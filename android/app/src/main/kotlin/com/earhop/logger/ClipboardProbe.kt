package com.earhop.logger

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.util.UUID

/** Sends an encrypted round trip without reading or writing the system clipboard. */
object ClipboardProbe {
    private val handler by lazy { Handler(Looper.getMainLooper()) }
    private val tokenPattern = Regex("[0-9a-fA-F-]{16,36}")
    private val links = setOf("Bluetooth", "Wi-Fi")
    private var active: Probe? = null
    private var lastStartedAt: Long? = null
    @Volatile private var result = "Ready to test"

    internal class Probe(val token: String, val quiet: Boolean) {
        val contacted = HashSet<String>()

        /** A valid pong names the same nonce, the original route, and a peer we contacted. */
        fun route(from: String, payload: String, via: String): String? {
            if (from !in contacted || via !in links) return null
            val (returnedToken, outgoing) = payload.split('|', limit = 2).let {
                if (it.size != 2) return null
                it
            }
            if (returnedToken != token || outgoing !in links) return null
            return if (outgoing == via) via else "$outgoing out, $via back"
        }
    }

    fun status(): String = result

    @Synchronized fun start(ctx: Context, quiet: Boolean = false): String {
        if (!EhState.running) return show("Start EarHop to test", quiet)
        if (!ClipSync.enabled(ctx) || ClipSync.paused(ctx)) return show("Enable clipboard sync to test", quiet)
        val now = SystemClock.elapsedRealtime()
        if (quiet && (active != null || lastStartedAt?.let { now - it < 30_000 } == true)) return result
        if (active?.quiet == false) return result
        val probe = Probe(UUID.randomUUID().toString().replace("-", ""), quiet)
        active = probe
        lastStartedAt = now
        show("Checking Mac connection…", quiet)
        val app = ctx.applicationContext
        handler.post { send(app, probe) }
        for (delay in listOf(3_000L, 7_000L, 11_000L)) handler.postDelayed({ send(app, probe) }, delay)
        handler.postDelayed({ timeout(probe) }, 15_000)
        return result
    }

    @Synchronized private fun send(ctx: Context, probe: Probe) {
        if (active !== probe || !EhState.running || !ClipSync.enabled(ctx) || ClipSync.paused(ctx)) return
        val now = System.currentTimeMillis()
        val candidates = (EhState.peers.keys + EhState.bleDevices.keys - ClipSync.excluded(ctx))
            .filter { DeviceNames.valid(it) && DeviceBook.kind(ctx, it) == DeviceKind.MAC }
            .filter { EhState.bleDevices[it]?.second?.let { at -> now - at < 60_000 } == true || EhState.wifiHostsOf(it).isNotEmpty() }
        for (peer in candidates) {
            probe.contacted.add(peer)
            ClipSync.sendControl(ctx, "clip-ping", probe.token.toByteArray(Charsets.US_ASCII), peer)
        }
    }

    @Synchronized private fun timeout(probe: Probe) {
        if (active !== probe) return
        active = null
        show(if (probe.contacted.isEmpty()) "No Mac in reach" else "No test reply from Mac", probe.quiet)
    }

    /** The caller checks the authenticated frame and freshness before passing it here. */
    @Synchronized fun receive(ctx: Context, item: ClipItem, via: String) {
        val self = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE).getString("name", "phone")
        if (item.to != self || item.dev == self || !DeviceNames.valid(item.dev) || via !in links || item.data.size > 46) return
        val payload = item.data.toString(Charsets.US_ASCII)
        when (item.kind) {
            "clip-ping" -> if (tokenPattern.matches(payload)) {
                ClipSync.sendControl(ctx, "clip-pong", "$payload|$via".toByteArray(Charsets.US_ASCII), item.dev)
            }
            "clip-pong" -> {
                val probe = active ?: return
                val route = probe.route(item.dev, payload, via) ?: return
                active = null
                result = "${DeviceBook.pretty(item.dev)} replied via $route"
            }
        }
    }

    private fun show(message: String, quiet: Boolean): String {
        if (!quiet) result = message
        return result
    }
}
