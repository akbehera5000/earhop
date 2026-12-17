package com.earhop.logger

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapShader
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.RuntimeShader
import android.graphics.Shader
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.view.Surface
import android.view.View
import kotlin.math.abs
import kotlin.math.roundToInt

/** Draws a live backdrop lens and, in the tab bar, a second lens under the selected item. */
internal class NavGlass(context: Context, private val glass: Glass, private val segmentTrack: Boolean = false, private val vertical: Boolean = false) :
    View(context), SensorEventListener {
    private val density = resources.displayMetrics.density
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val rect = RectF()
    private val sensors = context.getSystemService(SensorManager::class.java)
    private val optics = if (Build.VERSION.SDK_INT >= 33) runCatching { Optics() }.getOrNull() else null
    private var sampled: Bitmap? = null
    private var lightX = -0.38f
    private var lightY = -0.78f
    private var brightness = 0.5f
    private var observingLight = false
    var highlightLeft = 0f
    var highlightWidth = 0
    var touchX: Float? = null
    private val segment = RectF()

    init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }

    /** The card behind the segmented control moves with it, so sample only the ancestor backgrounds. */
    fun sampleCard() {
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
        setBackdrop(bitmap)
    }

    fun observeLight(active: Boolean) {
        if (optics == null || observingLight == active) return
        observingLight = active
        if (!active) {
            sensors.unregisterListener(this)
            return
        }
        for (type in intArrayOf(Sensor.TYPE_GRAVITY, Sensor.TYPE_LIGHT)) {
            sensors.getDefaultSensor(type)?.let { sensors.registerListener(this, it, SensorManager.SENSOR_DELAY_UI) }
        }
    }

    override fun onAccuracyChanged(sensor: Sensor, accuracy: Int) = Unit

    private var spectrum: Shader? = null

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        if (w > 0 && glass.night && !segmentTrack) {
            spectrum = android.graphics.LinearGradient(0f, 0f, w.toFloat(), h.toFloat(),
                intArrayOf(0xFF6296FF.toInt(), 0xFF828FFF.toInt(), 0xFFAF73FF.toInt(), 0xFF66B5FF.toInt()),
                null, Shader.TileMode.CLAMP)
        }
        if (w > 0 && h > 0 && Build.VERSION.SDK_INT >= 33) sampled?.let { optics?.setBackdrop(it, w, h) }
    }

    override fun onSensorChanged(event: SensorEvent) {
        if (event.sensor.type == Sensor.TYPE_LIGHT) {
            brightness = (kotlin.math.ln(1f + event.values[0].coerceAtLeast(0f)) / 8f).coerceIn(0f, 1f)
            postInvalidateOnAnimation()
            return
        }
        val x = event.values[0] / SensorManager.GRAVITY_EARTH
        val y = event.values[1] / SensorManager.GRAVITY_EARTH
        val (horizontal, vertical) = when (display?.rotation) {
            Surface.ROTATION_90 -> -y to x
            Surface.ROTATION_180 -> -x to -y
            Surface.ROTATION_270 -> y to -x
            else -> x to y
        }
        val targetX = (-0.38f + horizontal * 1.6f).coerceIn(-0.95f, 0.95f)
        val targetY = (-0.78f + vertical * 0.9f).coerceIn(-1f, 0.5f)
        if (abs(targetX - lightX) + abs(targetY - lightY) < 0.055f) return
        lightX += (targetX - lightX) * 0.42f
        lightY += (targetY - lightY) * 0.42f
        postInvalidateOnAnimation()
    }

    fun setBackdrop(bitmap: Bitmap) {
        if (sampled !== bitmap && Build.VERSION.SDK_INT >= 33) optics?.setBackdrop(bitmap, width, height)
        sampled = bitmap
        invalidate()
    }

    fun setSegment(bounds: RectF) {
        segment.set(bounds)
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val outerInset = 0.5f * density
        rect.set(outerInset, outerInset, width - outerInset, height - outerInset)
        drawLens(canvas, false)
        if (segmentTrack) {
            if (!segment.isEmpty) {
                rect.set(segment)
                drawLens(canvas, true)
            }
            return
        }
        if (highlightWidth <= 0) return
        spectrum?.let {
            paint.shader = it
            paint.alpha = 65
            val radius = rect.height()/2
            canvas.drawRoundRect(rect,radius,radius,paint)
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = density
            paint.alpha = 192
            canvas.drawRoundRect(rect,radius,radius,paint)
            paint.style = Paint.Style.FILL
            paint.alpha = 255
            paint.shader = null
        }
        val innerInset = 5f * density
        if (vertical) rect.set(innerInset, highlightLeft + density, width - innerInset, highlightLeft + highlightWidth - density)
        else rect.set(highlightLeft + density, innerInset, highlightLeft + highlightWidth - density, height - innerInset)
        drawLens(canvas, true)
    }

    private fun drawLens(canvas: Canvas, selected: Boolean) {
        val radius = minOf(minOf(rect.width(), rect.height()) / 2f,
            if (segmentTrack) density * (if (selected) 22f else 26f) else Float.MAX_VALUE)
        if (radius <= 0f) return
        val touch = touchX
        val color = if (glass.night) 0xFF191923.toInt() else 0xFFF4F4FA.toInt()
        val base = when {
            selected && segmentTrack -> glass.primary
            selected -> Glass.shade(color, if (glass.night) 0.17f else -0.09f)
            segmentTrack -> Glass.shade(color, if (glass.night) 0.06f else -0.04f)
            else -> color
        }
        if (Build.VERSION.SDK_INT >= 33 && optics != null && sampled != null && canvas.isHardwareAccelerated) {
            val position = if (touch == null || vertical) lightX else ((touch - rect.centerX()) / (rect.width() / 2f)).coerceIn(-1f, 1f)
            paint.color = -1
            paint.shader = optics.lens(rect, radius, density, base, if (selected) 1f else 0f,
                position, if (touch == null) lightY else if (vertical) ((touch - rect.centerY()) / (rect.height() / 2f)).coerceIn(-1f, 1f) else -0.86f, touch != null, brightness,
                if (selected && segmentTrack) 0.86f else 0.69f)
            canvas.drawRoundRect(rect, radius, radius, paint)
            paint.shader = null
        } else {
            paint.color = base
            canvas.drawRoundRect(rect, radius, radius, paint)
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = density.coerceAtLeast(1f)
            paint.color = if (glass.night) 0x4DFFFFFF else 0x42000000
            canvas.drawRoundRect(rect, radius, radius, paint)
            paint.style = Paint.Style.FILL
        }
    }

    @android.annotation.TargetApi(33)
    private class Optics {
        private val shader = RuntimeShader("""
            uniform shader backdrop;
            uniform float4 bounds;
            uniform float3 material;
            uniform float4 lighting;
            uniform float3 tint;
            uniform float opacity;

            half4 main(float2 position) {
                float2 local = position - bounds.xy;
                float2 limits = bounds.zw - material.x;
                float2 curve = local - clamp(local, -limits, limits);
                float distance = length(curve);
                float2 normal = curve / max(distance, 0.01);
                float inset = material.x - distance;
                float edge = 1.0 - smoothstep(0.0, 9.0 * material.y, inset);
                float2 bent = position - normal * edge * edge * material.y * (3.8 + 2.2 * material.z);
                float b = material.y * (2.75 - material.z * 0.35);
                half3 sides = backdrop.eval(bent + float2(b, 0)).rgb + backdrop.eval(bent - float2(b, 0)).rgb +
                    backdrop.eval(bent + float2(0, b)).rgb + backdrop.eval(bent - float2(0, b)).rgb;
                half3 diagonals = backdrop.eval(bent + float2(b, b)).rgb + backdrop.eval(bent - float2(b, b)).rgb +
                    backdrop.eval(bent + float2(b, -b)).rgb + backdrop.eval(bent - float2(b, -b)).rgb;
                half3 scene = (backdrop.eval(bent).rgb * 4.0 + sides * 2.0 + diagonals) / 16.0;
                if (edge > 0.18) {
                    float2 split = normal * edge * material.y * 0.72;
                    scene.r = mix(scene.r, backdrop.eval(bent - split).r, edge * 0.25);
                    scene.b = mix(scene.b, backdrop.eval(bent + split).b, edge * 0.25);
                }
                half3 surface = mix(scene, half3(tint), opacity);
                float direction = dot(normal, normalize(lighting.xy + float2(0.001)));
                float focus = 1.0 - smoothstep(0.0, 1.3, abs(local.x / bounds.z - lighting.x));
                float glint = pow(max(direction, 0.0), 3.0) * mix(0.45, 1.0, focus);
                float rim = 1.0 - smoothstep(0.25 * material.y, 1.9 * material.y, inset);
                float shine = rim * (0.14 + glint * (0.40 + lighting.z * 0.14 + lighting.w * 0.20)) +
                    edge * glint * (0.08 + lighting.w * 0.05);
                return half4(mix(surface, half3(1.0), shine), 1.0);
            }
        """.trimIndent())

        fun setBackdrop(bitmap: Bitmap, width: Int, height: Int) {
            val source = BitmapShader(bitmap, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
            source.setFilterMode(BitmapShader.FILTER_MODE_LINEAR)
            source.setLocalMatrix(Matrix().apply { setScale(width.toFloat() / bitmap.width, height.toFloat() / bitmap.height) })
            shader.setInputShader("backdrop", source)
        }

        fun lens(rect: RectF, radius: Float, density: Float, color: Int, selected: Float,
                 lightX: Float, lightY: Float, touched: Boolean, brightness: Float, opacity: Float): Shader {
            shader.setFloatUniform("bounds", rect.centerX(), rect.centerY(), rect.width() / 2f, rect.height() / 2f)
            shader.setFloatUniform("material", radius, density, selected)
            shader.setFloatUniform("lighting", lightX, lightY, if (touched) 1f else 0f, brightness)
            shader.setFloatUniform("tint", (color shr 16 and 255) / 255f, (color shr 8 and 255) / 255f, (color and 255) / 255f)
            shader.setFloatUniform("opacity", opacity)
            return shader
        }
    }
}
