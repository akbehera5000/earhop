package com.earhop.logger

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothSocket
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid

/**
 * Opens the AirPods control channel (L2CAP PSM 0x1001) and reads their in-ear packets, which report each bud
 * instantly (the beacon cannot see one bud being removed on some pairs, this can), the exact battery and the
 * AirPods' own settings, and sends setting changes (noise control and the rest, see [AacpProtocol]).
 * Packet layout from community reverse engineering: 04 00 04 00 06 00 <primary> <secondary>,
 * where 0x00 = in ear, 0x01 = out of ear, 0x02 = in case. If the phone or the AirPods refuse the
 * connection, every failure is logged and the beacon stays in use.
 */
class AacpClient(
    private val connectedDevice: () -> BluetoothDevice?,
    private val onEar: (AacpProtocol.Msg.Ear?) -> Unit,
) {
    private fun isOwner() = connectedDevice() != null
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var running = false
    private var thread: Thread? = null
    @Volatile private var socket: BluetoothSocket? = null
    @Volatile private var suspendedUntil = 0L
    @Volatile private var out: java.io.OutputStream? = null
    @Volatile private var placement: AacpProtocol.Msg.Ear? = null
    @Volatile private var address: String? = null
    @Volatile var oneBudRequest: Pair<Int, Long>? = null; private set
    @Volatile var conversationRequest: Pair<Int, Long>? = null; private set
    @Volatile private var settingsReadbackSocket: BluetoothSocket? = null
    @Volatile private var equalizerReadbackSocket: BluetoothSocket? = null
    @Volatile var equalizer: AacpProtocol.Equalizer? = null; private set
    @Volatile var equalizerRequest: Pair<AacpProtocol.Equalizer, Long>? = null; private set
    @Volatile var equalizerCheckAt = 0L; private set
    val batterySource get() = address
    @Volatile var dockingReport: Pair<Int, Long>? = null; private set

    /** Settings the AirPods reported (id to value, see [AacpProtocol]); empty while the channel is closed. */
    val settings = java.util.concurrent.ConcurrentHashMap<Int, Int>()
    private val pendingSettings = java.util.concurrent.ConcurrentHashMap<Int, Pair<Int, Long>>()
    fun pendingSetting(id: Int): Pair<Int, Long>? = pendingSettings[id]
    @Volatile private var power: AacpProtocol.Battery? = null
    val battery get() = power?.withFreshCharging(System.currentTimeMillis())
    val connected get() = out != null
    val locatorRoute: Pair<String, java.io.OutputStream>?
        get() {
            val stream = out ?: return null
            val target = address ?: return null
            if (!running || android.os.SystemClock.elapsedRealtime() < suspendedUntil ||
                !isOwner() || placement?.canLocate != true || out !== stream) return null
            return target to stream
        }

    /** Sends one setting. Keep the reported value until the AirPods respond. */
    fun set(id: Int, value: Int): Boolean {
        val o = out ?: return false
        return try {
            synchronized(this) {
                if (out !== o || !isOwner()) return false
                if (id == AacpProtocol.ADAPTIVE_LEVEL && !AacpProtocol.canSetAdaptiveLevel(noise(), value)) return false
                o.write(AacpProtocol.control(id, value))
                o.flush()
                val request = if (settings[id] == value) null else value to android.os.SystemClock.elapsedRealtime()
                when (id) {
                    AacpProtocol.ONE_BUD -> oneBudRequest = request
                    AacpProtocol.CONVERSATION -> conversationRequest = request
                    AacpProtocol.NOISE -> noiseRequest = request
                    in AacpProtocol.confirmedSettings -> {
                        if (request == null) pendingSettings.remove(id)
                        else pendingSettings[id] = request
                    }
                }
                // Some firmware reports these settings only when the control socket opens.
                if (request != null &&
                    id in setOf(AacpProtocol.CONVERSATION, AacpProtocol.ONE_BUD, AacpProtocol.ADAPTIVE_LEVEL)) {
                    main.postDelayed({
                        synchronized(this) {
                            val current = socket
                            val pending = when (id) {
                                AacpProtocol.ONE_BUD -> oneBudRequest
                                AacpProtocol.CONVERSATION -> conversationRequest
                                else -> pendingSettings[id]
                            }
                            if (out === o && current != null && pending === request && isOwner() && !EhState.call) {
                                settingsReadbackSocket = current
                                runCatching { current.close() }
                                    .onFailure { EhLog.w("aacp: setting readback failed: ${it.message}") }
                            }
                        }
                    }, 500)
                }
            }
            EhLog.w("aacp: set 0x%02x = %d".format(id, value))
            true
        } catch (e: Exception) { EhLog.w("aacp: send failed ${e.message}"); false }
    }

    @Synchronized fun setEqualizer(value: AacpProtocol.Equalizer): Boolean {
        val stream = out ?: return false
        val current = socket ?: return false
        if (!isOwner() || equalizer == null || EhState.call) return false
        if (equalizerCheckAt == 0L && !requestEqualizer()) return false
        return runCatching {
            stream.write(value.packet())
            stream.flush()
            val request = value to android.os.SystemClock.elapsedRealtime()
            equalizerRequest = request
            // Some firmware reports EQ only when the control channel opens.
            main.postDelayed({
                synchronized(this) {
                    if (out === stream && socket === current && equalizerRequest === request && isOwner() && !EhState.call) {
                        equalizerReadbackSocket = current
                        runCatching { current.close() }
                    }
                }
            }, 750)
            true
        }.getOrDefault(false)
    }

    @Synchronized fun requestEqualizer(): Boolean {
        val stream = out ?: return false
        if (!isOwner() || EhState.call) return false
        return runCatching {
            // The AirPods use this unspecified-region request to expose their Custom EQ setting.
            val query = ByteArray(14) { 0xff.toByte() }
            query[0] = 4; query[1] = 0; query[2] = 4; query[3] = 0
            query[4] = 0x29; query[5] = 0; query[6] = 0
            stream.write(query)
            stream.flush()
            equalizerCheckAt = android.os.SystemClock.elapsedRealtime()
            true
        }.getOrDefault(false)
    }

    // Off needs "Allow Off" on, else the AirPods ignore it and stay in their mode (2026-11-30).
    fun setNoise(mode: String): Boolean {
        if (mode == "off" && switch(AacpProtocol.ALLOW_OFF) == false) return false
        val steps = AacpProtocol.noiseSettings(mode, settings[AacpProtocol.ALLOW_OFF])
        return steps.isNotEmpty() && steps.all { (id, v) -> set(id, v) }
    }
    fun setSwitch(id: Int, on: Boolean) = set(id, if (on) 1 else 2)
    @Volatile var noiseRequest: Pair<Int, Long>? = null; private set
    fun noise(): String? = settings[AacpProtocol.NOISE]?.let(AacpProtocol::modeName)
    /** A reported on/off setting: true, false, or null when the AirPods never reported it. */
    fun switch(id: Int): Boolean? = AacpProtocol.switchValue(settings[id])

    private val handshake = byteArrayOf(0, 0, 4, 0, 1, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    private val features = byteArrayOf(4, 0, 4, 0, 0x4D, 0, 0xD7.toByte(), 0, 0, 0, 0, 0, 0, 0)
    private val notifications = byteArrayOf(4, 0, 4, 0, 0x0F, 0, 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte())

    fun start() {
        if (running) return
        if (Build.VERSION.SDK_INT < 29) { EhState.aacp = "needs Android 10"; return }
        running = true
        thread = Thread({ loop() }, "earhop-aacp").also { it.start() }
    }

    fun stop() {
        running = false
        try { socket?.close() } catch (e: Exception) { }
        thread?.interrupt()
        onEar(null)
    }

    fun suspendForRelease() {
        suspendedUntil = android.os.SystemClock.elapsedRealtime() + 5000
        mediaLinkLost()
    }

    fun mediaLinkLost() {
        try { socket?.close() } catch (_: java.io.IOException) { }
    }

    private fun classicL2cap(dev: BluetoothDevice, secure: Boolean): BluetoothSocket {
        org.lsposed.hiddenapibypass.HiddenApiBypass.addHiddenApiExemptions("Landroid/bluetooth/")
        val int = Int::class.javaPrimitiveType!!
        val bool = Boolean::class.javaPrimitiveType!!
        val name = if (secure) "createL2capSocket" else "createInsecureL2capSocket"
        val fromMethod = runCatching {
            BluetoothDevice::class.java.getDeclaredMethod(name, int).apply { isAccessible = true }
                .invoke(dev, PSM) as BluetoothSocket
        }
        if (fromMethod.isSuccess) return fromMethod.getOrThrow()
        val constructor = BluetoothSocket::class.java.getDeclaredConstructor(
            int, int, bool, bool, BluetoothDevice::class.java, int, ParcelUuid::class.java
        ).apply { isAccessible = true }
        return constructor.newInstance(3, -1, secure, secure, dev, PSM, null)
    }

    companion object {
        private const val PSM = 0x1001
        private const val CONNECT_TIMEOUT_MS = 6000L
    }

    @SuppressLint("MissingPermission")
    private fun loop() {
        var failures = 0
        var logged = 0
        var secure = BuildConfig.TABLET_BUILD
        while (running) {
            var firstReportDeadline: Runnable? = null
            var receivedReport = false
            try {
                val dev = connectedDevice()
                if (dev == null || android.os.SystemClock.elapsedRealtime() < suspendedUntil) {
                    onEar(null)
                    Thread.sleep(1000)
                    continue
                }
                val s = classicL2cap(dev, secure)
                socket = s
                if (!running || android.os.SystemClock.elapsedRealtime() < suspendedUntil) continue
                EhLog.w("aacp: opening ${if (secure) "secure" else "insecure"} control socket")
                val deadline = Runnable {
                    if (running && connectedDevice() == dev)
                        EhLog.w("aacp: timed out waiting for the first control report")
                    runCatching { s.close() }
                }
                firstReportDeadline = deadline
                main.postDelayed(deadline, CONNECT_TIMEOUT_MS)
                s.connect()
                if (connectedDevice() != dev) continue
                placement = null
                address = dev.address
                val out = s.outputStream
                val input = s.inputStream
                out.write(handshake); out.flush()
                Thread.sleep(300)
                out.write(features); out.flush()
                Thread.sleep(100)
                out.write(notifications); out.flush()
                val buf = ByteArray(4096) // some packets run past 512 bytes; a short buffer split them into junk reads
                while (running) {
                    val n = input.read(buf)
                    if (n < 0) break
                    val m = AacpProtocol.parse(buf, n)
                    if (!receivedReport && m != null && (m !is AacpProtocol.Msg.Ear || m.valid)) {
                        if (connectedDevice() != dev) break
                        receivedReport = true
                        main.removeCallbacks(deadline)
                        this.out = out
                        failures = 0
                        EhState.aacp = "connected"
                        EhLog.w("aacp: connected")
                        if (equalizerRequest != null && m !is AacpProtocol.Equalizer) requestEqualizer()
                    }
                    when (m) {
                        is AacpProtocol.Equalizer -> synchronized(this) {
                            equalizer = m
                            val requested = equalizerRequest?.first
                            if (requested == m || requested?.custom == false && !m.custom) equalizerRequest = null
                        }
                        is AacpProtocol.Msg.Ear -> {
                            placement = m
                            if (m.valid) {
                                val docked = (if (m.primary == 2) 1 else 0) + (if (m.secondary == 2) 1 else 0)
                                dockingReport = docked to System.currentTimeMillis()
                            }
                            EhLog.w("aacp: ear packet %02x %02x -> ${m.ear}".format(m.primary, m.secondary))
                            onEar(m)
                        }
                        is AacpProtocol.Msg.Setting -> {
                            synchronized(this) {
                                if (m.id == AacpProtocol.NOISE && noiseRequest?.first == m.value) noiseRequest = null
                                if (m.id == AacpProtocol.ONE_BUD && oneBudRequest?.first == m.value) {
                                    oneBudRequest = null
                                    EhLog.w("aacp: one-AirPod ANC confirmed (${m.value})")
                                }
                                if (m.id == AacpProtocol.CONVERSATION && conversationRequest?.first == m.value) {
                                    conversationRequest = null
                                    EhLog.w("aacp: Conversation Awareness confirmed (${m.value})")
                                }
                                if (settings.put(m.id, m.value) != m.value) {
                                    EhLog.w("aacp: setting 0x%02x = %d".format(m.id, m.value))
                                }
                                pendingSettings[m.id]?.let { if (it.first == m.value) pendingSettings.remove(m.id, it) }
                            }
                        }
                        is AacpProtocol.Msg.Power -> {
                            val previous = power
                            val now = System.currentTimeMillis()
                            val bat = m.merge(previous ?: AacpProtocol.Battery(), now)
                            if (previous == null || bat.left != previous.left || bat.right != previous.right || bat.case != previous.case) {
                                EhLog.w("aacp: battery L ${bat.left} R ${bat.right} case ${bat.case}")
                            }
                            power = bat
                            if (m.battery.case >= 0) EhState.rememberAirPodsCase(CaseBattery(bat.case, now, exact = true))
                        }
                        null -> if (logged < 30) {
                        logged++
                        // Only the opcode and two bytes: some packets carry Bluetooth addresses, which never go into the log.
                        EhLog.w("aacp: packet " + buf.take(minOf(n, 8)).joinToString(" ") { "%02x".format(it) } + " ($n bytes)")
                        }
                    }
                }
                if (!receivedReport) throw java.io.IOException("socket closed before an AirPods report")
                EhState.aacp = "disconnected"
                EhLog.w("aacp: disconnected")
            } catch (e: InterruptedException) {
                break
            } catch (e: Exception) {
                if (!running || android.os.SystemClock.elapsedRealtime() < suspendedUntil || !isOwner()) continue
                if (socket != null && (settingsReadbackSocket === socket || equalizerReadbackSocket === socket)) continue
                if (!receivedReport) secure = !secure
                failures = (failures + 1).coerceAtMost(6)
                EhState.aacp = "unavailable"
                if (failures <= 3) EhLog.w("aacp: connect failed (${e.javaClass.simpleName}: ${e.message})")
            } finally {
                firstReportDeadline?.let(main::removeCallbacks)
                synchronized(this) {
                    val refreshingSettings = socket != null && settingsReadbackSocket === socket
                    val adaptiveRequest = if (refreshingSettings) pendingSettings[AacpProtocol.ADAPTIVE_LEVEL] else null
                    out = null; settings.clear(); power = null; pendingSettings.clear()
                    if (adaptiveRequest != null) pendingSettings[AacpProtocol.ADAPTIVE_LEVEL] = adaptiveRequest
                    if (!refreshingSettings) {
                        oneBudRequest = null
                        conversationRequest = null
                    }
                    settingsReadbackSocket = null
                    if (equalizerReadbackSocket == null || equalizerReadbackSocket !== socket) equalizerRequest = null
                    equalizerReadbackSocket = null
                    equalizer = null
                    equalizerCheckAt = 0L
                    noiseRequest = null
                }
                placement = null
                address = null
                try { socket?.close() } catch (e: Exception) { }
                socket = null
                onEar(null)
            }
            if (failures > 0) {
                try { Thread.sleep(5000L * failures) } catch (_: InterruptedException) { break }
            }
        }
    }
}
