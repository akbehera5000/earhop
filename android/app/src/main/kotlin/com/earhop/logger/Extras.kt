package com.earhop.logger

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.Build
import android.view.KeyEvent

/**
 * Settings shared between devices (same names and rule as SettingsSync.swift): switching rules, clipboard options, low
 * battery alerts, speaker fallback and the sleep timer length. Each carries when it was last changed; the newest
 * change wins everywhere (stamps corrected for the sender's clock offset). Device name, secret and the per-device Buds
 * settings stay local.
 */
object SettingsSync {
    val portalStyles = listOf("orbit", "vortex", "ripple", "aurora")
    /** Wire name to (preference name, default). */
    val keys: Map<String, Pair<String, Any>> = linkedMapOf(
        "portalAnimation" to ("portalAnimation" to "orbit"),
        "autoSwitch" to ("auto" to true), "speakerFallback" to ("speakerFallback" to true),
        "followAttention" to ("followAttention" to false), "lowBatteryAlerts" to ("lowBatteryAlerts" to true),
        "volumeHandover" to ("volumeHandover" to true), "pauseWhenOneOut" to ("pauseOnOne" to true),
        "transport" to ("transport" to "both"), "clipSync" to ("clipSync" to true), "clipImages" to ("clipImages" to true),
        "clipReceive" to ("clipReceive" to true), "clipTransport" to ("clipTransport" to "both"),
        "clipSyncSensitive" to ("clipSyncSensitive" to false), "clipSyncFiles" to ("clipSyncFiles" to false),
        "clipSkipPasswords" to ("clipSkipPasswords" to false), "sleepMinutes" to ("sleepMinutes" to 30),
    )

    /**
     * The changes to apply: keys whose remote stamp, in this clock, is newer than ours and whose value differs from ours.
     * An equal value is never taken: every device sends the whole set every 5 minutes and each conversion moves a stamp
     * a little, so taking equal values made the same settings bounce between the devices forever, with stamps that kept
     * growing until an old value could beat a real newer change. Pure, unit tested.
     */
    fun merge(local: Map<String, Long>, remote: Map<String, Pair<Any, Long>>, offsetMs: Long,
              localValues: Map<String, Any> = emptyMap(), nowMs: Long = Long.MAX_VALUE / 2): Map<String, Pair<Any, Long>> =
        // A stamp more than a minute in the future (a clock that jumped ahead) is refused: kept, it would beat every
        // real change on every device until that time came.
        remote.filter { (k, r) -> k in keys && (k != "portalAnimation" || r.first in portalStyles) && localValues[k]?.toString() != r.first.toString() && r.second - offsetMs > (local[k] ?: 0L) &&
            r.second - offsetMs <= nowMs + 60_000 }.mapValues { (_, r) -> Pair(r.first, r.second - offsetMs) }

    fun values(ctx: Context): Map<String, Any> {
        val p = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)
        return keys.mapValues { (_, d) ->
            when (val def = d.second) {
                is Boolean -> p.getBoolean(d.first, def)
                is Int -> p.getInt(d.first, def)
                else -> p.getString(d.first, def as String) ?: def
            }
        }
    }

    fun stamps(ctx: Context): Map<String, Long> {
        val p = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)
        return keys.keys.associateWith { p.getLong("stamp_$it", 0L) }
    }

    /** Valid values only. */
    fun apply(ctx: Context, k: String, v: Any, stamp: Long) {
        val d = keys[k] ?: return
        val e = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE).edit()
        when (d.second) {
            is Boolean -> (v as? Boolean)?.let { e.putBoolean(d.first, it) } ?: return
            is Int -> (v as? Number)?.toInt()?.takeIf { it in 5..240 }?.let { e.putInt(d.first, it) } ?: return
            else -> (v as? String)?.takeIf { if (k == "portalAnimation") it in portalStyles else it in setOf("ble", "both", "wifi") }?.let { e.putString(d.first, it) } ?: return
        }
        e.putLong("stamp_$k", stamp).apply()
    }

    fun encode(ctx: Context): ByteArray {
        val v = org.json.JSONObject(); val t = org.json.JSONObject()
        values(ctx).forEach { (k, x) -> v.put(k, x) }
        stamps(ctx).forEach { (k, s) -> if (s > 0) t.put(k, s) }
        return org.json.JSONObject().put("v", v).put("t", t).toString().toByteArray()
    }

    fun decode(b: ByteArray): Map<String, Pair<Any, Long>> = try {
        val o = org.json.JSONObject(String(b, Charsets.UTF_8))
        val v = o.getJSONObject("v"); val t = o.getJSONObject("t")
        v.keys().asSequence().mapNotNull { k -> t.optLong(k, 0L).takeIf { it > 0 }?.let { k to Pair(v.get(k), it) } }.toMap()
    } catch (e: Exception) { emptyMap() }
}

/**
 * Battery reports and alerts, volume handover, shared settings and the sleep timer, run by the service every tick.
 * Messages travel as clip-channel control messages: "batt", "vol" and "settings".
 */
class Extras(private val ctx: Context) {
    private val prefs = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)
    private val alerts = BatteryAlerts()
    private val airPodsCare = AirPodsBatteryCare()
    private val learnedBattery = ctx.getSharedPreferences("airpods-battery-estimates", Context.MODE_PRIVATE)
    private var careDevice: String? = null
    private var careReset = 0L
    private var careTarget = 100
    private var careAlertsEnabled = false
    private var lastBattKey = ""; private var lastBattAt = 0L; private var checkedAt = 0L
    private var lastCaseKey: Pair<Int, Boolean>? = null
    private var lastCaseSentAt = 0L
    private var remoteVol: Triple<String, Float, Long>? = null
    private var lastVolSent = -1f; private var lastVolAt = 0L; private var wasOwner = false
    @Volatile private var ownerAt = 0L
    private var lastShared: Map<String, String> = emptyMap(); private var sharedAt = 0L; private var sharedPeers = setOf<String>()
    private var lastSentEarbuds: EarbudSelection? = null
    private var earbudsSentAt = 0L
    @Volatile private var remoteBattAt = 0L
    private var lastBudsPacket: Pair<String, Long>? = null
    private var lastAirPodsBatteryPacket: Pair<String, Long>? = null
    private var lastAirPodsRoutePacket: Pair<String, Long>? = null

    /** Messages from other devices. */
    fun onControl(item: ClipItem) {
        val text = String(item.data, Charsets.UTF_8)
        when (item.kind) {
            EarbudSelection.KIND -> {
                val selection = EarbudSelection.decode(text, System.currentTimeMillis()) ?: return
                if (EarbudSelection.receive(ctx, selection)) EhLog.w("earbuds: shared selection ${selection.choice} received from ${item.dev}")
            }
            "airpods-case" -> CaseBattery.decode(text, System.currentTimeMillis())?.let(EhState::rememberAirPodsCase)
            "airpods-route" -> {
                val now = System.currentTimeMillis()
                val peer = EhState.peers[item.dev] ?: return
                if (peer.prof != "airpods" || EhState.holder("airpods", now)?.name != item.dev ||
                    text !in setOf("stereo", "media", "call", "unverified") ||
                    !ClockGuard.shared.fresh(item.dev, item.ts, now, 20_000)) return
                if (lastAirPodsRoutePacket?.let { it.first == item.dev && it.second >= item.ts } == true) return
                lastAirPodsRoutePacket = item.dev to item.ts
                val transit = ClockGuard.shared.offset(item.dev)?.let { (now - (item.ts - it)).coerceAtLeast(0) } ?: 0
                EhState.peerAirPodsRoute = Triple(item.dev, text, now - transit)
            }
            "batt" -> {
                val p = text.split(",")
                val active = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
                val profile = p.getOrNull(6) ?: EhState.peers[item.dev]?.prof
                if (p.size < 6 || profile != active) return
                if (active == "buds") {
                    if (localBattery() != null) return
                    val now = System.currentTimeMillis()
                    val holder = EhState.peers.values.filter { it.owner && it.prof == "buds" && now - it.seenAt < 10_000 }
                        .maxByOrNull { it.seenAt }
                    if (holder != null && holder.name != item.dev) return
                }
                val now = System.currentTimeMillis()
                val senderOwnsAirPods = EhState.peers[item.dev]?.let {
                    it.owner && it.prof == "airpods" && now - it.seenAt < 10_000
                } == true
                if (EhState.owner && (active != "airpods" || !senderOwnsAirPods)) return
                val l = p[0].toIntOrNull()?.takeIf { it in 0..100 } ?: -1
                val r = p[1].toIntOrNull()?.takeIf { it in 0..100 } ?: -1
                if (active == "airpods" && l < 0 && r < 0) return
                val case = p[2].toIntOrNull()?.takeIf { it in 0..100 } ?: -1
                val age = if (active == "buds" && p.size > 7) {
                    val reportedAge = p[7].toLongOrNull()?.takeIf { it in 0 until 600_000 } ?: return
                    val delay = ClockGuard.shared.offset(item.dev)?.let { (now - (item.ts - it)).coerceAtLeast(0) } ?: 0
                    (reportedAge + delay).takeIf { it < 600_000 } ?: return
                } else 0
                if (active == "buds") {
                    if (lastBudsPacket?.let { it.first == item.dev && it.second > item.ts } == true) return
                    lastBudsPacket = item.dev to item.ts
                } else {
                    val holder = EhState.peers.values.filter { it.owner && it.prof == "airpods" && now - it.seenAt < 10_000 }
                        .maxByOrNull { it.seenAt }
                    if (holder != null && holder.name != item.dev) return
                    if (lastAirPodsBatteryPacket?.let { it.first == item.dev && it.second >= item.ts } == true) return
                    lastAirPodsBatteryPacket = item.dev to item.ts
                    EhState.peerAirPodsMode = p.getOrNull(7)?.takeIf { it.startsWith("mode=") }
                        ?.removePrefix("mode=")?.let(AacpProtocol::modeLabel)?.let { Triple(item.dev, it, now) }
                    val times = p.getOrNull(8)?.takeIf { it.startsWith("age=") }?.removePrefix("age=")?.split(':')
                    val transit = ClockGuard.shared.offset(item.dev)?.let { (now - (item.ts - it)).coerceAtLeast(0) } ?: 0
                    fun reportedAt(part: Int): Long? = times?.takeIf { it.size == 2 }?.get(part)?.toLongOrNull()
                        ?.takeIf { it >= 0 && transit < 600_000 && it < 600_000 - transit }?.let { now - it - transit }
                    EhState.peerAirPodsBatteryTimes = Triple(item.dev, reportedAt(0), reportedAt(1))
                }
                EhState.batDev = item.dev; EhState.batProfile = active
                EhState.batA = l; EhState.batB = r
                if (active == "buds") {
                    val caseLive = case >= 0 && p.getOrNull(8) == "1"
                    if (case >= 0 && (caseLive || p.size <= 8 || EhState.batCase < 0)) EhState.batCase = case
                    EhState.budsCaseLive = caseLive
                }
                EhState.batAt = now - age; remoteBattAt = EhState.batAt
                remoteCharging = Triple(l >= 0 && p[3] == "1", r >= 0 && p[4] == "1", p[5] == "1")
                EhState.remoteBatteryCharging = remoteCharging.copy(
                    third = remoteCharging.third && case >= 0 && case == EhState.caseLevel(active == "buds"))
            }
            "vol" -> text.toFloatOrNull()?.let { remoteVol = Triple(item.dev, it, System.currentTimeMillis()) }
            "hello" -> {
                // Another device says what it is (Mac, Windows PC, tablet, ...), for its icon here.
                val k = Hello.decode(item.data) ?: return
                if (!DeviceNames.valid(item.dev)) return
                NameBook.add(item.dev)
                if (DeviceBook.setAnnounced(ctx, item.dev, k)) EhLog.w("devices: ${item.dev} is a ${k.title}")
            }
            "settings" -> {
                val apply = SettingsSync.merge(SettingsSync.stamps(ctx), SettingsSync.decode(item.data), ClockGuard.shared.offset(item.dev) ?: 0L,
                    SettingsSync.values(ctx), System.currentTimeMillis())
                if (apply.isEmpty()) return
                apply.forEach { (k, r) -> SettingsSync.apply(ctx, k, r.first, r.second) }
                lastShared = SettingsSync.values(ctx).mapValues { it.value.toString() }
                EhLog.w("settings: ${apply.keys.sorted().joinToString(", ")} changed on ${item.dev}, applied here")
            }
        }
    }
    @Volatile private var remoteCharging = Triple(false, false, false)

    /** This device's own battery reading (the Buds channel or the AirPods beacon), or null. */
    private fun localBattery(): List<Any>? {
        val c = EhState.budsClient
        if (Earbuds.isBuds(ctx)) {
            if (c == null || !c.connected || !EhState.owner) return null
            val s = c.snapshot()
            if (s.batteryAge(System.currentTimeMillis()) == null) return null
            return listOf(s.battL, s.battR, EhState.batCase, s.chargeL, s.chargeR, s.chargeCase && s.caseLive, s.batteryAt, s.caseLive)
        }
        val direct = EhState.aacpClient?.takeIf { EhState.airPodsOwner && it.connected }?.battery
        val case = EhState.caseLevel(false)
        if (direct != null) return listOf(direct.left, direct.right, case, direct.chargingLeft, direct.chargingRight,
            direct.case >= 0 && direct.case == case && direct.chargingCase, direct.leftAt, direct.rightAt)
        return null
    }

    private fun channel(id: String, name: String) {
        if (Build.VERSION.SDK_INT >= 26) {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(id) == null) nm.createNotificationChannel(NotificationChannel(id, name, NotificationManager.IMPORTANCE_DEFAULT))
        }
    }

    private fun notify(id: Int, title: String, text: String, batteryCare: Boolean = false) {
        val channelId = if (batteryCare) "earhop-battery-care" else "earhop-battery"
        channel(channelId, if (batteryCare) "AirPods battery care" else "Low battery")
        @Suppress("DEPRECATION")
        val b = if (Build.VERSION.SDK_INT >= 26) android.app.Notification.Builder(ctx, channelId) else android.app.Notification.Builder(ctx)
        try { ctx.getSystemService(NotificationManager::class.java).notify(id, b.setSmallIcon(R.drawable.ic_tile_take).setContentTitle(title).setContentText(text).setAutoCancel(true).build()) } catch (e: Exception) { }
    }

    /** Every 2 s: share this device's own battery levels and alert at 20 % and 10 %. */
    fun batteryTick() {
        val now = System.currentTimeMillis()
        if (now - checkedAt < 2000) return
        checkedAt = now
        airPodsBatteryCareTick(now)
        if (EhState.airPodsOwner) EhState.airPodsCase?.let { reading ->
            val key = reading.level to reading.exact
            if (key != lastCaseKey || now - lastCaseSentAt >= 60_000) {
                lastCaseKey = key
                lastCaseSentAt = now
                ClipSync.sendControl(ctx, "airpods-case", reading.encode().toByteArray(), null)
            }
        } else lastCaseKey = null
        val local = localBattery()
        val l: Int; val r: Int; val c: Int; val ch: Triple<Boolean, Boolean, Boolean>
        if (local != null) {
            l = local[0] as Int; r = local[1] as Int; c = local[2] as Int; ch = Triple(local[3] as Boolean, local[4] as Boolean, local[5] as Boolean)
            val profile = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
            val key = "$l,$r,$c,${if (ch.first) 1 else 0},${if (ch.second) 1 else 0},${if (ch.third) 1 else 0},$profile"
            val caseLive = profile != "buds" || local[7] == true
            val mode = if (profile == "airpods" && EhState.airPodsOwner) EhState.aacpClient?.noise() else null
            val signature = "$key,$caseLive,$mode"
            if (signature != lastBattKey || now - lastBattAt > 60_000) {
                lastBattKey = signature; lastBattAt = now
                val payload = if (profile == "buds") {
                    val age = (now - (local[6] as Long)).coerceAtLeast(0)
                    val caseFlag = if (caseLive) 1 else 0
                    "$key,$age,$caseFlag"
                } else {
                    fun age(index: Int): Long = (local[index] as Long).takeIf { it > 0 }?.let { (now - it).coerceAtLeast(0) } ?: -1
                    "$key,mode=${mode.orEmpty()},age=${age(6)}:${age(7)}"
                }
                ClipSync.sendControl(ctx, "batt", payload.toByteArray(), null)
            }
        } else if (now - remoteBattAt < 600_000 && EhState.showEarbudBattery(Earbuds.isBuds(ctx), now)) {
            l = EhState.batA; r = EhState.batB; c = EhState.caseLevel(Earbuds.isBuds(ctx)); ch = remoteCharging
        } else { lastBattKey = ""; return }
        if (!prefs.getBoolean("lowBatteryAlerts", true)) return
        val buds = if (Earbuds.isBuds(ctx)) "Galaxy Buds" else "AirPods"
        listOf(Triple("left", l, ch.first) to "Left earbud", Triple("right", r, ch.second) to "Right earbud", Triple("case", c, ch.third) to "$buds case")
            .forEachIndexed { i, (p, words) ->
                alerts.update(p.first, p.second, p.third)?.let { t ->
                    notify(4100 + i, "$words battery low", "${p.second} % left" + if (t == 10) ", charge soon" else "")
                    EhLog.w("battery: ${p.first} at ${p.second} % (alert at $t %)")
                }
            }
    }

    private fun airPodsBatteryCareTick(now: Long) {
        val airPods = if (Earbuds.isBuds(ctx)) null else EhState.aacpClient
        val client = airPods?.takeIf { EhState.airPodsOwner && it.connected }
        val source = client?.batterySource
        val battery = client?.battery
        val reset = prefs.getLong("airPodsBatteryReset", 0)
        val target = prefs.getInt("airPodsChargeTarget", 100).coerceIn(80, 100)
        val alertsEnabled = prefs.getBoolean("airPodsChargedAlert", false)
        if ((source != null && source != careDevice) || reset != careReset ||
            target != careTarget || careAlertsEnabled != alertsEnabled) {
            airPodsCare.clearSession()
            if (source != null) careDevice = source
            careReset = reset; careTarget = target; careAlertsEnabled = alertsEnabled
        }
        fun sample(level: Int, stamp: Long, charging: Boolean) = if (level >= 0 && stamp > 0 && now - stamp in 0L..120_000L)
            AirPodsBatteryCare.Sample(level, stamp, charging) else null
        val samples = listOf(
            battery?.let { sample(it.left, it.leftAt, it.chargingLeft) },
            battery?.let { sample(it.right, it.rightAt, it.chargingRight) },
            battery?.let { sample(it.case, it.caseAt, it.chargingCase) }
        )
        val playing = EhState.playing && !EhState.call
        val estimatesEnabled = prefs.getBoolean("airPodsBatteryEstimates", false)
        EhState.airPodsBatteryEstimates = samples.mapIndexed { part, reading ->
            val side = if (part == 0) BeaconPick.Side.LEFT else BeaconPick.Side.RIGHT
            val listening = part < 2 && playing && (EhState.ear == "both" || EhState.ear == "one" && EhState.wornAirPod == side)
            if (!estimatesEnabled || source == null || reading == null) {
                airPodsCare.observe(part, null, false, null)
                null
            } else {
                val key = "$reset/$source/$part/${reading.charging}"
                val saved = learnedBattery.getFloat(key, 0f).takeIf { it > 0 }
                val learned = airPodsCare.observe(part, reading, listening, saved)
                if (learned != null && prefs.getLong("airPodsBatteryReset", 0) == reset) {
                    learnedBattery.edit().putFloat(key, learned).apply()
                }
                airPodsCare.estimate(reading.takeIf { it.charging || listening }, learned ?: saved, target)
            }
        }
        if (alertsEnabled && airPodsCare.reachedTarget(samples, now, target)) {
            notify(4110, "AirPods charge target reached", "The parts that were charging reached $target%.", batteryCare = true)
        }
        val docked = airPods?.dockingReport?.takeIf { now - it.second in 0L..5_000L }?.first
        val case = EhState.airPodsCase
        if (airPodsCare.remindCase(docked, case, now) && prefs.getBoolean("airPodsCaseReminder", false)) {
            notify(4111, "Charge your AirPods case", "The case last reported ${case?.level}% battery.", batteryCare = true)
        }
    }

    /**
     * While this device has the earbuds it tells the others its volume; when they arrive here it takes the last one.
     * This device's own volume profile wins over the handover (they used to fight: the profile, then 1.5 s later the
     * handover). A device reports only after holding the earbuds 5 s, so a stray connection of a second or two (the
     * earbuds reconnecting by themselves during a handoff) does not set everyone's volume.
     */
    fun volumeTick(owner: Boolean) {
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
        val rv = remoteVol
        val now0 = System.currentTimeMillis()
        if (owner && !wasOwner) ownerAt = now0
        if (owner && !wasOwner && prefs.getBoolean("volumeHandover", true) && !prefs.getBoolean("volumeOn", false) &&
            rv != null && now0 - rv.third < 600_000) {
            val session = ownerAt
            val controller = EhState.controller
            val filter = controller?.filter
            android.os.Handler(ctx.mainLooper).postDelayed({
                if (!EhState.running || !EhState.owner || ownerAt != session ||
                    controller !== EhState.controller || controller == null || filter == null ||
                    controller.filter != filter || !controller.claimer.isActiveMediaDevice(filter)) return@postDelayed
                try { am.setStreamVolume(AudioManager.STREAM_MUSIC, Math.round(rv.second * max), 0) } catch (e: Exception) { }
                EhLog.w("volume: set to ${(rv.second * 100).toInt()} %, as on ${rv.first}")
            }, 1500)
        }
        wasOwner = owner
        if (!owner || now0 - ownerAt < 5000) return
        val v = am.getStreamVolume(AudioManager.STREAM_MUSIC).toFloat() / max
        val now = System.currentTimeMillis()
        if (Math.abs(v - lastVolSent) > 0.02f || now - lastVolAt > 60_000) {
            lastVolSent = v; lastVolAt = now
            ClipSync.sendControl(ctx, "vol", "%.3f".format(java.util.Locale.US, v).toByteArray(), null)
        }
    }

    /** A shared setting changed here is stamped and sent; the whole set goes out every 5 minutes and to new devices. */
    fun settingsTick() {
        val now = System.currentTimeMillis()
        val vals = SettingsSync.values(ctx).mapValues { it.value.toString() }
        if (lastShared.isEmpty()) lastShared = vals
        var changed = false
        val e = prefs.edit()
        for ((k, v) in vals) if (lastShared[k] != v) { e.putLong("stamp_$k", now); changed = true }
        e.apply()
        lastShared = vals
        val peersNow = EhState.peers.filterValues { now - it.seenAt < 15_000 }.keys
        val newPeers = peersNow - sharedPeers
        val newPeer = newPeers.isNotEmpty()
        sharedPeers = peersNow
        EarbudSelection.read(ctx)?.let { selection ->
            if (peersNow.isNotEmpty() && (selection != lastSentEarbuds || now - earbudsSentAt >= 30_000)) {
                lastSentEarbuds = selection
                earbudsSentAt = now
                ClipSync.sendControl(ctx, EarbudSelection.KIND, selection.encode().toByteArray(), null)
            } else {
                for (peer in newPeers) {
                    ClipSync.sendControl(ctx, EarbudSelection.KIND, selection.encode().toByteArray(), peer)
                }
            }
        }
        if (changed || newPeer || now - sharedAt > 300_000) { sharedAt = now; ClipSync.sendControl(ctx, "settings", SettingsSync.encode(ctx), null) }
        // Tell the others what this device is (phone or tablet): at start, when a device joins, and every 10 minutes.
        if (newPeer || now - helloAt > 600_000) {
            helloAt = now
            val version = try { ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionName ?: "" } catch (e: Exception) { "" }
            ClipSync.sendControl(ctx, "hello", Hello.encode(DeviceBook.selfKind(ctx), "android", version), null)
        }
    }
    private var helloAt = 0L

    /** The sleep timer: when it ends, pause and let go of the earbuds. */
    fun sleepTick(owner: Boolean, controller: HandoffController?) {
        val until = EhState.sleepUntil
        if (until == 0L || System.currentTimeMillis() < until) return
        EhState.sleepUntil = 0L
        EhLog.w("sleep: timer ended, pausing and releasing the earbuds")
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PAUSE))
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PAUSE))
        if (owner) android.os.Handler(ctx.mainLooper).postDelayed({ controller?.manual(false) }, 1000)
        notify(4200, "Sleep timer", "Paused and released the earbuds")
    }

    companion object {
        fun setSleep(ctx: Context, minutes: Int) {
            if (minutes <= 0) { EhState.sleepUntil = 0L; EhLog.w("sleep: timer cancelled"); return }
            EhState.sleepUntil = System.currentTimeMillis() + minutes * 60_000L
            if (minutes in 5..240) ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE).edit().putInt("sleepMinutes", minutes).apply()
            EhLog.w("sleep: pause and release in $minutes min")
        }
    }
}

/**
 * Automation for Tasker and other apps (only when "Allow other apps to control EarHop" is on): broadcasts
 * com.earhop.logger.action.TAKE, RELEASE, SEND_CLIPBOARD, SEND_TEXT (extra "text"), SLEEP (extra "minutes") and
 * SLEEP_CANCEL.
 */
class AutomationReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, i: Intent) {
        val app = ctx.applicationContext
        if (!app.getSharedPreferences("earhop", Context.MODE_PRIVATE).getBoolean("allowAutomation", false)) {
            EhLog.w("automation: ${i.action} ignored, other apps are not allowed to control EarHop"); return
        }
        if (!EhState.running) { EhLog.w("automation: ${i.action} ignored, EarHop is stopped"); return }
        EhLog.w("automation: ${i.action?.substringAfterLast('.')}")
        when (i.action) {
            "com.earhop.logger.action.TAKE" -> EhState.controller?.manual(true)
            "com.earhop.logger.action.RELEASE" -> EhState.controller?.manual(false)
            "com.earhop.logger.action.SEND_TEXT" -> i.getStringExtra("text")?.let { ClipSync.sendClip(app, android.content.ClipData.newPlainText("Automation", it)) }
            "com.earhop.logger.action.SEND_CLIPBOARD" -> try {
                app.startActivity(Intent(app, ClipActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_USER_ACTION))
            } catch (e: Exception) { EhLog.w("automation: Android blocked opening the send screen; use SEND_TEXT with %CLIP") }
            "com.earhop.logger.action.SLEEP" -> Extras.setSleep(app, i.getIntExtra("minutes", app.getSharedPreferences("earhop", Context.MODE_PRIVATE).getInt("sleepMinutes", 30)))
            "com.earhop.logger.action.SLEEP_CANCEL" -> Extras.setSleep(app, 0)
        }
    }
}
