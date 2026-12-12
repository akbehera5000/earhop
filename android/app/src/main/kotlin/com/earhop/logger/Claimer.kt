package com.earhop.logger

import android.annotation.SuppressLint
import android.bluetooth.BluetoothA2dp
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.media.AudioManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.SystemClock

/**
 * EXPERIMENTAL claim and release. BluetoothA2dp.connect/disconnect are hidden APIs, so they are
 * called by reflection and may be blocked by some Android builds. Every result is logged so the
 * milestone 2 test shows what the real devices allow.
 */
class Claimer(
    private val ctx: android.content.Context, private val adapter: BluetoothAdapter?, private val a2dp: () -> BluetoothA2dp?,
    private val headset: () -> android.bluetooth.BluetoothHeadset? = { null },
) {

    @SuppressLint("MissingPermission")
    private fun find(filter: String): BluetoothDevice? =
        adapter?.bondedDevices?.firstOrNull { it.name?.contains(filter, ignoreCase = true) == true }

    /** Returns true or false when the call ran, null when the phone blocked it (hidden API refused). */
    private fun call(method: String, filter: String): Boolean? {
        val dev = find(filter)
        if (dev == null) { EhLog.w("claim: no paired device matching '$filter'"); return false }
        val proxy = a2dp()
        if (proxy == null) { EhLog.w("claim: A2DP proxy not ready"); return false }
        return try {
            val m = BluetoothA2dp::class.java.getMethod(method, BluetoothDevice::class.java)
            val ok = m.invoke(proxy, dev) as? Boolean ?: false
            EhLog.w("claim: $method returned $ok")
            ok
        } catch (e: Exception) {
            EhLog.w("claim: $method blocked (${e.javaClass.simpleName}: ${e.cause?.message ?: e.message})")
            null
        }
    }

    /**
     * Normal call only, exactly as before. Root is used only when the user switched it on and the
     * normal call was blocked outright, never when it merely returned false.
     */
    private fun withRoot(method: String, filter: String): Boolean? {
        val prefs = ctx.getSharedPreferences("earhop", android.content.Context.MODE_PRIVATE)
        val useRoot = prefs.getBoolean("rootGranted", false) && prefs.getBoolean("useRoot", false)
        if (useRoot && prefs.getBoolean("rootFirst", false)) {
            val dev = find(filter)
            if (dev != null && RootShell.bluetooth(ctx, method, dev.address)) return true
        }
        val r = call(method, filter)
        if (r != null) return r
        if (!useRoot) return null
        val dev = find(filter) ?: return false
        EhLog.w("claim: trying $method as root")
        return RootShell.bluetooth(ctx, method, dev.address)
    }

    private var activeBlocked = false

    /**
     * Both pairs connected: Android plays on the one connected last, which can be the pair in its case. Makes the pair
     * EarHop uses the active one (hidden BluetoothA2dp.setActiveDevice). Returns true when it changed it. If the phone
     * refuses the hidden call it is logged once and not tried again.
     */
    @SuppressLint("MissingPermission")
    fun makeActive(filter: String): Boolean {
        if (activeBlocked) return false
        val proxy = a2dp() ?: return false
        val dev = proxy.connectedDevices.firstOrNull { it.name?.contains(filter, ignoreCase = true) == true } ?: return false
        return try {
            val current = BluetoothA2dp::class.java.getMethod("getActiveDevice").invoke(proxy) as? BluetoothDevice
            if (current == null || current.address == dev.address) return false
            val ok = BluetoothA2dp::class.java.getMethod("setActiveDevice", BluetoothDevice::class.java).invoke(proxy, dev) as? Boolean ?: false
            EhLog.w("earbuds: sound moved to the pair in use (both pairs connected): $ok")
            ok
        } catch (e: Exception) {
            activeBlocked = true
            EhLog.w("earbuds: cannot choose the playing pair on this device (${e.javaClass.simpleName}: ${e.cause?.message ?: e.message})")
            false
        }
    }

    @SuppressLint("MissingPermission")
    fun mediaConnectionState(filter: String): Int? {
        val device = find(filter) ?: return null
        return runCatching { a2dp()?.getConnectionState(device) }.getOrNull()
    }

    @SuppressLint("MissingPermission")
    @android.annotation.TargetApi(28)
    fun verifyMediaRoute(filter: String, playbackDelayMs: Long, cancelled: () -> Boolean): Boolean {
        val target = a2dp()?.connectedDevices?.firstOrNull { it.name?.contains(filter, ignoreCase = true) == true }
            ?: return false
        val rate = 48_000
        val audio = ctx.getSystemService(AudioManager::class.java)
        val silence = ShortArray(1920)
        val buffer = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        if (buffer <= 0) return false
        val track = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(rate)
                .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(buffer).build()
        try {
            track.play()
            val deadline = SystemClock.elapsedRealtime() + 1700 + playbackDelayMs
            val hold = MediaRouteHold()
            while (!cancelled() && SystemClock.elapsedRealtime() < deadline) {
                if (track.write(silence, 0, silence.size, AudioTrack.WRITE_NON_BLOCKING) < 0) break
                val route = track.routedDevice
                val ready = audio.mode == AudioManager.MODE_NORMAL &&
                    route?.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP &&
                    route.address.equals(target.address, ignoreCase = true)
                if (hold.update(ready, SystemClock.elapsedRealtime(), 600 + playbackDelayMs)) return true
                Thread.sleep(if (playbackDelayMs > 0) 10 else 20)
            }
            return false
        } finally {
            runCatching { track.pause(); track.flush() }
            track.release()
        }
    }

    @SuppressLint("MissingPermission")
    fun callRouteMatches(filter: String): Boolean {
        val target = find(filter) ?: return false
        val audio = ctx.getSystemService(AudioManager::class.java)
        return runCatching {
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                val route = audio.communicationDevice
                route?.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO && route.address.equals(target.address, ignoreCase = true)
            } else {
                @Suppress("DEPRECATION")
                val sco = audio.isBluetoothScoOn
                sco && headset()?.connectedDevices?.singleOrNull()?.address == target.address
            }
        }.getOrDefault(false)
    }

    @SuppressLint("MissingPermission")
    fun isActiveMediaDevice(filter: String): Boolean {
        val proxy = a2dp() ?: return false
        return runCatching {
            val device = BluetoothA2dp::class.java.getMethod("getActiveDevice").invoke(proxy) as? BluetoothDevice
            device?.name?.contains(filter, ignoreCase = true) == true
        }.getOrDefault(false)
    }

    @SuppressLint("MissingPermission")
    fun requestCallLink(filter: String) {
        val proxy = headset() ?: return
        val device = find(filter) ?: return
        runCatching {
            if (proxy.getConnectionState(device) != android.bluetooth.BluetoothProfile.STATE_DISCONNECTED) return
            val connect = android.bluetooth.BluetoothHeadset::class.java.getMethod("connect", BluetoothDevice::class.java)
            EhLog.w("claim: call link connect returned ${connect.invoke(proxy, device)}")
        }.onFailure {
            val cause = it.cause ?: it
            EhLog.w("claim: call link request unavailable (${cause.javaClass.simpleName})")
        }
    }

    /** true or false when the call ran, null when the phone blocked it and root is not in use. */
    fun take(filter: String): Boolean? = withRoot("connect", filter)
    fun release(filter: String): Boolean? {
        val r = withRoot("disconnect", filter)
        dropCallLink(filter)
        return r
    }

    /**
     * Also drops the call link (HFP). With only the music link dropped, Galaxy Buds stayed tied to this device by the
     * call link and reconnected the music within 2 s, so the Mac or tablet could not take them. Best effort: some
     * Android builds refuse the hidden call, which is logged and otherwise ignored.
     */
    @SuppressLint("MissingPermission")
    private fun dropCallLink(filter: String) {
        val hs = headset() ?: return
        val dev = find(filter) ?: return
        try {
            if (hs.getConnectionState(dev) != android.bluetooth.BluetoothProfile.STATE_CONNECTED) return
            val m = android.bluetooth.BluetoothHeadset::class.java.getMethod("disconnect", BluetoothDevice::class.java)
            EhLog.w("claim: call link disconnect returned ${m.invoke(hs, dev)}")
        } catch (e: Exception) {
            EhLog.w("claim: call link disconnect blocked (${e.javaClass.simpleName}: ${e.cause?.message ?: e.message})")
        }
    }
}
