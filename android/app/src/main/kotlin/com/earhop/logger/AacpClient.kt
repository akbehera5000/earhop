package com.earhop.logger

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothSocket
import android.content.Context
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
    private val ctx: Context,
    private val filter: String,
    private val isOwner: () -> Boolean,
    private val onEar: (AacpProtocol.Msg.Ear?) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var running = false
    private var thread: Thread? = null
    @Volatile private var socket: BluetoothSocket? = null
    @Volatile private var suspendedUntil = 0L
    @Volatile private var out: java.io.OutputStream? = null
    @Volatile private var placement: AacpProtocol.Msg.Ear? = null
    @Volatile private var address: String? = null
    @Volatile var oneBudRequest: Pair<Int, Long>? = null; private set

    /** Settings the AirPods reported (id to value, see [AacpProtocol]); empty while the channel is closed. */
    val settings = java.util.concurrent.ConcurrentHashMap<Int, Int>()
    @Volatile var battery: AacpProtocol.Battery? = null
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
                if (out !== o) return false
                o.write(AacpProtocol.control(id, value))
                o.flush()
                if (id == AacpProtocol.ONE_BUD) oneBudRequest = value to android.os.SystemClock.elapsedRealtime()
                if (id == AacpProtocol.NOISE) { chosenNoise = value; chosenAt = System.currentTimeMillis() }
            }
            EhLog.w("aacp: set 0x%02x = %d".format(id, value))
            true
        } catch (e: Exception) { EhLog.w("aacp: send failed ${e.message}"); false }
    }

    // Off needs "Allow Off" on, else the AirPods ignore it and stay in their mode (2026-11-30).
    fun setNoise(mode: String): Boolean {
        val steps = AacpProtocol.noiseSettings(mode, settings[AacpProtocol.ALLOW_OFF])
        return steps.isNotEmpty() && steps.all { (id, v) -> set(id, v) }
    }
    fun setSwitch(id: Int, on: Boolean) = set(id, if (on) 1 else 2)
    @Volatile private var chosenNoise: Int? = null
    @Volatile private var chosenAt = 0L
    fun noise(): String? = AacpProtocol.shownNoise(settings[AacpProtocol.NOISE], chosenNoise, chosenAt, System.currentTimeMillis())
    /** A reported on/off setting: true, false, or null when the AirPods never reported it. */
    fun switch(id: Int): Boolean? = settings[id]?.let { it == 1 }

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
        try { socket?.close() } catch (_: java.io.IOException) { }
    }

    @SuppressLint("MissingPermission")
    private fun device(): BluetoothDevice? {
        val bm = ctx.getSystemService(BluetoothManager::class.java)
        return bm.adapter?.bondedDevices?.firstOrNull { it.name?.contains(filter, ignoreCase = true) == true }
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
        var secure = false
        while (running) {
            var firstReportDeadline: Runnable? = null
            var receivedReport = false
            try {
                if (!isOwner() || android.os.SystemClock.elapsedRealtime() < suspendedUntil) {
                    onEar(null)
                    Thread.sleep(1000)
                    continue
                }
                val dev = device()
                if (dev == null) { Thread.sleep(5000); continue }
                val s = classicL2cap(dev, secure)
                socket = s
                if (!running || android.os.SystemClock.elapsedRealtime() < suspendedUntil) continue
                EhLog.w("aacp: opening ${if (secure) "secure" else "insecure"} control socket")
                val deadline = Runnable {
                    EhLog.w("aacp: timed out waiting for the first control report")
                    runCatching { s.close() }
                }
                firstReportDeadline = deadline
                main.postDelayed(deadline, CONNECT_TIMEOUT_MS)
                s.connect()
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
                    if (!receivedReport && m != null) {
                        receivedReport = true
                        main.removeCallbacks(deadline)
                        this.out = out
                        failures = 0
                        EhState.aacp = "connected"
                        EhLog.w("aacp: connected")
                    }
                    when (m) {
                        is AacpProtocol.Msg.Ear -> {
                            placement = m
                            EhLog.w("aacp: ear packet %02x %02x -> ${m.ear}".format(m.primary, m.secondary))
                            onEar(m)
                        }
                        is AacpProtocol.Msg.Setting -> {
                            synchronized(this) {
                                if (m.id == AacpProtocol.ONE_BUD && oneBudRequest?.first == m.value) oneBudRequest = null
                                if (settings.put(m.id, m.value) != m.value) {
                                    EhLog.w("aacp: setting 0x%02x = %d".format(m.id, m.value))
                                }
                            }
                        }
                        is AacpProtocol.Msg.Power -> {
                            val bat = m.battery
                            val now = System.currentTimeMillis()
                            if (bat != battery) EhLog.w("aacp: battery L ${bat.left} R ${bat.right} case ${bat.case}")
                            battery = bat
                            // Exact levels; the beacon's 10 % steps wait while these are fresh (EarScanner).
                            if (bat.case >= 0) EhState.rememberAirPodsCase(CaseBattery(bat.case, now, exact = true))
                            if (bat.left >= 0 || bat.right >= 0) {
                                EhState.batDev = null; EhState.batProfile = "airpods"
                                EhState.batA = bat.left; EhState.batB = bat.right
                                EhState.batAt = now; EhState.aacpBatAt = now
                            }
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
                if (!receivedReport) secure = !secure
                failures = (failures + 1).coerceAtMost(6)
                EhState.aacp = "unavailable"
                if (failures <= 3) EhLog.w("aacp: connect failed (${e.javaClass.simpleName}: ${e.message})")
            } finally {
                firstReportDeadline?.let(main::removeCallbacks)
                synchronized(this) {
                    out = null; settings.clear(); battery = null
                    oneBudRequest = null
                    chosenNoise = null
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
