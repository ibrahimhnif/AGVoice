package com.agvoice.android.ui

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.util.AttributeSet
import android.view.View
import kotlin.math.max
import kotlin.math.sin

/**
 * Lightweight 7-bar reactive audio waveform view used in both the Floating Pill HUD
 * and the Voice Keyboard IME.
 */
class WaveformBarsView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null
) : View(context, attrs) {

    private val barCount = 7
    private val barHeights = FloatArray(barCount) { 0.18f }
    private val weights = floatArrayOf(0.45f, 0.72f, 0.92f, 1.0f, 0.88f, 0.68f, 0.42f)

    private var targetLevel = 0f
    private var phase = 0f
    private var active = false

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#FF5A5F")
        style = Paint.Style.FILL
    }
    private val rect = RectF()

    fun setBarColor(color: Int) {
        paint.color = color
        invalidate()
    }

    fun setLevel(normalizedLevel: Float, isRecording: Boolean) {
        active = isRecording
        targetLevel = normalizedLevel.coerceIn(0f, 1f)
        phase += 0.45f
        for (i in 0 until barCount) {
            val desired = if (active) {
                val wave = 0.5f + 0.5f * sin(phase + i * 0.85f)
                val energy = max(0.18f, targetLevel * weights[i] * (0.65f + 0.35f * wave))
                energy.coerceIn(0.16f, 1.0f)
            } else {
                0.18f
            }
            barHeights[i] = barHeights[i] * 0.55f + desired * 0.45f
        }
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return

        val slotWidth = w / barCount
        val barWidth = (slotWidth * 0.48f).coerceAtLeast(3f)
        val radius = barWidth / 2f

        for (i in 0 until barCount) {
            val barH = (h * barHeights[i]).coerceAtLeast(barWidth)
            val cx = slotWidth * i + slotWidth / 2f
            val left = cx - barWidth / 2f
            val top = (h - barH) / 2f
            rect.set(left, top, left + barWidth, top + barH)
            canvas.drawRoundRect(rect, radius, radius, paint)
        }
    }
}
