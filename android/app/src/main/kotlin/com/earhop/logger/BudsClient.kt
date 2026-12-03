package com.earhop.logger

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothSocket
import android.content.Context
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Galaxy Buds link over Samsung's serial channel. While the Buds are connected to this device it reads their status
 * (wear, battery, noise mode, equalizer and more) and sends control commands. Only works on the device that currently
 * holds the Buds, and may be refused if Galaxy Wearable already holds the channel. Every outcome is logged.
 */
class BudsClient(private val ctx: Context, private val filter: () -> String, private val isOwner: () -> Boolean) {
    @Volatile private var running = false
    @Volatile private var socket: BluetoothSocket? = null
    @Volatile private var thread: Thread? = null
    @Volatile private var at = 0L
    @Volatile private var failures = 0
    @Volatile private var holdUntil = 0L
    @Volatile private var closedAt = 0L
    private val lock = Any()
    private val st = BudsProtocol.State()
    private val writer = Executors.newSingleThreadScheduledExecutor()

    // find my earbuds
    @Volatile var findActive = false; private set
    @Volatile var findMessage = ""; private set
    private var findPlacementVerified = false
    private var findTimeout: ScheduledFuture<*>? = null
    private var findStopWritten: CountDownLatch? = null

    val connected get() = socket != null

    fun snapshot(): BudsProtocol.State = synchronized(lock) { st.copy() }

    /** Current wear state, or "unknown" when nothing fresh has been heard. */
    fun ear(): String = reading().ear

    /**
     * Wear state with its source: live from the channel (high), the last report for 20 s after the channel closed
     * (low, never pauses or resumes), or unknown. The Buds only report placement when it changes, so while the channel
     * is open the last report stays true however old it is (it used to expire after 2 minutes of sitting still, which
     * turned the wear state "unknown" and broke switching).
     */
    fun reading(): EarReading {
        val now = System.currentTimeMillis()
        val e = synchronized(lock) { st.ear }
        if (socket != null && at != 0L) return EarReading(e, "buds-rfcomm", "high")
        if (at != 0L && closedAt != 0L && now - closedAt < 20_000) return EarReading(e, "last-known", "low")
        return EarReading.UNKNOWN
    }

    /** Closes the channel before EarHop releases the Buds and keeps it closed for a moment, so the disconnect is quick. */
    fun suspend(ms: Long) {
        holdUntil = System.currentTimeMillis() + ms
        if (socket != null) {
            stopBeforeClose()
            EhLog.w("buds: closing wear channel before release")
            close()
        }
    }

    fun start() {
        if (running) return
        running = true
        EhState.budsClient = this
        thread = Thread({ loop() }, "earhop-buds").also { it.start() }
    }

    fun stop() {
        stopBeforeClose()
        running = false
        if (EhState.budsClient === this) EhState.budsClient = null
        close()
        thread?.interrupt()
        writer.shutdownNow()
    }

    @Synchronized
    private fun close(expected: BluetoothSocket? = null) {
        val old = socket
        if (expected != null && old !== expected) return
        socket = null
        findPlacementVerified = false
        finishFind("Connection closed before the Buds confirmed Stop")
        if (old != null) closedAt = System.currentTimeMillis()
        try { old?.close() } catch (e: Exception) { }
        EhState.buds = "off"
    }

    // ---- commands ----

    fun send(bytes: ByteArray, written: () -> Unit = {}): Boolean = enqueue(bytes, written = written)

    private fun enqueue(bytes: ByteArray, canWrite: () -> Boolean = { true }, written: () -> Unit = {}): Boolean {
        val s = socket ?: return false
        try {
            writer.execute {
                if (socket !== s || !canWrite()) return@execute
                try {
                    s.outputStream.write(bytes)
                    s.outputStream.flush()
                    written()
                } catch (e: Exception) {
                    EhLog.w("buds: send failed ${e.message}")
                    close(s)
                }
            }
        } catch (_: RejectedExecutionException) { return false }
        return true
    }

    @Volatile var onEqualizerChoice: ((String) -> Unit)? = null
    @Volatile var ownEqualizer: () -> String? = { null }

    fun setNoise(mode: String) = send(BudsProtocol.noiseCommand(mode))
    fun setEq(preset: String) = send(BudsProtocol.eqCommand(preset)) { onEqualizerChoice?.invoke(preset) }
    fun setSeamless(on: Boolean) = send(BudsProtocol.seamlessCommand(on))
    fun setTouch(on: Boolean) = send(BudsProtocol.touchCommand(on, snapshot()))

    @Synchronized
    fun findStart() {
        if (findActive || !running || writer.isShutdown) return
        if (socket == null || !isOwner()) { findMessage = "Buds are not connected to this device"; return }
        if (!findPlacementVerified) { findMessage = "Waiting for the Buds to report their position"; return }
        BudsProtocol.findRefusal(snapshot())?.let { findMessage = it; return }
        findActive = true
        findMessage = "Starting search"
        findTimeout = writer.schedule({ findStop() }, 60, TimeUnit.SECONDS)
        val search = findTimeout
        enqueue(BudsProtocol.encode(BudsProtocol.ID_FIND_START), canWrite = {
            synchronized(this) {
                if (findTimeout !== search) return@synchronized false
                val refusal = BudsProtocol.findRefusal(snapshot())
                if (refusal != null || !findPlacementVerified || !isOwner()) {
                    finishFind(refusal ?: "Couldn’t verify the Buds’ position")
                    return@synchronized false
                }
                true
            }
        }, written = {
            synchronized(this) { if (findTimeout === search && findStopWritten == null) findMessage = "Ringing" }
        })
    }

    @Synchronized
    fun findStop() = requestFindStop()

    @Synchronized
    private fun requestFindStop() {
        if (!findActive || findStopWritten != null) return
        val sent = CountDownLatch(1)
        findStopWritten = sent
        findMessage = "Stopping search…"
        findTimeout?.cancel(false)
        if (!send(BudsProtocol.encode(BudsProtocol.ID_FIND_STOP)) { sent.countDown() }) {
            finishFind("Couldn’t send Stop to the Buds")
            return
        }
        findTimeout = writer.schedule({
            synchronized(this) {
                finishFind(if (sent.count == 0L) "Stop sent. The Buds didn’t confirm." else "Couldn’t send Stop to the Buds")
            }
        }, 2, TimeUnit.SECONDS)
    }

    private fun stopBeforeClose() {
        val sent = synchronized(this) {
            requestFindStop()
            findStopWritten
        } ?: return
        try { sent.await(200, TimeUnit.MILLISECONDS) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
    }

    private fun finishFind(why: String) {
        if (!findActive) return
        findActive = false
        findStopWritten = null
        findMessage = why
        findTimeout?.cancel(false)
        findTimeout = null
    }

    @Synchronized
    private fun foundPlacement(s: BluetoothSocket, report: BudsProtocol.Msg) {
        if (socket !== s) return
        findPlacementVerified = report.verified
        if (findActive) {
            if (!findPlacementVerified || BudsProtocol.findRefusal(snapshot()) != null) findStop()
        }
    }

    // ---- connection ----

    @SuppressLint("MissingPermission")
    private fun loop() {
        val adapter = BluetoothAdapter.getDefaultAdapter()
        while (running) {
            try {
                if (!isOwner()) { if (socket != null) close(); failures = 0; Thread.sleep(1000); continue }
                if (System.currentTimeMillis() < holdUntil) { Thread.sleep(500); continue }
                if (socket == null) {
                    // Back off 2, 4, 8, 15 s so a refused channel never becomes a busy loop, but the controls come back
                    // quickly once Galaxy Wearable or Quick connect lets go (it used to wait up to a minute).
                    val wait = minOf(15_000L, 2000L shl minOf(failures, 3))
                    val dev = adapter?.bondedDevices?.firstOrNull { it.name?.contains(filter(), true) == true }
                    if (dev == null) { EhState.buds = "no paired Buds"; Thread.sleep(wait); continue }
                    EhState.buds = "connecting"
                    try {
                        adapter.cancelDiscovery()
                        val s = dev.createRfcommSocketToServiceRecord(UUID.fromString(BudsProtocol.SERVICE_UUID))
                        // connect() has no timeout of its own and can hang while the Buds are busy switching; closing
                        // the socket from a watchdog ends it so the loop can try again.
                        val watchdog = Thread({
                            try { Thread.sleep(12_000); EhLog.w("buds: wear channel connect timed out"); s.close() } catch (e: InterruptedException) { } catch (e: Exception) { }
                        }, "earhop-buds-watchdog").also { it.isDaemon = true; it.start() }
                        try { s.connect() } finally { watchdog.interrupt() }
                        synchronized(this) {
                            if (running && System.currentTimeMillis() >= holdUntil && isOwner()) {
                                at = 0L
                                socket = s
                            }
                        }
                        if (socket !== s) { s.close(); continue }
                        failures = 0
                        EhState.buds = "connected"
                        EhLog.w("buds: wear channel open")
                        // Restore the equalizer only after a stable connection. The Buds retain their current noise mode.
                        Thread {
                            try { Thread.sleep(5000) } catch (e: InterruptedException) { }
                            if (socket !== s) return@Thread
                            ownEqualizer()?.let { eq ->
                                send(BudsProtocol.eqCommand(eq)) { EhLog.w("buds: applied this device's equalizer $eq") }
                            }
                        }.start()
                    } catch (e: Exception) {
                        failures++
                        EhState.buds = "refused (${e.message ?: e.javaClass.simpleName})" +
                            if (failures >= 3) ", Galaxy Wearable may hold the channel" else ""
                        if (failures <= 2 || failures % 10 == 0) EhLog.w("buds: wear channel failed ($failures, next try in ${wait / 1000} s): ${e.message}")
                        Thread.sleep(wait)
                        continue
                    }
                }
                readLoop(socket!!)
            } catch (e: InterruptedException) {
                break
            } catch (e: Exception) {
                EhLog.w("buds: error ${e.message}")
                close()
                try { Thread.sleep(3000) } catch (x: InterruptedException) { break }
            }
        }
        close()
    }

    private fun readLoop(s: BluetoothSocket) {
        val input = s.inputStream
        val buf = ArrayList<Byte>()
        val chunk = ByteArray(512)
        var lastId = -1
        var lastEar = ""
        val crc = BudsProtocol.CrcStats()
        while (running && isOwner()) {
            val n = try { input.read(chunk) } catch (e: Exception) { -1 }
            if (n < 0) { EhLog.w("buds: wear channel closed"); close(s); return }
            for (i in 0 until n) buf.add(chunk[i])
            val hadGood = crc.good; val hadBad = crc.bad
            val msgs = BudsProtocol.extract(buf, crc)
            if (hadGood == 0 && crc.good > 0) EhLog.w("buds: frame checksums verified, bad frames are now dropped")
            if (crc.bad > hadBad && (crc.bad == 1 || crc.bad % 20 == 0))
                EhLog.w("buds: ${crc.bad} frames with a bad checksum (${if (crc.enforcing) "dropped" else "kept, checksum not confirmed yet"})")
            for (m in msgs) {
                val known = m.id in setOf(BudsProtocol.ID_STATUS, BudsProtocol.ID_EXTENDED_STATUS, BudsProtocol.ID_ACK,
                    BudsProtocol.ID_NOISE_UPDATE, BudsProtocol.ID_MUTE_UPDATED, BudsProtocol.ID_FIND_STOP)
                if (m.id != lastId && !known) { lastId = m.id; EhLog.w("buds: message id 0x%02x size ${m.payload.size}".format(m.id)) }
                val now = System.currentTimeMillis()
                val ended: Boolean
                val ear: String
                synchronized(lock) {
                    BudsProtocol.apply(m, st)
                    ended = st.findEnded
                    st.findEnded = false
                    ear = st.ear
                    EhState.batDev = null; EhState.batProfile = "buds"
                    EhState.batA = st.battL; EhState.batB = st.battR; EhState.batCase = st.battCase
                    if (st.battL >= 0 || st.battR >= 0) EhState.batAt = now
                }
                if (m.reportsPlacement) {
                    at = now
                    foundPlacement(s, m)
                    if (ear != lastEar) {
                        val sn = snapshot()
                        EhLog.w("buds: wear $lastEar -> $ear (L=${sn.placeL} R=${sn.placeR})")
                        lastEar = ear
                    }
                }
                if (ended && m.verified) synchronized(this) {
                    if (socket === s) finishFind("The Buds stopped the search")
                }
            }
        }
    }
}
