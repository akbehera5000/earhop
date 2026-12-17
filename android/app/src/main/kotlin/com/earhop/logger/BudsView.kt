package com.earhop.logger

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.view.View

/**
 * The hero picture: both earbuds and the case, drawn live. A bud in an ear floats above the case, bobbing gently
 * with sound waves while audio plays here; a bud in the case sits in its slot; a bud that is out but not worn rests beside
 * the case, dimmed. Each bud has a battery ring with its level under it, and the case shows its own level. Buds move
 * smoothly between places. White on the coloured hero card; only a low battery ring changes colour (it is an outline).
 */
class BudsView(ctx: Context, private val density: Float) : View(ctx) {
    /** One bud: battery 0..100 or -1, place "wearing", "case", "idle" or "unknown". */
    data class Bud(val battery: Int = -1, val place: String = "unknown", val charging: Boolean = false)

    data class Model(
        val left: Bud = Bud(), val right: Bud = Bud(), val case: Int = -1, val caseCharging: Boolean = false,
        val playing: Boolean = false, val here: Boolean = false, val stem: Boolean = false,
        val stowed: Boolean = false, val lidOpen: Boolean = false,
    ) {
        val caseOpen get() = !stowed && lidOpen && (place(left) == "case" || place(right) == "case")
        fun showsSound(bud: Bud) = playing && place(bud) == "wearing"
        val showWaveMotion get() = showsSound(left) || showsSound(right)
        fun place(bud: Bud) = if (stowed || (bud.charging && bud.place == "unknown")) "case" else bud.place
    }

    var model = Model(stowed = true)
        set(v) {
            if (v == field) return
            field = v
            contentDescription = describe(v)
            invalidate()
        }

    init { contentDescription = describe(model) }

    private fun dp(v: Float) = v * density

    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND }
    private val label = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = 0xFFFFFFFF.toInt(); textAlign = Paint.Align.CENTER; typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
    }
    private val oval = RectF()
    private val path = Path()
    private val low = 0xFFFF8A80.toInt()

    // Animated positions (x, y, scale, alpha) of the left and right bud, eased toward their targets every frame.
    private val pos = Array(2) { floatArrayOf(Float.NaN, 0f, 1f, 1f) }
    private val start = android.os.SystemClock.uptimeMillis()
    private var lastT = Float.NaN
    private val target = FloatArray(4)
    // The lid opens while a bud goes into or comes out of the case, then closes: the app cannot see the real lid.
    private var lidAngle = 0f
    private var lidUntil = -1f
    private var lastPlaces: Array<String>? = null
    private val power = ctx.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager

    /** Height of the picture; a little lower in landscape, where a phone's screen is short. */
    var heightDp = 206f
        set(v) { if (v != field) { field = v; requestLayout() } }

    override fun onMeasure(w: Int, h: Int) {
        setMeasuredDimension(MeasureSpec.getSize(w), dp(heightDp).toInt())
    }

    private val sheet by lazy { android.graphics.BitmapFactory.decodeResource(resources, R.drawable.earhop_pairs) }
    private val sprite = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val source = android.graphics.Rect()
    private val night = ctx.earHopNight()
    private val ribbon by lazy {
        android.graphics.LinearGradient(0f, 0f, 1f, 0f, intArrayOf(0xFF68A9FF.toInt(),
            0xFFD39AFF.toInt(), 0xFF9B97FF.toInt(), 0xFFB9CEFF.toInt()), null, android.graphics.Shader.TileMode.CLAMP)
    }
    private var opened = Float.NaN
    private var docked = Float.NaN
    private fun soundWaves(c: Canvas, x: Float, y: Float, size: Float, side: Float, t: Float, animate: Boolean) {
        stroke.color = if (night) 0xFFB6AFFF.toInt() else 0xFF5746C0.toInt()
        stroke.strokeWidth = dp(2f)
        for (i in 0..2) {
            val phase = if (animate) (t / 1.15f + i / 3f) % 1f else i / 3f
            val radius = size * (.58f + phase * .36f)
            stroke.alpha = if (animate) (255 * kotlin.math.sin(phase * Math.PI)).toInt().coerceIn(0,255) else 255 - i*60
            oval.set(x-radius,y-radius,x+radius,y+radius)
            c.drawArc(oval, if (side < 0) 160f else -20f, 40f, false, stroke)
        }
    }


    private fun product(c: Canvas, slot: Int, x: Float, y: Float, size: Float, alpha: Float) {
        if (alpha < 0.005f) return
        val col = slot % 4
        val top = if (slot < 4) 0 else 444
        source.set(col * 443, top, (col + 1) * 443, top + 443)
        oval.set(x - size/2, y - size/2, x + size/2, y + size/2)
        sprite.alpha = (255 * alpha).toInt().coerceIn(0, 255)
        c.drawBitmap(sheet, source, oval, sprite)
    }

    private fun battery(c: Canvas, x: Float, name: String, level: Int, charging: Boolean) {
        if (level !in 0..100) return
        val half = width * .112f
        val y = height - dp(7f)
        label.textSize = dp(13f) * resources.configuration.fontScale.coerceAtMost(1.5f)
        label.color = if (night) android.graphics.Color.WHITE else android.graphics.Color.BLACK
        val title = "$name $level%"
        c.drawText(title, x, y - dp(13f), label)
        if (charging) bolt(c, x + label.measureText(title)/2 + dp(8f), y - dp(18f))
        stroke.strokeWidth = dp(6f)
        stroke.color = if (night) 0xFF30303E.toInt() else 0xFFDADAE4.toInt()
        c.drawLine(x-half, y, x+half, y, stroke)
        stroke.color = when {
            charging -> 0xFF42CB99.toInt()
            level <= 15 -> low
            night -> 0xFFB6AFFF.toInt()
            else -> 0xFF5746C0.toInt()
        }
        if (level > 0) c.drawLine(x-half, y, x-half + 2*half*level/100, y, stroke)
    }

    private fun drawPhone(c: Canvas, t: Float, k: Float, animate: Boolean) {
        val m = model
        val w = width.toFloat()
        val h = height - dp(42f)
        val live = animate && m.showWaveMotion
        val open = if (m.caseOpen) 1f else 0f
        if (opened.isNaN()) opened = open
        opened += (open - opened) * k
        val inside = if (m.place(m.left) == "case" && m.place(m.right) == "case") 1f else 0f
        if (docked.isNaN()) docked = inside
        docked += (inside - docked) * k
        var moving = kotlin.math.abs(opened - open) > .004f || kotlin.math.abs(docked - inside) > .004f
        val phase = if (live) kotlin.math.sin(t * 1.6f) * .16f else 0f
        c.save()
        c.scale(w,h)
        stroke.shader = ribbon
        for (i in 0..40) {
            val u = i / 40f
            path.rewind()
            path.moveTo(0f,.20f + .55f*u)
            path.cubicTo(.20f,1.12f - u*.75f + phase, .33f,.25f + u*.50f, .5f,.48f)
            path.cubicTo(.66f,.70f-u*1.06f-phase, .78f,.26f+u*.64f, 1f,.04f+u*.47f)
            stroke.strokeWidth = if (i%8 == 0) .024f else .0035f
            stroke.alpha = (if (i%8 == 0) 46 else 204) / (if (m.showWaveMotion) 1 else 2)
            c.drawPath(path,stroke)
        }
        stroke.shader = null
        c.restore()
        val base = if (m.stem) 0 else 4
        val caseSize = h * (.71f + docked * .22f)
        val caseY = h * (.67f - docked * .17f)
        product(c,base+3,w*.5f,caseY,caseSize,1-opened)
        product(c,base+2,w*.5f,caseY,caseSize,opened)
        for (i in 0..1) {
            val bud = if (i == 0) m.left else m.right
            val side = if (i == 0) -1f else 1f
            val place = m.place(bud)
            when (place) {
                "case" -> set(target,w*.5f+side*caseSize*.18f,caseY+caseSize*(if (m.stem) -.05f else .10f),
                    (caseSize/h)*(if (m.stem) .32f else .34f),open)
                "idle" -> set(target,w*(.5f+side*.33f),h*.55f,.45f,.72f)
                "wearing" -> set(target,w*(.5f+side*.235f),h*.27f,.52f,1f)
                else -> set(target,w*(.5f+side*.28f),h*.31f,.48f,.65f)
            }
            val p = pos[i]
            if (p[0].isNaN()) target.copyInto(p)
            for (j in p.indices) {
                p[j] += (target[j] - p[j])*k
                val tolerance = if (j < 2) .4f else .002f
                if (kotlin.math.abs(p[j]-target[j]) > tolerance) moving = true else p[j] = target[j]
            }
            val y = p[1] + if (live && place == "wearing") dp(2.5f)*kotlin.math.sin(t*2+i) else 0f
            product(c,base+i,p[0],y,p[2]*h,p[3])
            if (m.showsSound(bud)) soundWaves(c,p[0],y - (if (m.stem) .09f*p[2]*h else 0f),p[2]*h,side,t,live)
        }
        if (!m.stowed) {
            battery(c,w/6,"L",m.left.battery,m.left.charging)
            battery(c,w/2,"Case",m.case,m.caseCharging)
            battery(c,w*5/6,"R",m.right.battery,m.right.charging)
        }
        if ((moving || live) && isShown && hasWindowFocus() && getLocalVisibleRect(source)) postInvalidateOnAnimation()
    }

    override fun onDraw(c: Canvas) {
        val w = width.toFloat(); val h = height.toFloat()
        val t = (android.os.SystemClock.uptimeMillis() - start) / 1000f
        // Match the Mac's easing regardless of the display refresh rate.
        val dt = if (lastT.isNaN()) 1f / 30 else (t - lastT).coerceIn(0f, 0.1f)
        lastT = t
        val animate = android.animation.ValueAnimator.areAnimatorsEnabled()
        val phone = heightDp >= 190f
        val k = if (animate) 1f - Math.exp((if (phone) -22.0 else -16.0) * dt.coerceAtMost(if (phone) .033f else .1f)).toFloat() else 1f
        if (phone) return drawPhone(c,t,k,animate && !power.isPowerSaveMode)
        var moving = false
        val m = model
        val cx = w / 2
        val r = dp(25f)

        // Reserve horizontal space around the case for the buds and their battery rings.
        val caseW = minOf(w * 0.35f, dp(142f)); val caseH = dp(66f)
        val wearingOffset = minOf(w * 0.34f, cx - dp(49f)).coerceAtLeast(0f)
        val idleOffset = minOf(w * 0.37f, cx - dp(35f)).coerceAtLeast(0f)
        val caseTop = h - caseH - dp(30f)
        val leftPlace = m.place(m.left)
        val rightPlace = m.place(m.right)
        val prev = lastPlaces
        if (m.stowed) lidUntil = -1f
        else if (prev != null && (changedCase(prev[0], leftPlace) || changedCase(prev[1], rightPlace))) lidUntil = t + 0.45f
        if (prev == null || prev[0] != leftPlace || prev[1] != rightPlace) lastPlaces = arrayOf(leftPlace, rightPlace)
        val lidTarget = if (animate && t < lidUntil) -14f else 0f
        lidAngle += (lidTarget - lidAngle) * k
        if (Math.abs(lidTarget - lidAngle) > 0.05f || (animate && t < lidUntil)) moving = true else lidAngle = lidTarget
        val caseX = cx - caseW / 2
        val lidY = caseTop + dp(4f)
        val closed = m.stowed && lidAngle == 0f
        val bodyTop = if (closed) lidY - dp(16f) else caseTop
        oval.set(caseX, bodyTop, caseX + caseW, caseTop + caseH)
        fill.color = 0x26FFFFFF; c.drawRoundRect(oval, dp(26f), dp(26f), fill)
        stroke.color = 0x66FFFFFF; stroke.strokeWidth = dp(1.5f); c.drawRoundRect(oval, dp(26f), dp(26f), stroke)
        stroke.color = 0x4DFFFFFF
        if (closed) {
            val seamY = bodyTop + dp(27f)
            c.drawLine(caseX, seamY, caseX + caseW, seamY, stroke)
        } else {
            c.save()
            if (lidAngle != 0f) c.rotate(lidAngle, caseX + dp(10f), lidY)
            oval.set(caseX, lidY - dp(16f), caseX + caseW, lidY + dp(6f))
            fill.color = 0x1AFFFFFF; c.drawRoundRect(oval, dp(14f), dp(14f), fill)
            c.drawRoundRect(oval, dp(14f), dp(14f), stroke)
            c.restore()
        }
        label.textSize = dp(13f); label.color = 0xE6FFFFFF.toInt()
        val caseText = "Case " + (if (m.case >= 0) "${m.case}%" else "–")
        c.drawText(caseText, cx, h - dp(8f), label)
        if (m.caseCharging) bolt(c, cx + label.measureText(caseText) / 2 + dp(9f), h - dp(13f))

        val lively = animate && m.playing && !m.stowed
        for (side in 0..1) {
            val bud = if (side == 0) m.left else m.right
            val sign = if (side == 0) -1f else 1f
            val place = if (side == 0) leftPlace else rightPlace
            // Where this bud belongs.
            // Bobs only while audio plays here: worn and quiet, the picture is still and costs nothing.
            val bob = if (lively) Math.sin(t * 2.0 + side * 1.4).toFloat() * dp(4f) else 0f
            when (place) {
                "wearing" -> set(target, cx + sign * wearingOffset, dp(52f) + bob, 1f, 1f)
                "case" -> set(target, cx + sign * caseW * 0.22f, caseTop + caseH * 0.42f, 0.62f, if (m.stowed) 0f else 1f)
                "idle" -> set(target, cx + sign * idleOffset, caseTop + caseH * 0.20f, 0.85f, 0.55f)
                else -> set(target, cx + sign * wearingOffset, dp(60f), 0.95f, if (m.here) 0.75f else 0.45f)
            }
            val p = pos[side]
            if (p[0].isNaN()) target.copyInto(p)
            for (i in 0..3) p[i] += (target[i] - p[i]) * k
            if (Math.abs(target[0] - p[0]) > 0.5f || Math.abs(target[1] - p[1]) > 0.5f || Math.abs(target[3] - p[3]) > 0.01f) moving = true
            val x = p[0]; val y = p[1]; val s = p[2]; val a = p[3]
            if (m.stowed && a <= 0.01f) continue

            // Sound waves beside a worn bud while audio plays.
            if (place == "wearing" && lively) {
                stroke.strokeWidth = dp(2f)
                for (i in 0..2) {
                    val ph = ((t * 0.9f + i / 3f) % 1f)
                    val rr = r + dp(14f) + ph * dp(26f)
                    stroke.color = ((1f - ph) * 150).toInt() shl 24 or 0xFFFFFF
                    oval.set(x - rr, y - rr, x + rr, y + rr)
                    c.drawArc(oval, if (side == 0) 150f else -30f, 60f, false, stroke)
                }
            }

            // Battery ring.
            val rr = (r + dp(8f)) * s
            oval.set(x - rr, y - rr, x + rr, y + rr)
            stroke.strokeWidth = dp(3f) * s
            stroke.color = alpha(0x33FFFFFF, a); c.drawArc(oval, 0f, 360f, false, stroke)
            if (bud.battery >= 0) {
                stroke.color = alpha(if (bud.battery <= 20) low else 0xFFFFFFFF.toInt(), a)
                c.drawArc(oval, -90f, bud.battery * 3.6f, false, stroke)
            }

            // The bud: a rounded body with a speaker grille (and a stem for AirPods), mirrored for the right side.
            c.save()
            c.translate(x, y); c.scale(s * sign * -1f, s)
            fill.color = alpha(0xF2FFFFFF.toInt(), a)
            if (m.stem) {
                oval.set(-r * 0.30f, r * 0.10f, r * 0.12f, r * 1.25f); c.drawRoundRect(oval, r * 0.2f, r * 0.2f, fill)
                c.drawCircle(0f, -r * 0.15f, r * 0.62f, fill)
            } else {
                path.reset()
                oval.set(-r * 0.78f, -r * 0.70f, r * 0.70f, r * 0.72f); path.addOval(oval, Path.Direction.CW)
                oval.set(r * 0.25f, -r * 0.40f, r * 0.95f, r * 0.30f); path.addOval(oval, Path.Direction.CW)
                c.drawPath(path, fill)
            }
            fill.color = alpha(0x40000000, a)
            c.drawCircle(if (m.stem) r * 0.18f else r * 0.45f, if (m.stem) -r * 0.2f else -r * 0.05f, r * 0.20f, fill)
            fill.color = alpha(0x1A000000, a)
            c.drawCircle(-r * 0.18f, r * 0.05f, r * 0.36f, fill)
            c.restore()

            // Level under the ring.
            label.textSize = dp(13f) * maxOf(s, 0.8f); label.color = alpha(0xFFFFFFFF.toInt(), maxOf(a, 0.7f))
            val text = (if (side == 0) "L " else "R ") + (if (bud.battery >= 0) "${bud.battery}%" else "–")
            val ly = y + rr + dp(17f)
            if (place != "case") {
                c.drawText(text, x, ly, label)
                if (bud.charging) bolt(c, x + label.measureText(text) / 2 + dp(8f), ly - dp(5f))
            }
        }
        // Levels of buds in the case go beside it, level with the bud, clear of the lid.
        label.textSize = dp(13f); label.color = 0xFFFFFFFF.toInt()
        for (side in 0..1) {
            val b = if (side == 0) m.left else m.right
            if (m.place(b) != "case" || (m.stowed && b.battery < 0)) continue
            val sign = if (side == 0) -1f else 1f
            val text = (if (side == 0) "L " else "R ") + (if (b.battery >= 0) "${b.battery}%" else "\u2013")
            val x = cx + sign * (caseW / 2 + dp(32f)); val y = caseTop + caseH * 0.42f + dp(5f)
            c.drawText(text, x, y, label)
            if (b.charging) bolt(c, x + sign * dp(30f), y - dp(5f))
        }

        // Keep animating while something moves, or bobs while playing; otherwise draw only when the model changes.
        // Frames follow the display's refresh (smooth on 90 and 120 Hz screens); 30 a second in Battery Saver.
        val alive = moving || (lively && (leftPlace == "wearing" || rightPlace == "wearing"))
        if (!alive || !isShown) lastT = Float.NaN
        else if (power.isPowerSaveMode) postInvalidateDelayed(33) else postInvalidateOnAnimation()
    }

    private fun changedCase(a: String, b: String) = a != b && (a == "case" || b == "case")

    private fun set(a: FloatArray, x: Float, y: Float, s: Float, al: Float) { a[0] = x; a[1] = y; a[2] = s; a[3] = al }

    private fun alpha(color: Int, a: Float): Int = (((color ushr 24) * a).toInt().coerceIn(0, 255) shl 24) or (color and 0xFFFFFF)

    /** A small lightning bolt for "charging". */
    private fun bolt(c: Canvas, x: Float, y: Float) {
        val u = dp(1f)
        path.reset()
        path.moveTo(x + 1 * u, y - 6 * u); path.lineTo(x - 3 * u, y + 1 * u); path.lineTo(x, y + 1 * u)
        path.lineTo(x - 1 * u, y + 6 * u); path.lineTo(x + 3 * u, y - 1 * u); path.lineTo(x, y - 1 * u); path.close()
        fill.color = if (night) 0xFFFFFFFF.toInt() else 0xFF175634.toInt(); c.drawPath(path, fill)
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (hasWindowFocus && model.playing) invalidate()
    }

    override fun onVisibilityChanged(changedView: View, visibility: Int) {
        super.onVisibilityChanged(changedView, visibility)
        if (visibility == VISIBLE) invalidate()
    }

    private fun describe(m: Model): String {
        fun one(n: String, b: Bud) = "$n " + when (m.place(b)) { "wearing" -> "in ear"; "case" -> "in case"; "idle" -> "out"; else -> "" } +
            (if (b.battery >= 0) " ${b.battery}%" else "") + (if (b.charging) " charging" else "")
        if (m.stowed) return "Closed case"
        val label = (if (m.caseOpen) "Open case" else "Case") + if (m.caseCharging) " charging" else ""
        return listOf(one("Left", m.left), one("Right", m.right), label + (if (m.case >= 0) " ${m.case}%" else "")).joinToString(", ")
    }
}
