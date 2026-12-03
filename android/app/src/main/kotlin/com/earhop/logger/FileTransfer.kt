package com.earhop.logger

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.net.InetSocketAddress
import java.net.Socket
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Files and photos over Wi-Fi, any size, streamed (same format as FileStream in FileTransfer.swift):
 * "EHF1" | header length (4) | header (ClipCodec frame, kind "file", data = JSON {"name","size"}) | records | a record of
 * length 0. Record: length (4) | nonce (12) | AES-256-GCM ciphertext and tag of up to 1 MB, with "EHF1" + file id +
 * record number (4) as associated data. Pure parts are unit tested.
 */
object FileStream {
    val MAGIC = "EHF1".toByteArray()
    const val MAGIC_INT = 0x45484631
    const val CHUNK = 1 shl 20

    fun aad(id: String, index: Int) = MAGIC + id.toByteArray() +
        byteArrayOf((index ushr 24).toByte(), (index ushr 16).toByte(), (index ushr 8).toByte(), index.toByte())

    fun seal(data: ByteArray, len: Int, secret: String, id: String, index: Int): ByteArray {
        val n = ByteArray(12).also { java.security.SecureRandom().nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(ClipCodec.key(secret), "AES"), GCMParameterSpec(128, n))
        c.updateAAD(aad(id, index))
        return n + c.doFinal(data, 0, len)
    }

    fun open(rec: ByteArray, secret: String, id: String, index: Int): ByteArray? = try {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(ClipCodec.key(secret), "AES"), GCMParameterSpec(128, rec, 0, 12))
        c.updateAAD(aad(id, index))
        c.doFinal(rec, 12, rec.size - 12)
    } catch (e: Exception) { null }

    /** A file name safe to save: no folders, no hidden names, at most 120 characters. */
    fun safeName(n: String): String {
        var s = n.substringAfterLast('/').substringAfterLast('\\').replace(':', '-').trimStart('.')
        if (s.isEmpty()) s = "file"
        return s.take(120)
    }

    /** Writes a whole stream for [input] to [out]. */
    fun write(out: OutputStream, header: ByteArray, input: InputStream, secret: String, id: String,
              progress: (Long) -> Unit = {}) {
        val d = DataOutputStream(out.buffered(1 shl 16))
        d.write(MAGIC); d.writeInt(header.size); d.write(header)
        val buf = ByteArray(CHUNK)
        var index = 0
        var bytes = 0L
        while (true) {
            var n = 0
            while (n < CHUNK) { val r = input.read(buf, n, CHUNK - n); if (r < 0) break; n += r }
            if (n == 0) break
            val rec = seal(buf, n, secret, id, index++)
            d.writeInt(rec.size); d.write(rec)
            bytes += n
            progress(bytes)
            if (n < CHUNK) break
        }
        d.writeInt(0)
        d.flush()
    }

    /** Reads the records after the header into [out]; false when the stream is broken or forged. */
    fun read(inp: DataInputStream, out: OutputStream, secret: String, id: String, size: Long = -1,
             progress: (Long) -> Unit = {}): Boolean {
        var index = 0
        var bytes = 0L
        while (true) {
            val n = inp.readInt()
            if (n == 0) return size < 0 || bytes == size
            if (n < 28 || n > CHUNK + 64) return false
            val rec = ByteArray(n); inp.readFully(rec)
            val plain = open(rec, secret, id, index++) ?: return false
            bytes += plain.size
            if (size >= 0 && bytes > size) return false
            out.write(plain)
            progress(bytes)
        }
    }
}

/** Receiving and sending files and links on Android. */
object FileShare {
    private const val CHANNEL = "earhop-shared"
    private const val PROGRESS_CHANNEL = "earhop-file-progress"
    private const val PROGRESS_ID = 47475
    const val SHOW_TRANSFERS = "com.earhop.logger.SHOW_TRANSFERS"

    private fun channel(ctx: Context) {
        if (Build.VERSION.SDK_INT >= 26) {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(CHANNEL) == null)
                nm.createNotificationChannel(NotificationChannel(CHANNEL, "Files and links from your devices", NotificationManager.IMPORTANCE_DEFAULT))
        }
    }

    private fun notify(ctx: Context, title: String, text: String, open: Intent) {
        channel(ctx)
        val pi = PendingIntent.getActivity(ctx, (System.currentTimeMillis() and 0xFFFF).toInt(), open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        @Suppress("DEPRECATION")
        val b = if (Build.VERSION.SDK_INT >= 26) android.app.Notification.Builder(ctx, CHANNEL) else android.app.Notification.Builder(ctx)
        val n = b.setSmallIcon(R.drawable.ic_tile_clip).setContentTitle(title).setContentText(text)
            .setContentIntent(pi).setAutoCancel(true).build()
        try { ctx.getSystemService(NotificationManager::class.java).notify((System.currentTimeMillis() and 0x7FFFFFF).toInt(), n) } catch (e: Exception) { }
    }

    /** A link from another device: a notification, one tap opens it (Android does not let EarHop open it by itself). */
    fun showLink(ctx: Context, from: String, url: String) {
        val u = Uri.parse(url)
        if (u.scheme?.lowercase() !in setOf("http", "https")) return
        notify(ctx, "Link from ${ClipSync.pretty(from)}", url, Intent(Intent.ACTION_VIEW, u))
        EhLog.w("link: a link from $from is waiting in the notification")
    }

    private val timers = Executors.newSingleThreadScheduledExecutor()
    private val workers = Executors.newCachedThreadPool()
    private val staging = Executors.newSingleThreadExecutor()
    private val queue = FileQueue { seconds, run -> timers.schedule({ run() }, seconds, TimeUnit.SECONDS) }
    private val receipts = ConcurrentHashMap<String, FileReceipt>()
    private val inbox = FileInbox()
    private val saveLock = Any()
    private val sink = object : OutputStream() {
        override fun write(value: Int) = Unit
        override fun write(value: ByteArray, offset: Int, length: Int) = Unit
    }

    fun deliveries() = queue.snapshot()
    fun clearHistory() = queue.clearHistory()
    fun retry(ctx: Context, id: String) {
        queue.retry(id)
        watchProgress(ctx.applicationContext)
    }
    fun cancel(id: String) = queue.cancel(id)
    fun acknowledge(id: String, peer: String) { receipts[id]?.confirm(peer) }

    internal fun clipboardDir(ctx: Context) = File(ctx.cacheDir, "clipboard-files")

    fun receive(ctx: Context, item: ClipItem, inp: DataInputStream, secret: String): String? {
        val meta = try { org.json.JSONObject(String(item.data, Charsets.UTF_8)) } catch (e: Exception) { return null }
        val name = FileStream.safeName(meta.optString("name", "file"))
        val size = meta.optLong("size", -1)
        if (size < 0) return null
        val key = "in:${item.dev}:${item.id}"
        when (inbox.begin(key)) {
            FileInbox.Admission.BUSY -> return null
            FileInbox.Admission.COMPLETED -> {
                if (FileStream.read(inp, sink, secret, item.id, size)) ClipSync.confirmFile(ctx, item)
                return null
            }
            FileInbox.Admission.NEW -> Unit
        }
        var committed = false
        try {
            val row = FileDelivery(key, name, item.dev, size, incoming = true, state = FileState.RECEIVING)
            queue.add(row)
            watchProgress(ctx)
            val progress = progressEveryHalfSecond { bytes -> queue.update(row.id, bytes = bytes) }
            val write = { out: OutputStream -> FileStream.read(inp, out, secret, item.id, size, progress) }
            val saved = try {
                if (item.kind == "clip-file") stageClipboardCopy(ctx, item, name, write)
                else save(ctx, item, name, write)
            } catch (e: Exception) { null }
            if (saved == null) {
                EhLog.w("file: incoming stream incomplete or could not be saved")
                queue.update(row.id, FileState.FAILED)
                return null
            }
            committed = true
            queue.update(row.id, FileState.RECEIVED, size.takeIf { it >= 0 })
            ClipSync.confirmFile(ctx, item)
            EhLog.w(if (item.kind == "clip-file") "file: incoming stream on clipboard" else "file: incoming stream saved")
            return saved
        } finally {
            inbox.finish(key, committed)
        }
    }

    private fun stageClipboardCopy(ctx: Context, item: ClipItem, name: String, write: (OutputStream) -> Boolean): String? {
        val dir = File(clipboardDir(ctx), UUID.randomUUID().toString())
        if (!dir.mkdirs()) return null
        var published = false
        try {
            if (!File(dir, name).outputStream().use(write)) return null
            val uri = Uri.Builder().scheme("content").authority("${ctx.packageName}.clip")
                .appendPath(dir.name).appendPath(name).build()
            published = ClipSync.publishFileCopy(ctx, uri, "${item.dev}:${item.after}")
            return if (published) name else null
        } finally {
            if (!published) dir.deleteRecursively()
        }
    }

    private fun save(ctx: Context, item: ClipItem, name: String, write: (OutputStream) -> Boolean): String? {
        if (Build.VERSION.SDK_INT >= 29) {
            val cr = ctx.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.RELATIVE_PATH, "Download/EarHop")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = cr.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: return null
            var committed = false
            try {
                if (cr.openOutputStream(uri)?.use(write) != true) return null
                committed = cr.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null) > 0
                if (!committed) return null
            } finally {
                if (!committed) runCatching { cr.delete(uri, null, null) }
            }
            val saved = runCatching {
                cr.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else name
                }
            }.getOrNull() ?: name
            runCatching {
                notify(ctx, "$saved from ${ClipSync.pretty(item.dev)}", "Saved in Downloads/EarHop",
                    Intent(Intent.ACTION_VIEW).setDataAndType(uri, cr.getType(uri) ?: "*/*").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
            }
            return saved
        }

        val downloads = ctx.getExternalFilesDir(android.os.Environment.DIRECTORY_DOWNLOADS) ?: return null
        val dir = File(downloads, "EarHop").apply { mkdirs() }
        val part = File.createTempFile(".earhop-", ".part", dir)
        try {
            if (!part.outputStream().use(write)) return null
            return synchronized(saveLock) {
                var dest = File(dir, name)
                var n = 2
                while (dest.exists()) {
                    dest = File(dir, name.substringBeforeLast('.') + " ${n++}" + (if ('.' in name) "." + name.substringAfterLast('.') else ""))
                }
                if (part.renameTo(dest)) dest.name else null
            }
        } finally {
            part.delete()
        }
    }

    private var progressTask: java.util.concurrent.ScheduledFuture<*>? = null

    @Synchronized private fun watchProgress(ctx: Context) {
        if (progressTask != null) return
        progressTask = timers.scheduleWithFixedDelay({ updateNotification(ctx) }, 0, 1, TimeUnit.SECONDS)
    }

    @Synchronized private fun updateNotification(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java)
        val pending = queue.snapshot().filter {
            it.state.canCancel || it.state == FileState.RECEIVING
        }
        if (pending.isEmpty()) {
            nm.cancel(PROGRESS_ID)
            progressTask?.cancel(false)
            progressTask = null
            return
        }
        val current = pending.firstOrNull { it.state.showsProgress } ?: pending.first()
        val pct = current.percent
        val open = Intent(ctx, MainActivity::class.java).setAction(SHOW_TRANSFERS)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val tap = PendingIntent.getActivity(ctx, PROGRESS_ID, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        runCatching {
            nm.createNotificationChannel(NotificationChannel(PROGRESS_CHANNEL, "File transfer progress", NotificationManager.IMPORTANCE_LOW))
            val notification = android.app.Notification.Builder(ctx, PROGRESS_CHANNEL)
                .setSmallIcon(R.drawable.ic_tile_clip).setContentTitle(current.name)
                .setContentText("${current.state.label} · ${pending.size} pending")
                .setContentIntent(tap).setProgress(100, pct ?: 0, pct == null || current.state == FileState.WAITING)
                .setOngoing(true).setOnlyAlertOnce(true).build()
            nm.notify(PROGRESS_ID, notification)
        }
    }

    private var stagingDir: File? = null

    /** Reads the shared URIs before the originating activity ends and releases its grants. */
    fun enqueue(ctx: Context, uris: List<Uri>, targets: List<String>, clipboard: Boolean = false,
                prepared: (Int) -> Unit, finished: (Int) -> Unit) {
        enqueueSources(ctx, uris.map { uri -> ({ fileName(ctx, uri) }) to {
            require(uri.scheme == "content")
            ctx.contentResolver.openInputStream(uri) ?: throw java.io.IOException("Missing share stream")
        } }, targets, prepared, finished, if (clipboard) UUID.randomUUID().toString() else "")
    }

    internal fun fileName(ctx: Context, uri: Uri): String = runCatching {
        ctx.contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
    }.getOrNull() ?: "file"

    fun enqueueClipboard(ctx: Context, asset: android.content.res.AssetFileDescriptor, name: String?, targets: List<String>,
                         batch: String, canSend: () -> Boolean) {
        enqueueSources(ctx, listOf(({ name ?: "file" }) to {
            try {
                check(canSend())
                asset.createInputStream()
            } catch (e: Exception) {
                asset.close()
                throw e
            }
        }), targets, {}, {}, batch)
    }

    private fun enqueueSources(ctx: Context, sources: List<Pair<() -> String, () -> java.io.InputStream>>,
                               targets: List<String>, prepared: (Int) -> Unit, finished: (Int) -> Unit, batch: String) {
        staging.execute {
            val dir = stagingDir ?: File(ctx.cacheDir, "outgoing-files").also {
                it.deleteRecursively()
                it.mkdirs()
                stagingDir = it
            }
            var staged = 0
            for ((index, entry) in sources.withIndex()) {
                val (nameOf, open) = entry
                val name = FileStream.safeName(nameOf())
                var part: File? = null
                val source = try {
                    open().use { from ->
                        File.createTempFile("out-", ".part", dir).also { file ->
                            part = file
                            file.outputStream().use { from.copyTo(it) }
                        }
                    }
                } catch (e: Exception) {
                    part?.delete()
                    EhLog.w("file: could not stage shared source")
                    for (dev in targets) queue.add(FileDelivery(UUID.randomUUID().toString(), name, dev, -1, state = FileState.FAILED))
                    prepared(index + 1)
                    continue
                }
                staged++
                val remaining = java.util.concurrent.atomic.AtomicInteger(targets.size)
                for (dev in targets) {
                    val row = FileDelivery(UUID.randomUUID().toString(), name, dev, source.length(), canRetry = true)
                    queue.add(row, releaseSource = { if (remaining.decrementAndGet() == 0) source.delete() }) { attempt, control, progress, written, done ->
                        workers.execute {
                            val ok = send(ctx, source, row, attempt, control, progressEveryHalfSecond(progress), written, batch)
                            done(ok)
                            if (ok) ClipSync.recordSentFile(ctx, row)
                        }
                    }
                }
                watchProgress(ctx)
                prepared(index + 1)
            }
            finished(staged)
        }
    }

    private fun progressEveryHalfSecond(update: (Long) -> Unit): (Long) -> Unit {
        var last = 0L
        return { bytes ->
            val now = android.os.SystemClock.elapsedRealtime()
            if (now - last >= 500) { last = now; update(bytes) }
        }
    }

    private fun send(ctx: Context, source: File, row: FileDelivery, attempt: Int, control: FileAttemptCancellation,
                     progress: (Long) -> Unit, written: () -> Unit, batch: String): Boolean {
        val receipt = FileReceipt(row.peer)
        receipts[row.id] = receipt
        var confirmed = false
        try {
            val p = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)
            val secret = p.getString("secret", "") ?: ""
            val self = p.getString("name", "phone") ?: "phone"
            val hosts = EhState.wifiHostsOf(row.peer)
            if (hosts.isEmpty() || self == row.peer) return false
            val meta = org.json.JSONObject().put("name", row.name).put("size", row.size).toString()
            val kind = if (batch.isEmpty()) "file" else "clip-file"
            val header = ClipCodec.encode(ClipItem(row.id, self, kind, "application/octet-stream",
                System.currentTimeMillis(), meta.toByteArray(), row.peer, after = batch), secret) ?: return false
            Socket().use { socket ->
                control.onCancel {
                    runCatching { socket.close() }
                    receipt.confirmation.complete(false)
                }
                socket.connect(InetSocketAddress(hosts[attempt % hosts.size], ClipTcp.PORT), 5000)
                val lastWrite = AtomicLong(android.os.SystemClock.elapsedRealtime())
                val watchdog = timers.scheduleAtFixedRate({
                    if (android.os.SystemClock.elapsedRealtime() - lastWrite.get() >= 30_000) runCatching { socket.close() }
                }, 1, 1, TimeUnit.SECONDS)
                try {
                    val raw = socket.getOutputStream()
                    val out = object : OutputStream() {
                        override fun write(value: Int) { raw.write(value); wrote() }
                        override fun write(value: ByteArray, offset: Int, length: Int) {
                            var start = offset
                            val end = offset + length
                            while (start < end) {
                                val chunk = minOf(end - start, 65_536)
                                raw.write(value, start, chunk)
                                wrote()
                                start += chunk
                            }
                        }
                        private fun wrote() { lastWrite.set(android.os.SystemClock.elapsedRealtime()) }
                    }
                    source.inputStream().use { FileStream.write(out, header, it, secret, row.id, progress) }
                } finally { watchdog.cancel(false) }
            }
            written()
            confirmed = receipt.confirmation.get(15, TimeUnit.SECONDS)
        } catch (e: Exception) {
            confirmed = receipt.confirmation.getNow(false)
        } finally {
            receipts.remove(row.id, receipt)
            EhLog.w("file: outgoing attempt ${if (confirmed) "confirmed" else "unconfirmed"} (${row.size} bytes)")
        }
        return confirmed
    }
}
