package com.earhop.logger

import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.service.quicksettings.TileService
import android.widget.Toast
import java.io.DataInputStream
import java.io.File
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.Executors

// Clipboard sync, the same design as Clipboard.swift on the Mac: text goes over Bluetooth LE and Wi-Fi at the same
// time (the first copy wins, the other is recognised by its id), images over Wi-Fi only, everything AES-256-GCM
// encrypted with a key derived from the shared secret (ClipCodec).

/** Wi-Fi: a direct TCP connection to the peer, port 47475, one length prefixed frame per connection. */
class ClipTcp(private val port: Int = PORT, private val onFrame: (ByteArray) -> Unit) {
    companion object { const val PORT = 47475; const val MAX_FRAME = 16 * 1024 * 1024 }
    /** Whether a connecting address belongs to one of the user's devices. */
    @Volatile var allowed: (java.net.InetAddress) -> Boolean = { true }
    private val open = java.util.concurrent.atomic.AtomicInteger(0)
    @Volatile private var server: ServerSocket? = null
    private val pool = Executors.newCachedThreadPool()
    /** True while the Wi-Fi clipboard port is open (status card). */
    val listening: Boolean get() = server?.let { it.isBound && !it.isClosed } == true

    fun start() {
        Thread({
            try {
                val s = ServerSocket().apply { reuseAddress = true; bind(InetSocketAddress(port)) }
                server = s
                while (!s.isClosed) {
                    val c = try { s.accept() } catch (e: Exception) { break }
                    // Only the user's devices (addresses learned from a signed status in the last 10 minutes), at most
                    // 4 at a time: anything else on the network is closed at once and cannot tie the listener up.
                    if (!allowed(c.inetAddress) || open.get() >= 4) { try { c.close() } catch (e: Exception) { }; continue }
                    open.incrementAndGet()
                    pool.execute { try { serve(c) } finally { open.decrementAndGet() } }
                }
            } catch (e: Exception) { EhLog.w("clip: Wi-Fi listener not started: ${e.message}") }
        }, "earhop-clip-tcp").start()
    }

    /** A file stream arrived: handled by the clipboard sync (checks the header, saves the file). */
    @Volatile var onFileStream: ((DataInputStream) -> Unit)? = null

    private fun serve(c: Socket) {
        try {
            c.soTimeout = 10_000 // the length must arrive within 10 s
            val inp = DataInputStream(c.getInputStream().buffered(1 shl 16))
            val len = inp.readInt()
            c.soTimeout = 30_000
            if (len == FileStream.MAGIC_INT) { onFileStream?.invoke(inp); return }
            if (len in 1..MAX_FRAME) { val b = ByteArray(len); inp.readFully(b); onFrame(b) }
        } catch (e: Exception) { } finally { try { c.close() } catch (e: Exception) { } }
    }

    fun send(frame: ByteArray, hosts: () -> List<java.net.InetAddress>, kind: String,
             onFailure: (() -> Unit)? = null, needed: () -> Boolean = { true }) {
        pool.execute {
            val tried = HashSet<java.net.InetAddress>()
            while (needed() && tried.size < 4) {
                val host = hosts().firstOrNull { tried.add(it) } ?: break
                if (host !in hosts()) continue
                try {
                    Socket().use { s ->
                        s.connect(InetSocketAddress(host, port), if (onFailure != null) 1500 else 5000)
                        if (!needed() || host !in hosts()) return@use
                        val out = java.io.DataOutputStream(s.getOutputStream())
                        out.writeInt(frame.size); out.write(frame); out.flush()
                        return@execute
                    }
                } catch (e: java.io.IOException) {
                    EhLog.w("${ClipRoute.logChannel(kind)}: Wi-Fi $kind send failed (${e.javaClass.simpleName})")
                }
            }
            if (needed()) onFailure?.invoke()
        }
    }

    fun stop() { try { server?.close() } catch (e: Exception) { }; pool.shutdownNow() }
}

/**
 * Bluetooth LE: a small GATT service other devices write clips into, and a client that connects to a peer for a
 * moment, writes the chunks and disconnects. Peers are known from their status advertisements (EhState.bleDevices).
 */
@SuppressLint("MissingPermission")
class ClipGatt(private val ctx: Context, private val selfName: String, private val secret: String, private val onFrame: (ByteArray) -> Unit) {
    companion object {
        val SERVICE: UUID = UUID.fromString("eac1b000-5eed-4c1e-8a00-000000000001")
        val INBOX: UUID = UUID.fromString("eac1b001-5eed-4c1e-8a00-000000000001")
        /** Read: this device's name (v4 advertisements carry only an id). */
        val NAME: UUID = UUID.fromString("eac1b002-5eed-4c1e-8a00-000000000001")
        const val MAX_FRAME = 64 * 1024
    }
    @Volatile private var server: BluetoothGattServer? = null
    /** True once Android confirmed the clipboard service was added (for the status page). */
    @Volatile var serviceUp = false
        private set
    private val lookedUp = java.util.concurrent.ConcurrentHashMap<Int, Long>()
    private val assembler = ClipChunks.Assembler()
    private val worker = Executors.newSingleThreadExecutor()
    /** One queue per device: a device that does not answer (36 s per try) no longer holds up the sends to the others. */
    private val workers = java.util.concurrent.ConcurrentHashMap<String, java.util.concurrent.ExecutorService>()
    private val jobSeq = java.util.concurrent.atomic.AtomicLong()
    /** A send in a device's queue: what the user copied goes ahead of battery, volume and settings messages. */
    private class Job(val kind: String, val priority: Int, val seq: Long, val run: Runnable) : Runnable, Comparable<Job> {
        override fun run() = run.run()
        override fun compareTo(other: Job) = if (priority != other.priority) priority.compareTo(other.priority) else seq.compareTo(other.seq)
    }
    private fun queueFor(name: String) = workers.getOrPut(name) {
        java.util.concurrent.ThreadPoolExecutor(1, 1, 0L, java.util.concurrent.TimeUnit.MILLISECONDS, java.util.concurrent.PriorityBlockingQueue<Runnable>())
    }
    val health = BleHealth()
    private val textJobs = java.util.concurrent.ConcurrentHashMap<String, String>()
    /** Where the last send on this thread stopped (each device has its own thread). */
    private var lastStage: String
        get() = stageOf.get() ?: ""
        set(v) = stageOf.set(v)
    private val stageOf = ThreadLocal<String>()

    /**
     * Opens the clipboard service, closing any earlier one first. Called again after Android's Bluetooth restarts:
     * the old server disappears with it, and other devices then find no clipboard service here.
     */
    @Synchronized
    fun start() {
        try { server?.close() } catch (e: Exception) { }
        server = null
        serviceUp = false
        try {
            val bm = ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            if (bm.adapter?.isEnabled != true) { EhLog.w("clip: Bluetooth is off, the clipboard service opens when it is back"); return }
            val s = bm.openGattServer(ctx, object : BluetoothGattServerCallback() {
                override fun onServiceAdded(status: Int, service: BluetoothGattService) {
                    if (status != BluetoothGatt.GATT_SUCCESS) EhLog.w("clip: Bluetooth clipboard service not added (status $status)")
                    else serviceUp = true
                }
                override fun onCharacteristicReadRequest(device: BluetoothDevice, requestId: Int, offset: Int, ch: BluetoothGattCharacteristic) {
                    val v = selfName.toByteArray(Charsets.UTF_8)
                    val ok = ch.uuid == NAME && offset <= v.size
                    try {
                        server?.sendResponse(device, requestId, if (ok) BluetoothGatt.GATT_SUCCESS else BluetoothGatt.GATT_INVALID_OFFSET, offset,
                            if (ok) v.copyOfRange(offset, v.size) else null)
                    } catch (e: Exception) { }
                }
                override fun onCharacteristicWriteRequest(device: BluetoothDevice, requestId: Int, ch: BluetoothGattCharacteristic,
                                                          prepared: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?) {
                    if (responseNeeded) try { server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null) } catch (e: Exception) { }
                    if (ch.uuid == INBOX && value != null) assembler.add(value, device.address)?.let(onFrame)
                }
            }) ?: run { EhLog.w("clip: Bluetooth server not available"); return }
            val svc = BluetoothGattService(SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
            // Both need an encrypted link: the first connection between two devices asks once to pair them. Paired devices
            // recognise each other's changing Bluetooth addresses, so a send never goes to an address that is gone.
            svc.addCharacteristic(BluetoothGattCharacteristic(INBOX,
                BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                BluetoothGattCharacteristic.PERMISSION_WRITE_ENCRYPTED))
            svc.addCharacteristic(BluetoothGattCharacteristic(NAME, BluetoothGattCharacteristic.PROPERTY_READ,
                BluetoothGattCharacteristic.PERMISSION_READ_ENCRYPTED))
            server = s
            if (!s.addService(svc)) EhLog.w("clip: Bluetooth clipboard service could not be added")
        } catch (e: Exception) { EhLog.w("clip: Bluetooth server failed: ${e.message}") }
    }

    /**
     * Sends a frame to each device (name to Bluetooth device), each on its own queue with a short connection. A device
     * that fails (or is resting after failures) is handed to [onFail], which sends to it over Wi-Fi instead.
     */
    fun send(frame: ByteArray, devices: List<Pair<String, BluetoothDevice>>, urgent: Boolean = false, kind: String = "",
             quickRetry: Boolean = false, textId: String? = null, needed: (String) -> Boolean = { true },
             onFail: (String) -> Unit = {}) {
        if (frame.size > (if (textId == null) MAX_FRAME else ClipChunks.MAX_FRAME)) return
        for ((name, d0) in devices) {
            val q = queueFor(name)
            if (textId != null && textJobs.put(name, textId) == textId) continue
            val priority = if (ClipRoute.urgentHandoff(kind)) 0 else if (urgent) 1 else 2
            var attempt = 1
            lateinit var job: Job
            job = Job(kind, priority, jobSeq.incrementAndGet(), Runnable {
                try {
                    if (!needed(name)) return@Runnable
                    if (!health.usable(name, System.currentTimeMillis(), quickRetry, kind)) { onFail(name); return@Runnable }
                    fun sendCurrent() = sendTo(frame, EhState.bleDevices[name]?.first ?: d0, kind) { needed(name) }
                    val started = android.os.SystemClock.elapsedRealtime()
                    var result = sendCurrent()
                    while (!result.first && !result.second && needed(name) &&
                        ClipRoute.retryWrite(kind, lastStage, attempt, android.os.SystemClock.elapsedRealtime() - started)) {
                        if (attempt == 2 && (q as java.util.concurrent.ThreadPoolExecutor).queue.any { it is Job && it.priority <= priority }) break
                        attempt++
                        EhLog.w("${ClipRoute.logChannel(kind)}: Bluetooth $kind to $name retrying while $lastStage")
                        if (ClipRoute.replaceable(kind)) {
                            // Leave the peer queue free for a release while its Bluetooth link settles.
                            Handler(Looper.getMainLooper()).postDelayed({
                                if (needed(name) && !q.isShutdown) {
                                    try { q.execute(job) } catch (_: java.util.concurrent.RejectedExecutionException) { }
                                }
                            }, ClipRoute.retryDelayMs(kind))
                            return@Runnable
                        }
                        try { Thread.sleep(ClipRoute.retryDelayMs(kind)) } catch (e: InterruptedException) { return@Runnable }
                        if (!needed(name)) return@Runnable
                        result = sendCurrent()
                    }
                    if (needed(name)) {
                        val channel = ClipRoute.logChannel(kind)
                        if (!result.first) EhLog.w("$channel: Bluetooth send of $kind to $name failed while $lastStage")
                        else if (attempt > 1 || channel == "clip" || ClipRoute.urgentHandoff(kind))
                            EhLog.w("$channel: Bluetooth $kind to $name written on attempt $attempt")
                        health.report(name, result.first, result.second, System.currentTimeMillis())?.let { EhLog.w(it) }
                        if (!result.first) onFail(name)
                    }
                } finally {
                    if (textId != null) textJobs.remove(name, textId)
                }
            })
            val queued = synchronized(q) {
                val pending = (q as java.util.concurrent.ThreadPoolExecutor).queue
                val replaceable = ClipRoute.replaceable(kind)
                if (replaceable) pending.removeIf { it is Job && it.kind == kind }
                if (priority == 2 && pending.size > 30) false
                else try { q.execute(job); true } catch (e: java.util.concurrent.RejectedExecutionException) { false }
            }
            if (!queued) {
                if (textId != null) textJobs.remove(name, textId)
                if (!ClipRoute.replaceable(kind)) onFail(name)
            }
        }
    }

    /** (sent, refused for lack of pairing). */
    @Suppress("DEPRECATION")
    private fun sendTo(frame: ByteArray, device: BluetoothDevice, kind: String,
                       needed: () -> Boolean): Pair<Boolean, Boolean> {
        val stage = java.util.concurrent.atomic.AtomicReference("connecting")
        val done = java.util.concurrent.CountDownLatch(1)
        val connected = java.util.concurrent.CountDownLatch(1)
        var ok = false
        var authFail = false
        var writeIdleExpired = false
        // Paired devices write in well under a second; only an unpaired one needs time to accept the pairing request.
        val bonded = try { device.bondState == BluetoothDevice.BOND_BONDED } catch (e: SecurityException) { false }
        var chunks = emptyList<ByteArray>()
        val lastProgress = java.util.concurrent.atomic.AtomicLong(android.os.SystemClock.elapsedRealtime())
        var next = 0
        var gatt: BluetoothGatt? = null
        val cb = object : BluetoothGattCallback() {
            fun writeNext(g: BluetoothGatt) {
                if (!needed()) { done.countDown(); return }
                val ch = g.getService(SERVICE)?.getCharacteristic(INBOX) ?: run { done.countDown(); return }
                if (next >= chunks.size) { ok = true; done.countDown(); return }
                stage.set("writing")
                ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                ch.value = chunks[next]
                if (!g.writeCharacteristic(ch)) done.countDown()
            }
            override fun onConnectionStateChange(g: BluetoothGatt, status: Int, state: Int) {
                if (state == BluetoothProfile.STATE_CONNECTED) {
                    connected.countDown()
                    stage.set("setting up")
                    if (ClipRoute.textTraffic(kind)) runCatching { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) }
                    if (!g.requestMtu(185)) onMtuChanged(g, 23, -1)
                } else {
                    done.countDown()
                    connected.countDown()
                }
            }
            override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
                chunks = ClipChunks.split(frame, if (status == BluetoothGatt.GATT_SUCCESS) (mtu - 11).coerceIn(12, 172) else 12,
                    java.util.Random().nextInt())
                if (chunks.isEmpty()) { done.countDown(); return }
                stage.set("finding the clipboard service")
                if (!g.discoverServices()) done.countDown()
            }
            override fun onServicesDiscovered(g: BluetoothGatt, status: Int) { writeNext(g) }
            override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    if (status == 5 || status == 15) {
                        stage.set("pairing: accept the pairing request on both devices")
                        authFail = true
                    }
                    done.countDown(); return
                }
                lastProgress.set(android.os.SystemClock.elapsedRealtime())
                next++; writeNext(g)
            }
        }
        try {
            gatt = device.connectGatt(ctx, false, cb, BluetoothDevice.TRANSPORT_LE)
            // 6 s to connect, then 10 s (paired) or 30 s (enough to accept the one-time pairing request) for the rest.
            if (gatt != null && connected.await(6, java.util.concurrent.TimeUnit.SECONDS)) {
                lastProgress.set(android.os.SystemClock.elapsedRealtime())
                val idle = if (bonded) 10_000 else 30_000
                while (needed() && !done.await(500, java.util.concurrent.TimeUnit.MILLISECONDS) &&
                    android.os.SystemClock.elapsedRealtime() - lastProgress.get() < idle) { }
                writeIdleExpired = needed() && done.count != 0L &&
                    android.os.SystemClock.elapsedRealtime() - lastProgress.get() >= idle
            }
        } catch (e: Exception) { }
        val last = stage.get()
        // A disconnect or a refused write completes the latch. Only an outstanding write can time out in pairing.
        val pairing = authFail || ClipRules.waitingForPairing(bonded, last == "writing", writeIdleExpired)
        try { gatt?.disconnect(); gatt?.close() } catch (e: Exception) { }
        lastStage = last
        return Pair(ok, pairing)
    }

    /** Reads the name of the device behind an unknown Bluetooth LE id, once a minute at most per id. */
    @Suppress("DEPRECATION")
    fun lookupName(id: Int, device: BluetoothDevice) {
        val now = System.currentTimeMillis()
        if (now - (lookedUp[id] ?: 0L) < 60_000) return
        lookedUp[id] = now
        worker.execute {
            val done = java.util.concurrent.CountDownLatch(1)
            val connected = java.util.concurrent.CountDownLatch(1)
            var name: String? = null
            val cb = object : BluetoothGattCallback() {
                override fun onConnectionStateChange(g: BluetoothGatt, status: Int, state: Int) {
                    if (state == BluetoothProfile.STATE_CONNECTED) { connected.countDown(); g.discoverServices() } else done.countDown()
                }
                override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                    val ch = g.getService(SERVICE)?.getCharacteristic(NAME)
                    if (ch == null || !g.readCharacteristic(ch)) done.countDown()
                }
                override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
                    if (status == BluetoothGatt.GATT_SUCCESS) name = ch.value?.toString(Charsets.UTF_8)
                    done.countDown()
                }
            }
            var gatt: BluetoothGatt? = null
            try {
                gatt = device.connectGatt(ctx, false, cb, BluetoothDevice.TRANSPORT_LE)
                if (connected.await(6, java.util.concurrent.TimeUnit.SECONDS)) done.await(30, java.util.concurrent.TimeUnit.SECONDS)
            } catch (e: Exception) { }
            try { gatt?.disconnect(); gatt?.close() } catch (e: Exception) { }
            val n = name
            // Only a name that really belongs to this id (by the shared secret) is learned.
            if (n != null && DeviceNames.valid(n) && DeviceNames.id(n, secret) == id) {
                if (NameBook.add(n)) EhLog.w("ble: learned the device name $n")
            } else EhLog.w("ble: could not read the name of device id ${"%04x".format(id)}")
        }
    }

    fun stop() { try { server?.close() } catch (e: Exception) { }; worker.shutdownNow(); workers.values.forEach { it.shutdownNow() }; workers.clear() }
}

/** Grants paste targets read access to clipboard attachments. */
class ClipImageProvider : ContentProvider() {
    override fun onCreate() = true

    private fun file(uri: Uri): File? {
        val ctx = context ?: return null
        val segments = uri.pathSegments
        val name = segments.lastOrNull()?.takeIf { it == FileStream.safeName(it) } ?: return null
        val dir = when (segments.size) {
            1 -> File(ctx.cacheDir, "clip")
            2 -> {
                val id = segments[0]
                if (runCatching { UUID.fromString(id).toString() }.getOrNull() != id) return null
                File(FileShare.clipboardDir(ctx), id)
            }
            else -> return null
        }
        return File(dir, name).takeIf { it.isFile }
    }

    override fun getType(uri: Uri): String? {
        val file = file(uri) ?: return null
        return android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor? =
        if (mode == "r") file(uri)?.let { ParcelFileDescriptor.open(it, ParcelFileDescriptor.MODE_READ_ONLY) } else null

    override fun query(uri: Uri, p: Array<out String>?, s: String?, a: Array<out String>?, o: String?): Cursor? {
        val f = file(uri) ?: return null
        val columns = p ?: arrayOf(android.provider.OpenableColumns.DISPLAY_NAME, android.provider.OpenableColumns.SIZE)
        return android.database.MatrixCursor(columns).apply {
            addRow(columns.map {
                when (it) {
                    android.provider.OpenableColumns.DISPLAY_NAME -> f.name
                    android.provider.OpenableColumns.SIZE -> f.length()
                    else -> null
                }
            })
        }
    }
    override fun insert(uri: Uri, v: ContentValues?): Uri? = null
    override fun delete(uri: Uri, s: String?, a: Array<out String>?) = 0
    override fun update(uri: Uri, v: ContentValues?, s: String?, a: Array<out String>?) = 0
}

/**
 * Clipboard sync on Android. Sends what you copy (automatically when Android lets EarHop read the clipboard in the
 * background, otherwise with the Send clipboard tile, the notification button or Share, EarHop) and puts clips from
 * the other devices on the clipboard.
 */
object ClipSync {
    @Volatile private var tcp: ClipTcp? = null
    @Volatile private var gatt: ClipGatt? = null
    private val seen = ArrayList<String>()
    private val main = Handler(Looper.getMainLooper())
    private val clipboardRevision = AtomicLong()
    private var keyboardFileBatch = ""
    private var keyboardFileRevision = -1L
    @Volatile private var publishedFileCopy: Triple<String, Long, List<Uri>>? = null
    @Volatile private var ownWriteAt = 0L
    @Volatile private var lastSentHash = 0
    @Volatile private var lastSentClipboardStamp = 0L
    /** Hash of the last clip that arrived from another device, so it is never sent straight back. */
    @Volatile private var lastReceivedHash = 0
    @Volatile private var rootWatch: Process? = null
    @Volatile private var lastTrigger = 0L
    @Volatile var rootWatching = false
        private set
    private var diagLines = 0
    /** Whether a background read has worked on this device (Android 10 and later usually refuse it). */
    @Volatile var backgroundWorks: Boolean? = null
        private set
    @Volatile var lastEvent = ""
        private set
    @Volatile var lastEventAt = 0L
        private set
    const val MAX_TEXT = 1024 * 1024
    const val MAX_IMAGE = 10 * 1024 * 1024
    private var listener: ClipboardManager.OnPrimaryClipChangedListener? = null

    private fun prefs(ctx: Context) = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)
    fun enabled(ctx: Context) = prefs(ctx).getBoolean("clipSync", true)
    internal fun syncSensitive(ctx: Context) = prefs(ctx).getBoolean("clipSyncSensitive", false)
    internal fun syncFiles(ctx: Context) = prefs(ctx).getBoolean("clipSyncFiles", false)
    private fun images(ctx: Context) = prefs(ctx).getBoolean("clipImages", true)
    private fun receiving(ctx: Context) = prefs(ctx).getBoolean("clipReceive", true)
    /** Clipboard sync paused until a time set on Home or Devices (Pause buttons). */
    fun paused(ctx: Context) = System.currentTimeMillis() < prefs(ctx).getLong("clipPausedUntil", 0)
    /** "both", "ble" or "wifi": how clips travel, separate from the handoff connection setting. */
    fun method(ctx: Context) = prefs(ctx).getString("clipTransport", "both") ?: "both"
    /** Devices this one does not send clips to. */
    fun excluded(ctx: Context): Set<String> = prefs(ctx).getStringSet("clipExclude", emptySet()) ?: emptySet()
    /** Apps (package names) whose copies are never sent automatically. */
    fun excludedApps(ctx: Context): Set<String> = prefs(ctx).getStringSet("clipExcludeApps", emptySet()) ?: emptySet()
    /** Skip password-like text in automatic sends. Off by default: such text is synced. */
    fun skipPasswords(ctx: Context) = prefs(ctx).getBoolean("clipSkipPasswords", false)

    private fun event(text: String) { lastEvent = text; lastEventAt = System.currentTimeMillis() }

    /**
     * Recent clips, newest first, kept in memory only: never written to a file or the log, gone when EarHop stops.
     * Text is kept so it can be copied again; images only as an entry.
     */
    class Recent(val at: Long, val sent: Boolean, val dev: String, val kind: String, val text: String?, val size: Int,
                 val clipId: String = "", val fileUri: Uri? = null) {
        /** For sent clips: "Delivered to Mac ✓, Tablet ✓", who is still waited for, or who did not answer. */
        @Volatile var receipt = ""
    }
    val receipts = Receipts()
    /** Sent clips kept for a quiet retry until every device confirmed them (at most a minute). */
    private val outbox = java.util.concurrent.ConcurrentHashMap<String, Pair<ByteArray, String>>()
    private val latestStatus = java.util.concurrent.ConcurrentHashMap<Pair<String, String>, Any>()
    @Volatile private var pendingCopy: TextDelivery? = null
    private var latestCopyId: String? = null
    private var latestCopyStatus = ""
    private var clipboardObservedAt = 0L

    @Synchronized private fun updateDelivery(id: String, status: String) {
        if (status.isEmpty()) return
        recent.firstOrNull { it.clipId == id }?.receipt = status
        if (latestCopyId == id && latestCopyStatus != status) {
            latestCopyStatus = status
            event(status)
        }
    }

    @Synchronized private fun supersedeCopy() {
        pendingCopy?.let { copy ->
            recent.firstOrNull { it.clipId == copy.id && it.receipt.startsWith("Waiting") }
                ?.receipt = "Replaced by a newer copy"
        }
        pendingCopy = null
        latestCopyId = null
    }

    @Synchronized private fun observeCopy(stamp: Long) {
        if (stamp <= clipboardObservedAt) return
        clipboardObservedAt = stamp
        clipboardRevision.incrementAndGet()
        supersedeCopy()
        textInbox.localCopy(stamp)
    }

    private fun observeReadableClipboard(ctx: Context) {
        val description = runCatching { ctx.getSystemService(ClipboardManager::class.java).primaryClipDescription }.getOrNull()
        if (description != null && description.label?.startsWith("EarHop") != true) observeCopy(description.timestamp)
    }

    @Synchronized internal fun nextCopyStamp(now: Long = System.currentTimeMillis()): Long {
        lastOutgoingStamp = maxOf(now, lastOutgoingStamp + 1)
        return lastOutgoingStamp
    }
    private val manualText = ManualTextQueue()
    private val textInbox = TextInbox()
    private var lastOutgoingStamp = 0L
    @Volatile private var keyboardLatest: String? = null
    /** Other control messages (battery, notices, volume, settings), handled by the service. */
    @Volatile var onControl: ((Context, ClipItem) -> Unit)? = null
    /** A diagnostics reply arrived: (device, text). Set by the screen while it collects. */
    @Volatile var onDiagnostics: ((String, String) -> Unit)? = null
    fun pretty(n: String) = when (n) { "mac" -> "Mac"; "phone" -> "Phone"; "tab" -> "Tablet"; else -> n.replaceFirstChar { it.uppercase() } }
    val recent = java.util.concurrent.CopyOnWriteArrayList<Recent>()
    fun keepRecent(ctx: Context) = prefs(ctx).getBoolean("clipHistory", true)
    @Synchronized private fun addRecent(ctx: Context, r: Recent) {
        if (!keepRecent(ctx)) return
        recent.add(0, r)
        while (recent.size > 50) recent.removeAt(recent.size - 1)
    }

    // ---------- pinned clips: the only ones saved, encrypted with the shared secret ----------

    val pinned = java.util.concurrent.CopyOnWriteArrayList<Recent>()
    private fun pinFile(ctx: Context) = File(ctx.filesDir, "pins.bin")

    fun loadPins(ctx: Context) {
        pinned.clear()
        try {
            val f = pinFile(ctx); if (!f.exists()) return
            val item = ClipCodec.decode(f.readBytes(), prefs(ctx).getString("secret", "") ?: "") ?: return
            val arr = org.json.JSONArray(String(item.data, Charsets.UTF_8))
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                pinned.add(Recent(o.optLong("at"), o.optBoolean("sent"), o.optString("dev"), o.optString("kind", "text"), o.optString("text"), o.optString("text").length))
            }
        } catch (e: Exception) { EhLog.w("clip: pinned clips not read: ${e.message}") }
    }

    private fun savePins(ctx: Context) {
        try {
            val arr = org.json.JSONArray()
            for (r in pinned) arr.put(org.json.JSONObject().put("at", r.at).put("sent", r.sent).put("dev", r.dev).put("kind", r.kind).put("text", r.text ?: ""))
            val frame = ClipCodec.encode(ClipItem("pins", "", "pins", "application/json", System.currentTimeMillis(), arr.toString().toByteArray()),
                prefs(ctx).getString("secret", "") ?: "") ?: return
            pinFile(ctx).writeBytes(frame)
        } catch (e: Exception) { EhLog.w("clip: pinned clips not saved: ${e.message}") }
    }

    fun isPinned(r: Recent) = pinned.any { it.text == r.text && it.kind == r.kind }

    /** Pins or unpins a text, link or file name. */
    fun togglePin(ctx: Context, r: Recent) {
        if (r.text == null || r.kind == "image" || r.kind == "file" && !isPinned(r)) return
        if (isPinned(r)) pinned.removeAll { it.text == r.text && it.kind == r.kind } else pinned.add(0, Recent(r.at, r.sent, r.dev, r.kind, r.text, r.size))
        savePins(ctx)
    }

    /** Puts a recent text back on this clipboard without sending it again. */
    fun copyBack(ctx: Context, text: String) {
        val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        ownWriteAt = System.currentTimeMillis()
        lastReceivedHash = text.toByteArray().contentHashCode()
        cm.setPrimaryClip(ClipData.newPlainText("EarHop", text))
        keyboardPrivateCopy()
    }

    fun copyBackFile(ctx: Context, row: Recent): Boolean {
        val uri = row.fileUri ?: return false
        return runCatching {
            ctx.contentResolver.openFileDescriptor(uri, "r")?.use { } ?: return false
            val clip = ClipData.newUri(ctx.contentResolver, "EarHop files", uri)
            ctx.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
            ownWriteAt = System.currentTimeMillis()
            File(FileShare.clipboardDir(ctx), uri.pathSegments.first()).setLastModified(ownWriteAt)
            keyboardPrivateCopy()
            true
        }.getOrDefault(false)
    }

    fun start(ctx: Context) {
        val app = ctx.applicationContext
        FileShare.initialize(app)
        loadPins(app)
        tcp = ClipTcp { f -> receive(app, f, "Wi-Fi") }.also {
            it.allowed = { a -> a in EhState.wifiPeers(emptySet()) }
            it.onFileStream = { inp -> receiveFile(app, inp) }
            it.start()
        }
        val p0 = prefs(app)
        gatt = ClipGatt(app, p0.getString("name", "phone") ?: "phone", p0.getString("secret", "") ?: "") { f -> receive(app, f, "Bluetooth") }.also { it.start() }
        // A pairing just finished: the devices that refused for lack of pairing are tried over Bluetooth again at once.
        // (The bond event names the identity address, which differs from the changing one the advertisements show.)
        if (bondReceiver == null) bondReceiver = object : android.content.BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                if (i.getIntExtra(android.bluetooth.BluetoothDevice.EXTRA_BOND_STATE, -1) != android.bluetooth.BluetoothDevice.BOND_BONDED) return
                val waiting = needsPairing()
                if (waiting.isEmpty()) return
                waiting.forEach { bluetoothPaired(it) }
                EhLog.w("clip: a Bluetooth pairing finished, trying ${waiting.joinToString(", ")} over Bluetooth again")
            }
        }.also { r ->
            try { app.registerReceiver(r, android.content.IntentFilter(android.bluetooth.BluetoothDevice.ACTION_BOND_STATE_CHANGED)) } catch (e: Exception) { }
        }
        main.post {
            val cm = app.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            listener?.let { try { cm.removePrimaryClipChangedListener(it) } catch (e: Exception) { } }
            val l = ClipboardManager.OnPrimaryClipChangedListener {
                if (!enabled(app) || autoMethod(app) == "keyboard" && keyboardDefault(app)) return@OnPrimaryClipChangedListener
                // Android 10 and later only allow this while EarHop is in front, unless background access was granted.
                val clip = try { cm.primaryClip } catch (e: Exception) { null }
                if (clip == null) {
                    if (backgroundWorks != false) EhLog.w("clip: Android did not let EarHop read the clipboard in the background; use the Send clipboard tile")
                    backgroundWorks = false
                } else {
                    backgroundWorks = true
                    if (clip.description.label?.startsWith("EarHop") != true) observeCopy(clip.description.timestamp)
                    // auto: some phones report a change again whenever the clipboard is read, so the same clip
                    // must never be sent twice from here, or EarHop sends it every second while it is on screen.
                    sendClip(app, clip, auto = true)
                }
            }
            cm.addPrimaryClipChangedListener(l)
            listener = l
        }
        main.removeCallbacks(retryTick)
        retryApp = app
        main.postDelayed(retryTick, 1000)
        tryStartAuto(app)
        // Keep the helper running: check a minute after start (an existing helper says hello within 60 s), then every
        // minute, and again a minute after Shizuku comes up (after a phone restart it starts later than EarHop).
        main.removeCallbacks(helperWatch)
        helperApp = app
        main.postDelayed(helperWatch, 70_000)
        HelperStarter.onShizukuReady { main.postDelayed({ watchHelper(app) }, 70_000) }
    }

    @Volatile private var bondReceiver: android.content.BroadcastReceiver? = null
    @Volatile private var retryApp: Context? = null
    /** Once a second: sends unconfirmed clips again (after 5 and 15 s) and refreshes the receipt words. */
    private val retryTick: Runnable = object : Runnable {
        override fun run() {
            retryApp?.let { app -> try { retryUnconfirmed(app) } catch (e: Exception) { } }
            main.postDelayed(this, 1000)
        }
    }

    private fun retryUnconfirmed(ctx: Context) {
        flushCopy(ctx)
        val now = System.currentTimeMillis()
        for ((id, devs) in receipts.due(now)) {
            val o = outbox[id] ?: continue
            Thread { deliver(ctx, o.first, o.second, devs.toSet()) }.start()
            EhLog.w("clip: no receipt from ${devs.joinToString(", ")} yet, sending again")
        }
        for (r in recent) if (r.sent && r.clipId.isNotEmpty()) {
            val w = receipts.words(r.clipId, now, ::pretty, clipboard = r.kind in setOf("text", "image"))
            if (w.isNotEmpty() && w != r.receipt && r.receipt != "Replaced by a newer copy") {
                r.receipt = w
                if (w.contains("not delivered", ignoreCase = true)) EhLog.w("clip: a device did not confirm a clip before its retry window ended")
            }
        }
        outbox.keys.removeIf { k -> (receipts.sentAt(k) ?: 0L) < now - Receipts.GIVE_UP }
    }

    private fun reachableTextPeers(ctx: Context, now: Long): Set<String> {
        val wifi = (EhState.peers.keys + EhState.bleDevices.keys).filter { EhState.wifiHostsOf(it).isNotEmpty() }
        val bluetooth = EhState.bleDevices.filter { now - it.value.second < 60_000 }.keys
        val reachable = if (method(ctx) == "wifi") wifi.toSet() else bluetooth + wifi
        return reachable - excluded(ctx) - (prefs(ctx).getString("name", "phone") ?: "phone")
    }

    @Synchronized internal fun flushCopy(ctx: Context) {
        val now = System.currentTimeMillis()
        if (!enabled(ctx) || paused(ctx)) {
            pendingCopy = null
            manualText.clear()
            keyboardLatest = null
            return
        }
        pendingCopy?.takeIf { now - it.created >= ClipCodec.MAX_AGE_MS ||
            it.sensitive && !syncSensitive(ctx) || it.kind == "image" && !images(ctx) }?.let {
            pendingCopy = null
            updateDelivery(it.id, if (now - it.created >= ClipCodec.MAX_AGE_MS)
                receipts.words(it.id, now, ::pretty, clipboard = true) else "Sharing is off for this copy")
        }
        val reachable = reachableTextPeers(ctx, now)
        val manual = manualText.active(reachable, now)
        for ((text, peers) in manual.entries.groupBy({ it.value }, { it.key })) {
            dispatchText(ctx, text, peers.toSet(), now)
        }
        pendingCopy?.let { dispatchText(ctx, it, reachable - manual.keys, now) }
    }

    private fun dispatchText(ctx: Context, text: TextDelivery, reachable: Set<String>, now: Long) {
        val peers = text.due(reachable, now)
        if (peers.isEmpty()) return
        receipts.expect(text.id, peers)
        val links = deliver(ctx, text.frame, text.kind, peers, textId = text.id)
        updateDelivery(text.id, receipts.words(text.id, now, ::pretty, clipboard = true))
        if (links.isNotEmpty()) EhLog.w("clip: queued ${text.kind} over ${links.joinToString(" and ")}")
    }

    /**
     * Sends a frame to the given devices (null: every device not excluded) over the clipboard's method: text and small
     * control messages over Bluetooth LE and Wi-Fi, images over Wi-Fi. Returns the links used.
     */
    fun deliver(ctx: Context, frame: ByteArray, kind: String, only: Set<String>?, textId: String? = null): List<String> {
        val p = prefs(ctx)
        val name = p.getString("name", "phone") ?: "phone"
        val deviceControl = ClipRoute.isDeviceControl(kind)
        val handoffControl = ClipRoute.urgentHandoff(kind)
        val mode = if (handoffControl) p.getString("transport", "both") ?: "both" else if (deviceControl) "both" else method(ctx)
        val skip = if (deviceControl) emptySet() else excluded(ctx)
        fun wanted(d: String) = d != name && (only?.contains(d) ?: (d !in skip))
        val links = ArrayList<String>()
        val now = System.currentTimeMillis()
        val g = gatt
        val wifiNow = if (handoffControl && mode == "ble") emptySet() else
            (EhState.peers.keys + EhState.bleDevices.keys).filter { EhState.wifiHostsOf(it).isNotEmpty() }.toSet()
        val quickRetry = handoffControl || kind in setOf("text", "ack", "clip-stale", "clip-ping", "clip-pong")
        val bleNow = EhState.bleDevices.filter { now - it.value.second < 60_000 && g != null &&
            g.health.usable(it.key, now, quickRetry, kind) }
        val wantedSet = (EhState.bleDevices.keys + wifiNow + EhState.peers.keys).filter { wanted(it) }.toSet()
        val (viaBle, viaWifi) = ClipRoute.plan(kind, frame.size, mode, wantedSet, bleNow.keys, wifiNow, ClipGatt.MAX_FRAME)
        val snapshot = if (ClipRoute.replaceable(kind)) Any() else null
        if (snapshot != null) wantedSet.forEach { latestStatus[it to kind] = snapshot }
        fun needed(dev: String): Boolean {
            if (snapshot != null) return latestStatus[dev to kind] === snapshot && System.currentTimeMillis() - now in 0..45_000L
            if (kind == "airpods-release" || kind == "buds-release") return System.currentTimeMillis() - now in 0 until 5000L
            if (textId == null) return true
            val pending = pendingCopy?.takeIf { it.id == textId } ?: manualText.find(textId) ?: return false
            return pending.needs(dev) && enabled(ctx) && !paused(ctx) &&
                (pending.kind != "image" || images(ctx)) && (!pending.sensitive || syncSensitive(ctx)) &&
                dev !in excluded(ctx) && System.currentTimeMillis() - pending.created < ClipCodec.MAX_AGE_MS
        }
        if (viaBle.isNotEmpty() && g != null) {
            g.send(frame, viaBle.mapNotNull { d -> bleNow[d]?.let { Pair(d, it.first) } },
                quickRetry || kind == "link", kind, quickRetry, textId, ::needed) { d ->
                if (mode != "ble" && d !in viaWifi && needed(d)) tcp?.send(frame, { EhState.wifiHostsOf(d) }, kind) { needed(d) }
            }
            links += "Bluetooth"
        }
        val wifiTargets = viaWifi.filter(::needed)
        wifiTargets.forEach { d ->
            val backup = bleNow[d]?.first
            val fallback: (() -> Unit)? = if (snapshot != null && mode == "both" && backup != null && g != null) {
                {
                    if (needed(d) && g === gatt) {
                        EhLog.w("peer control: Wi-Fi $kind unavailable for $d, trying Bluetooth")
                        g.send(frame, listOf(d to backup), kind = kind, needed = ::needed)
                    }
                }
            } else null
            val link = tcp
            if (link != null) link.send(frame, { EhState.wifiHostsOf(d) }, kind, fallback) { needed(d) }
            else fallback?.invoke()
        }
        if (wifiTargets.isNotEmpty()) links += "Wi-Fi"
        return links
    }

    /** Bluetooth to that device paired (Android's bond state changed), so it is tried again at once. */
    fun bluetoothPaired(name: String) { gatt?.health?.paired(name) }
    /** Devices whose Bluetooth needs pairing again (status page). */
    fun needsPairing(): List<String> = EhState.bleDevices.keys.filter { gatt?.health?.needsPairing(it) == true }

    /** A control message (receipt or diagnostics) to one device, or to all when [to] is null. */
    fun sendControl(ctx: Context, kind: String, data: ByteArray, to: String?, wifiOnly: Boolean = false) {
        val p = prefs(ctx)
        val id = (1..8).joinToString("") { "%02x".format(java.util.Random().nextInt(256)) }
        val item = ClipItem(id, p.getString("name", "phone") ?: "phone", kind, "application/octet-stream", System.currentTimeMillis(), data, to ?: "")
        val frame = ClipCodec.encode(item, p.getString("secret", "") ?: "") ?: return
        remember(id)
        if (wifiOnly && to != null) tcp?.send(frame, { EhState.wifiHostsOf(to) }, "file receipt")
        else Thread { deliver(ctx, frame, kind, to?.let { setOf(it) }) }.start()
    }

    /** An incoming file stream: checks the header like a clip, saves the file in Downloads and confirms it. */
    private fun receiveFile(ctx: Context, inp: DataInputStream) {
        val p = prefs(ctx)
        val secret = p.getString("secret", "") ?: ""
        val hl = inp.readInt()
        if (hl !in 1..65535) return
        val h = ByteArray(hl); inp.readFully(h)
        val item = ClipCodec.decode(h, secret) ?: return
        val self = p.getString("name", "phone")
        if (item.kind !in setOf("file", "clip-file") || !DeviceNames.valid(item.dev) || item.id.isEmpty() ||
            item.dev == self || (item.to.isNotEmpty() && item.to != self)) return
        if (!enabled(ctx) || !receiving(ctx) || paused(ctx)) return
        if (item.kind == "clip-file" && (!syncFiles(ctx) || runCatching { UUID.fromString(item.after) }.isFailure)) return
        if (!ClockGuard.shared.fresh(item.dev, item.ts, System.currentTimeMillis(), ClipCodec.MAX_AGE_MS)) return
        FileShare.receive(ctx, item, inp, secret) ?: return
        if (item.kind == "clip-file") event("File ready to paste")
    }

    fun publishFileCopy(ctx: Context, uri: Uri, item: ClipItem): Boolean {
        val publish = java.util.concurrent.FutureTask {
            if (!enabled(ctx) || !receiving(ctx) || !syncFiles(ctx) || paused(ctx)) return@FutureTask false
            observeReadableClipboard(ctx)
            val batch = "${item.dev}:${item.after}"
            val previous = publishedFileCopy?.takeIf { it.first == batch }
            val now = System.currentTimeMillis()
            val offset = ClockGuard.shared.offset(item.dev)
            val ordered = item.copy(after = "")
            if (previous == null && textInbox.check(ordered, offset, now) != TextInbox.Decision.APPLY) return@FutureTask false
            if (previous != null && previous.second != clipboardRevision.get()) return@FutureTask false
            val uris = previous?.third.orEmpty() + uri
            val clip = ClipData.newUri(ctx.contentResolver, "EarHop files", uris.first())
            for (extra in uris.drop(1)) clip.addItem(ctx.contentResolver, ClipData.Item(extra))
            ownWriteAt = System.currentTimeMillis()
            ctx.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
            clipboardRevision.incrementAndGet()
            supersedeCopy()
            if (previous == null) textInbox.didApply(ordered, offset, now)
            publishedFileCopy = Triple(batch, clipboardRevision.get(), uris)
            addRecent(ctx, Recent(now, false, item.dev, "file", uri.lastPathSegment, 0, item.id, uri))
            true
        }
        if (!main.post(publish)) return false
        val published = runCatching { publish.get() }.getOrDefault(false)
        if (published) pruneFileCopies(ctx)
        return published
    }

    fun confirmFile(ctx: Context, item: ClipItem) {
        if (receiptDue("${item.dev}:${item.id}")) sendControl(ctx, "ack", item.id.toByteArray(), item.dev, wifiOnly = true)
    }

    private fun pruneFileCopies(ctx: Context) {
        val cutoff = System.currentTimeMillis() - 86_400_000
        val active = publishedFileCopy?.third.orEmpty().map { it.pathSegments.first() }.toSet()
        FileShare.clipboardDir(ctx).listFiles()?.forEach {
            if (it.name !in active && it.lastModified() < cutoff) it.deleteRecursively()
        }
    }

    @Synchronized fun recordSentFile(ctx: Context, row: FileDelivery, source: File) {
        if (!keepRecent(ctx)) return
        pruneFileCopies(ctx)
        val dir = File(FileShare.clipboardDir(ctx), row.id)
        val uri = runCatching {
            check(dir.mkdirs())
            android.system.Os.link(source.path, File(dir, row.name).path)
            Uri.Builder().scheme("content").authority("${ctx.packageName}.clip")
                .appendPath(dir.name).appendPath(row.name).build()
        }.getOrElse {
            dir.delete()
            null
        }
        addRecent(ctx, Recent(System.currentTimeMillis(), true, row.peer, "file", row.name, row.name.length, row.id, uri).also {
            it.receipt = "Ready to paste on ${pretty(row.peer)}"
        })
    }

    /** Records a sent link for the recent list and its receipts. */
    fun trackSent(ctx: Context, id: String, targets: Set<String>, kind: String, text: String) {
        val now = System.currentTimeMillis()
        receipts.track(id, targets, now)
        addRecent(ctx, Recent(now, true, "", kind, text, text.length, id).also {
            if (targets.isNotEmpty()) it.receipt = "Sending to " + targets.sorted().joinToString(", ") { t -> pretty(t) }
        })
    }

    /** Opens a web link on one device ("continue on"). Returns false when that device is not in reach. */
    fun sendLink(ctx: Context, url: String, dev: String): Boolean {
        val p = prefs(ctx)
        val id = (1..8).joinToString("") { "%02x".format(java.util.Random().nextInt(256)) }
        val item = ClipItem(id, p.getString("name", "phone") ?: "phone", "link", "text/uri-list", System.currentTimeMillis(), url.toByteArray(), dev)
        val frame = ClipCodec.encode(item, p.getString("secret", "") ?: "") ?: return false
        remember(id)
        val links = deliver(ctx, frame, "link", setOf(dev))
        if (links.isEmpty()) return false
        outbox[id] = Pair(frame, "link")
        trackSent(ctx, id, setOf(dev), "link", url)
        EhLog.w("link: sent to $dev")
        return true
    }

    /** Asks every device for its diagnostics; replies arrive through [onDiagnostics]. */
    fun requestDiagnostics(ctx: Context) = sendControl(ctx, "diag-req", ByteArray(0), null)

    /** This device's part of a diagnostics file: status lines and the end of the log (never clipboard contents). */
    fun diagnosticsPart(ctx: Context): String {
        val p = prefs(ctx)
        val v = try { ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionName } catch (e: Exception) { "?" }
        val head = "EarHop $v on Android ${Build.VERSION.RELEASE}, name ${p.getString("name", "?")}\n" +
            "transport ${p.getString("transport", "both")} clip method ${method(ctx)} clip sync ${enabled(ctx)} auto method ${autoMethod(ctx)}\n" +
            EhState.statusLines().joinToString("\n") + "\n--- log ---\n"
        return head + EhLog.dumpAll(1500).takeLast(50_000)
    }

    @Volatile private var helperApp: Context? = null
    @Volatile private var helperStartedAt = 0L
    private val helperWatch: Runnable = object : Runnable {
        override fun run() { helperApp?.let { watchHelper(it) }; main.postDelayed(this, 60_000) }
    }

    /** Whether automatic sending should use the helper here (the method chosen on the Clipboard page). */
    fun wantsHelper(ctx: Context) = enabled(ctx) && autoRoot(ctx) && autoMethod(ctx) == "helper"

    /**
     * How copies on this device are noticed: "root" (system log watch as root), "helper" (the shell-user helper, started
     * by Shizuku or a computer), "accessibility" (copy confirmations, ClipAccessibilityService) or "keyboard" (EarHop
     * Keyboard as the default input method hands over every copy, ClipKeyboardProvider). Only the chosen one
     * runs. Without a choice: root when it was granted, else the helper.
     */
    fun autoMethod(ctx: Context): String {
        val p = prefs(ctx)
        val m = p.getString("clipAutoMethod", null)
        if (m == "root" && !RootShell.hasSu()) return "helper"
        return m ?: if (p.getBoolean("rootGranted", false)) "root" else "helper"
    }

    /** Switches the method: stops what the old one runs and starts the new one. */
    fun setAutoMethod(ctx: Context, m: String) {
        val app = ctx.applicationContext
        prefs(app).edit().putString("clipAutoMethod", m).putBoolean("clipAccessibilityTrigger", m == "accessibility").apply()
        EhLog.w("clip: automatic sending method $m")
        stopRootWatch()
        if (m != "helper" && helperRunning() && HelperStarter.granted()) { Thread { HelperStarter.stop() }.start(); helperAt = 0L }
        if (EhState.running) { tryStartAuto(app); if (m == "helper") watchHelper(app, manual = !helperRunning()) }
    }

    /**
     * Starts the helper through Shizuku when it should run and has not said hello. At most every 90 s, so a helper that
     * cannot start does not loop. Returns what happened, for the Start helper button.
     */
    fun watchHelper(ctx: Context, manual: Boolean = false): String {
        if (!EhState.running) return "Start EarHop first"
        if (helperRunning() && !manual) return "The helper is running"
        if (!manual && !wantsHelper(ctx)) return "Not needed"
        if (!HelperStarter.shizukuInstalled(ctx)) return "Install Shizuku first"
        if (!HelperStarter.shizukuRunning()) return "Start Shizuku first"
        if (!HelperStarter.granted()) return "Allow EarHop in Shizuku first"
        val now = System.currentTimeMillis()
        if (!manual && now - helperStartedAt < 90_000) return "Starting"
        helperStartedAt = now
        if (!manual) EhLog.w("clip: the clipboard helper is not running, starting it")
        return if (HelperStarter.start(ctx)) "Starting the helper" else "Could not start the helper"
    }

    // ---------- the clipboard helper (phone, no root) ----------

    /** When the helper last said hello (it does every 60 s). */
    @Volatile var helperAt = 0L
        private set
    fun helperRunning() = System.currentTimeMillis() - helperAt < 150_000

    /** A message from the shell-user helper (ClipHelper), through ClipHelperProvider, which checked the caller. */
    fun onHelper(app: Context, method: String, text: String?) {
        val first = !helperRunning()
        helperAt = System.currentTimeMillis()
        if (first) {
            EhLog.w("clip: clipboard helper connected, copies here are sent automatically")
            if (rootWatching && !watchRoot) stopRootWatch() // the log watch is not needed any more
        }
        if (method == "sensitive") {
            if (!syncSensitive(app)) return
        } else if (method != "text" && method != "big") return
        // Another method is chosen: the helper may still run (started by a computer), but only one method sends.
        if (!enabled(app) || !autoRoot(app) || autoMethod(app) != "helper" || !EhState.running || paused(app)) return
        if (System.currentTimeMillis() - ownWriteAt < 2000) return // our own write of a clip that just arrived
        EhLog.w("clip: copy noticed (helper)")
        if (method == "big" || text == null) {
            // Too long for the helper to pass on: read it with the invisible send screen ("Display over other apps").
            try { app.startActivity(Intent(app, ClipActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_USER_ACTION).putExtra("auto", true)) }
            catch (e: Exception) { EhLog.w("clip: could not open the send screen: ${e.message}") }
            return
        }
        main.post { sendClip(app, ClipData.newPlainText("copy", text), auto = true) }
    }

    // ---------- EarHop Keyboard (a separate GPL app, signed with the same key) ----------

    /** When EarHop Keyboard last handed over a copy. */
    private var keyboardCopy: Pair<ByteArray, Long>? = null
    @Volatile var keyboardAt = 0L
        private set

    /**
     * A copy from EarHop Keyboard, through ClipKeyboardProvider, which checked the signature permission. The keyboard
     * is the default input method, so Android lets it read the clipboard in the background. [label] lets the echo
     * guard recognize EarHop's own writes.
     * "copy" is automatic (only with the keyboard method), "send" is the user's Send again on a clip.
     */
    fun keyboardAuto(ctx: Context) = enabled(ctx) && EhState.running && !paused(ctx) &&
        autoRoot(ctx) && autoMethod(ctx) == "keyboard" && keyboardDefault(ctx)

    fun onKeyboardContent(app: Context, asset: android.content.res.AssetFileDescriptor, mime: String?, name: String?, sensitive: Boolean, batch: String?): String {
        val image = mime?.startsWith("image/") == true
        val canSend = { keyboardAuto(app) && (!sensitive || syncSensitive(app)) && (if (image) images(app) else syncFiles(app)) }
        if (!canSend()) {
            asset.close()
            return "Clipboard copy is filtered"
        }
        if (image) {
            keyboardPrivateCopy()
            val revision = clipboardRevision.get()
            val stillCurrent = { canSend() && clipboardRevision.get() == revision }
            Thread {
                asset.use {
                    if (stillCurrent()) sendImage(app, mime ?: "image/png", { it.createInputStream() }, sensitive, stillCurrent)
                }
            }.start()
            return "Image noticed"
        }
        val targets = clipboardFileTargets(app)
        if (targets.isEmpty()) {
            asset.close()
            return "No paired device in reach"
        }
        val group = runCatching { UUID.fromString(batch).toString() }.getOrNull() ?: UUID.randomUUID().toString()
        val revision = synchronized(this) {
            if (keyboardFileBatch != group || keyboardFileRevision != clipboardRevision.get()) {
                keyboardPrivateCopy()
                keyboardFileBatch = group
                keyboardFileRevision = clipboardRevision.get()
            }
            keyboardFileRevision
        }
        FileShare.enqueueClipboard(app, asset, name, targets, group) { canSend() && clipboardRevision.get() == revision }
        return "File queued"
    }

    fun onKeyboard(app: Context, method: String, text: String?, label: String?, sensitive: Boolean = false,
                   copiedAt: Long = 0L): String {
        if (!enabled(app)) return "Clipboard sync is off"
        if (!EhState.running) return "Start EarHop first"
        if (paused(app)) return "Clipboard sync is paused"
        if (text.isNullOrEmpty()) return "Nothing to send"
        if (text.length > MAX_TEXT || text.toByteArray().size > MAX_TEXT) return "Text exceeds 1 MiB"
        if (method == "send") return send(app, "text", "text/plain", text.toByteArray(), manual = true, keyboard = true)
        if (!keyboardAuto(app)) return "Keyboard sync is off"
        keyboardAt = System.currentTimeMillis()
        val fingerprint = java.security.MessageDigest.getInstance("SHA-256").digest(text.toByteArray())
        main.post {
            if (!keyboardAuto(app)) return@post
            observeReadableClipboard(app)
            if (!ClipRules.currentKeyboardCopy(copiedAt, clipboardObservedAt, ownWriteAt, System.currentTimeMillis())) return@post
            if (sensitive && !syncSensitive(app)) {
                keyboardPrivateCopy()
                return@post
            }
            val stamp = if (copiedAt > 0) copiedAt else System.currentTimeMillis()
            if (keyboardCopy?.let { it.first.contentEquals(fingerprint) &&
                    (stamp == it.second || copiedAt == 0L && stamp - it.second in 0..249L) } == true) return@post
            keyboardCopy = fingerprint to stamp
            if (copiedAt > 0) observeCopy(copiedAt)
            clipboardRevision.incrementAndGet()
            val copy = ClipData.newPlainText(label ?: "copy", text)
            if (sensitive) copy.description.extras = android.os.PersistableBundle().apply {
                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
            val result = sendClip(app, copy, auto = true, fromKeyboard = true)
            if (result != "Text queued" && label?.startsWith("EarHop") != true) keyboardPrivateCopy()
        }
        return "Copy noticed"
    }

    @Synchronized fun keyboardPrivateCopy() {
        clipboardRevision.incrementAndGet()
        supersedeCopy()
        textInbox.localCopy(System.currentTimeMillis())
        keyboardLatest = null
    }

    fun keyboardDeliveryStatus(ctx: Context): String = when {
        !enabled(ctx) -> "Clipboard sync is off"
        !EhState.running -> "Start EarHop first"
        paused(ctx) -> "Clipboard sync is paused"
        else -> keyboardLatest?.let { receipts.keyboardStatus(it, System.currentTimeMillis(), ::pretty) }
            ?.takeIf { it.isNotBlank() }
            ?: if (autoMethod(ctx) == "keyboard" && autoRoot(ctx) && keyboardDefault(ctx)) "Ready to sync text" else "Automatic keyboard sync is off"
    }

    /** Whether EarHop Keyboard is the default input method now (only then may it read the clipboard). */
    fun keyboardDefault(ctx: Context) = android.provider.Settings.Secure.getString(ctx.contentResolver,
        android.provider.Settings.Secure.DEFAULT_INPUT_METHOD)?.startsWith("$KEYBOARD_PACKAGE/") == true
    fun keyboardInstalled(ctx: Context) = try { ctx.packageManager.getPackageInfo(KEYBOARD_PACKAGE, 0); true } catch (e: Exception) { false }
    const val KEYBOARD_PACKAGE = "com.earhop.keyboard"

    fun autoRoot(ctx: Context) = prefs(ctx).getBoolean("clipAutoRoot", true)
    fun accessibilityCopyTrigger(ctx: Context) = autoMethod(ctx) == "accessibility"

    /** Without root: log access (granted once from a computer) and "Display over other apps" (Settings). */
    fun hasLogAccess(ctx: Context) = ctx.checkSelfPermission(android.Manifest.permission.READ_LOGS) == android.content.pm.PackageManager.PERMISSION_GRANTED
    fun hasOverlay(ctx: Context) = android.provider.Settings.canDrawOverlays(ctx)

    /** Starts automatic sending when it is switched on and possible: with root, or with the two permissions. */
    fun tryStartAuto(ctx: Context) {
        if (rootWatching || !autoRoot(ctx) || !enabled(ctx)) return
        when (autoMethod(ctx)) {
            "root" -> if (prefs(ctx).getBoolean("rootGranted", false)) startRootWatch(ctx, root = true)
            "helper" -> if (!helperRunning() && hasLogAccess(ctx) && hasOverlay(ctx)) startRootWatch(ctx, root = false)
        }
    }

    /** "root" or "log access" while automatic sending runs. */
    @Volatile var watchMode = ""
        private set
    @Volatile private var watchRoot = true

    /**
     * Android 10 and later neither let a background app read the clipboard nor tell it that the clipboard changed. But
     * when it changes, Android logs that it refused EarHop ("Denying clipboard access to ..."). Reading the system log,
     * EarHop notices the copy and opens its invisible send screen, which reads the clipboard with focus and sends it.
     * With root: the log is read and the screen opened as root (no prompts). Without root: the log is read with the
     * READ_LOGS permission (granted once from a computer; Android 13 and later may ask to allow log access when EarHop
     * starts), and the screen is opened with "Display over other apps", which lifts the background launch block.
     */
    fun startRootWatch(ctx: Context, root: Boolean = true) {
        if (rootWatching) return
        val app = ctx.applicationContext
        rootWatching = true
        watchRoot = root
        watchMode = if (root) "root" else "log access"
        logOk = null; foreignLines = 0; diagLines = 0
        // After a few seconds: if no other app's line was seen, Android is showing EarHop only its own log.
        Handler(Looper.getMainLooper()).postDelayed({
            if (rootWatching && logOk == null && !helperRunning()) {
                logOk = false
                EhLog.w("clip: Android shows EarHop only its own log lines; open EarHop and tap Allow when Android asks for log access")
            }
        }, 8000)
        Thread({
            var failures = 0
            while (rootWatching) {
                try {
                    val p = (if (root) ProcessBuilder("su", "-c", "logcat -v brief -T 1 *:W")
                        else ProcessBuilder("logcat", "-v", "brief", "-T", "1", "*:W")).redirectErrorStream(true).start()
                    rootWatch = p
                    EhLog.w("clip: watching for copies through the system log ($watchMode)")
                    p.inputStream.bufferedReader().forEachLine { line -> onLogLine(app, line) }
                } catch (e: Exception) { EhLog.w("clip: root log watch failed: ${e.message}") }
                rootWatch = null
                if (!rootWatching) break
                failures++
                Thread.sleep(minOf(60_000L, 2000L shl minOf(failures, 5)))
            }
        }, "earhop-clip-root").start()
    }

    fun stopRootWatch() {
        rootWatching = false
        try { rootWatch?.destroy() } catch (e: Exception) { }
        rootWatch = null
    }

    /**
     * Whether the log watch can see other apps' lines: null until checked, false when Android shows EarHop only its own
     * (Android 13 and later ask "Allow access to all device logs?" only while EarHop is on screen).
     */
    @Volatile var logOk: Boolean? = null
        private set
    @Volatile private var foreignLines = 0
    private val myPid = android.os.Process.myPid()

    /** Restarts the log watch, used while EarHop is on screen so Android can ask for log access. */
    fun restartLogWatch(ctx: Context) {
        if (!rootWatching || watchRoot || helperRunning()) return
        EhLog.w("clip: restarting the log watch while EarHop is open, so Android can ask for log access")
        stopRootWatch()
        Handler(Looper.getMainLooper()).postDelayed({ tryStartAuto(ctx) }, 400)
    }

    private fun onLogLine(ctx: Context, line: String) {
        // "W/Tag( 1234): message": count lines from other processes to know whether log access was granted.
        if (foreignLines < 5) {
            val pid = line.substringAfter('(', "").substringBefore(')').trim().toIntOrNull()
            if (pid != null && pid != myPid) { foreignLines++; if (logOk != true) { logOk = true; EhLog.w("clip: log access works") } }
        }
        if (!line.contains(ctx.packageName) || !line.contains("lipboard", ignoreCase = true)) return
        if (diagLines < 3) { diagLines++; EhLog.w("clip: system log: ${line.take(160)}") }
        if (!line.contains("Deny", ignoreCase = true) && !line.contains("not in focus", ignoreCase = true)) return
        val now = System.currentTimeMillis()
        if (now - lastTrigger < 1200 || now - ownWriteAt < 2000 || !enabled(ctx) || !EhState.running) return
        // Android clears the clipboard by itself an hour after the last copy, and that also shows as a denied read. It
        // is not a copy: opening the send screen for it only interrupted the app on screen (seen 2026-11-08, exactly 60
        // minutes after each clip).
        if (ClipRules.isAutoClear(now, maxOf(lastTrigger, ownWriteAt))) {
            lastTrigger = now
            EhLog.w("clip: the clipboard was cleared by Android (an hour after the last copy), nothing to send")
            return
        }
        lastTrigger = now
        EhLog.w("clip: copy noticed (system log)")
        // Open the invisible send screen: as root, or directly (allowed with "Display over other apps").
        // Not a user action (FLAG_ACTIVITY_NO_USER_ACTION, 0x00040000): otherwise the video app on screen takes it for the
        // user leaving and goes into picture-in-picture by itself.
        if (watchRoot) RootShell.run("am start -f 0x10040000 -n ${ctx.packageName}/.ClipActivity --ez auto true", 5)
        else try {
            ctx.startActivity(Intent(ctx, ClipActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_USER_ACTION).putExtra("auto", true))
        } catch (e: Exception) { EhLog.w("clip: could not open the send screen: ${e.message}") }
    }

    /** Reads an unknown device's name over its Bluetooth clipboard service. */
    fun lookupName(id: Int, device: BluetoothDevice) { gatt?.lookupName(id, device) }
    /** Whether the Wi-Fi clipboard port is open (status page). */
    val portOpen: Boolean get() = tcp?.listening == true
    /** Whether the Bluetooth clipboard service is registered (status page). */
    val gattUp: Boolean get() = gatt?.serviceUp == true

    /** Opens the Bluetooth clipboard service again (after Android's Bluetooth came back). */
    fun restartGatt() { gatt?.let { g -> Thread { g.start() }.start() } }

    fun stop(ctx: Context) {
        recent.clear()
        main.removeCallbacks(helperWatch)
        main.removeCallbacks(retryTick)
        retryApp = null
        pendingCopy = null
        manualText.clear()
        keyboardLatest = null
        stopRootWatch()
        try { listener?.let { (ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).removePrimaryClipChangedListener(it) } } catch (e: Exception) { }
        tcp?.stop(); gatt?.stop(); tcp = null; gatt = null
    }

    /** Reads the clip (call while EarHop has focus or background access) and sends it. */
    fun sendClip(ctx: Context, clip: ClipData, auto: Boolean = false, source: String? = null, fromKeyboard: Boolean = false): String {
        if (clip.itemCount == 0) return "The clipboard is empty"
        // Copies noticed in an excluded app stay here (the app is known when the accessibility trigger saw the copy).
        if (auto && source != null && source in excludedApps(ctx)) { EhLog.w("clip: not sent, copied in an excluded app"); return "Not sent: excluded app" }
        if (auto && paused(ctx)) return "Clipboard sync is paused"
        val desc = clip.description
        // Automatic sends never pass on what EarHop itself just put on the clipboard (a clip that arrived): Android shows
        // its clipboard preview for that too, which the copy triggers take for a new copy, and it would bounce back.
        if (auto && desc.label?.startsWith("EarHop") == true) return "Already synced"
        if (!fromKeyboard && desc.label?.startsWith("EarHop") != true) observeCopy(desc.timestamp)
        val sensitive = desc.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE) == true
        if (sensitive && !syncSensitive(ctx)) {
            EhLog.w("clip: skipped a sensitive item"); return "Not sent: marked as sensitive"
        }
        val item = clip.getItemAt(0)
        val uri = item.uri
        if (uri?.scheme == "content" && clip.itemCount == 1 && desc.hasMimeType("image/*")) {
            if (!images(ctx)) return "Image sending is off"
            val mime = runCatching { ctx.contentResolver.getType(uri) }.getOrNull() ?: "image/png"
            return sendImage(ctx, mime, { ctx.contentResolver.openInputStream(uri) }, sensitive)
        }
        val uris = (0 until clip.itemCount).mapNotNull { index ->
            clip.getItemAt(index).let { if (it.text == null) it.uri?.takeIf { u -> u.scheme == "content" } else null }
        }
        if (uris.isNotEmpty()) {
            if (auto && !syncFiles(ctx)) return "Copied file sending is off"
            val targets = clipboardFileTargets(ctx)
            if (targets.isEmpty()) return "No paired device in reach"
            val revision = clipboardRevision.get()
            FileShare.enqueue(ctx.applicationContext, uris, targets, clipboard = true, canSend = {
                clipboardRevision.get() == revision && enabled(ctx) && !paused(ctx) && (!sensitive || syncSensitive(ctx))
            }, prepared = {}, finished = {})
            return "Files queued"
        }
        if (item.text == null && uri != null) return "Unsupported clipboard URI"
        val text = item.coerceToText(ctx)?.toString() ?: return "Nothing to send"
        if (text.isEmpty()) return "The clipboard is empty"
        val b = text.toByteArray()
        // Automatic sends skip what just arrived from another device or was already sent.
        val clipStamp = desc.timestamp
        if (!fromKeyboard && (clipStamp == 0L || clipStamp == lastSentClipboardStamp) &&
            EchoGuard.skip(auto, null, 0, Long.MIN_VALUE / 2, b.contentHashCode(), lastReceivedHash, lastSentHash)) return "Already synced"
        if (auto && !syncSensitive(ctx) && skipPasswords(ctx) && PasswordLike.looks(text)) {
            EhLog.w("clip: skipped text that looks like a password (Skip password-like text is on)")
            return "Not sent: looks like a password"
        }
        if (b.size > MAX_TEXT) return "Text too large"
        val result = send(ctx, "text", "text/plain", b, keyboard = fromKeyboard, sensitive = sensitive)
        if (result == "Text queued" && !fromKeyboard) lastSentClipboardStamp = clipStamp
        return result
    }

    private fun clipboardFileTargets(ctx: Context): List<String> =
        ((EhState.peers.keys + EhState.bleDevices.keys) - excluded(ctx) -
            (prefs(ctx).getString("name", "phone") ?: "phone")).sorted()

    private fun sendImage(ctx: Context, mime: String, open: () -> InputStream?, sensitive: Boolean,
                          canSend: () -> Boolean = { true }): String {
        val bytes = runCatching {
            open()?.use { input ->
                val output = java.io.ByteArrayOutputStream()
                val buffer = ByteArray(32 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    if (output.size() + count > MAX_IMAGE) {
                        if (canSend()) event("Image exceeds the 10 MiB clipboard limit")
                        return "Image exceeds the 10 MiB clipboard limit"
                    }
                    output.write(buffer, 0, count)
                }
                output.toByteArray()
            }
        }.getOrNull() ?: return "Could not read the image"
        if (bytes.isEmpty() || !canSend()) return "Image was not sent"
        return send(ctx, "image", mime, bytes, sensitive = sensitive)
    }

    @Synchronized private fun send(ctx: Context, kind: String, mime: String, data: ByteArray,
                                    manual: Boolean = false, keyboard: Boolean = false, sensitive: Boolean = false): String {
        if (sensitive && !syncSensitive(ctx)) return "Sensitive copy is filtered"
        val hash = data.contentHashCode()
        val p = prefs(ctx)
        val id = (1..8).joinToString("") { "%02x".format(java.util.Random().nextInt(256)) }
        val name = p.getString("name", "phone") ?: "phone"
        val now = System.currentTimeMillis()
        val stamp = nextCopyStamp(now)
        val item = ClipItem(id, name, kind, mime, stamp, data, after = textInbox.lastIncomingId, sensitive = sensitive)
        val frame = ClipCodec.encode(item, p.getString("secret", "") ?: "") ?: return "Could not encrypt"
        val targets = reachableTextPeers(ctx, now)
        val copy = TextDelivery(id, frame, now, sensitive, kind)
        if (manual) {
            if (!manualText.add(copy, targets)) return "Clipboard send queue is full"
        } else {
            supersedeCopy()
            textInbox.localCopy(stamp, id)
            pendingCopy = copy
        }
        lastSentHash = hash
        if (keyboard) keyboardLatest = id
        latestCopyId = id
        receipts.track(id, targets, now, ClipCodec.MAX_AGE_MS)
        val status = receipts.words(id, now, ::pretty, clipboard = true)
        addRecent(ctx, Recent(now, true, "", kind,
            if (!sensitive && kind == "text" && data.size <= 100_000) String(data, Charsets.UTF_8) else null,
            data.size, id).also { it.receipt = status })
        updateDelivery(id, status)
        flushCopy(ctx)
        return if (manual) "Queued" else if (kind == "text") "Text queued" else "Image queued"
    }

    private val ackedAt = HashMap<String, Long>()
    @Synchronized private fun receiptDue(id: String): Boolean {
        val now = System.currentTimeMillis()
        if (now - (ackedAt[id] ?: 0L) < 3000) return false
        ackedAt[id] = now
        if (ackedAt.size > 200) ackedAt.entries.removeIf { now - it.value > 60_000 }
        return true
    }
    @Synchronized private fun remember(id: String) { seen += id; while (seen.size > 100) seen.removeAt(0) }
    /** True the first time an id is seen (and records it), false for every later copy. */
    @Synchronized private fun firstTime(id: String): Boolean { if (id in seen) return false; remember(id); return true }

    private fun receive(ctx: Context, frame: ByteArray, via: String) {
        val p = prefs(ctx)
        val item = ClipCodec.decode(frame, p.getString("secret", "") ?: "") ?: return
        val self = p.getString("name", "phone")
        // A signed message that came over Bluetooth proves the encrypted link to that device works (it was paired
        // again), so its Bluetooth wait ends at once.
        gatt?.health?.let { h ->
            if (via == "Bluetooth" && item.dev != self && (h.needsPairing(item.dev) || !h.usable(item.dev, System.currentTimeMillis()))) {
                h.paired(item.dev); EhLog.w("clip: Bluetooth from ${item.dev} works, sending to it over Bluetooth again")
            }
        }
        if (item.dev == self || (item.to.isNotEmpty() && item.to != self)) return
        // Receipts and diagnostics work whatever the clipboard settings; clips only when receiving is on.
        val content = item.kind == "text" || item.kind == "image" || item.kind == "link"
        if (content && (!enabled(ctx) || !receiving(ctx) || paused(ctx))) return
        // Within 5 minutes by the sender's own clock (its offset is learned from its status), so clocks may differ.
        if (!ClockGuard.shared.fresh(item.dev, item.ts, System.currentTimeMillis(), ClipCodec.MAX_AGE_MS)) return
        if (item.kind == "text" || item.kind == "image") {
            main.post { receiveCopy(ctx, item, via) }
            return
        }
        // Checked and recorded in one step: the copies over Bluetooth LE and Wi-Fi can arrive at the same moment.
        if (!firstTime(item.id)) {
            // A second copy (the other link, or a retry because the receipt was lost) is confirmed again, but at most once
            // every 3 s: on 2026-11-08 one clip arrived over and over during a stuck Bluetooth write, and a receipt for
            // every copy built up 1,400 queued sends to the Mac.
            if (content && receiptDue(item.id)) sendControl(ctx, "ack", item.id.toByteArray(), item.dev)
            return
        }
        when (item.kind) {
            "edge-cancel" -> if (item.to == self && item.data.size <= 64 && DeviceNames.valid(item.dev)) {
                val remote = item.data.decodeToString()
                val prefix = "in:$self:"
                val id = remote.removePrefix(prefix)
                if (id.length == 36 && runCatching { java.util.UUID.fromString(id) }.isSuccess)
                    FileShare.cancelPortal(ctx, if (remote == id) "in:${item.dev}:$id" else id, item.dev)
            }
            "edge-offer", "edge-ready", "edge-text" -> if (item.to == self) main.post { EdgeSharing.control(ctx,item) }
            "ack", "clip-stale" -> {
                val id = String(item.data, Charsets.UTF_8)
                val applied = item.kind == "ack"
                if (applied) FileShare.acknowledge(id, item.dev)
                (pendingCopy?.takeIf { it.id == id } ?: manualText.find(id))?.ack(item.dev)
                if (applied) {
                    if (receipts.ack(id, item.dev)) EhLog.w("clip: confirmed by ${item.dev} over $via")
                } else receipts.stale(id, item.dev)
                val words = receipts.words(id, System.currentTimeMillis(), ::pretty, clipboard = receipts.isClipboard(id))
                updateDelivery(id, words)
            }
            "clip-ping", "clip-pong" -> ClipboardProbe.receive(ctx, item, via)
            "diag-req" -> {
                EhLog.w("diag: ${item.dev} asked for diagnostics")
                sendControl(ctx, "diag", diagnosticsPart(ctx).toByteArray(), item.dev)
            }
            "diag" -> onDiagnostics?.invoke(item.dev, String(item.data, Charsets.UTF_8))
            "link" -> {
                val url = String(item.data, Charsets.UTF_8)
                FileShare.showLink(ctx, item.dev, url)
                sendControl(ctx, "ack", item.id.toByteArray(), item.dev)
                addRecent(ctx, Recent(System.currentTimeMillis(), false, item.dev, "link", url, url.length, item.id))
            }
            else -> onControl?.invoke(ctx, item)
        }
    }

    private fun replyToCopy(ctx: Context, item: ClipItem, via: String, kind: String) {
        if (!receiptDue(item.id)) return
        // Give the sender time to close the incoming GATT write before connecting back.
        if (via == "Bluetooth") main.postDelayed({ sendControl(ctx, kind, item.id.toByteArray(), item.dev) }, 180)
        else sendControl(ctx, kind, item.id.toByteArray(), item.dev)
    }

    @Synchronized private fun receiveCopy(ctx: Context, item: ClipItem, via: String) {
        if (item.data.isEmpty() || item.kind == "image" && item.data.size > MAX_IMAGE ||
            item.kind == "text" && item.data.size > MAX_TEXT || !enabled(ctx) || !receiving(ctx) || paused(ctx)) return
        val now = System.currentTimeMillis()
        val offset = ClockGuard.shared.offset(item.dev)
        when (textInbox.check(item, offset, now) { observeReadableClipboard(ctx) }) {
            TextInbox.Decision.APPLY -> {
                if (apply(ctx, item, via)) textInbox.didApply(item, offset, now)
            }
            TextInbox.Decision.REPEAT -> replyToCopy(ctx, item, via, "ack")
            TextInbox.Decision.STALE -> replyToCopy(ctx, item, via, "clip-stale")
        }
    }

    private fun apply(ctx: Context, item: ClipItem, via: String): Boolean {
        val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = when (item.kind) {
            "text" -> ClipData.newPlainText("EarHop from ${item.dev}", String(item.data, Charsets.UTF_8)) // the keyboard shows the device
            "image" -> {
                if (!images(ctx) || !item.mime.startsWith("image/")) return false
                val metadata = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                android.graphics.BitmapFactory.decodeByteArray(item.data, 0, item.data.size, metadata)
                if (metadata.outWidth <= 0 || metadata.outHeight <= 0) return false
                val dir = File(ctx.cacheDir, "clip").apply { mkdirs() }
                dir.listFiles()?.forEach { if (System.currentTimeMillis() - it.lastModified() > 3_600_000) it.delete() }
                val ext = android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(metadata.outMimeType)
                    ?: return false
                val f = File(dir, "${UUID.randomUUID()}.$ext")
                try { f.writeBytes(item.data) } catch (e: Exception) { f.delete(); return false }
                ClipData.newUri(ctx.contentResolver, "EarHop image", Uri.parse("content://${ctx.packageName}.clip/${f.name}"))
            }
            else -> return false
        }
        ownWriteAt = System.currentTimeMillis()
        if (item.sensitive) clip.description.extras = android.os.PersistableBundle().apply {
            putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
        }
        try { cm.setPrimaryClip(clip) } catch (e: Exception) { EhLog.w("clip: could not set the clipboard"); return false }
        clipboardRevision.incrementAndGet()
        supersedeCopy()
        lastReceivedHash = if (item.kind == "text") String(item.data, Charsets.UTF_8).toByteArray().contentHashCode() else item.data.contentHashCode()
        EhLog.w("clip: received ${item.kind} from ${item.dev} over $via")
        replyToCopy(ctx, item, via, "ack")
        event("${if (item.kind == "text") "Text" else "Image"} from ${pretty(item.dev)} ready to paste")
        if (!item.sensitive) addRecent(ctx, Recent(System.currentTimeMillis(), false, item.dev, item.kind,
            if (item.kind == "text" && item.data.size <= 100_000) String(item.data, Charsets.UTF_8) else null, item.data.size))
        return true
    }
}

/**
 * Invisible screen that reads the clipboard (Android only allows that with focus) and sends it, then closes. Opened
 * by the Send clipboard tile, the notification button, and Share, EarHop from other apps.
 */
class ClipActivity : Activity() {
    private var done = false

    private val auto get() = intent?.getBooleanExtra("auto", false) == true

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        @Suppress("DEPRECATION") overridePendingTransition(0, 0)
        if (intent?.action == Intent.ACTION_SEND) { done = true; sendShared(); finish() }
    }

    override fun finish() {
        super.finish()
        @Suppress("DEPRECATION") overridePendingTransition(0, 0)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || done) return
        done = true
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = cm.primaryClip
        val msg = if (!EhState.running) "Start EarHop first" else if (clip == null) "The clipboard is empty"
            else ClipSync.sendClip(applicationContext, clip, auto, intent?.getStringExtra("source"))
        // Automatic sends stay silent; only a manual send confirms with a toast.
        if (!auto) Toast.makeText(applicationContext, msg, Toast.LENGTH_SHORT).show()
        finish()
    }

    private fun sendShared() {
        if (!EhState.running) { Toast.makeText(applicationContext, "Start EarHop first", Toast.LENGTH_SHORT).show(); return }
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)
        @Suppress("DEPRECATION")
        val stream = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
        val clip = when {
            stream != null && (intent.type ?: "").startsWith("image/") -> ClipData("Shared", arrayOf(intent.type), ClipData.Item(stream))
            text != null -> ClipData.newPlainText("Shared", text)
            else -> null
        }
        val msg = if (clip == null) "Nothing to send" else ClipSync.sendClip(applicationContext, clip)
        Toast.makeText(applicationContext, msg, Toast.LENGTH_SHORT).show()
    }
}

/** Quick settings tile: send what is on the clipboard to the other devices. */
class ClipTile : TileService() {
    override fun onStartListening() {
        qsTile?.let {
            it.label = "Send clipboard"
            it.state = if (EhState.running) android.service.quicksettings.Tile.STATE_INACTIVE else android.service.quicksettings.Tile.STATE_UNAVAILABLE
            if (Build.VERSION.SDK_INT >= 29) it.subtitle = if (EhState.running) "To your other devices" else "EarHop is stopped"
            it.updateTile()
        }
    }

    @SuppressLint("StartActivityAndCollapseDeprecated")
    @Suppress("DEPRECATION")
    override fun onClick() {
        val i = Intent(this, ClipActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(android.app.PendingIntent.getActivity(this, 40, i, android.app.PendingIntent.FLAG_IMMUTABLE))
        } else startActivityAndCollapse(i)
    }
}
