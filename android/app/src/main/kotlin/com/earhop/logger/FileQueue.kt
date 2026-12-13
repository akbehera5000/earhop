package com.earhop.logger

import java.util.concurrent.CompletableFuture

enum class FileState(val label: String) {
    WAITING("Waiting"), SENDING("Sending"), RETRYING("Retrying"), FAILED("Failed"), SENT("Sent"),
    RECEIVING("Receiving"), RECEIVED("Received"), CONFIRMING("Awaiting confirmation"), CANCELLED("Cancelled");

    val canCancel get() = this == WAITING || this == SENDING || this == CONFIRMING || this == RETRYING
    val showsProgress get() = this == SENDING || this == RECEIVING || this == CONFIRMING
    val inHistory get() = this == SENT || this == RECEIVED || this == CANCELLED
}

data class FileDelivery(
    val id: String, val name: String, val peer: String, val size: Long, val incoming: Boolean = false,
    val state: FileState = FileState.WAITING, val bytes: Long = 0, val canRetry: Boolean = false,
    val location: String? = null, val staged: String? = null, val clipboard: Boolean = false, val hidden: Boolean = false, val edgeRoute: String? = null
) {
    val canOpen get() = location != null && !clipboard && (state == FileState.RECEIVED || state == FileState.SENT)
    val portalPercent: Int? get() = if (!clipboard && bytes > 0 && bytes < size &&
        (if (incoming) state == FileState.RECEIVING else state == FileState.SENDING && edgeRoute != null)) percent else null
    val percent: Int? get() = when {
        state == FileState.CONFIRMING -> 100
        size > 0 -> (100.0 * bytes / size).toInt().coerceIn(0, 100)
        else -> null
    }
}

internal class TransferRate(private var time: Long) {
    private var bytes = 0L
    private var rate = 0.0

    fun sample(total: Long, size: Long, now: Long): String {
        if (now > time && total > bytes) {
            val recent = (total - bytes) * 1000.0 / (now - time)
            rate = if (rate == 0.0) recent else 0.7 * rate + 0.3 * recent
            bytes = total
            time = now
        }
        if (total >= size) return "Finishing…"
        if (rate <= 0) return "Estimating…"
        val speed = when {
            rate >= 1_000_000 -> "%.1f MB/s".format(rate / 1_000_000)
            rate >= 1000 -> "%.0f KB/s".format(rate / 1000)
            else -> "%.0f B/s".format(rate)
        }
        val seconds = kotlin.math.ceil((size - total) / rate).toLong()
        val eta = when {
            seconds >= 86400 -> "1d+"
            seconds >= 3600 -> "${seconds/3600}h ${seconds/60%60}m"
            seconds >= 60 -> "${seconds/60}m ${seconds%60}s"
            else -> "${seconds}s"
        }
        return "$speed · $eta left"
    }
}

internal typealias FileAttempt = (Int, FileAttemptCancellation, (Long) -> Unit, () -> Unit, (Boolean) -> Unit) -> Unit

internal class FileAttemptCancellation {
    private var cancelled = false
    private var stop: (() -> Unit)? = null

    @Synchronized fun onCancel(stop: () -> Unit) {
        if (cancelled) stop() else this.stop = stop
    }

    @Synchronized fun cancel() {
        cancelled = true
        stop?.invoke()
        stop = null
    }
}

internal class FileQueue(private val delay: (Long, () -> Unit) -> Unit) {
    private val rows = LinkedHashMap<String, FileDelivery>()
    private val attempts = HashMap<String, FileAttempt>()
    private val active = HashMap<String, String>()
    private val running = HashMap<String, FileAttemptCancellation>()
    private val cleanup = HashMap<String, () -> Unit>()

    private var save: ((List<FileDelivery>) -> Unit)? = null

    @Synchronized fun restore(saved: List<FileDelivery>, save: (List<FileDelivery>) -> Unit) {
        saved.forEach { row ->
            rows[row.id] = if (row.state.canCancel || row.state == FileState.RECEIVING)
                row.copy(state = FileState.FAILED) else row
        }
        this.save = save
    }

    private fun persist() { save?.invoke(rows.values.filterNot { it.clipboard }) }

    @Synchronized fun snapshot() = rows.values.filterNot { it.hidden }

    @Synchronized fun delivery(id: String) = rows[id]

    @Synchronized fun attach(id: String, releaseSource: (() -> Unit)?, attempt: FileAttempt) {
        attempts[id] = attempt
        if (releaseSource != null) cleanup[id] = releaseSource
    }

    @Synchronized fun clearHistory() {
        rows.values.removeAll { it.state.inHistory && (it.state != FileState.RECEIVED || it.clipboard) }
        rows.replaceAll { _, row -> if (row.state == FileState.RECEIVED) row.copy(hidden = true) else row }
        persist()
    }

    @Synchronized fun add(row: FileDelivery, releaseSource: (() -> Unit)? = null, attempt: FileAttempt? = null) {
        rows[row.id] = row
        if (!row.clipboard) persist()
        if (attempt != null) {
            attach(row.id, releaseSource, attempt)
            pump(row.peer)
        }
    }

    @Synchronized fun update(id: String, state: FileState? = null, bytes: Long? = null, location: String? = null, name: String? = null) {
        val row = rows[id] ?: return
        rows[id] = row.copy(state = state ?: row.state, bytes = bytes ?: row.bytes, location = location ?: row.location, name = name ?: row.name)
        if (!row.clipboard && state != null) persist()
    }

    @Synchronized fun retry(id: String) {
        val row = rows[id] ?: return
        if (row.state != FileState.FAILED || id !in attempts) return
        update(id, FileState.WAITING, 0)
        pump(row.peer)
    }

    @Synchronized fun discard(id: String) {
        val row = rows[id] ?: return
        if (row.incoming || row.state != FileState.FAILED) return
        rows.remove(id)
        attempts.remove(id)
        if (!row.clipboard) persist()
        cleanup.remove(id)?.invoke()
    }

    @Synchronized fun cancel(id: String) {
        val row = rows[id] ?: return
        if (row.incoming || !row.state.canCancel) return
        update(id, FileState.CANCELLED)
        attempts.remove(id)
        val control = running[id]
        if (control != null) control.cancel()
        else {
            cleanup.remove(id)?.invoke()
            if (active[row.peer] == id) release(row.peer)
        }
    }

    private fun pump(peer: String) {
        if (peer in active) return
        val row = rows.values.firstOrNull { it.peer == peer && it.state == FileState.WAITING } ?: return
        active[peer] = row.id
        run(row, 0)
    }

    private fun release(peer: String) {
        active.remove(peer)
        pump(peer)
    }

    @Synchronized private fun run(row: FileDelivery, number: Int) {
        val attempt = attempts[row.id] ?: return
        val control = FileAttemptCancellation()
        running[row.id] = control
        update(row.id, FileState.SENDING, 0)
        attempt(number, control, { bytes -> updateSending(row.id, control, bytes) },
            { updateSending(row.id, control, row.size, FileState.CONFIRMING) },
            { ok -> finish(row, number, control, ok) })
    }

    @Synchronized private fun updateSending(id: String, control: FileAttemptCancellation, bytes: Long, state: FileState? = null) {
        if (running[id] === control && rows[id]?.state == FileState.SENDING) update(id, state, bytes)
    }

    @Synchronized private fun finish(row: FileDelivery, number: Int, control: FileAttemptCancellation, ok: Boolean) {
        if (running[row.id] !== control) return
        running.remove(row.id)
        if (row.id !in attempts) {
            if (ok) update(row.id, FileState.SENT, row.size)
            cleanup.remove(row.id)?.invoke()
            release(row.peer)
            return
        }
        if (!ok && number < 2) {
            update(row.id, FileState.RETRYING)
            delay(if (number == 0) 5 else 15) { run(row, number + 1) }
            return
        }
        update(row.id, if (ok) FileState.SENT else FileState.FAILED, row.size.takeIf { ok && it >= 0 })
        if (ok) {
            attempts.remove(row.id)
            cleanup.remove(row.id)?.invoke()
        }
        release(row.peer)
    }

}

internal class FileReceipt(private val peer: String) {
    val confirmation = CompletableFuture<Boolean>()

    fun confirm(from: String) {
        if (from == peer) confirmation.complete(true)
    }
}

internal class FileInbox {
    enum class Admission { NEW, BUSY, COMPLETED }
    private val receiving = HashSet<String>()
    private val completed = HashSet<String>()

    @Synchronized fun restore(ids: List<String>) { completed.addAll(ids) }

    @Synchronized fun begin(key: String): Admission = when {
        key in completed -> Admission.COMPLETED
        receiving.add(key) -> Admission.NEW
        else -> Admission.BUSY
    }

    @Synchronized fun finish(key: String, saved: Boolean) {
        receiving.remove(key)
        if (saved) completed.add(key)
    }
}
