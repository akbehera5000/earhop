package com.earhop.logger

import android.content.Context
import android.content.SharedPreferences
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.SystemClock
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.PI
import kotlin.math.sin

/** A short local sound on the confirmed AirPods audio route, with a temporary media volume change. */
internal class AirPodsLocator(context: Context) {
    private val audio = context.getSystemService(AudioManager::class.java)
    private val prefs = context.getSharedPreferences("earhop", Context.MODE_PRIVATE)
    @Volatile private var stopped = false
    private var restorePending = false

    fun stop() { stopped = true }

    fun start(report: (String, Boolean) -> Unit) {
        if (!active.compareAndSet(false, true)) { report("A locator sound is already running.", true); return }
        Thread({
            val result = try {
                play(report)
            } catch (e: Exception) {
                EhLog.w("AirPods locator: playback unavailable (${e.javaClass.simpleName})")
                "Couldn’t play a sound on the AirPods."
            } finally {
                active.set(false)
            }
            report(if (restorePending) "$result Media volume restore is pending." else result, true)
        }, "earhop-airpods-locator").start()
    }

    @android.annotation.TargetApi(28)
    private fun play(report: (String, Boolean) -> Unit): String {
        if (Build.VERSION.SDK_INT < 28) return "Connected sound requires Android 9 or later."
        val client = EhState.aacpClient
        val route = client?.locatorRoute ?: return "Connect the AirPods and take both out of your ears."
        fun safe() = !stopped && !EhState.call && audio.mode == AudioManager.MODE_NORMAL &&
            EhState.aacpClient === client && client.locatorRoute == route
        if (EhState.call || audio.mode != AudioManager.MODE_NORMAL) {
            return "End the call or voice session before playing a sound."
        }
        if (!safe()) return "Stopped before playing."
        val target = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).firstOrNull {
            it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP && it.address.equals(route.first, ignoreCase = true)
        } ?: return "The AirPods stereo output is unavailable."

        val rate = 48000
        val samples = ShortArray(rate / 50)
        val silence = ShortArray(samples.size)
        val buffer = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (buffer <= 0) return "Couldn’t prepare the AirPods sound."
        val track = AudioTrack.Builder()
            .setAudioAttributes(attributes)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(rate).setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
            .setBufferSizeInBytes(buffer).setTransferMode(AudioTrack.MODE_STREAM).build()
        val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
            .setAudioAttributes(attributes)
            .setOnAudioFocusChangeListener { if (it < 0) stop() }
            .build()
        var focused = false
        var restoreVolume = false
        try {
            if (!safe()) return "Stopped before playing."
            focused = audio.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
            if (!focused) return "Wait for other audio to finish and try again."
            track.setVolume(0f)
            track.play()
            val deadline = SystemClock.elapsedRealtime() + 1000
            while (safe() && track.routedDevice?.id != target.id && SystemClock.elapsedRealtime() < deadline) {
                if (track.write(silence, 0, silence.size, AudioTrack.WRITE_NON_BLOCKING) < 0) break
                Thread.sleep(10)
            }
            if (!safe()) return "Stopped before playing."
            if (track.routedDevice?.id != target.id || outputAddress(audio, track) != target.address) {
                return "Select your AirPods as the phone’s media output and try again."
            }
            if (!restoreMediaVolume(prefs, audio, outputAddress(audio, track))) {
                return "Reconnect your AirPods to restore the previous volume first."
            }
            val originalVolume = audio.getStreamVolume(AudioManager.STREAM_MUSIC)
            val maxVolume = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            // Older Android cannot verify the affected route after the track disconnects.
            if (Build.VERSION.SDK_INT >= 33 && originalVolume < maxVolume && !audio.isVolumeFixed) {
                if (!prefs.edit().putString(volumeRouteKey, target.address).putInt(volumeIndexKey, originalVolume).commit()) {
                    return "Couldn’t save the current media volume."
                }
                restoreVolume = true
                if (!safe() || outputAddress(audio, track) != target.address) return "Stopped before playing."
                audio.setStreamVolume(AudioManager.STREAM_MUSIC, maxVolume, 0)
            }
            track.setVolume(0.50f)
            EhLog.w("AirPods locator: confirmed stereo route, playing test sound")
            report("Playing on your AirPods. Stops after 12 seconds.", false)
            val endsAt = SystemClock.elapsedRealtime() + 12_000
            for (chunk in 0 until 600) {
                val envelope = minOf(1f, chunk % 25 / 3f, (17 - chunk % 25).coerceAtLeast(0) / 4f)
                val frequency = if (chunk / 25 % 2 == 0) 1400 else 1900
                for (i in samples.indices) {
                    samples[i] = (sin(2 * PI * frequency * i / rate) * Short.MAX_VALUE * envelope).toInt().toShort()
                }
                var offset = 0
                while (offset < samples.size) {
                    if (stopped) return "Sound stopped."
                    if (!safe() || track.routedDevice?.id != target.id) {
                        return "Stopped because wear status, connection, or the audio route changed."
                    }
                    if (SystemClock.elapsedRealtime() >= endsAt) return "Sound finished."
                    val written = track.write(samples, offset, samples.size - offset, AudioTrack.WRITE_NON_BLOCKING)
                    if (written < 0) return "The AirPods sound was interrupted."
                    if (written == 0) Thread.sleep(10)
                    offset += written
                }
            }
            return "Sound finished."
        } finally {
            runCatching { track.setVolume(0f) }
            val verifiedOutput = runCatching { outputAddress(audio, track) }.getOrNull()
            try {
                restorePending = restoreVolume && !restoreMediaVolume(prefs, audio, verifiedOutput)
                if (restorePending) {
                    EhLog.w("AirPods locator: volume restore pending for the AirPods output")
                }
            } finally {
                runCatching { track.pause(); track.flush() }
                try { track.release() } finally { if (focused) audio.abandonAudioFocusRequest(focus) }
            }
        }
    }

    companion object {
        private val active = AtomicBoolean()
        val isActive get() = active.get()
        private const val volumeRouteKey = "airPodsLocatorVolumeRoute"
        private const val volumeIndexKey = "airPodsLocatorVolumeIndex"
        private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()

        @android.annotation.TargetApi(28)
        private fun outputAddress(audio: AudioManager, track: AudioTrack? = null): String? {
            val output = if (Build.VERSION.SDK_INT >= 33) audio.getAudioDevicesForAttributes(attributes).singleOrNull()
                else track?.routedDevice
            return output?.takeIf { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP }?.address
        }

        fun recoverVolume(prefs: SharedPreferences, audio: AudioManager) {
            if (Build.VERSION.SDK_INT < 33 || isActive || !prefs.contains(volumeRouteKey)) return
            restoreMediaVolume(prefs, audio, null, deferred = true)
        }

        @Synchronized
        private fun restoreMediaVolume(prefs: SharedPreferences, audio: AudioManager, address: String?, deferred: Boolean = false): Boolean {
            val route = prefs.getString(volumeRouteKey, null) ?: return true
            if (deferred && isActive) return false
            val verifiedAddress = if (Build.VERSION.SDK_INT >= 33) {
                runCatching { outputAddress(audio) }.getOrNull()
            } else address
            if (verifiedAddress == null || !route.equals(verifiedAddress, ignoreCase = true)) return false
            val original = prefs.getInt(volumeIndexKey, -1)
            val stream = AudioManager.STREAM_MUSIC
            return runCatching {
                val current = audio.getStreamVolume(stream)
                if (original >= 0 && current != original && (!deferred || current == audio.getStreamMaxVolume(stream))) {
                    audio.setStreamVolume(stream, original, 0)
                    check(audio.getStreamVolume(stream) == original) { "Android did not restore the media volume" }
                    EhLog.w("AirPods locator: restored media volume to $original")
                }
                prefs.edit().remove(volumeRouteKey).remove(volumeIndexKey).commit()
            }.getOrDefault(false)
        }
    }
}
