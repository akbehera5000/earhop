package com.earhop.logger

import com.earhop.logger.SpeakerPolicy.Action
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SpeakerPolicyTest {
    private var now = 1_000_000L
    private val policy = SpeakerPolicy()

    @Test fun recoverWornPlaybackOnInitialSpeakerAndRespectLaterManualChange() {
        fun recover(at: Long, output: MediaOutput) = policy.update(now + at, true, true,
            EarReading("both", "airpods-direct", "high"), output, false, recoverPlayback = true)
        assertNull(recover(0, MediaOutput.SPEAKER))
        assertEquals(Action.TO_EARBUDS, recover(1000, MediaOutput.SPEAKER))
        policy.routed(Action.TO_EARBUDS, true)
        assertNull(recover(2000, MediaOutput.EARBUDS))
        assertNull(recover(4500, MediaOutput.SPEAKER))
    }

    private fun tick(wear: String, output: MediaOutput = MediaOutput.EARBUDS, call: Boolean = false): Action? {
        now += 250
        return policy.update(now, true, true, EarReading(wear, "test", "high"), output, call)
    }

    @Test fun settledRemovalMovesEvenWithoutANewPlayEdgeAndReinsertionReturns() {
        repeat(4) { assertNull(tick("none")) }
        assertEquals(Action.TO_SPEAKER, tick("none"))
        policy.routed(Action.TO_SPEAKER, true)
        assertTrue(policy.onSpeaker)
        repeat(4) { assertNull(tick("one", MediaOutput.SPEAKER)) }
        assertEquals(Action.TO_EARBUDS, tick("one", MediaOutput.SPEAKER))
        policy.routed(Action.TO_EARBUDS, true)
        assertFalse(policy.onSpeaker)
    }

    @Test fun callExternalOutputAndUnknownDoNotTriggerRouting() {
        repeat(6) { assertNull(tick("none", call = true)) }
        repeat(6) { assertNull(tick("none", MediaOutput.OTHER)) }
        repeat(6) { assertNull(tick("none", MediaOutput.UNKNOWN)) }
    }

    @Test fun failedRouteRetriesOnceAndAnAbortedAttemptDoesNotUseTheRetry() {
        repeat(4) { assertNull(tick("none")) }
        assertEquals(Action.TO_SPEAKER, tick("none"))
        policy.cancelled(Action.TO_SPEAKER)
        repeat(7) { assertNull(tick("none")) }
        assertEquals(Action.TO_SPEAKER, tick("none"))
        assertFalse(policy.routed(Action.TO_SPEAKER, false))
        assertNull(tick("unknown"))
        repeat(6) { assertNull(tick("none")) }
        assertEquals(Action.TO_SPEAKER, tick("none"))
        assertTrue(policy.routed(Action.TO_SPEAKER, false))
        repeat(12) { assertNull(tick("none")) }
        assertFalse(policy.onSpeaker)
    }
}
