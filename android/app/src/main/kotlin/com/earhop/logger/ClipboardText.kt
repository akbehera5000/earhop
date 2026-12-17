package com.earhop.logger

/** Explicitly selected history clips use a FIFO per destination instead of the latest clipboard slot. */
internal class ManualTextQueue {
    private class Entry(val text: TextDelivery, var peers: Set<String>)
    private val entries = LinkedHashMap<String, Entry>()

    @Synchronized fun add(text: TextDelivery, peers: Set<String>): Boolean {
        if (entries.size >= 64 || entries.values.sumOf { it.text.frame.size } + text.frame.size > 8 * 1024 * 1024) return false
        entries[text.id] = Entry(text, peers)
        return true
    }

    @Synchronized fun active(reachable: Set<String>, now: Long): Map<String, TextDelivery> {
        entries.values.removeIf { now - it.text.created >= ClipCodec.MAX_AGE_MS ||
            it.peers.isNotEmpty() && it.peers.none(it.text::needs) }
        val next = LinkedHashMap<String, TextDelivery>()
        for (entry in entries.values) {
            if (entry.peers.isEmpty()) entry.peers = reachable
            for (peer in entry.peers.intersect(reachable)) {
                if (entry.text.needs(peer)) next.putIfAbsent(peer, entry.text)
            }
        }
        return next
    }

    @Synchronized fun find(id: String) = entries[id]?.text

    @Synchronized fun clear() = entries.clear()
}

/** Recognizes actual repeats separately from older copies that must never be reported as applied. */
internal class TextInbox {
    enum class Decision { APPLY, REPEAT, STALE }
    private val applied = LinkedHashMap<Pair<String, String>, Long>()
    private val latestFrom = HashMap<String, Pair<Long, Long>>()
    private var lastWrite = Long.MIN_VALUE
    private var lastLocalId = ""
    var lastIncomingId = ""
        private set

    fun localCopy(stamp: Long, id: String = "") {
        lastWrite = stamp
        lastLocalId = id
    }

    fun check(item: ClipItem, offset: Long?, now: Long, observeLocal: () -> Unit = {}): Decision {
        applied.entries.removeIf { now - it.value >= ClipCodec.MAX_AGE_MS }
        latestFrom.entries.removeIf { now - it.value.second >= ClipCodec.MAX_AGE_MS }
        if ((item.dev to item.id) in applied) return Decision.REPEAT
        if (latestFrom[item.dev]?.let { item.ts <= it.first } == true) return Decision.STALE
        // A denied clipboard read can trigger the tablet copy watcher. Never read for a duplicate.
        observeLocal()
        val followsLocal = lastLocalId.isNotEmpty() && item.after == lastLocalId
        return if (followsLocal || (localTime(item, offset, now) >= lastWrite)) Decision.APPLY else Decision.STALE
    }

    fun didApply(item: ClipItem, offset: Long?, now: Long) {
        if (applied.size >= 512) applied.remove(applied.keys.first())
        applied[item.dev to item.id] = now
        latestFrom[item.dev] = item.ts to now
        lastWrite = maxOf(lastWrite, localTime(item, offset, now))
        lastLocalId = item.id
        lastIncomingId = item.id
    }

    // BLE advertisements report whole seconds, so the estimate can otherwise place a copy in the future.
    private fun localTime(item: ClipItem, offset: Long?, now: Long) = minOf(now, item.ts - (offset ?: 0))
}
