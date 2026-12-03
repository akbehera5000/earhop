package com.earhop.logger

import android.media.AudioAttributes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.assertFalse
import org.junit.Test

class AutoGateTest {
    @Test fun voiceCommunicationModeNeedsACallNotification() {
        val communication = android.media.AudioManager.MODE_IN_COMMUNICATION
        assertFalse(AppRules.isCall(communication, false))
        assertTrue(AppRules.isCall(communication, true))
        assertFalse(AppRules.isCall(android.media.AudioManager.MODE_NORMAL, true))
        assertTrue(AppRules.isCall(android.media.AudioManager.MODE_IN_CALL, false))
        assertTrue(AppRules.isCall(android.media.AudioManager.MODE_RINGTONE, false))
    }

    private val quiet = AutoGate.Rules(quietEnabled = true, quietStartMin = 22 * 60, quietEndMin = 7 * 60)

    @Test fun handoffWaitsForMediaEvidence() {
        assertTrue(AppRules.onlyTransientAudio(listOf(AudioAttributes.USAGE_NOTIFICATION, AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)))
        assertFalse(AppRules.onlyTransientAudio(listOf(AudioAttributes.USAGE_MEDIA, AudioAttributes.USAGE_NOTIFICATION)))
        assertFalse(AppRules.onlyTransientAudio(emptyList()))
        assertFalse(AppRules.onlyTransientAudio(listOf(AudioAttributes.USAGE_UNKNOWN)))
        assertTrue(AppRules.fixedMediaCounts(true, 250, true))
        assertFalse(AppRules.fixedMediaCounts(false, 1749, false))
        assertTrue(AppRules.fixedMediaCounts(false, 1750, false))
        assertFalse(AppRules.fixedMediaCounts(false, 3999, true))
        assertTrue(AppRules.fixedMediaCounts(false, 4000, true))
    }

    @Test fun quietWrapsMidnight() {
        assertEquals("quiet hours", AutoGate.reason(quiet, 23 * 60 + 30, null, false))
        assertEquals("quiet hours", AutoGate.reason(quiet, 3 * 60, null, false))
        assertNull(AutoGate.reason(quiet, 12 * 60, null, false))
        assertNull(AutoGate.reason(quiet, 7 * 60, null, false))
    }

    @Test fun quietSameDayWindow() {
        val r = AutoGate.Rules(quietEnabled = true, quietStartMin = 13 * 60, quietEndMin = 14 * 60)
        assertEquals("quiet hours", AutoGate.reason(r, 13 * 60 + 10, null, false))
        assertNull(AutoGate.reason(r, 14 * 60, null, false))
    }

    @Test fun wifiRules() {
        val r = AutoGate.Rules(wifiOnly = true, wifiNames = setOf("Home"))
        assertNull(AutoGate.reason(r, 0, "Home", false))
        assertNull(AutoGate.reason(r, 0, null, false)) // unknown name never blocks
        assertEquals("not on a listed Wi-Fi (Cafe)", AutoGate.reason(r, 0, "Cafe", false))
        assertNull(AutoGate.reason(AutoGate.Rules(wifiOnly = true), 0, "Cafe", false)) // empty list never blocks
    }

    @Test fun dnd() {
        val r = AutoGate.Rules(respectDnd = true)
        assertEquals("Do Not Disturb is on", AutoGate.reason(r, 0, null, true))
        assertNull(AutoGate.reason(r, 0, null, false))
        assertNull(AutoGate.reason(AutoGate.Rules(), 0, null, true))
    }

    @Test fun appsThatNeverSwitch() {
        val ig = setOf("com.instagram.android")
        assertFalse(AppRules.fromIgnored(null, "com.instagram.android", emptySet()))
        assertTrue(AppRules.fromIgnored(setOf("com.instagram.android"), null, ig))
        assertFalse(AppRules.fromIgnored(setOf("com.instagram.android", "com.spotify.music"), null, ig))
        // No media session: the app on screen decides; unknown counts as playing.
        assertTrue(AppRules.fromIgnored(emptySet(), "com.instagram.android", ig))
        assertFalse(AppRules.fromIgnored(emptySet(), "com.spotify.music", ig))
        assertFalse(AppRules.fromIgnored(null, null, ig))
    }
}
