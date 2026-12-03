package com.earhop.logger

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Build
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

/** Keep text readable on both sides of the moving glass edge. */
internal class GlassSegmentLabel(context: Context, private val glass: Glass) : TextView(context) {
    private val lens = RectF()
    private val path = Path()

    fun showLens(bounds: RectF, cell: RectF) {
        val left = bounds.left - cell.left
        val top = bounds.top - cell.top
        val right = bounds.right - cell.left
        val bottom = bounds.bottom - cell.top
        if (RectF.intersects(bounds, cell)) {
            lens.set(left, top, right, bottom)
            invalidate()
        } else if (!lens.isEmpty) {
            lens.setEmpty()
            invalidate()
        }
    }

    override fun onDraw(canvas: Canvas) {
        val textLayout = layout
        if (lens.isEmpty || textLayout == null) {
            super.onDraw(canvas)
            return
        }
        val radius = minOf(22f * resources.displayMetrics.density, lens.width() / 2f, lens.height() / 2f)
        path.rewind()
        path.addRoundRect(lens, radius, radius, Path.Direction.CW)
        canvas.save()
        canvas.clipOutPath(path)
        super.onDraw(canvas)
        canvas.restore()

        canvas.save()
        canvas.clipPath(path)
        canvas.translate(totalPaddingLeft.toFloat(), totalPaddingTop.toFloat())
        val paint = textLayout.paint
        val original = paint.color
        paint.color = glass.onPrimary
        textLayout.draw(canvas)
        paint.color = original
        canvas.restore()
    }
}

/** Presents standard focusable labels above one movable glass selection. */
internal class GlassSegments(
    context: Context,
    private val glass: Glass,
    private val cells: List<GlassSegmentLabel>,
    private val columns: Int,
    private val choose: (Int) -> Unit,
) : FrameLayout(context) {
    private val lens = NavGlass(context, glass, segmentTrack = true)
    private val grid = LinearLayout(context)
    private val positions = Array(cells.size) { RectF() }
    private val pill = RectF()
    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private var selected = -1
    private var animation: ValueAnimator? = null
    private var eligible = false
    private var dragging = false
    private var downX = 0f
    private var downY = 0f
    private val dragStart = RectF()
    private val dragFrame = RectF()

    init {
        val gap = (4 * resources.displayMetrics.density).roundToInt()
        addView(lens, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        grid.orientation = LinearLayout.VERTICAL
        grid.setPadding(gap, gap, gap, gap)
        for (chunk in cells.chunked(columns)) {
            val row = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL }
            grid.addView(row, LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
            for (cell in chunk) row.addView(cell, LinearLayout.LayoutParams(0, LayoutParams.MATCH_PARENT, 1f))
        }
        addView(grid, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        cells.forEachIndexed { index, cell ->
            cell.background = glass.rowTouch()
            cell.setOnClickListener { choose(index) }
        }
    }

    override fun onMeasure(widthSpec: Int, heightSpec: Int) {
        measureChild(grid, widthSpec, heightSpec)
        setMeasuredDimension(grid.measuredWidth, grid.measuredHeight)
        lens.measure(MeasureSpec.makeMeasureSpec(measuredWidth, MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec(measuredHeight, MeasureSpec.EXACTLY))
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        super.onLayout(changed, left, top, right, bottom)
        val wasReady = !positions.first().isEmpty
        cells.forEachIndexed { index, cell ->
            val row = cell.parent as View
            val x = grid.left + row.left + cell.left
            val y = grid.top + row.top + cell.top
            positions[index].set(x.toFloat(), y.toFloat(), (x + cell.width).toFloat(), (y + cell.height).toFloat())
        }
        if (changed || !wasReady) {
            animateToSelection(false)
            sampleCard()
        }
    }

    /** The card behind the segmented control moves with it, so sample only the ancestor backgrounds. */
    private fun sampleCard() {
        if (Build.VERSION.SDK_INT < 33 || width <= 0 || height <= 0) return
        val ratio = 0.25f
        val bitmap = Bitmap.createBitmap((width * ratio).roundToInt().coerceAtLeast(1),
            (height * ratio).roundToInt().coerceAtLeast(1), Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        canvas.drawColor(glass.bg)
        canvas.scale(ratio, ratio)
        val origin = IntArray(2).also(::getLocationInWindow)
        val layers = generateSequence(parent as? View) { it.parent as? View }.filter { it.background != null }.toList()
        val location = IntArray(2)
        for (layer in layers.asReversed()) {
            layer.getLocationInWindow(location)
            canvas.save()
            canvas.translate((location[0] - origin[0]).toFloat(), (location[1] - origin[1]).toFloat())
            layer.background?.draw(canvas)
            canvas.restore()
        }
        lens.setBackdrop(bitmap)
    }

    fun select(index: Int) {
        if (selected == index) return
        selected = index
        cells.forEachIndexed { i, cell ->
            cell.isSelected = i == selected
            cell.typeface = if (i == selected) Typeface.DEFAULT_BOLD else Typeface.create("sans-serif-medium", Typeface.NORMAL)
        }
        if (!dragging) animateToSelection(true)
    }

    private fun show(bounds: RectF) {
        pill.set(bounds)
        lens.setSegment(pill)
        cells.forEachIndexed { i, cell -> cell.showLens(pill, positions[i]) }
    }

    private fun animateToSelection(animate: Boolean) {
        animation?.cancel()
        val destination = positions.getOrNull(selected) ?: RectF()
        if (!animate || !ValueAnimator.areAnimatorsEnabled() || pill.isEmpty || destination.isEmpty || pill == destination) {
            show(destination)
            return
        }
        val start = RectF(pill)
        val end = RectF(destination)
        val frame = RectF()
        animation = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 200
            interpolator = DecelerateInterpolator()
            addUpdateListener {
                val progress = it.animatedFraction
                fun between(a: Float, b: Float) = a + (b - a) * progress
                frame.set(between(start.left, end.left), between(start.top, end.top),
                    between(start.right, end.right), between(start.bottom, end.bottom))
                show(frame)
            }
            start()
        }
    }

    override fun onInterceptTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = event.x
                downY = event.y
                eligible = pill.contains(downX, downY)
            }
            MotionEvent.ACTION_MOVE -> {
                val dx = abs(event.x - downX)
                val dy = abs(event.y - downY)
                val intended = if (columns == 1) dy > slop && dy > dx else dx > slop && dx > dy
                if (eligible && intended) {
                    dragging = true
                    parent.requestDisallowInterceptTouchEvent(true)
                    animation?.cancel()
                    dragStart.set(pill)
                    movePill(event.x, event.y)
                    return true
                }
            }
        }
        return false
    }

    private fun movePill(x: Float, y: Float) {
        val gap = grid.paddingLeft.toFloat()
        dragFrame.set(dragStart)
        val left = (dragStart.left + x - downX).coerceIn(gap, (width - gap - dragFrame.width()).coerceAtLeast(gap))
        val top = (dragStart.top + y - downY).coerceIn(gap, (height - gap - dragFrame.height()).coerceAtLeast(gap))
        dragFrame.offsetTo(left, if (grid.childCount == 1) dragStart.top else top)
        lens.touchX = x
        show(dragFrame)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (!dragging) return super.onTouchEvent(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_MOVE -> movePill(event.x, event.y)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL, MotionEvent.ACTION_POINTER_DOWN -> {
                val commit = event.actionMasked == MotionEvent.ACTION_UP
                if (commit) movePill(event.x, event.y)
                dragging = false
                eligible = false
                lens.touchX = null
                parent.requestDisallowInterceptTouchEvent(false)
                val before = selected
                if (commit) {
                    val closest = positions.indices.minBy {
                        hypot(pill.centerX() - positions[it].centerX(), pill.centerY() - positions[it].centerY())
                    }
                    choose(closest)
                }
                if (before == selected) animateToSelection(true)
            }
        }
        return true
    }

    override fun onDetachedFromWindow() {
        animation?.cancel()
        dragging = false
        lens.touchX = null
        super.onDetachedFromWindow()
    }
}
