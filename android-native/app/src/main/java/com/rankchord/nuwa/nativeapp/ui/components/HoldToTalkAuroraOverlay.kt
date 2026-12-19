package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.service.SpeechUiState
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.sin

/**
 * 模块职责：“按住说话”（Hold-to-Talk）全宽底部极光声波反馈浮层组件。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 监听 `ChatViewModel.speechState`（来自 `SpeechService` 实时音量与状态），挂载于聊天底部层之上。
 * - 状态切换：录音正常态（蓝光极光 + 41 根对称双相位动态波形 + “松手发送，上滑取消”） -> 上滑取消态（平滑过渡至红光警示） ->
 *   松手转写态（“识别中” + 低幅行波微光动画，识别完成后自动触发 `sendHoldVoiceTranscript` 发送）。
 *
 * UI线程与渲染性能约束：
 * - 仅在 `isHoldToTalk && (isRecording || isTranscribing)` 为真时通过 `AnimatedVisibility` 挂载无限动画转换器，平时完全移出组合树，零后台帧消耗。
 * - 极光光晕与 41 根高斯钟形包络圆角柱状波形均在纯 `Canvas` 绘制阶段完成，无子微件树重组开销。
 */
@Composable
fun HoldToTalkAuroraOverlay(
    speechState: SpeechUiState,
    locale: AppLocale,
    modifier: Modifier = Modifier,
) {
    val visible = speechState.isHoldToTalk && (speechState.isRecording || speechState.isTranscribing)
    val isEn = locale == AppLocale.EN_US

    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(tween(180)) + slideInVertically(tween(220)) { it / 4 },
        exit = fadeOut(tween(180)) + slideOutVertically(tween(200)) { it / 5 },
        modifier = modifier.fillMaxWidth(),
    ) {
        val canceling = speechState.isHoldCanceling && speechState.isRecording
        val transcribing = speechState.isTranscribing

        val infinite = rememberInfiniteTransition(label = "auroraWave")
        val phase by infinite.animateFloat(
            initialValue = 0f,
            targetValue = (2.0 * PI).toFloat(),
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 900, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "wavePhase",
        )
        val secondaryPhase by infinite.animateFloat(
            initialValue = 0f,
            targetValue = (2.0 * PI).toFloat(),
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 1450, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "wavePhase2",
        )

        val smoothedLevel by animateFloatAsState(
            targetValue = if (transcribing) 0.16f else speechState.audioLevel.coerceIn(0.12f, 1f),
            animationSpec = tween(90),
            label = "smoothAudioLevel",
        )

        val coreColor by animateColorAsState(
            targetValue = if (canceling) Color(0xFFE0353B) else Color(0xFF2160FF),
            animationSpec = tween(180),
            label = "auroraCoreColor",
        )
        val midColor by animateColorAsState(
            targetValue = if (canceling) Color(0xCC8F1D24) else Color(0xD90E38A8),
            animationSpec = tween(180),
            label = "auroraMidColor",
        )
        val deepColor by animateColorAsState(
            targetValue = if (canceling) Color(0x663B0A10) else Color(0x7306184D),
            animationSpec = tween(180),
            label = "auroraDeepColor",
        )

        val caption = when {
            transcribing -> if (isEn) "Recognizing…" else "识别中"
            canceling -> if (isEn) "Release to cancel" else "松开手指，取消发送"
            else -> if (isEn) "Release to send, slide up to cancel" else "松手发送，上滑取消"
        }

        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(340.dp),
            contentAlignment = Alignment.BottomCenter,
        ) {
            // Ambient vertical + radial glowing blue aurora backdrop
            Canvas(modifier = Modifier.fillMaxSize()) {
                val w = size.width
                val h = size.height
                drawRect(
                    brush = Brush.verticalGradient(
                        0.00f to Color.Transparent,
                        0.32f to Color(0x1F051136),
                        0.58f to deepColor,
                        0.82f to midColor,
                        1.00f to coreColor,
                    )
                )
                val pulseRadius = w * (0.86f + 0.14f * smoothedLevel)
                drawCircle(
                    brush = Brush.radialGradient(
                        colors = listOf(
                            coreColor.copy(alpha = 0.85f),
                            midColor.copy(alpha = 0.42f),
                            Color.Transparent,
                        ),
                        center = Offset(w * 0.54f, h * 0.98f),
                        radius = pulseRadius.coerceAtLeast(1f),
                    ),
                    radius = pulseRadius,
                    center = Offset(w * 0.54f, h * 0.98f),
                )
            }

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .windowInsetsPadding(WindowInsets.navigationBars)
                    .padding(bottom = 54.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Bottom,
            ) {
                Text(
                    text = caption,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.Normal,
                    color = if (canceling) Color(0xFFFFD9D9) else Color.White.copy(alpha = 0.78f),
                )

                Spacer(modifier = Modifier.height(26.dp))

                // 41-bar symmetric white vertical waveform matching DeepSeek reference
                Canvas(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(36.dp),
                ) {
                    val barCount = 41
                    val barWidthPx = 2.3.dp.toPx()
                    val gapPx = 3.6.dp.toPx()
                    val totalWidth = barCount * barWidthPx + (barCount - 1) * gapPx
                    val startX = (size.width - totalWidth) / 2f
                    val centerY = size.height / 2f
                    val minBarH = 3.2.dp.toPx()
                    val maxBarH = 32.dp.toPx()
                    val half = (barCount - 1) / 2f

                    for (i in 0 until barCount) {
                        val normDist = abs(i - half) / half // 0 at center, 1 at outer edges
                        // Smooth bell-shaped envelope tapering cleanly at both ends
                        val envelope = exp(-2.6f * normDist * normDist)
                        val edgeAlpha = (1f - normDist * 0.78f).coerceIn(0.18f, 0.95f)

                        val barHeight = if (transcribing) {
                            val shimmer = 0.5f + 0.5f * sin(phase * 1.4f - i * 0.32f)
                            minBarH + (8.dp.toPx()) * envelope * shimmer
                        } else {
                            val wave1 = abs(sin(phase * 1.8f + i * 0.48f))
                            val wave2 = abs(cos(secondaryPhase * 1.3f - i * 0.31f))
                            val combinedWave = (0.58f * wave1 + 0.42f * wave2)
                            val dynamicFactor = (0.22f + 0.78f * smoothedLevel) * combinedWave
                            (minBarH + (maxBarH - minBarH) * envelope * dynamicFactor).coerceAtMost(maxBarH)
                        }

                        val x = startX + i * (barWidthPx + gapPx)
                        drawRoundRect(
                            color = Color.White.copy(alpha = edgeAlpha),
                            topLeft = Offset(x, centerY - barHeight / 2f),
                            size = Size(barWidthPx, barHeight),
                            cornerRadius = CornerRadius(barWidthPx / 2f, barWidthPx / 2f),
                        )
                    }
                }
            }
        }
    }
}
