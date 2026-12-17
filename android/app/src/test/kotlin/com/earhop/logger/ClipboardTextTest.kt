package com.earhop.logger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ClipboardTextTest {
    @Test fun manualTextKeepsFifoIndependentlyForEachPeer() {
        val queue = ManualTextQueue()
        val one = TextDelivery("first", byteArrayOf(1), 100)
        val two = TextDelivery("next", byteArrayOf(2), 200)
        val peers = setOf("mac", "tablet")
        assertTrue(queue.add(one, peers))
        assertTrue(queue.add(two, peers))
        assertEquals(mapOf("mac" to one), queue.active(setOf("mac"), 300))
        assertEquals(setOf("mac"), one.due(setOf("mac"), 300))
        one.ack("mac")
        assertEquals(mapOf("mac" to two, "tablet" to one), queue.active(peers, 400))
        assertTrue(queue.active(peers, ClipCodec.MAX_AGE_MS + 200).isEmpty())
    }

    @Test fun mediaCopyUsesSharedOrderingAndNeedsAnAppliedReceipt() {
        val inbox = TextInbox()
        val image = ClipItem("image", "mac", "image", "image/png", 40, byteArrayOf(1))
        val receipts = Receipts()
        receipts.track(image.id, emptySet(), 40, ClipCodec.MAX_AGE_MS)
        assertEquals("Waiting for a device", receipts.words(image.id, 41, { it }, clipboard = true))
        receipts.expect(image.id, setOf("phone", "tab"))
        assertEquals(TextInbox.Decision.APPLY, inbox.check(image, offset = 0, now = 50))
        assertEquals(TextInbox.Decision.APPLY, inbox.check(image, offset = 0, now = 51))
        inbox.didApply(image, offset = 0, now = 51)
        assertEquals(TextInbox.Decision.REPEAT, inbox.check(image, offset = 0, now = 52))
        inbox.localCopy(60, "new-text")
        val file = image.copy(id = "file", kind = "clip-file", ts = 50)
        assertEquals(TextInbox.Decision.STALE, inbox.check(file, offset = 0, now = 70))
        receipts.stale(image.id, "tab")
        assertTrue(receipts.ack(image.id, "phone"))
        assertEquals("Ready to paste on phone ✓; newer clipboard on tab",
            receipts.words(image.id, 70, { it }, clipboard = true))
    }

    @Test fun staleRetryCannotOverwriteNewerCopyAndOnlyAppliedTextIsConfirmed() {
        val inbox = TextInbox()
        fun clip(id: String, stamp: Long, after: String = "") =
            ClipItem(id, "mac", "text", "text/plain", stamp, byteArrayOf(1), after = after)
        val applied = clip("first", 30)
        inbox.didApply(applied, offset = 0, now = 35)
        assertEquals(TextInbox.Decision.REPEAT, inbox.check(applied, offset = 0, now = 110) {
            error("A receipt retry must not trigger a clipboard read")
        })
        assertEquals(TextInbox.Decision.STALE, inbox.check(clip("old", 99), offset = 0, now = 110) {
            inbox.localCopy(100, "new-local")
        })
        val reply = clip("reply", 80, "new-local")
        assertEquals(TextInbox.Decision.APPLY, inbox.check(reply, offset = 0, now = 111))
        inbox.didApply(reply, offset = 0, now = 111)
        assertEquals(TextInbox.Decision.STALE, inbox.check(clip("delayed", 70), offset = 0, now = 112))
        assertEquals("new-local", ClipCodec.decode(ClipCodec.encode(reply, "secret")!!, "secret")?.after)

        val receipts = Receipts()
        receipts.track("copy", setOf("mac"), 100)
        assertEquals("Waiting for mac", receipts.keyboardStatus("copy", 101) { it })
        receipts.stale("copy", "mac")
        assertFalse(receipts.keyboardStatus("copy", 102) { it }.contains("Sent"))
        assertTrue(receipts.ack("copy", "mac"))
        assertEquals("Sent to mac", receipts.keyboardStatus("copy", 103) { it })
    }
}
