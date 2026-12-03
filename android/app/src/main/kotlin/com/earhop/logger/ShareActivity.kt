package com.earhop.logger

import android.app.Activity
import android.app.Dialog
import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.Canvas
import android.graphics.ColorFilter
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.Shader
import android.graphics.Typeface
import android.graphics.drawable.ClipDrawable
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.Icon
import android.graphics.drawable.LayerDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import java.text.NumberFormat

/**
 * Share, EarHop. Files and photos go to the chosen devices over Wi-Fi (any size); a web link opens on the chosen
 * device; other text goes to the clipboards. A direct share target ("Send to Mac") picks the device; otherwise EarHop
 * asks which device.
 */
class ShareActivity : Activity() {
    private val night get() = earHopNight()
    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
    private lateinit var dim: android.widget.FrameLayout
    private var staging = false
    private var preparationDialog: Dialog? = null
    private lateinit var sheet: android.widget.LinearLayout

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        @Suppress("DEPRECATION") overridePendingTransition(0, 0)
        if (!EhState.running) { toast("Start EarHop first"); finish(); return }
        val self = getSharedPreferences("earhop", MODE_PRIVATE).getString("name", "phone") ?: "phone"
        val devices = (EhState.peers.keys + NameBook.all).distinct().filter { it != self }.sorted()
        val chosen = intent.getStringExtra(Intent.EXTRA_SHORTCUT_ID)?.removePrefix("send:")?.takeIf { it in devices }
        if (chosen != null) { go(listOf(chosen)); return }
        val now = System.currentTimeMillis()
        fun online(d: String) = EhState.peers[d]?.let { now - it.seenAt < 60_000 } == true
        val shown = devices.filter { online(it) || it in EhState.peers.keys }
        if (shown.none(::online)) { toast("No other device in reach"); finish(); return }
        showSheet(shown, ::online)
    }

    /** A bottom sheet: what is being sent, a round tile per device (and all), springy presses, tap outside to cancel. */
    private fun showSheet(devs: List<String>, online: (String) -> Boolean) {
        val bg = if (night) 0xFF1C1C1F.toInt() else 0xFFF7F7FA.toInt()
        val glass = Glass(this, night, 0)
        val fg = glass.text
        val sub = glass.sub
        val tile = if (night) 0xFF2C2C30.toInt() else 0xFFE6E6EC.toInt()
        dim = android.widget.FrameLayout(this).apply { setBackgroundColor(0x99000000.toInt()); alpha = 0f; setOnClickListener { close() } }
        sheet = android.widget.LinearLayout(this).apply {
            orientation = android.widget.LinearLayout.VERTICAL
            setPadding(dp(22), dp(10), dp(22), dp(26))
            background = android.graphics.drawable.GradientDrawable().apply {
                setColor(bg); cornerRadii = floatArrayOf(dp(30).toFloat(), dp(30).toFloat(), dp(30).toFloat(), dp(30).toFloat(), 0f, 0f, 0f, 0f)
            }
            isClickable = true
        }
        sheet.addView(android.view.View(this).apply {
            background = android.graphics.drawable.GradientDrawable().apply { setColor(0x40808080); cornerRadius = dp(3).toFloat() }
        }, android.widget.LinearLayout.LayoutParams(dp(40), dp(5)).apply { gravity = android.view.Gravity.CENTER_HORIZONTAL; bottomMargin = dp(16) })
        fun label(t: String, size: Float, c: Int, bold: Boolean = false) = android.widget.TextView(this).apply {
            text = t; textSize = size; setTextColor(c); if (bold) typeface = android.graphics.Typeface.create("sans-serif-medium", android.graphics.Typeface.BOLD)
        }
        sheet.addView(label(if (isLink()) "Open on" else "Send to", 22f, fg, true))
        sheet.addView(label(what(), 14f, sub).apply { maxLines = 2; setPadding(0, dp(4), 0, dp(18)) })

        val row = android.widget.LinearLayout(this).apply { orientation = android.widget.LinearLayout.HORIZONTAL }
        val scroller = android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(row) }
        val reach = devs.filter(online)
        fun addTile(name: String, icon: Int, on: Boolean, pick: () -> Unit) {
            val col = android.widget.LinearLayout(this).apply {
                orientation = android.widget.LinearLayout.VERTICAL; gravity = android.view.Gravity.CENTER_HORIZONTAL
                setPadding(dp(6), 0, dp(6), 0); alpha = if (on) 1f else 0.4f
            }
            val circle = android.widget.ImageView(this).apply {
                setImageResource(icon); setColorFilter(fg); scaleType = android.widget.ImageView.ScaleType.CENTER_INSIDE
                setPadding(dp(20), dp(20), dp(20), dp(20))
                // Online on the outline (green), the glow of the touch on top.
                background = android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x55FFFFFF),
                    android.graphics.drawable.GradientDrawable().apply {
                        shape = android.graphics.drawable.GradientDrawable.OVAL; setColor(tile)
                        if (on) setStroke(dp(2), 0xFF30D158.toInt())
                    }, null)
                contentDescription = "$name${if (on) "" else ", not in reach"}"
                isEnabled = on
                setOnClickListener { Motion.jelly(this); postDelayed({ pick() }, 160) }
            }
            Motion.springy(circle, 0.88f)
            col.addView(circle, android.widget.LinearLayout.LayoutParams(dp(72), dp(72)))
            col.addView(label(name, 13f, fg).apply { gravity = android.view.Gravity.CENTER; maxLines = 1; setPadding(0, dp(8), 0, 0) },
                android.widget.LinearLayout.LayoutParams(dp(84), android.view.ViewGroup.LayoutParams.WRAP_CONTENT))
            row.addView(col)
        }
        if (reach.size > 1) addTile("All devices", R.drawable.ic_dev_all, true) { go(reach) }
        for (d in devs) addTile(ClipSync.pretty(d), iconFor(d), online(d)) { go(listOf(d)) }
        sheet.addView(scroller)

        sheet.addView(android.widget.TextView(this).apply {
            text = "Cancel"; textSize = 16f; setTextColor(fg); gravity = android.view.Gravity.CENTER
            background = android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x40808080),
                android.graphics.drawable.GradientDrawable().apply { setColor(tile); cornerRadius = dp(26).toFloat() }, null)
            setOnClickListener { close() }
            Motion.springy(this)
        }, android.widget.LinearLayout.LayoutParams(android.view.ViewGroup.LayoutParams.MATCH_PARENT, dp(52)).apply { topMargin = dp(22) })

        // On a wide screen the sheet stays a comfortable width, centred.
        val w = minOf(resources.displayMetrics.widthPixels, dp(560))
        dim.addView(sheet, android.widget.FrameLayout.LayoutParams(w, android.view.ViewGroup.LayoutParams.WRAP_CONTENT,
            android.view.Gravity.BOTTOM or android.view.Gravity.CENTER_HORIZONTAL))
        setContentView(dim)
        @Suppress("DEPRECATION")
        dim.setOnApplyWindowInsetsListener { _, ins -> sheet.setPadding(dp(22), dp(10), dp(22), dp(26) + ins.systemWindowInsetBottom); ins }
        sheet.post {
            sheet.translationY = sheet.height.toFloat()
            dim.animate().alpha(1f).setDuration(180).start()
            sheet.animate().translationY(0f).setDuration(420).setInterpolator(android.view.animation.OvershootInterpolator(0.9f)).start()
        }
    }

    private fun iconFor(d: String) = when {
        d.contains("tab") || d.contains("pad") -> R.drawable.ic_dev_tablet
        d.contains("mac") || d.contains("pc") || d.contains("book") || d.contains("laptop") -> R.drawable.ic_dev_laptop
        else -> R.drawable.ic_dev_phone
    }

    @Suppress("DEPRECATION")
    private fun what(): String {
        if (isLink()) return text() ?: ""
        val uris = if (intent.action == Intent.ACTION_SEND_MULTIPLE) intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM) ?: arrayListOf()
            else listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
        if (uris.isEmpty()) return text()?.let { "Text: " + it.take(80) } ?: ""
        if (uris.size > 1) return "${uris.size} items, over Wi-Fi"
        val name = try {
            contentResolver.query(uris[0], arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
        } catch (e: Exception) { null }
        return (name ?: if (intent.type?.startsWith("image/") == true) "A photo" else "A file") + ", over Wi-Fi"
    }

    private fun dismissThen(next: () -> Unit) {
        sheet.animate().translationY(sheet.height.toFloat()).setDuration(220).start()
        dim.animate().alpha(0f).setDuration(220).withEndAction { next() }.start()
    }

    private fun close() { if (!staging) dismissThen { finish() } }

    @Deprecated("Back closes the sheet")
    override fun onBackPressed() { if (!staging) { if (::sheet.isInitialized) close() else finish() } }

    private fun text() = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
    private fun isLink(): Boolean = intent.action == Intent.ACTION_SEND && intent.type?.startsWith("text/") == true &&
        text()?.let { (it.startsWith("http://") || it.startsWith("https://")) && it.none { c -> c.isWhitespace() } } == true

    @Suppress("DEPRECATION")
    private fun go(devs: List<String>) {
        if (staging) return
        val app = applicationContext
        when {
            isLink() -> {
                val ok = devs.count { ClipSync.sendLink(app, text()!!, it) }
                toast(if (ok > 0) "Opening on ${devs.joinToString { ClipSync.pretty(it) }}" else "Not in reach")
            }
            intent.action == Intent.ACTION_SEND && intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM) == null && text() != null ->
                toast(ClipSync.sendClip(app, android.content.ClipData.newPlainText("Shared", text())))
            else -> {
                val uris = if (intent.action == Intent.ACTION_SEND_MULTIPLE) intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM) ?: arrayListOf()
                    else listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
                if (uris.isEmpty()) { toast("Nothing to send"); finish(); return }
                staging = true
                val updatePreparation = showPreparation(uris.size)
                FileShare.enqueue(app, uris, devs, prepared = { processed ->
                    runOnUiThread {
                        if (isFinishing || isDestroyed) return@runOnUiThread
                        updatePreparation(processed)
                    }
                }) { saved ->
                    runOnUiThread {
                        if (isFinishing || isDestroyed) return@runOnUiThread
                        toast(if (saved == uris.size) "Queued $saved ${if (saved == 1) "file" else "files"}"
                            else "Queued $saved of ${uris.size}. Check the Transfers tab.")
                        finish()
                    }
                }
                return
            }
        }
        finish()
    }

    private fun showPreparation(total: Int): (Int) -> Unit {
        val accent = if (night) 0xFFF6F6FA.toInt() else 0xFF242330.toInt()
        val glass = Glass(this, night, accent)
        val secondary = if (night) 0xFFE5E3EB.toInt() else 0xFF383743.toInt()
        fun capsule(color: Int) = GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(32).toFloat()
        }

        val percent = TextView(this).apply {
            textSize = 15f
            fontFeatureSettings = "tnum"
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            gravity = Gravity.END
            setTextColor(glass.text)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        val count = TextView(this).apply {
            textSize = 13f
            setTextColor(secondary)
        }
        val meter = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            isIndeterminate = false
            max = total
            val track = capsule(if (night) 0x3FFFFFFF else 0x30242330)
            val fill = capsule(accent)
            progressDrawable = LayerDrawable(arrayOf(track, ClipDrawable(fill, Gravity.START, ClipDrawable.HORIZONTAL))).apply {
                setId(0, android.R.id.background)
                setId(1, android.R.id.progress)
            }
            contentDescription = "File preparation progress"
        }
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(17), dp(15), dp(17), dp(16))
            addView(LinearLayout(this@ShareActivity).apply {
                gravity = Gravity.CENTER_VERTICAL
                addView(ImageView(this@ShareActivity).apply {
                    setImageResource(R.drawable.ic_tile_clip)
                    setColorFilter(accent)
                    scaleType = ImageView.ScaleType.CENTER_INSIDE
                    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                }, LinearLayout.LayoutParams(dp(38), dp(38)).apply { marginEnd = dp(11) })
                addView(LinearLayout(this@ShareActivity).apply {
                    orientation = LinearLayout.VERTICAL
                    addView(TextView(this@ShareActivity).apply {
                        text = "Preparing files"
                        textSize = 17f
                        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                        setTextColor(glass.text)
                        isAccessibilityHeading = true
                    })
                    addView(count)
                }, LinearLayout.LayoutParams(0, -2, 1f).apply { marginEnd = dp(8) })
                addView(percent, LinearLayout.LayoutParams(-2, -2))
            })
            addView(meter, LinearLayout.LayoutParams(-1, dp(7)).apply { topMargin = dp(12) })
        }

        val format = NumberFormat.getPercentInstance(resources.configuration.locales[0])
        fun update(processed: Int) {
            meter.setProgress(processed, true)
            percent.text = format.format(processed.toDouble() / total)
            count.text = "$processed of $total checked"
        }
        update(0)
        // Keep the blur on a card-sized window so it samples the originating app without blurring the foreground.
        setContentView(View(this))
        preparationDialog = Dialog(this, R.style.SharePreparationWindow).apply {
            setCancelable(false)
            setContentView(card)
            val lensWindow = requireNotNull(window)
            lensWindow.setGravity(Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
            lensWindow.attributes = lensWindow.attributes.apply { y = dp(16) }
            val radius = dp(26).toFloat()
            fun updateMaterial(blur: Boolean) {
                val tint = if (night) 0xFF19181F.toInt() else 0xFFF8F7FC.toInt()
                lensWindow.setBackgroundDrawable(GradientDrawable().apply {
                    cornerRadius = radius
                    setColor(Glass.alpha(tint, if (!blur) 255 else if (night) 142 else 170))
                    if (!blur) setStroke(dp(1).coerceAtLeast(1), if (night) 0x35FFFFFF else 0x29242330)
                })
                card.foreground = if (blur) PreparationGlassRim(radius, resources.displayMetrics.density) else null
            }
            lensWindow.setDimAmount(0.18f)
            if (Build.VERSION.SDK_INT >= 31) {
                val manager = getSystemService(WindowManager::class.java)
                val listener = java.util.function.Consumer<Boolean> { updateMaterial(it) }
                updateMaterial(manager.isCrossWindowBlurEnabled)
                lensWindow.setBackgroundBlurRadius(dp(21))
                lensWindow.decorView.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                    override fun onViewAttachedToWindow(view: View) {
                        manager.addCrossWindowBlurEnabledListener(mainExecutor, listener)
                    }
                    override fun onViewDetachedFromWindow(view: View) {
                        manager.removeCrossWindowBlurEnabledListener(listener)
                    }
                })
            } else updateMaterial(false)
            show()
            lensWindow.setLayout(minOf(resources.displayMetrics.widthPixels - dp(32), dp(520)), -2)
        }
        return ::update
    }

    private fun toast(s: String) = Toast.makeText(applicationContext, s, Toast.LENGTH_SHORT).show()

    override fun finish() {
        preparationDialog?.dismiss()
        super.finish()
        @Suppress("DEPRECATION") overridePendingTransition(0, 0)
    }

    override fun onDestroy() {
        preparationDialog?.dismiss()
        super.onDestroy()
    }
}

private class PreparationGlassRim(private val radius: Float, private val density: Float) : Drawable() {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }

    override fun onBoundsChange(bounds: Rect) {
        if (bounds.isEmpty) return
        paint.shader = LinearGradient(bounds.left.toFloat(), bounds.top.toFloat(),
            bounds.exactCenterX(), bounds.bottom.toFloat(),
            intArrayOf(0xDDFFFFFF.toInt(), 0x16FFFFFF, 0x9EFFFFFF.toInt()),
            floatArrayOf(0f, 0.55f, 1f), Shader.TileMode.CLAMP)
    }

    override fun draw(canvas: Canvas) {
        for (width in 3 downTo 1) {
            paint.strokeWidth = width * density
            paint.alpha = when (width) { 3 -> 19; 2 -> 42; else -> 200 }
            val inset = paint.strokeWidth / 2f
            canvas.drawRoundRect(bounds.left + inset, bounds.top + inset, bounds.right - inset, bounds.bottom - inset,
                radius - inset, radius - inset, paint)
        }
    }

    override fun setAlpha(alpha: Int) = Unit
    override fun setColorFilter(colorFilter: ColorFilter?) = Unit
    @Deprecated("Deprecated in Android")
    override fun getOpacity() = PixelFormat.TRANSLUCENT
}

/** Publishes the direct share targets "Send to Mac", "Send to Tablet" ... for the devices EarHop knows. */
object ShareTargets {
    @Volatile private var last = ""

    fun publish(ctx: Context, devices: List<String>) {
        if (Build.VERSION.SDK_INT < 25) return
        val key = devices.joinToString()
        if (key == last) return
        last = key
        try {
            val sm = ctx.getSystemService(ShortcutManager::class.java) ?: return
            val list = devices.take(4).map { d ->
                ShortcutInfo.Builder(ctx, "send:$d")
                    .setShortLabel("Send to ${ClipSync.pretty(d)}")
                    .setIcon(Icon.createWithResource(ctx, R.drawable.ic_tile_clip))
                    .setIntent(Intent(ctx, MainActivity::class.java).setAction(Intent.ACTION_MAIN))
                    .setCategories(setOf("com.earhop.logger.category.SEND"))
                    .apply { if (Build.VERSION.SDK_INT >= 29) setLongLived(true) }
                    .build()
            }
            sm.dynamicShortcuts = list
        } catch (e: Exception) { EhLog.w("share: direct share targets not published: ${e.message}") }
    }
}
