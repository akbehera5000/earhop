package com.earhop.logger

import android.annotation.SuppressLint
import android.bluetooth.BluetoothA2dp
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.content.Context

/**
 * Moves media between the earbuds and this device's speaker while the earbuds stay connected, by changing Android's
 * active audio device: none sends media to the speaker, the earbuds send it back. These are hidden calls, tried in
 * order (the adapter's, then the A2DP profile's), with root as a last resort when it is switched on. The result is
 * checked by reading the active device back. Every outcome is logged, so a phone that refuses shows up clearly.
 */
class SpeakerRoute(private val ctx: Context, private val adapter: BluetoothAdapter?, private val a2dp: () -> BluetoothA2dp?) {

    @SuppressLint("MissingPermission")
    private fun find(filter: String): BluetoothDevice? =
        adapter?.bondedDevices?.firstOrNull { it.name?.contains(filter, ignoreCase = true) == true }

    /** The A2DP device media plays on now, or null for the speaker; failure to read gives "unknown". */
    private fun active(): Any? = try {
        BluetoothA2dp::class.java.getMethod("getActiveDevice").invoke(a2dp())
    } catch (e: Exception) { "unknown" }

    fun toSpeaker(filter: String, valid: () -> Boolean = { true }): Boolean = route(null, filter, valid)
    fun toEarbuds(filter: String, valid: () -> Boolean = { true }): Boolean {
        val dev = find(filter) ?: return false
        return route(dev, filter, valid)
    }

    @Volatile private var adapterBlocked = false

    private fun route(dev: BluetoothDevice?, filter: String, valid: () -> Boolean): Boolean {
        val what = if (dev == null) "speaker" else "earbuds"
        val tries = listOf<Pair<String, () -> Any?>>(
            "adapter" to {
                if (dev == null) BluetoothAdapter::class.java.getMethod("removeActiveDevice", Int::class.javaPrimitiveType).invoke(adapter, 0)
                else BluetoothAdapter::class.java.getMethod("setActiveDevice", BluetoothDevice::class.java, Int::class.javaPrimitiveType).invoke(adapter, dev, 0)
            },
            "a2dp" to { BluetoothA2dp::class.java.getMethod("setActiveDevice", BluetoothDevice::class.java).invoke(a2dp(), dev) },
        )
        for ((name, call) in tries) {
            if (!valid()) return false
            if (name == "adapter" && adapterBlocked) continue
            val r = try { call() } catch (e: Exception) {
                val cause = e.cause ?: e
                if (name == "adapter" && (cause is SecurityException || cause is NoSuchMethodException)) adapterBlocked = true
                EhLog.w("speaker: $name route to $what blocked (${cause.javaClass.simpleName}: ${cause.message})")
                continue
            }
            if ((r != false && confirm(dev, filter, valid)) ||
                musicOutput(filter) == (if (dev == null) MediaOutput.SPEAKER else MediaOutput.EARBUDS)) { EhLog.w("speaker: media on the $what ($name returned $r)"); return true }
            EhLog.w("speaker: $name route to $what returned $r but did not take effect")
        }
        if (!valid()) return false
        val p = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)
        if (p.getBoolean("rootGranted", false) && p.getBoolean("useRoot", false)) {
            val target = dev ?: find(filter)
            if (target != null && RootShell.bluetooth(ctx, if (dev == null) "activeNone" else "activeSet", target.address) && confirm(dev, filter, valid)) {
                EhLog.w("speaker: media on the $what (root)"); return true
            }
        }
        EhLog.w("speaker: could not move media to the $what on this device")
        return false
    }

    private val media = android.media.AudioAttributes.Builder().setUsage(android.media.AudioAttributes.USAGE_MEDIA).build()

    /** A paired device only counts as the media output when both the stream and the active address agree. */
    @SuppressLint("MissingPermission")
    fun musicOutput(filter: String): MediaOutput {
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            val routes = runCatching { am.getAudioDevicesForAttributes(media) }.getOrNull()
            if (!routes.isNullOrEmpty()) {
                val route = routes.singleOrNull() ?: return MediaOutput.OTHER
                return when (route.type) {
                    android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> MediaOutput.SPEAKER
                    android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> {
                        val address = find(filter)?.address
                        if (address == null || route.address.isEmpty()) MediaOutput.UNKNOWN
                        else if (route.address.equals(address, ignoreCase = true)) MediaOutput.EARBUDS
                        else MediaOutput.OTHER
                    }
                    else -> MediaOutput.OTHER
                }
            }
        }
        val mask = runCatching {
            android.media.AudioManager::class.java.getMethod("getDevicesForStream", Int::class.javaPrimitiveType)
                .invoke(am, android.media.AudioManager.STREAM_MUSIC) as Int
        }.getOrNull() ?: return MediaOutput.UNKNOWN
        val audioDevices = mask and 0x40000000.inv()
        if (audioDevices == 0x2) return MediaOutput.SPEAKER
        if (audioDevices == 0) return MediaOutput.UNKNOWN
        if (audioDevices and 0x380 == 0) return MediaOutput.OTHER
        val device = active()
        return when (device) {
            is BluetoothDevice -> if (device.address == find(filter)?.address) MediaOutput.EARBUDS else MediaOutput.OTHER
            else -> MediaOutput.UNKNOWN
        }
    }

    private fun confirm(dev: BluetoothDevice?, filter: String, valid: () -> Boolean): Boolean {
        val want = if (dev == null) MediaOutput.SPEAKER else MediaOutput.EARBUDS
        repeat(15) {
            if (musicOutput(filter) == want) return true
            if (!valid()) return false
            Thread.sleep(100)
        }
        EhLog.w("speaker: music output could not be verified")
        return false
    }
}
