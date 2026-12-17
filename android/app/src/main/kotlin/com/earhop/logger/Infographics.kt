package com.earhop.logger

import android.content.Context
import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.SoundEffectConstants
import android.view.View

/**
 * Interactive pictures for the Android screens, the same ideas as the Mac's Settings (SettingsKit.swift): a map of the
 * devices, a quiet hours clock, link lanes and a strip of who held the earbuds. They draw only when their data changes
 * or a finger is on them: no timers, no animation loops (battery). State colours stay on outlines: green working,
 * orange on but nobody heard, grey off.
 */
private fun View.dp(v: Float) = v * resources.displayMetrics.density

/** One device on the map. */
data class MapNode(val name: String, val title: String, val icon: Int, val live: Boolean, val holds: Boolean, val ble: Boolean)

/**
 * This device in the middle, every other device in two columns beside it, joined by a line (dashed over Bluetooth LE).
 * Tap a device to open it; tap the middle to act on this device. The touched node grows a little and the phone ticks.
 */
class DeviceMapView(ctx: Context, private val colors: ControlColors, private val accent: Int,
                    private val onTap: (name: String, self: Boolean) -> Unit) : View(ctx) {
    private val compact get() = nodes.size <= 3
    private var center: MapNode? = null
    private var nodes: List<MapNode> = emptyList()
    private var sig = ""
    private var pressed: String? = null
    private val pts = HashMap<String, Pair<Float, Float>>()
    private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND }
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val label = android.text.TextPaint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER; typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) }
    private val dash by lazy { DashPathEffect(floatArrayOf(dp(4f), dp(5f)), 0f) }

    init { isClickable = true; isFocusable = true }

    /** Updates the map; redraws only when something it shows changed. */
    fun set(center: MapNode, nodes: List<MapNode>) {
        val s = (listOf(center) + nodes).joinToString { "${it.name}${it.title}${it.live}${it.holds}${it.ble}${it.icon}" }
        if (s == sig) return
        val grew = nodes.size != this.nodes.size
        sig = s; this.center = center; this.nodes = nodes.take(8)
        contentDescription = "${center.title} with ${nodes.size} other devices, ${nodes.count { it.live }} heard just now. Tap a device to open it."
        if (grew) requestLayout()
        invalidate()
    }

    override fun onMeasure(w: Int, h: Int) {
        val rows = maxOf(1, (nodes.size + 1) / 2)
        // One or two other devices sit in a row with this one, so the map stays short and balanced.
        setMeasuredDimension(MeasureSpec.getSize(w), dp(if (compact) 76f else if (nodes.size <= 2) 132f else maxOf(200f, rows * 88f + 24f)).toInt())
    }

    private fun layoutPoints() {
        pts.clear()
        val c = center ?: return
        val w = width.toFloat(); val h = height.toFloat()
        val cy = h / 2 - dp(8f)
        if (compact || nodes.size <= 2) {
            // In a row: this device, then the others, evenly across the width.
            val slots = nodes.size + 1
            val all = listOf(c) + nodes
            all.forEachIndexed { i, n -> pts[n.name] = (w * (i + 0.5f) / slots) to cy }
            return
        }
        val cx = w / 2
        pts[c.name] = cx to cy
        val colX = minOf(w / 2 - dp(54f), dp(150f))
        val right = nodes.filterIndexed { i, _ -> i % 2 == 0 }
        val left = nodes.filterIndexed { i, _ -> i % 2 == 1 }
        for ((side, list) in listOf(1f to right, -1f to left)) {
            val step = (h - dp(34f)) / maxOf(list.size, 1)
            list.forEachIndexed { k, n -> pts[n.name] = (cx + side * colX) to (dp(10f) + step * (k + 0.5f)) }
        }
    }

    override fun onDraw(cv: Canvas) {
        val c = center ?: return
        layoutPoints()
        val (cx, cy) = pts[c.name] ?: return
        line.strokeWidth = dp(1.6f)
        for (n in nodes) {
            val (x, y) = pts[n.name] ?: continue
            line.color = if (n.live) (accent and 0x00FFFFFF) or 0x99000000.toInt() else (colors.sub and 0x00FFFFFF) or 0x40000000
            line.pathEffect = if (n.ble) dash else null
            if (compact) {
                val step = width.toFloat() / (nodes.size + 1)
                line.pathEffect = dash
                cv.drawLine(x-step+dp(29f),y,x-dp(29f),y,line)
            } else cv.drawLine(cx, cy, x, y, line)
        }
        line.pathEffect = null
        node(cv, c, cx, cy, true)
        for (n in nodes) pts[n.name]?.let { (x, y) -> node(cv, n, x, y, false) }
    }

    private fun node(cv: Canvas, n: MapNode, x: Float, y: Float, big: Boolean) {
        val r = dp(if (compact) 23f else if (big) 30f else 23f) * (if (pressed == n.name) 1.1f else 1f)
        if (compact && n.holds) {
            fill.color = (accent and 0x00FFFFFF) or 0x44000000
            cv.drawCircle(x,y,r,fill)
            ring.strokeWidth = dp(1.5f)
            ring.color = accent
            cv.drawCircle(x,y,r,ring)
        } else if (!compact) {
            fill.color = (accent and 0x00FFFFFF) or (if (big) 0x33000000 else 0x1F000000)
            cv.drawCircle(x, y, r + dp(6f), fill)
            fill.color = colors.fill
            cv.drawCircle(x, y, r, fill)
            ring.strokeWidth = dp(if (n.live) 2.2f else 1.2f)
            ring.color = if (n.live) 0xFF30D158.toInt() else (colors.sub and 0x00FFFFFF) or 0x55000000
            cv.drawCircle(x, y, r, ring)
        }
        context.getDrawable(n.icon)?.mutate()?.let { d ->
            val s = (r * (if (compact) 1.24f else .95f)).toInt()
            d.setBounds((x - s / 2).toInt(), (y - s / 2).toInt(), (x + s / 2).toInt(), (y + s / 2).toInt())
            d.setTint(if (n.live || big) (if (compact) colors.text else accent) else colors.sub)
            d.draw(cv)
        }
        if (!compact && n.holds) {
            val bx = x + r * 0.72f; val by = y - r * 0.72f; val br = dp(8f)
            fill.color = colors.fill; cv.drawCircle(bx, by, br + dp(2f), fill)
            fill.color = accent; cv.drawCircle(bx, by, br, fill)
            fill.color = 0xFFFFFFFF.toInt(); cv.drawCircle(bx, by, br * 0.35f, fill)
        }
        label.textSize = dp(if (big) 13f else 12f)
        label.color = colors.text
        val title = if (compact) android.text.TextUtils.ellipsize(n.title, label, width.toFloat()/(nodes.size+1)-dp(4f),android.text.TextUtils.TruncateAt.END).toString() else n.title
        cv.drawText(title, x, y + r + dp(16f), label)
    }

    private fun hit(x: Float, y: Float): String? {
        val all = listOfNotNull(center) + nodes
        if (compact) return all.getOrNull((x * all.size / width).toInt())?.name
        return all.firstOrNull { n -> pts[n.name]?.let { (px, py) -> Math.hypot((px - x).toDouble(), (py - y).toDouble()) < dp(44f) } == true }?.name
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { pressed = hit(e.x, e.y); invalidate(); return pressed != null }
            MotionEvent.ACTION_UP -> {
                val p = pressed; pressed = null; invalidate()
                if (p != null && hit(e.x, e.y) == p) {
                    performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                    playSoundEffect(SoundEffectConstants.CLICK)
                    onTap(p, p == center?.name)
                }
            }
            MotionEvent.ACTION_CANCEL -> { pressed = null; invalidate() }
        }
        return true
    }
}

/**
 * A 24 hour clock face with the quiet hours as an arc. Drag either end to change the time (15 minute steps, a tick on
 * each step); tap the middle to turn quiet hours on or off. Changes are saved when the finger lifts.
 */
class QuietClockView(ctx: Context, private val colors: ControlColors, private val tint: Int,
                     private val onChange: (start: Int, end: Int, on: Boolean) -> Unit) : View(ctx) {
    private var start = 22 * 60
    private var end = 7 * 60
    private var on = false
    private var dragging = 0 // 1 start, 2 end
    private val arc = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND }
    private val p = Paint(Paint.ANTI_ALIAS_FLAG)
    private val txt = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER }
    private val oval = RectF()

    init { isClickable = true; isFocusable = true }

    fun set(start: Int, end: Int, on: Boolean) {
        if (dragging != 0 || (start == this.start && end == this.end && on == this.on)) return
        this.start = start; this.end = end; this.on = on
        describe(); invalidate()
    }

    private fun fmt(m: Int) = String.format("%02d:%02d", m / 60, m % 60)
    private fun describe() {
        contentDescription = if (on) "Quiet hours from ${fmt(start)} until ${fmt(end)}. Drag the ends to change, tap the middle to turn off."
            else "Quiet hours off. Tap the middle to turn on."
    }

    override fun onMeasure(w: Int, h: Int) = setMeasuredDimension(MeasureSpec.getSize(w), dp(230f).toInt())

    private val cx get() = width / 2f
    private val cy get() = height / 2f
    private val rad get() = height / 2f - dp(22f)

    private fun angle(min: Int) = min / 1440f * 360f - 90f
    private fun point(min: Int): Pair<Float, Float> {
        val a = Math.toRadians(angle(min).toDouble())
        return (cx + rad * Math.cos(a).toFloat()) to (cy + rad * Math.sin(a).toFloat())
    }

    override fun onDraw(cv: Canvas) {
        val stroke = dp(14f)
        arc.strokeWidth = stroke
        oval.set(cx - rad, cy - rad, cx + rad, cy + rad)
        arc.color = colors.fill
        cv.drawArc(oval, 0f, 360f, false, arc)
        if (on) {
            arc.color = tint
            val mins = ((end - start + 1440) % 1440).let { if (it == 0) 1440 else it }
            cv.drawArc(oval, angle(start), mins / 1440f * 360f, false, arc)
        }
        txt.typeface = Typeface.DEFAULT; txt.color = colors.sub; txt.textSize = dp(11f)
        for (h in listOf(0, 6, 12, 18)) {
            val a = Math.toRadians((h * 15 - 90).toDouble())
            val r = rad - stroke - dp(6f)
            cv.drawText("$h", cx + r * Math.cos(a).toFloat(), cy + r * Math.sin(a).toFloat() + dp(4f), txt)
        }
        if (on) for ((i, m) in listOf(start, end).withIndex()) {
            val (x, y) = point(m)
            p.color = 0xFFFFFFFF.toInt()
            cv.drawCircle(x, y, dp(if (dragging == i + 1) 15f else 12f), p)
            p.color = tint
            cv.drawCircle(x, y, dp(5f), p)
        }
        txt.color = colors.text; txt.textSize = dp(19f); txt.typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        cv.drawText(if (on) "${fmt(start)} – ${fmt(end)}" else "Off", cx, cy + dp(2f), txt)
        txt.typeface = Typeface.DEFAULT; txt.textSize = dp(12f); txt.color = colors.sub
        cv.drawText(if (on) "Tap to turn off" else "Tap to turn on", cx, cy + dp(22f), txt)
    }

    private fun minuteAt(x: Float, y: Float): Int {
        var a = Math.toDegrees(Math.atan2((y - cy).toDouble(), (x - cx).toDouble())) + 90
        if (a < 0) a += 360
        return (Math.round(a / 360 * 1440 / 15).toInt() * 15) % 1440
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                dragging = 0
                if (on) {
                    val (sx, sy) = point(start); val (ex, ey) = point(end)
                    val ds = Math.hypot((e.x - sx).toDouble(), (e.y - sy).toDouble())
                    val de = Math.hypot((e.x - ex).toDouble(), (e.y - ey).toDouble())
                    if (minOf(ds, de) < dp(34f)) dragging = if (ds <= de) 1 else 2
                }
                if (dragging != 0) { parent?.requestDisallowInterceptTouchEvent(true); invalidate() }
            }
            MotionEvent.ACTION_MOVE -> if (dragging != 0) {
                val m = minuteAt(e.x, e.y)
                if (m != (if (dragging == 1) start else end)) {
                    if (dragging == 1) start = m else end = m
                    performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                    invalidate()
                }
            }
            MotionEvent.ACTION_UP -> {
                if (dragging != 0) {
                    dragging = 0; describe(); invalidate(); onChange(start, end, on)
                } else if (Math.hypot((e.x - cx).toDouble(), (e.y - cy).toDouble()) < rad - dp(20f)) {
                    performClick()
                }
            }
            MotionEvent.ACTION_CANCEL -> { dragging = 0; invalidate() }
        }
        return true
    }

    override fun performClick(): Boolean {
        super.performClick()
        on = !on
        performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
        describe(); invalidate(); onChange(start, end, on)
        return true
    }
}

/** One link lane: its name, whether it is used, and whether a device was heard over it. */
data class Lane(val name: String, val icon: Int, val on: Boolean, val live: Boolean, val detail: String)

/**
 * Two lanes side by side, Bluetooth LE and Wi-Fi. Tap a lane to use it or not; [onToggle] returns false when it refused
 * (the last link on stays on), and the phone gives a reject buzz. Outline green: heard just now; orange: on but nobody
 * heard; grey: off.
 */
class LinkLanesView(ctx: Context, private val colors: ControlColors, private val onToggle: (index: Int) -> Boolean) : View(ctx) {
    private var lanes: List<Lane> = emptyList()
    private var sig = ""
    private var pressed = -1
    private val p = Paint(Paint.ANTI_ALIAS_FLAG)
    private val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val t = Paint(Paint.ANTI_ALIAS_FLAG)
    private val r = RectF()

    init { isClickable = true; isFocusable = true }

    fun set(lanes: List<Lane>) {
        val s = lanes.joinToString { "${it.on}${it.live}${it.detail}" }
        if (s == sig) return
        sig = s; this.lanes = lanes
        contentDescription = lanes.joinToString(". ") { "${it.name} ${if (it.on) "on" else "off"}, ${it.detail}" } + ". Tap a link to turn it on or off."
        invalidate()
    }

    override fun onMeasure(w: Int, h: Int) = setMeasuredDimension(MeasureSpec.getSize(w), dp(72f).toInt())

    private fun laneRect(i: Int): RectF {
        val gap = dp(10f)
        val lw = (width - gap) / 2f
        return RectF(i * (lw + gap), 0f, i * (lw + gap) + lw, height.toFloat())
    }

    override fun onDraw(cv: Canvas) {
        lanes.forEachIndexed { i, l ->
            val box = laneRect(i)
            if (pressed == i) box.inset(dp(3f), dp(3f))
            p.color = colors.fill
            cv.drawRoundRect(box, dp(22f), dp(22f), p)
            ring.strokeWidth = dp(2f)
            ring.color = if (!l.on) (colors.sub and 0x00FFFFFF) or 0x66000000 else if (l.live) 0xFF30D158.toInt() else 0xFFFF9F0A.toInt()
            r.set(box); r.inset(dp(1f), dp(1f))
            cv.drawRoundRect(r, dp(21f), dp(21f), ring)
            val iconSize = dp(22f).toInt()
            val ix = (box.left + dp(16f)).toInt(); val iy = (box.centerY() - iconSize / 2).toInt()
            context.getDrawable(l.icon)?.mutate()?.apply { setBounds(ix, iy, ix + iconSize, iy + iconSize); setTint(if (l.on) colors.text else colors.sub); draw(cv) }
            val tx = box.left + dp(48f)
            t.color = if (l.on) colors.text else colors.sub; t.textSize = dp(15f); t.typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            cv.drawText(l.name, tx, box.centerY() - dp(3f), t)
            t.color = colors.sub; t.textSize = dp(12.5f); t.typeface = Typeface.DEFAULT
            cv.drawText(if (l.on) l.detail else "Off", tx, box.centerY() + dp(15f), t)
        }
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        val i = if (e.x < width / 2f) 0 else 1
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { pressed = i; invalidate() }
            MotionEvent.ACTION_UP -> {
                pressed = -1; invalidate()
                if (i < lanes.size) {
                    val changed = onToggle(i)
                    performHapticFeedback(if (changed) HapticFeedbackConstants.CONTEXT_CLICK else HapticFeedbackConstants.REJECT)
                    if (changed) playSoundEffect(SoundEffectConstants.CLICK)
                }
            }
            MotionEvent.ACTION_CANCEL -> { pressed = -1; invalidate() }
        }
        return true
    }
}

/** A stretch of time when the earbuds were here ([here]) or with another device ([who]). */
data class HoldSpan(val from: Long, val to: Long, val here: Boolean, val who: String)

/**
 * Who had the earbuds over the last hour, as a bar: this device in the accent, elsewhere in grey. Touch and drag
 * across it to read the time and who had them at that moment.
 */
class HoldStripView(ctx: Context, private val colors: ControlColors, private val accent: Int) : View(ctx) {
    private var spans: List<HoldSpan> = emptyList()
    private var from = 0L
    private var to = 1L
    private var sig = ""
    private var touchX = -1f
    private val p = Paint(Paint.ANTI_ALIAS_FLAG)
    private val t = Paint(Paint.ANTI_ALIAS_FLAG)
    private val r = RectF()
    private val clip = android.graphics.Path()
    private val fmt = java.text.SimpleDateFormat("HH:mm", java.util.Locale.getDefault())

    init { isClickable = true; isFocusable = true }

    fun set(spans: List<HoldSpan>, from: Long, to: Long) {
        val s = spans.joinToString { "${it.from}-${it.to}${it.here}" } + "|${from / 60000}"
        if (s == sig) return
        sig = s; this.spans = spans; this.from = from; this.to = maxOf(to, from + 1)
        val here = spans.filter { it.here }.sumOf { minOf(it.to, to) - maxOf(it.from, from) } / 60000
        contentDescription = "In the last hour the earbuds were here for $here minutes. Touch and drag to read the time."
        invalidate()
    }

    override fun onMeasure(w: Int, h: Int) = setMeasuredDimension(MeasureSpec.getSize(w), dp(84f).toInt())

    private fun xOf(ms: Long) = ((ms - from).toFloat() / (to - from)) * width

    override fun onDraw(cv: Canvas) {
        val top = dp(28f); val bh = dp(18f)
        r.set(0f, top, width.toFloat(), top + bh)
        p.color = colors.fill
        cv.drawRoundRect(r, bh / 2, bh / 2, p)
        cv.save()
        clip.reset(); clip.addRoundRect(r, bh / 2, bh / 2, android.graphics.Path.Direction.CW)
        cv.clipPath(clip)
        for (s in spans) {
            p.color = if (s.here) accent else (colors.sub and 0x00FFFFFF) or 0x80000000.toInt()
            cv.drawRect(xOf(maxOf(s.from, from)), top, xOf(minOf(s.to, to)), top + bh, p)
        }
        cv.restore()
        t.color = colors.sub; t.textSize = dp(11f)
        t.textAlign = Paint.Align.LEFT; cv.drawText(fmt.format(java.util.Date(from)), 0f, top + bh + dp(18f), t)
        t.textAlign = Paint.Align.RIGHT; cv.drawText("now", width.toFloat(), top + bh + dp(18f), t)
        if (touchX >= 0) {
            p.color = colors.text
            cv.drawRect(touchX - dp(1f), top - dp(4f), touchX + dp(1f), top + bh + dp(4f), p)
            val at = from + ((touchX / width) * (to - from)).toLong()
            val s = spans.firstOrNull { at >= it.from && at < it.to }
            val who = when { s == null -> "not known"; s.here -> "here"; else -> s.who }
            t.color = colors.text; t.textSize = dp(12.5f); t.textAlign = Paint.Align.CENTER
            val x = touchX.coerceIn(dp(70f), width - dp(70f))
            cv.drawText("${fmt.format(java.util.Date(at))}  ·  $who", x, top - dp(9f), t)
        } else {
            t.color = colors.sub; t.textSize = dp(12f); t.textAlign = Paint.Align.LEFT
            cv.drawText("Touch and drag to read the time", 0f, top - dp(9f), t)
        }
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE -> {
                parent?.requestDisallowInterceptTouchEvent(true)
                val nx = e.x.coerceIn(0f, width.toFloat())
                if (Math.abs(nx - touchX) >= 1f) { touchX = nx; invalidate() }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { touchX = -1f; invalidate() }
        }
        return true
    }
}
