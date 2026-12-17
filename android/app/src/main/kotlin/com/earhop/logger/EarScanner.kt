package com.earhop.logger

import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Handler
import android.os.Looper

/**
 * Reads the AirPods proximity pairing beacon (see project brief).
 * Manufacturer payload after the company id: [0]=0x07 [1]=len [2]=0x01 [3..4]=model (little endian) [5]=status.
 * Starts with a filtered scan, and falls back to an unfiltered scan if no beacon arrives, because some
 * phones drop manufacturer data filters.
 */
class EarScanner(private val ctx: Context, private val minRssi: Int, private val allowAnyModel: Boolean) {
    private val knownModels = setOf(0x2014, 0x2924, 0x2024, 0x200E, 0x2013)
    private var lastIgnoredLog = 0L
    /** One entry per broadcasting address; rssi is smoothed so one weak packet does not move it. */
    private class Source(var status: Int, var count: Int, var rssi: Double, var at: Long) {
        var wornSide: BeaconPick.Side? = null
    }
    private val sources = java.util.concurrent.ConcurrentHashMap<String, Source>()
    @Volatile private var aacpEar: String? = null
    private var directPlacement: AacpProtocol.Msg.Ear? = null
    private var aacpWornSide: BeaconPick.Side? = null
    private var scanner: BluetoothLeScanner? = null
    private val main = Handler(Looper.getMainLooper())
    private var gentle = false
    private var started = false

    private var beaconVal: String? = null
    private var beaconSeenAt = 0L
    private var candidate: String? = null
    private var candidateSince = 0L
    private var aacpChangedAt = 0L
    private var resolved = ""

    /** Instant in-ear state from the direct control channel, or null when it is not connected. */
    @Synchronized
    fun setAacp(report: AacpProtocol.Msg.Ear?): Boolean {
        val ear = report?.ear
        val changed = ear != aacpEar
        if (changed) {
            val now = System.currentTimeMillis()
            aacpChangedAt = now
            aacpWornSide = if (aacpEar == "both" && ear == "one" && report != null) {
                // The first removal packet uses the previous roles. Later packets may swap them.
                val fresh = sources.values.filter { now - it.at < 2500 }
                val broadcasting = BeaconPick.pickWornSide(fresh.map {
                    BeaconPick.broadcastingSide(it.status).takeIf { _ -> it.status and 0x0A == 0x0A } to it.rssi
                })
                broadcasting?.let { BeaconPick.sideAtRemoval(it, report) }
            } else null
        }
        aacpEar = ear
        directPlacement = report
        if (EhState.airPodsOwner) main.post { queuePicture() }
        return changed && report?.valid == true
    }

    private var pictureStatus = 0
    private var pictureCount: Int? = null
    private var pictureAt = 0L
    private var lidOpen = false

    // Coalesce a burst from the two transmitters without touching the wear policy.
    private val updatePicture = Runnable {
        pictureQueued = false
        if (!EhState.airPodsOwner) return@Runnable
        val now = System.currentTimeMillis()
        val fresh = now - pictureAt in 0..2500
        val direct = synchronized(this) { directPlacement?.takeIf { it.valid } }
        val count = direct?.count ?: pictureCount?.takeIf { fresh } ?: return@Runnable
        val wear = when (count) { 2 -> "both"; 1 -> "one"; else -> "none" }
        val side = if (count == 1) {
            BeaconPick.wornSide(pictureStatus, pictureCount).takeIf { fresh } ?: aacpWornSide ?: wornSide
        } else null
        val slots = when {
            count == 2 -> emptySet()
            direct?.primary == 2 && direct.secondary == 2 -> setOf(BeaconPick.Side.LEFT, BeaconPick.Side.RIGHT)
            direct != null && direct.primary != 2 && direct.secondary != 2 -> emptySet()
            direct != null && side != null -> setOf(side.opposite())
            fresh -> BeaconPick.inCase(pictureStatus)
            else -> emptySet()
        }
        val picture = BudsPresentation.local(wear, false, null, null, side, slots)
        val open = fresh && lidOpen && slots.isNotEmpty()
        EhState.phonePictureAt = now
        if (picture != EhState.phonePicture || open != EhState.phoneLidOpen) {
            EhState.phonePicture = picture
            EhState.phoneLidOpen = open
            EhState.onPhonePicture?.invoke()
        }
    }

    private var pictureQueued = false
    private fun queuePicture() {
        if (pictureQueued) return
        pictureQueued = true
        main.postDelayed(updatePicture, 45)
    }

    /**
     * Beacon state: the earbuds may broadcast from more than one address, so each source is tracked
     * separately and the lowest in-ear count among fresh sources wins. A new value must hold for
     * 300 ms before it is adopted, which filters out single stray packets.
     */
    private fun beaconNow(now: Long) {
        val fresh = sources.values.filter { now - it.at < 2500 }
        if (fresh.isEmpty()) return
        beaconSeenAt = fresh.maxOf { it.at }
        val n = BeaconPick.pick(fresh.map { Pair(it.count, it.rssi) }) ?: return
        val raw = when (n) { 2 -> "both"; 1 -> "one"; else -> "none" }
        if (beaconVal == null) { beaconVal = raw; return }
        if (raw == beaconVal) { candidate = null; return }
        if (raw != candidate) { candidate = raw; candidateSince = now }
        // Fewer buds in ("out") must hold for 1 s before it shows, like on the Mac (2026-12-01). A later "one" after
        // "none" is often the second bud reporting late, so it also needs a second. More buds in needs 300 ms.
        else if (now - candidateSince >= (if (rank(raw) < rank(beaconVal) || (beaconVal == "none" && raw == "one")) 1000L else 300L)) {
            beaconVal = raw; candidate = null
        }
    }

    private fun rank(e: String?) = when (e) { "both" -> 2; "one" -> 1; else -> 0 }

    /**
     * The direct channel wins while it has a wear report. Beacons can arrive late or out of order.
     */
    /** Where the last value came from: direct, beacon or none. */
    @Volatile var via = "none"; private set
    @Volatile var wornSide: BeaconPick.Side? = null; private set
    @Volatile var inCase: Set<BeaconPick.Side> = emptySet(); private set

    /**
     * Ear state with confidence. The direct channel is exact. On the beacon, "none" is reliable, while the second bud's
     * removal can arrive 24 to 33 s late, so "one" and "both" are medium.
     */
    val reading: EarReading
        get() {
            val e = ear
            return when {
                e == "unknown" -> EarReading.UNKNOWN
                via == "direct" -> EarReading(e, "airpods-direct", "high")
                e == "none" -> EarReading(e, "airpods-beacon", "high")
                else -> EarReading(e, "airpods-beacon", "medium")
            }
        }

    val ear: String
        @Synchronized get() {
            val now = System.currentTimeMillis()
            beaconNow(now)
            // The last beacon reading stays 30 s when beacons stop (closed case, out of range), instead of flipping to
            // unknown and back every few seconds (2026-12-01).
            val b = if (beaconVal != null && now - beaconSeenAt < 30_000) beaconVal else null
            val a = aacpEar
            val (value, via) = when {
                a != null -> Pair(a, "direct")
                b != null -> Pair(b, "beacon")
                else -> Pair("unknown", "none")
            }
            this.via = via
            // The direct report has primary/secondary roles that can swap. Use the beacon for physical side.
            wornSide = if (value == "one") {
                val fresh = sources.values.filter { now - it.at < 2500 }
                val cutoff = if (a == "one") aacpChangedAt - 250 else 0L
                val observed = BeaconPick.pickWornSide(fresh.map { source ->
                    source.wornSide.takeIf { source.at >= cutoff } to source.rssi
                })
                if (a == "one" && observed != null) aacpWornSide = observed
                observed ?: aacpWornSide.takeIf { a == "one" }
            } else null
            val direct = directPlacement
            val beaconCase = sources.values.filter { now - it.at < 2500 }.maxByOrNull { it.rssi }
                ?.let { BeaconPick.inCase(it.status) }.orEmpty()
            val worn = wornSide
            inCase = when {
                value == "both" || value == "unknown" -> emptySet()
                direct?.primary == 2 && direct.secondary == 2 -> setOf(BeaconPick.Side.LEFT, BeaconPick.Side.RIGHT)
                direct?.count == 1 && worn != null ->
                    if (direct.primary == 2 || direct.secondary == 2) setOf(worn.opposite()) else emptySet()
                direct != null && direct.primary != 2 && direct.secondary != 2 -> emptySet()
                worn != null -> beaconCase - worn
                else -> beaconCase
            }
            val key = "$value/$via"
            if (key != resolved) {
                resolved = key
                if (value != "unknown") EhLog.w("ear: CHANGE -> $value (via $via, sources=${sources.size})")
            }
            return value
        }

    private val callback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, r: ScanResult) {
            val md = r.scanRecord?.getManufacturerSpecificData(0x004C) ?: return
            EhState.appleSeen++
            if (md.size < 6 || md[0] != 0x07.toByte()) return
            val rssi = r.rssi
            val model = ((md[4].toInt() and 0xFF) shl 8) or (md[3].toInt() and 0xFF)
            val status = md[5].toInt() and 0xFF
            if (rssi < minRssi) return
            if (!allowAnyModel && model !in knownModels) {
                val t = System.currentTimeMillis()
                if (t - lastIgnoredLog > 30000) { lastIgnoredLog = t; EhLog.w("ear: ignored other AirPods model=%04x rssi=$rssi".format(model)) }
                return
            }
            // A bud not reporting gives an unknown reading, not "one out" (BeaconPick.inEar). Same as the Mac.
            val pods = if (md.size > 6) md[6].toInt() and 0xFF else 0
            val inEar = BeaconPick.inEar(status, pods)
            val known = inEar != null
            val n = inEar ?: 0
            val now = System.currentTimeMillis()
            val addr = r.device?.address ?: "?"
            if (!known && sources[addr] == null) return
            val src = sources.getOrPut(addr) { Source(-1, -1, rssi.toDouble(), now) }
            if (src.status != status) {
                EhLog.w("ear: src ${addr.takeLast(5)} status=0x%02x (in-ear count ${if (known) "$n" else "unknown"}) rssi=$rssi".format(status))
            }
            src.status = status; if (known) src.count = n
            src.wornSide = BeaconPick.wornSide(status, inEar)
            src.rssi = src.rssi * 0.7 + rssi * 0.3; src.at = now
            sources.entries.removeIf { now - it.value.at > 30000 }
            EhState.beaconAt = now
            // Battery only from the strongest source: your own AirPods, not a pair nearby.
            val strongest = sources.values.filter { now - it.at < 10000 }.maxByOrNull { it.rssi }
            if (EhState.airPodsOwner && known && md.size > 6 &&
                strongest != null && src.rssi >= strongest.rssi - 8) {
                pictureStatus = status
                pictureCount = n
                pictureAt = now
                lidOpen = BudsPresentation.openLid(model, md)
                queuePicture()
            }
            if (md.size > 6 && strongest === src) {
                val cs = if (md.size > 7) (md[7].toInt() and 0x0F) else 15
                if (cs <= 10 && EhState.airPodsConnected(now)) {
                    EhState.rememberAirPodsCase(CaseBattery(cs * 10, now, exact = false))
                }
                val (left, right) = BeaconPick.batteryLevels(status, pods)
                if (left >= 0 || right >= 0)
                    EhState.airPodsBeaconBattery = AacpProtocol.Battery(left = left, right = right, leftAt = now, rightAt = now)
            }
            EhState.beaconInfo = "status=0x%02x model=%04x rssi=$rssi sources=${sources.size}".format(status, model)
        }

        override fun onScanFailed(errorCode: Int) {
            EhLog.w("ear: scan failed code=$errorCode")
        }
    }

    @SuppressLint("MissingPermission")
    private fun startScan(filtered: Boolean) {
        val sc = scanner ?: return
        try {
            val settings = ScanSettings.Builder()
                .setScanMode(if (gentle) ScanSettings.SCAN_MODE_BALANCED else ScanSettings.SCAN_MODE_LOW_LATENCY).build()
            if (filtered) {
                val filter = ScanFilter.Builder()
                    .setManufacturerData(0x004C, byteArrayOf(0x07), byteArrayOf(0xFF.toByte())).build()
                sc.startScan(listOf(filter), settings, callback)
            } else {
                sc.startScan(null, settings, callback)
            }
            EhState.scanMode = if (filtered) "filtered" else "unfiltered"
            EhLog.w("ear: ${EhState.scanMode} scan started${if (gentle) " (gentle)" else ""}")
        } catch (e: SecurityException) {
            EhLog.w("ear: scan blocked, grant location and Bluetooth permission")
        } catch (e: Exception) {
            EhLog.w("ear: scan error ${e.message}")
        }
    }

    @SuppressLint("MissingPermission")
    fun start() {
        val bm = ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
        scanner = bm.adapter?.bluetoothLeScanner
        if (scanner == null) {
            EhLog.w("ear: bluetooth off or unavailable")
            return
        }
        started = true
        val scanStartedAt = System.currentTimeMillis()
        startScan(true)
        // If the filter delivers nothing for this scan, switch to an unfiltered scan.
        main.postDelayed({
            if (EhState.beaconAt < scanStartedAt && scanner != null) {
                EhLog.w("ear: no beacon with filter after 10s, trying an unfiltered scan")
                try { scanner?.stopScan(callback) } catch (e: Exception) { }
                startScan(false)
            }
        }, 10000)
    }

    private var gentleWant = false
    private var gentleWantSince = 0L

    /**
     * While audio streams to the AirPods, scan less aggressively to avoid crackling. The mode changes only after the
     * wish held 10 s: it used to follow every start and stop of playback, and restarting the scan six times in 17 s
     * crossed Android's limit (5 scan starts per 30 s), which silently stops the scan and ear detection with it
     * (2026-11-30).
     */
    @SuppressLint("MissingPermission")
    fun setGentle(on: Boolean) {
        if (!started) return
        val now = System.currentTimeMillis()
        if (on != gentleWant) { gentleWant = on; gentleWantSince = now }
        if (on == gentle || now - gentleWantSince < 10_000) return
        gentle = on
        try { scanner?.stopScan(callback) } catch (e: Exception) { }
        startScan(EhState.scanMode != "unfiltered")
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        pictureQueued = false
        pictureAt = 0L
        EhState.phonePicture = null
        EhState.phoneLidOpen = false
        main.removeCallbacksAndMessages(null)
        try { scanner?.stopScan(callback) } catch (e: Exception) { }
        scanner = null
    }
}
