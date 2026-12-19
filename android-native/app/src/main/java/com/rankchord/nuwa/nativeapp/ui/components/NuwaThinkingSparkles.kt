package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.Easing
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette

/**
 * 模块职责：原生 120fps 三星错位呼吸倾摆 AI 深度思考徽标组件（Tri-Sparkle Thinking Emblem）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`LiveReplyRows`（首包到达前等待占位）与 `ReplyProcessView`（深度思考折叠卡片头部）传入 `animating` 状态驱动动画或静止态。
 *
 * UI线程与渲染性能约束：
 * - 零帧分配绘制：三颗四角星共用同一个在半径 100 坐标系预构建的二次贝塞尔路径 [FourPointStarPath]，通过 `withTransform` 缩放旋转，每帧零 `Path` 对象分配。
 * - 全局单调时钟相位对齐：基于 `System.nanoTime()` / `withFrameNanos` 对公倍周期 44.8s（10 倍倾摆周期 = 20 倍呼吸周期）取模，
 *   确保消息从“等待首包”行切换为“思考过程折叠头”时三星相位无缝衔接、零跳帧。
 * - 零闲置开销：当 [animating] 变为 `false` 时，历经 220ms 平滑收敛回静止姿态后立即退出 `withFrameNanos` 协程循环，使历史消息列表滚动保持 0% 空转帧消耗。
 */
@Composable
fun NuwaThinkingSparkles(
    animating: Boolean,
    modifier: Modifier = Modifier,
    size: Dp = 20.dp,
    mainColor: Color? = null,
    subColor: Color? = null,
    muted: Boolean = false,
) {
    val palette = LocalNuwaPalette.current
    val resolvedMain = when {
        muted -> palette.labelTertiary
        mainColor != null -> mainColor
        palette.isDark -> palette.brandText
        else -> palette.brand
    }
    val resolvedSub = when {
        muted -> palette.labelTertiary.copy(alpha = 0.78f)
        subColor != null -> subColor
        else -> NuwaSparkleSubCyan
    }

    var clockSec by remember { mutableFloatStateOf(currentSparkleClockSec(System.nanoTime())) }
    var activeWeight by remember { mutableFloatStateOf(if (animating) 1f else 0f) }

    LaunchedEffect(animating) {
        if (animating) {
            var lastNanos = 0L
            while (true) {
                withFrameNanos { frameNanos ->
                    clockSec = currentSparkleClockSec(frameNanos)
                    if (activeWeight < 1f) {
                        val dt = if (lastNanos == 0L) 0.016f else ((frameNanos - lastNanos) / 1_000_000_000f).coerceIn(0.001f, 0.05f)
                        activeWeight = (activeWeight + dt / 0.18f).coerceAtMost(1f)
                    }
                    lastNanos = frameNanos
                }
            }
        } else if (activeWeight > 0f) {
            // Smooth 220ms exhale back to calm resting pose, then stop ticking completely.
            var lastNanos = 0L
            while (activeWeight > 0f) {
                withFrameNanos { frameNanos ->
                    clockSec = currentSparkleClockSec(frameNanos)
                    val dt = if (lastNanos == 0L) 0.016f else ((frameNanos - lastNanos) / 1_000_000_000f).coerceIn(0.001f, 0.05f)
                    activeWeight = (activeWeight - dt / 0.22f).coerceAtLeast(0f)
                    lastNanos = frameNanos
                }
            }
        }
    }

    Canvas(modifier = modifier.size(size)) {
        val viewScale = minOf(this.size.width, this.size.height) / VIEWBOX_SIZE
        val offsetX = (this.size.width - VIEWBOX_SIZE * viewScale) * 0.5f
        val offsetY = (this.size.height - VIEWBOX_SIZE * viewScale) * 0.5f

        val t = clockSec
        // Smooth ease-out weight when transitioning active <-> resting
        val w = activeWeight * activeWeight * (3f - 2f * activeWeight)

        for (i in SparkleSpecs.indices) {
            val spec = SparkleSpecs[i]
            val starColor = if (spec.useSubColor) resolvedSub else resolvedMain

            val scaleFactor: Float
            val alpha: Float
            val degrees: Float
            if (w <= 0.0001f) {
                scaleFactor = REST_SCALE
                alpha = REST_ALPHA
                degrees = 0f
            } else {
                val breathe = evalPingPong(t, spec.breatheNegDelaySec, BREATHE_PERIOD_SEC, BreatheEasing)
                val tilt = evalPingPong(t, spec.tiltNegDelaySec, TILT_PERIOD_SEC, TiltEasing)
                val animScale = BREATHE_MIN_SCALE + (BREATHE_MAX_SCALE - BREATHE_MIN_SCALE) * breathe
                val animAlpha = BREATHE_MIN_ALPHA + (BREATHE_MAX_ALPHA - BREATHE_MIN_ALPHA) * breathe
                val animDeg = spec.tiltStartDeg + (spec.tiltMidDeg - spec.tiltStartDeg) * tilt
                scaleFactor = REST_SCALE + (animScale - REST_SCALE) * w
                alpha = REST_ALPHA + (animAlpha - REST_ALPHA) * w
                degrees = animDeg * w
            }

            val cx = offsetX + (spec.viewX - VIEWBOX_MIN_X) * viewScale
            val cy = offsetY + (spec.viewY - VIEWBOX_MIN_Y) * viewScale
            val pathScale = (spec.radius * scaleFactor * viewScale) / STAR_PATH_RADIUS

            withTransform({
                translate(left = cx, top = cy)
                if (degrees != 0f) {
                    rotate(degrees = degrees, pivot = androidx.compose.ui.geometry.Offset.Zero)
                }
                scale(scaleX = pathScale, scaleY = pathScale, pivot = androidx.compose.ui.geometry.Offset.Zero)
            }) {
                drawPath(
                    path = FourPointStarPath,
                    color = starColor,
                    alpha = alpha,
                )
            }
        }
    }
}

private data class SparkleSpec(
    val viewX: Float,
    val viewY: Float,
    val radius: Float,
    val useSubColor: Boolean,
    val breatheNegDelaySec: Float,
    val tiltNegDelaySec: Float,
    val tiltStartDeg: Float,
    val tiltMidDeg: Float,
)

private val NuwaSparkleSubCyan = Color(0xFF38BDF8)

private const val VIEWBOX_MIN_X = 10f
private const val VIEWBOX_MIN_Y = 12f
private const val VIEWBOX_SIZE = 100f

private const val BREATHE_PERIOD_SEC = 2.24f
private const val TILT_PERIOD_SEC = 4.48f
private const val CLOCK_MODULO_NANOS = 44_800_000_000L // 10x tilt = 20x breathe

private const val BREATHE_MIN_SCALE = 0.68f
private const val BREATHE_MAX_SCALE = 1.10f
private const val BREATHE_MIN_ALPHA = 0.45f
private const val BREATHE_MAX_ALPHA = 0.97f

private const val REST_SCALE = 0.95f
private const val REST_ALPHA = 0.92f

private val BreatheEasing: Easing = CubicBezierEasing(0.45f, 0f, 0.55f, 1f)
private val TiltEasing: Easing = CubicBezierEasing(0.42f, 0f, 0.58f, 1f)

private val SparkleSpecs = arrayOf(
    // 1. 主星（左下大星）
    SparkleSpec(
        viewX = 49f,
        viewY = 67f,
        radius = 31f,
        useSubColor = false,
        breatheNegDelaySec = 0f,
        tiltNegDelaySec = 0f,
        tiltStartDeg = -9f,
        tiltMidDeg = 9f,
    ),
    // 2. 副星（右上中星）
    SparkleSpec(
        viewX = 83f,
        viewY = 41f,
        radius = 18f,
        useSubColor = true,
        breatheNegDelaySec = 1.60f,
        tiltNegDelaySec = 1.28f,
        tiltStartDeg = 12f,
        tiltMidDeg = -12f,
    ),
    // 3. 伴星（右下小星）
    SparkleSpec(
        viewX = 85f,
        viewY = 81f,
        radius = 12f,
        useSubColor = false,
        breatheNegDelaySec = 0.99f,
        tiltNegDelaySec = 2.50f,
        tiltStartDeg = -14f,
        tiltMidDeg = 14f,
    ),
)

private const val STAR_PATH_RADIUS = 100f

/**
 * High-precision four-point quadratic Bézier star built at radius 100 so Skia tessellation
 * stays razor-sharp at any display density (exact ratio 6.51/31 = 3.78/18 = 2.52/12 = 0.21).
 */
private val FourPointStarPath: Path = Path().apply {
    val r = STAR_PATH_RADIUS
    val k = r * 0.21f
    moveTo(0f, -r)
    quadraticTo(k, -k, r, 0f)
    quadraticTo(k, k, 0f, r)
    quadraticTo(-k, k, -r, 0f)
    quadraticTo(-k, -k, 0f, -r)
    close()
}

private fun currentSparkleClockSec(nanos: Long): Float {
    val mod = ((nanos % CLOCK_MODULO_NANOS) + CLOCK_MODULO_NANOS) % CLOCK_MODULO_NANOS
    return (mod / 1_000_000_000.0).toFloat()
}

private fun evalPingPong(elapsedSec: Float, negDelaySec: Float, periodSec: Float, easing: Easing): Float {
    val phase = (((elapsedSec + negDelaySec) % periodSec) + periodSec) % periodSec / periodSec
    return if (phase <= 0.5f) {
        easing.transform(phase * 2f)
    } else {
        1f - easing.transform((phase - 0.5f) * 2f)
    }
}
