package com.earhop.logger

import android.content.ClipData
import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import java.util.concurrent.ConcurrentHashMap
import java.util.function.Consumer

internal fun portalPeers(offers: Map<String,Long>, now: Long, eligible: (String) -> Boolean) =
    offers.filter { (dev, seen) -> now - seen in 0L until 12000L && eligible(dev) }.keys.sorted()

object EdgeSharing {
    private val offers = ConcurrentHashMap<String,Long>()
    private val probes = ConcurrentHashMap<String,Long>()
    private val main = Handler(Looper.getMainLooper())

    private fun enabled(ctx: Context) = EhState.running &&
        ctx.getSharedPreferences("earhop",0).getBoolean("edgeSharing",false) && Settings.canDrawOverlays(ctx)

    fun refresh(ctx: Context) {
        val on = enabled(ctx)
        if (!on) { offers.clear(); probes.clear() }
        EdgePortal.enable(ctx,on)
    }

    private fun eligible(ctx: Context, dev: String) = enabled(ctx) && ClipSync.enabled(ctx) &&
        ctx.getSharedPreferences("earhop",0).getBoolean("clipReceive",true) && !ClipSync.paused(ctx) &&
        dev !in ClipSync.excluded(ctx) && EhState.wifiHostsOf(dev).isNotEmpty()

    fun heard(ctx: Context, dev: String) {
        val now = SystemClock.elapsedRealtime()
        if (now - (probes[dev] ?: -4000L) < 4000 || !eligible(ctx,dev)) return
        probes[dev] = now
        ClipSync.sendControl(ctx,"edge-offer",byteArrayOf(1),dev,true)
    }

    @JvmStatic fun peers(ctx: Context): List<String> =
        portalPeers(offers, SystemClock.elapsedRealtime()) { eligible(ctx,it) }

    fun control(ctx: Context, item: ClipItem) {
        if (!DeviceNames.valid(item.dev) || !eligible(ctx,item.dev)) return
        if (item.kind == "edge-offer" || item.kind == "edge-ready") {
            offers[item.dev] = SystemClock.elapsedRealtime()
            if (item.kind == "edge-offer") ClipSync.sendControl(ctx,"edge-ready",byteArrayOf(1),item.dev,true)
        } else if (item.dev in peers(ctx) && item.data.size <= 65600) {
            val data = item.data.decodeToString()
            val text = data.substringAfter('\n',"")
            if (text.isNotEmpty() && text.toByteArray().size <= 65536)
                arrive(ctx,item.dev,data.substringBefore('\n'),text,null)
        }
    }

    fun endProgress(key: String) { main.post { EdgePortal.endProgress(key) } }

    fun arrive(ctx: Context, dev: String, route: String, name: String, uri: Uri?, key: String? = null, percent: Int? = null, stats: String? = null, outgoing: Boolean = false): Boolean {
        val parts = route.split(':')
        if (parts.size != 3 || parts[0] != "edge" || parts[1] !in setOf("R","L") || !enabled(ctx)) return false
        val y = parts[2].toFloatOrNull()?.takeIf { it in 0f..1f } ?: return false
        if (ctx.getSystemService(android.app.KeyguardManager::class.java).isKeyguardLocked) {
            if (key != null) endProgress(key)
            return false
        }
        val mime = uri?.let { runCatching { ctx.contentResolver.getType(it) }.getOrNull() } ?: "text/plain"
        main.post { EdgePortal.receive(uri,name,mime,(parts[1]=="R") != outgoing,y,ClipSync.pretty(dev),key,percent,stats,outgoing) }
        return true
    }

    @JvmStatic fun hasFiles(data: ClipData) = (0 until data.itemCount).any { data.getItemAt(it).uri?.scheme == "content" }

    @JvmStatic fun send(ctx: Context, data: ClipData, dev: String, side: String, height: Float, done: Consumer<Boolean>) {
        require(dev in peers(ctx))
        val route = "edge:" + (if (side == "Right edge") "R" else "L") + ":" + height
        val uris = (0 until data.itemCount).mapNotNull { data.getItemAt(it).uri?.takeIf { u -> u.scheme == "content" } }
        if (uris.isNotEmpty()) {
            FileShare.enqueue(ctx.applicationContext,uris,listOf(dev),edgeRoute=route,prepared={},finished={ done.accept(it == uris.size) })
        } else {
            val text = (0 until data.itemCount).mapNotNull {
                val item = data.getItemAt(it)
                item.text?.toString() ?: item.uri?.takeIf { u -> u.scheme in setOf("https","http") }?.toString()
            }.joinToString("\n")
            require(text.toByteArray().size in 1..65536)
            ClipSync.sendControl(ctx,"edge-text","$route\n$text".toByteArray(),dev,true)
            done.accept(true)
        }
    }
}
