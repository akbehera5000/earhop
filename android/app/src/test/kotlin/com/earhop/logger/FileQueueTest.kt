package com.earhop.logger

import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class FileQueueTest {
    @Test fun portalTargetsExpireAndRespectAvailability() {
        val seen = mapOf("tab" to 5000L, "mac" to 7000L)
        assertEquals(listOf("mac","tab"),portalPeers(seen,8000L) { true })
        assertEquals(listOf("tab"),portalPeers(seen,8000L) { it != "mac" })
        assertEquals(listOf("mac"),portalPeers(seen,17000L) { true })
        assertTrue(portalPeers(seen,19000L) { true }.isEmpty())
        assertTrue(portalPeers(seen,8000L) { false }.isEmpty())
    }

    @Test fun transferSpeedAndTimeRemaining() {
        val rate = TransferRate(0)
        assertEquals("Estimating…",rate.sample(0,80,0))
        assertTrue(rate.sample(2_000_000,126_000_000,1000).endsWith("MB/s · 1m 2s left"))
        assertTrue(rate.sample(3_000_000,20_000_000,2000).endsWith("10s left"))
        assertEquals("Finishing…",rate.sample(4,4,3000))
        assertTrue(TransferRate(0).sample(5000,6000,1000).endsWith("KB/s · 1s left"))
    }

    @Test fun portalShowsOnlyActiveEdgeSends() {
        val row = FileDelivery("id","sample","mac",80,state=FileState.SENDING,bytes=20)
        assertNull(row.portalPercent)
        val edge = row.copy(edgeRoute="edge:R:0.5")
        assertEquals(25,edge.portalPercent)
        assertNull(edge.copy(state=FileState.CANCELLED).portalPercent)
    }

    @Test fun portalShowsOnlyPartialIncomingFiles() {
        val row = FileDelivery("id","sample","mac",80,incoming=true,state=FileState.RECEIVING,bytes=20)
        assertEquals(25,row.portalPercent)
        assertNull(row.copy(bytes=80).portalPercent)
        assertNull(row.copy(clipboard=true).portalPercent)
        assertNull(row.copy(state=FileState.FAILED).portalPercent)
    }

    @Test fun completedFilesWithLocationsOpen() {
        val row = FileDelivery("id","photo.png","mac",123,location="content://example/photo")
        for (state in FileState.values())
            assertEquals(state == FileState.SENT || state == FileState.RECEIVED,row.copy(state=state).canOpen)
        assertFalse(row.copy(state=FileState.SENT,location=null).canOpen)
        assertFalse(row.copy(state=FileState.RECEIVED,clipboard=true).canOpen)
    }
    @Test fun fifoRetriesAndManualRetry() {
        val timers = mutableListOf<Pair<Long, () -> Unit>>()
        val queue = FileQueue { seconds, run -> timers.add(seconds to run) }
        val starts = mutableListOf<String>()
        val complete = mutableMapOf<String, (Boolean) -> Unit>()
        for (n in 1..10) {
            val row = FileDelivery("$n", "$n.txt", "mac", n.toLong())
            queue.add(row) { _, _, _, _, done -> starts.add(row.id); complete[row.id] = done }
        }
        queue.add(FileDelivery("other", "other.txt", "tab", 1)) { _, _, _, _, done -> starts.add("other"); done(true) }
        assertEquals(listOf("1", "other"), starts)
        for (delay in listOf(5L, 15L)) {
            complete.getValue("1")(false)
            assertEquals(FileState.RETRYING, queue.snapshot().first().state)
            val (seconds, retry) = timers.removeAt(0)
            assertEquals(delay, seconds)
            retry()
        }
        complete.getValue("1")(false)
        assertEquals(FileState.FAILED, queue.snapshot().first().state)
        assertEquals("2", starts.last())
        queue.retry("1")
        assertEquals(FileState.WAITING, queue.snapshot().first().state)
        complete.getValue("2")(true)
        assertEquals("1", starts.last())
        complete.getValue("1")(true)
        for (n in 3..10) {
            assertEquals("$n", starts.last())
            complete.getValue("$n")(true)
        }
        assertEquals(10, queue.snapshot().count { it.peer == "mac" && it.state == FileState.SENT })
    }

    @Test fun cancellationStopsActiveSendAndDiscardsQueuedRetries() {
        var resumeBackoff: (() -> Unit)? = null
        val queue = FileQueue { _, run -> resumeBackoff = run }
        var stopped = false
        var released = 0
        var nextStarted = 0
        var complete: ((Boolean) -> Unit)? = null
        queue.add(FileDelivery("active", "active.txt", "mac", 8), releaseSource = { released++ }) { _, control, progress, written, done ->
            control.onCancel { stopped = true }
            progress(3)
            written()
            complete = done
        }
        queue.add(FileDelivery("waiting", "waiting.txt", "mac", 1), releaseSource = { released++ }) { _, _, _, _, _ ->
            fail("Cancelled waiting file started")
        }
        queue.add(FileDelivery("backoff", "backoff.txt", "mac", 1), releaseSource = { released++ }) { _, _, _, _, done ->
            nextStarted++
            done(false)
        }
        assertEquals(FileState.CONFIRMING, queue.snapshot()[0].state)
        assertEquals(100, queue.snapshot()[0].percent)
        queue.cancel("waiting")
        queue.cancel("active")
        assertTrue(stopped)
        assertEquals(1, released)
        assertEquals(0, nextStarted)
        complete?.invoke(false)
        assertEquals(1, nextStarted)
        assertEquals(FileState.RETRYING, queue.snapshot().last().state)
        queue.cancel("backoff")
        resumeBackoff?.invoke()
        complete?.invoke(false)
        assertEquals(1, nextStarted)
        assertEquals(3, released)
        assertTrue(queue.snapshot().all { it.state == FileState.CANCELLED })
    }

    @Test fun clearingHistoryLeavesLiveQueueAndIgnoresLateCancelledCompletion() {
        var delayed = 0
        val queue = FileQueue { _, _ -> delayed++ }
        queue.add(FileDelivery("sent", "sent.txt", "mac", 1, state = FileState.SENT))
        queue.add(FileDelivery("received", "received.txt", "mac", 1, incoming = true, state = FileState.RECEIVED))
        queue.add(FileDelivery("failed", "failed.txt", "mac", 1, state = FileState.FAILED))
        queue.add(FileDelivery("receiving", "receiving.txt", "mac", 1, incoming = true, state = FileState.RECEIVING))
        var released = 0
        lateinit var cancelledAttempt: (Boolean) -> Unit
        lateinit var nextAttempt: (Boolean) -> Unit
        queue.add(FileDelivery("cancelled", "cancelled.txt", "mac", 1), releaseSource = { released++ }) { _, _, _, _, done ->
            cancelledAttempt = done
        }
        queue.add(FileDelivery("next", "next.txt", "mac", 1)) { _, _, _, _, done -> nextAttempt = done }
        queue.cancel("cancelled")

        queue.clearHistory()
        assertEquals(listOf("failed", "receiving", "next"), queue.snapshot().map { it.id })
        cancelledAttempt(true)
        assertEquals(1, released)
        assertEquals(0, delayed)
        assertEquals(FileState.SENDING, queue.snapshot().last().state)
        nextAttempt(true)
        assertEquals(FileState.SENT, queue.snapshot().last().state)
    }

    @Test fun restartKeepsReceivedUrisAndAllowsFailedSendingToBeDiscarded() {
        val first = FileQueue { _, _ -> }
        var journal = emptyList<FileDelivery>()
        first.restore(emptyList()) { journal = it }
        first.add(FileDelivery("in:mac:id", "report.txt", "mac", 4, incoming = true, state = FileState.RECEIVING))
        first.update("in:mac:id", FileState.RECEIVED, 4, location = "content://test/report")
        first.clearHistory()
        first.add(FileDelivery("out", "test.txt", "mac", 5, state = FileState.SENDING, staged = "out-temp.part"))
        first.add(FileDelivery("clip", "clipboard.txt", "mac", 5, clipboard = true))
        val second = FileQueue { _, _ -> }
        second.restore(journal) { journal = it }
        assertEquals("content://test/report", second.delivery("in:mac:id")?.location)
        assertEquals(FileState.FAILED, second.delivery("out")?.state)
        assertEquals(listOf("out"), second.snapshot().map { it.id })
        val inbox = FileInbox()
        inbox.restore(journal.filter { it.state == FileState.RECEIVED }.map { it.id })
        assertEquals(FileInbox.Admission.COMPLETED, inbox.begin("in:mac:id"))
        var released = false
        second.attach("out", { released = true }) { _, _, _, _, _ -> }
        second.discard("out")
        assertTrue(released)
        assertEquals(listOf("in:mac:id"), journal.map { it.id })
    }

    @Test fun incomingDuplicatesDoNotSaveAgain() {
        val inbox = FileInbox()
        assertEquals(FileInbox.Admission.NEW, inbox.begin("mac:one"))
        assertEquals(FileInbox.Admission.BUSY, inbox.begin("mac:one"))
        inbox.finish("mac:one", false)
        assertEquals(FileInbox.Admission.NEW, inbox.begin("mac:one"))
        inbox.finish("mac:one", true)
        assertEquals(FileInbox.Admission.COMPLETED, inbox.begin("mac:one"))
        assertEquals(FileInbox.Admission.NEW, inbox.begin("tab:one"))
    }

    @Test fun receiptRequiresCorrectPeer() {
        val receipt = FileReceipt("mac")
        receipt.confirm("tab")
        assertFalse(receipt.confirmation.isDone)
        receipt.confirm("mac")
        receipt.confirm("mac")
        assertTrue(receipt.confirmation.getNow(false))
    }

    @Test fun encryptedFileStreamsOverLoopback() {
        val contents = (0..9).map { n -> ByteArray(if (n == 9) FileStream.CHUNK + 7 else n * 179) { (it + n).toByte() } }
        val executor = Executors.newSingleThreadExecutor()
        try {
            ServerSocket(0, 10, InetAddress.getLoopbackAddress()).use { listener ->
                listener.soTimeout = 5000
                val receiver = executor.submit {
                    for ((n, expected) in (contents + listOf(contents[0])).withIndex()) {
                        listener.accept().use { socket ->
                            socket.soTimeout = 5000
                            val input = DataInputStream(socket.getInputStream())
                            assertEquals(FileStream.MAGIC_INT, input.readInt())
                            val header = ByteArray(input.readInt())
                            input.readFully(header)
                            val item = ClipCodec.decode(header, "test-secret")!!
                            val output = ByteArrayOutputStream()
                            val received = FileStream.read(input, output, "test-secret", item.id, item.data.decodeToString().toLong())
                            if (n == 10) assertFalse("early terminator rejected", received) else {
                                assertTrue(received)
                                assertArrayEquals(expected, output.toByteArray())
                            }
                        }
                    }
                }
                for ((n, content) in (contents + listOf(contents[0])).withIndex()) {
                    val expectedSize = if (n == 10) 1 else content.size
                    val item = ClipItem("id-$n", "mac", "file", "application/octet-stream", 0, "$expectedSize".toByteArray(), "phone")
                    Socket(InetAddress.getLoopbackAddress(), listener.localPort).use {
                        FileStream.write(it.getOutputStream(), ClipCodec.encode(item, "test-secret")!!,
                            content.inputStream(), "test-secret", item.id)
                    }
                }
                receiver.get(10, TimeUnit.SECONDS)
            }
        } finally {
            executor.shutdownNow()
        }
    }
}
