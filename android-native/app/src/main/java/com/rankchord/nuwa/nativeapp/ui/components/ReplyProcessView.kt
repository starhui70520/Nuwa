package com.rankchord.nuwa.nativeapp.ui.components

import android.graphics.Bitmap
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.NorthEast
import androidx.compose.material.icons.rounded.Psychology
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.PlatformTextStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.PageAction
import com.rankchord.nuwa.nativeapp.model.RecalledMemory
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.ToolStepStatus
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.contextPressureColor
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaSheetTopDetent
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import java.net.URI
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 模块职责：AI 回复推理过程时间线（深度思考三态预览/展开、联网搜索与网页阅读步骤）、上下文压力环、历史记忆召回胶囊、分支切换器、压缩摘要分隔卡及全屏双指缩放图片灯箱。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen`、`ChatTimelineRows`、`LiveReplyRows` 将 `ReplyPresentation`、`ContextStats`、`MessageVersionInfo`、`CompactionSpan` 传入本模块各组件。
 * - 下游依赖：调用 [NativeMarkdownView] / [InlineMarkdownText] 渲染思考段落，调用 [FaviconLoader] 并发加载搜索来源站点图标，点击引用或来源时弹出 [SearchSourcesSheet]。
 *
 * UI线程、手势阻尼与重组性能约束：
 * - 流式思考防抖视窗（[LiveThinkingPreviewWindow]）：思考进行中默认锁定 152dp 最大高度，内部由 `withFrameNanos` + `snapshotFlow` 驱动单调向前平滑追帧滚动，
 *   追平后立即挂起（0% 空转 CPU），上下遮罩仅在绘制阶段改变 `graphicsLayer.alpha`，彻底消除长思考吐字引发的外层 `LazyColumn` 高度抖动。
 * - 增量思考分段（[LiveThoughtParagraphs]）：缓存已闭合的前序段落（`stableParas`），每帧仅切分并渐显末尾活跃段落，避免 5,000+ 字思考从下标 0 重复全量正则切分。
 * - 历史超长思考虚拟化（[LazyThoughtBlockRow] / [LazyToolStepRow]）：展开的历史思考步骤可拆解为独立 `LazyColumn` 子行，使上万字推理过程仅组合与绘制屏幕可见的 3~4 个块。
 */

// MARK: - Context Status Ring (Header Trigger)

/** 顶部导航栏上下文窗口压力进度环：空闲时按占用率映射绿/黄/橙/红圆弧，后台压缩进行中切换为品牌蓝无限旋转弧。 */
@Composable
fun ContextStatusRing(
    pressure: Double,
    compacting: Boolean,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val trackColor = palette.labelPrimary.copy(alpha = if (palette.isDark) 0.16f else 0.12f)
    val arcColor = if (compacting) palette.brand else contextPressureColor(pressure)

    if (compacting) {
        val spinTransition = rememberInfiniteTransition(label = "compactSpin")
        val spinAngle by spinTransition.animateFloat(
            initialValue = 0f,
            targetValue = 360f,
            animationSpec = infiniteRepeatable(tween(950, easing = LinearEasing), RepeatMode.Restart),
            label = "spinAngle",
        )
        Canvas(modifier = modifier.size(17.dp)) {
            val stroke = Stroke(width = 2.3.dp.toPx(), cap = StrokeCap.Round)
            drawCircle(color = trackColor, style = stroke)
            drawArc(
                color = arcColor,
                startAngle = spinAngle - 90f,
                sweepAngle = 126f,
                useCenter = false,
                style = stroke,
            )
        }
    } else {
        val sweep = (max(0.08, pressure.coerceIn(0.0, 1.0)) * 360.0).toFloat()
        Canvas(modifier = modifier.size(17.dp)) {
            val stroke = Stroke(width = 2.3.dp.toPx(), cap = StrokeCap.Round)
            drawCircle(color = trackColor, style = stroke)
            drawArc(
                color = arcColor,
                startAngle = -90f,
                sweepAngle = sweep,
                useCenter = false,
                style = stroke,
            )
        }
    }
}

// MARK: - Recalled Memory Pill

/** 助手回复顶部的本地 0ms 历史压缩记忆召回提示胶囊（展示本轮自动召回的原始轮次编号）。 */
@Composable
fun RecalledMemoryPill(
    recalled: RecalledMemory,
    locale: AppLocale,
) {
    val palette = LocalNuwaPalette.current
    if (recalled.roundNumbers.isEmpty()) return
    val roundsLabel = recalled.roundNumbers.joinToString("、")
    val text = L10n.t("recalledMemoryBadge", locale).replace("{rounds}", roundsLabel)
    Row(
        modifier = Modifier
            .clip(CircleShape)
            .background(palette.brand.copy(alpha = 0.11f))
            .padding(horizontal = 10.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        Icon(
            imageVector = Icons.Rounded.History,
            contentDescription = null,
            tint = palette.brandText,
            modifier = Modifier.size(13.dp),
        )
        Text(
            text = text,
            fontSize = 12.sp,
            fontWeight = FontWeight.Medium,
            color = palette.brandText,
        )
    }
}

// MARK: - Reply Process View (DeepSeek-Style Live Fading Preview Window + Full Expandable Disclosure)

/** 深度思考与工具调用区域的展示状态：折叠态（`COLLAPSED`）、流式固定窗预览态（`PREVIEW`）与完整展开态（`EXPANDED`）。 */
enum class ThinkingDisplayMode {
    COLLAPSED,
    PREVIEW,
    EXPANDED,
}

private val THOUGHT_PARAGRAPH_SPLIT_REGEX = Regex("""\n{2,}""")

internal fun resolveThinkingDisplayMode(
    presentation: ReplyPresentation,
    modeOverride: ThinkingDisplayMode?,
    alwaysExpandThinking: Boolean,
    classicUi: Boolean = false,
): ThinkingDisplayMode = when {
    !presentation.hasDisclosure -> ThinkingDisplayMode.EXPANDED
    modeOverride == ThinkingDisplayMode.EXPANDED -> ThinkingDisplayMode.EXPANDED
    modeOverride == ThinkingDisplayMode.COLLAPSED -> ThinkingDisplayMode.COLLAPSED
    classicUi || alwaysExpandThinking -> ThinkingDisplayMode.EXPANDED
    presentation.processing -> ThinkingDisplayMode.PREVIEW
    else -> ThinkingDisplayMode.COLLAPSED
}

/**
 * Classic v0.1.39 3-dot staggered fading waiting indicator shown before the first token arrives.
 */
@Composable
internal fun ClassicWaitingDots(modifier: Modifier = Modifier) {
    val palette = LocalNuwaPalette.current
    val transition = rememberInfiniteTransition(label = "classicWaitDots")
    val phase by transition.animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(tween(900, easing = LinearEasing), RepeatMode.Restart),
        label = "classicWaitPhase",
    )
    Row(
        modifier = modifier.height(34.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        for (idx in 0 until 3) {
            val shifted = (phase - idx * 0.12f + 1f) % 1f
            val dotAlpha = when {
                shifted < 0.33f -> 0.30f + (shifted / 0.33f) * 0.70f
                shifted < 0.66f -> 1.0f
                else -> 1.0f - ((shifted - 0.66f) / 0.34f) * 0.70f
            }.coerceIn(0.30f, 1.0f)
            Box(
                modifier = Modifier
                    .size(6.dp)
                    .graphicsLayer { alpha = dotAlpha }
                    .clip(CircleShape)
                    .background(palette.labelDimmed)
            )
        }
    }
}

/**
 * 助手回复的思考与联网工具执行过程主组件：
 * 根据流式进行态、用户手动折叠覆盖及全局“始终展开思考”/经典 UI 偏好自动裁决三态视图，折叠态下仍单独外露联网搜索结果入口行。
 */
@Composable
fun ReplyProcessView(
    presentation: ReplyPresentation,
    locale: AppLocale,
    baseFontSizeSp: Float,
    modeOverride: ThinkingDisplayMode?,
    alwaysExpandThinking: Boolean = false,
    renderExpandedStepsInline: Boolean = true,
    onChangeMode: (ThinkingDisplayMode) -> Unit,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    if (!presentation.hasDisclosure && presentation.steps.isEmpty()) return

    val effectiveMode = resolveThinkingDisplayMode(
        presentation = presentation,
        modeOverride = modeOverride,
        alwaysExpandThinking = alwaysExpandThinking,
        classicUi = classicUi,
    )

    // Preserve the last visible body mode while AnimatedVisibility is collapsing so it never flashes open during exit.
    var lastVisibleMode by remember { mutableStateOf(ThinkingDisplayMode.PREVIEW) }
    if (effectiveMode != ThinkingDisplayMode.COLLAPSED) {
        lastVisibleMode = effectiveMode
    }

    val chevronRotation by animateFloatAsState(
        targetValue = when (effectiveMode) {
            ThinkingDisplayMode.COLLAPSED -> 0f
            ThinkingDisplayMode.PREVIEW -> 90f
            ThinkingDisplayMode.EXPANDED -> -90f
        },
        animationSpec = tween(180),
        label = "chevron",
    )

    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (presentation.hasDisclosure) {
            val activeStep = presentation.steps.lastOrNull()
            val headerLabel = if (presentation.processing) {
                when (activeStep) {
                    is ReplyStep.Search -> if (activeStep.isImage) L10n.t("imageSearching", locale) else L10n.t("searchingNow", locale)
                    is ReplyStep.Pages -> L10n.t("readingLink", locale)
                    else -> L10n.t("thinkingNow", locale)
                }
            } else {
                val secs = presentation.totalThinkingSeconds
                when {
                    secs != null && secs >= 0.5 -> {
                        val n = max(1, secs.roundToInt())
                        L10n.count(n, "messageThinkDuration", "messageThinkDurationPlural", locale)
                    }
                    presentation.answer.isBlank() -> L10n.t("messageThinkStopped", locale)
                    else -> L10n.t("thinking", locale)
                }
            }

            Row(
                modifier = Modifier
                    .heightIn(min = 34.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .clickable {
                        val next = when (effectiveMode) {
                            ThinkingDisplayMode.COLLAPSED -> ThinkingDisplayMode.EXPANDED
                            ThinkingDisplayMode.PREVIEW -> ThinkingDisplayMode.EXPANDED
                            ThinkingDisplayMode.EXPANDED -> if (presentation.processing && !alwaysExpandThinking && !classicUi) {
                                ThinkingDisplayMode.PREVIEW
                            } else {
                                ThinkingDisplayMode.COLLAPSED
                            }
                        }
                        onChangeMode(next)
                    }
                    .padding(vertical = 4.dp, horizontal = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (classicUi) {
                    val stoppedMuted = !presentation.processing && presentation.answer.isBlank()
                    Icon(
                        imageVector = ClassicWebViewIcons.ThinkOutline16,
                        contentDescription = null,
                        tint = if (stoppedMuted) palette.labelTertiary else palette.brand,
                        modifier = Modifier.size(16.dp),
                    )
                } else {
                    NuwaThinkingSparkles(
                        animating = presentation.processing,
                        size = 20.dp,
                        muted = !presentation.processing && presentation.answer.isBlank(),
                    )
                }
                ActivityShimmerText(
                    text = headerLabel,
                    shimmering = presentation.processing,
                    fontSizeSp = if (classicUi) baseFontSizeSp else baseFontSizeSp * 0.9375f,
                    fontWeight = if (classicUi) FontWeight.Normal else FontWeight.Medium,
                )
                if (classicUi) {
                    Icon(
                        imageVector = if (effectiveMode == ThinkingDisplayMode.COLLAPSED) {
                            ClassicWebViewIcons.ChevronRightOutline14
                        } else {
                            ClassicWebViewIcons.ChevronDownOutline14
                        },
                        contentDescription = null,
                        tint = palette.labelSecondary,
                        modifier = Modifier.size(14.dp),
                    )
                } else {
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.KeyboardArrowRight,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier
                            .size(16.dp)
                            .rotate(chevronRotation),
                    )
                }
            }
        }

        val showBody = (!presentation.hasDisclosure || effectiveMode != ThinkingDisplayMode.COLLAPSED) &&
            presentation.steps.isNotEmpty() &&
            (renderExpandedStepsInline || effectiveMode == ThinkingDisplayMode.PREVIEW)
        AnimatedVisibility(
            visible = showBody,
            enter = fadeIn(tween(180)) + expandVertically(animationSpec = tween(220), expandFrom = Alignment.Top),
            exit = fadeOut(tween(150)) + shrinkVertically(animationSpec = tween(220), shrinkTowards = Alignment.Top),
        ) {
            val renderedMode = if (effectiveMode != ThinkingDisplayMode.COLLAPSED) effectiveMode else lastVisibleMode
            if (renderedMode == ThinkingDisplayMode.PREVIEW) {
                LiveThinkingPreviewWindow(
                    presentation = presentation,
                    locale = locale,
                    baseFontSizeSp = baseFontSizeSp,
                    onTapToExpand = { onChangeMode(ThinkingDisplayMode.EXPANDED) },
                    onOpenSources = onOpenSources,
                    onOpenUrl = onOpenUrl,
                )
            } else {
                // Intentionally omit animateContentSize here: live expanded thinking grows smoothly
                // on every wrapped line without restarting a 200ms height tween that fights LazyColumn auto-scroll.
                Column(
                    modifier = Modifier.fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    ThinkingStepsTimeline(
                        presentation = presentation,
                        locale = locale,
                        baseFontSizeSp = baseFontSizeSp,
                        useMonotonicLiveText = false,
                        onOpenSources = onOpenSources,
                        onOpenUrl = onOpenUrl,
                    )
                }
            }
        }

        if (presentation.hasDisclosure && effectiveMode == ThinkingDisplayMode.COLLAPSED) {
            val collapsedSearches = presentation.steps.filterIsInstance<ReplyStep.Search>()
            for (searchStep in collapsedSearches) {
                SearchStepRow(
                    step = searchStep,
                    locale = locale,
                    fontSizeSp = baseFontSizeSp * 0.875f,
                    onOpenSources = { onOpenSources(searchStep.results) },
                )
            }
        }
    }
}

/**
 * Fixed-max-height (~6 lines) calm preview window shown during active thinking (inspired by DeepSeek).
 *
 * - Outer height locks at 152dp once filled so the surrounding LazyColumn never shifts or jitters.
 * - Inner scroll smoothly glides forward on VSync with 0% CPU when caught up.
 * - Soft top & bottom fade masks dissolve scrolled lines smoothly into [palette.chatBackground].
 * - Tapping anywhere on the preview expands to the full thinking trace.
 */
@Composable
private fun LiveThinkingPreviewWindow(
    presentation: ReplyPresentation,
    locale: AppLocale,
    baseFontSizeSp: Float,
    onTapToExpand: () -> Unit,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val previewScrollState = rememberScrollState()

    // Oil-smooth VSync upward glide inside the fixed-height window (strictly monotonic forward -> zero bounce/jitter!)
    LaunchedEffect(Unit) {
        // If returning from EXPANDED -> PREVIEW mid-thought, start cleanly at the latest line instead of fast-forwarding from 0.
        withFrameNanos { }
        if (previewScrollState.maxValue > 0 && previewScrollState.value == 0) {
            previewScrollState.scrollTo(previewScrollState.maxValue)
        }
        while (true) {
            if (previewScrollState.value >= previewScrollState.maxValue) {
                snapshotFlow { previewScrollState.maxValue > previewScrollState.value }.first { it }
            }
            withFrameNanos { }
            val diff = previewScrollState.maxValue - previewScrollState.value
            if (diff > 0) {
                val step = (diff * 0.20f).coerceAtLeast(1.2f).coerceAtMost(diff.toFloat())
                previewScrollState.dispatchRawDelta(step)
            }
        }
    }

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(max = 152.dp)
            .clipToBounds()
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                onClick = onTapToExpand,
            ),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(previewScrollState, enabled = false)
                .padding(top = 4.dp, bottom = 14.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            ThinkingStepsTimeline(
                presentation = presentation,
                locale = locale,
                baseFontSizeSp = baseFontSizeSp,
                useMonotonicLiveText = true,
                onOpenSources = onOpenSources,
                onOpenUrl = onOpenUrl,
            )
        }

        // Top fade mask (pure draw-phase alpha -> zero recompositions during 120fps preview glide)
        Box(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .fillMaxWidth()
                .height(28.dp)
                .graphicsLayer {
                    alpha = (previewScrollState.value / 28f).coerceIn(0f, 1f)
                }
                .background(
                    Brush.verticalGradient(
                        colors = listOf(
                            palette.chatBackground,
                            palette.chatBackground.copy(alpha = 0.72f),
                            Color.Transparent,
                        )
                    )
                ),
        )

        // Bottom fade mask (softly feathers incoming lines once the preview window is scrolling)
        Box(
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .height(22.dp)
                .graphicsLayer {
                    alpha = (previewScrollState.maxValue / 24f).coerceIn(0f, 1f)
                }
                .background(
                    Brush.verticalGradient(
                        colors = listOf(
                            Color.Transparent,
                            palette.chatBackground.copy(alpha = 0.65f),
                            palette.chatBackground,
                        )
                    )
                ),
        )
    }
}

@Composable
private fun ThinkingStepsTimeline(
    presentation: ReplyPresentation,
    locale: AppLocale,
    baseFontSizeSp: Float,
    useMonotonicLiveText: Boolean,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    presentation.steps.forEachIndexed { idx, step ->
        val isLast = idx == presentation.steps.lastIndex
        val hasNext = idx < presentation.steps.lastIndex
        val isThoughtBody = step is ReplyStep.Thought || step is ReplyStep.Preamble
        val drawConnector = hasNext || (classicUi && isThoughtBody)
        val connectorColor = if (classicUi) palette.labelDimmed else palette.controlBorder
        val isSearchStep = step is ReplyStep.Search
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .then(
                    if (drawConnector) {
                        Modifier.drawBehind {
                            val lineX = if (classicUi) 7.5.dp.toPx() else 8.dp.toPx()
                            val startY = if (isSearchStep) {
                                (size.height / 2f + 10.dp.toPx()).coerceAtLeast(24.dp.toPx())
                            } else {
                                22.dp.toPx()
                            }
                            val endY = if (hasNext) size.height + 4.dp.toPx() else (size.height - 4.dp.toPx())
                            if (endY > startY) {
                                drawLine(
                                    color = connectorColor,
                                    start = Offset(lineX, startY),
                                    end = Offset(lineX, endY),
                                    strokeWidth = 1.dp.toPx(),
                                )
                            }
                        }
                    } else {
                        Modifier
                    }
                ),
        ) {
            when (step) {
                is ReplyStep.Thought -> {
                    ThoughtStepRow(
                        text = step.text,
                        isActive = presentation.processing && isLast,
                        useMonotonicLiveText = useMonotonicLiveText || (presentation.processing && isLast),
                        fontSizeSp = baseFontSizeSp * 0.875f,
                    )
                }
                is ReplyStep.Preamble -> {
                    ThoughtStepRow(
                        text = step.text,
                        isActive = presentation.processing && isLast,
                        useMonotonicLiveText = useMonotonicLiveText || (presentation.processing && isLast),
                        fontSizeSp = baseFontSizeSp * 0.875f,
                    )
                }
                is ReplyStep.Search -> {
                    SearchStepRow(
                        step = step,
                        locale = locale,
                        fontSizeSp = baseFontSizeSp * 0.875f,
                        onOpenSources = { onOpenSources(step.results) },
                    )
                }
                is ReplyStep.Pages -> {
                    PageStepRow(
                        step = step,
                        locale = locale,
                        fontSizeSp = baseFontSizeSp * 0.875f,
                        onOpenUrl = onOpenUrl,
                    )
                }
            }
        }
    }
}

@Suppress("DEPRECATION")
private fun nuwaCenteredSingleLineStyle(
    fontSizeSp: Float,
    fontWeight: FontWeight = FontWeight.Normal,
    lineHeightSp: Float = fontSizeSp * 1.15f,
    textAlign: TextAlign = TextAlign.Unspecified,
): TextStyle = TextStyle(
    fontSize = fontSizeSp.sp,
    lineHeight = lineHeightSp.sp,
    fontWeight = fontWeight,
    textAlign = textAlign,
    platformStyle = PlatformTextStyle(includeFontPadding = false),
    lineHeightStyle = LineHeightStyle(
        alignment = LineHeightStyle.Alignment.Center,
        trim = LineHeightStyle.Trim.Both,
    ),
)

@Composable
internal fun ActivityShimmerText(
    text: String,
    shimmering: Boolean,
    fontSizeSp: Float,
    fontWeight: FontWeight = FontWeight.Normal,
) {
    val palette = LocalNuwaPalette.current
    val baseStyle = nuwaCenteredSingleLineStyle(fontSizeSp = fontSizeSp, fontWeight = fontWeight)
    if (!shimmering) {
        Text(
            text = text,
            style = baseStyle,
            color = palette.labelSecondary,
        )
        return
    }
    val visualTier = com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier.current
    if (visualTier == com.rankchord.nuwa.nativeapp.model.NuwaVisualTier.SMOOTH) {
        val transition = rememberInfiniteTransition(label = "smoothPulse")
        val alpha by transition.animateFloat(
            initialValue = 0.55f,
            targetValue = 1.0f,
            animationSpec = infiniteRepeatable(tween(900, easing = LinearEasing), RepeatMode.Reverse),
            label = "smoothPulseAlpha",
        )
        Text(
            text = text,
            style = baseStyle,
            color = palette.labelSecondary,
            modifier = Modifier.graphicsLayer { this.alpha = alpha },
        )
        return
    }
    val transition = rememberInfiniteTransition(label = "shimmer")
    val shift by transition.animateFloat(
        initialValue = -120f,
        targetValue = 360f,
        animationSpec = infiniteRepeatable(tween(2000, easing = LinearEasing), RepeatMode.Restart),
        label = "shimmerShift",
    )
    val brush = Brush.linearGradient(
        colors = listOf(palette.labelSecondary, palette.labelPrimary, palette.labelSecondary),
        start = Offset(shift, 0f),
        end = Offset(shift + 120f, 0f),
    )
    Text(
        text = text,
        style = baseStyle.copy(brush = brush),
    )
}

@Composable
private fun ThoughtStepRow(
    text: String,
    isActive: Boolean,
    useMonotonicLiveText: Boolean,
    fontSizeSp: Float,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Box(
            modifier = Modifier
                .size(width = 16.dp, height = 21.dp),
            contentAlignment = Alignment.Center,
        ) {
            val dotScale = if (classicUi && isActive) {
                val pulse = rememberInfiniteTransition(label = "classicDotPulse")
                val s by pulse.animateFloat(
                    initialValue = 1.0f,
                    targetValue = 1.3f,
                    animationSpec = infiniteRepeatable(tween(500), RepeatMode.Reverse),
                    label = "classicDotScale",
                )
                s
            } else 1f
            Box(
                modifier = Modifier
                    .size(5.dp)
                    .graphicsLayer {
                        scaleX = dotScale
                        scaleY = dotScale
                    }
                    .clip(CircleShape)
                    .background(
                        when {
                            isActive -> if (classicUi) palette.brand else palette.brandText
                            else -> palette.labelTertiary
                        }
                    )
            )
        }
        if (useMonotonicLiveText) {
            LiveThoughtParagraphs(
                text = text,
                isActive = isActive,
                fontSizeSp = fontSizeSp,
                modifier = Modifier.weight(1f),
            )
        } else {
            NativeMarkdownView(
                markdown = text,
                baseTextSizeSp = fontSizeSp,
                textColor = palette.labelSecondary,
                selectable = false,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

/**
 * Incremental O(1)-tail thought paragraph renderer used during live streaming:
 * - Caches completed paragraphs so a 5,000-char thought never re-splits from index 0 on every character tick.
 * - Uses pure Compose [InlineMarkdownText] (no async AndroidView re-measure and no block-type spacing flips)
 *   with smooth 210ms per-character fade-in on only the active last paragraph, eliminating vertical jitter.
 */
@Composable
private fun LiveThoughtParagraphs(
    text: String,
    isActive: Boolean,
    fontSizeSp: Float,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val paraCache = remember {
        object {
            var stableLen = 0
            var stableTailSig = ""
            var stableParas: List<String> = emptyList()
        }
    }
    val paragraphs = remember(text) {
        val clean = text.trimEnd('\n', '\r')
        if (clean.isEmpty()) {
            paraCache.stableLen = 0
            paraCache.stableTailSig = ""
            paraCache.stableParas = emptyList()
            emptyList()
        } else {
            val splitIdx = clean.lastIndexOf("\n\n")
            if (splitIdx < 0) {
                paraCache.stableLen = 0
                paraCache.stableTailSig = ""
                paraCache.stableParas = emptyList()
                listOf(clean.replace("\r\n", "\n").replace('\r', '\n'))
            } else {
                val stableEnd = splitIdx + 2
                val tail = clean.substring(stableEnd).replace("\r\n", "\n").replace('\r', '\n').trim('\n')
                val matchesPrev = paraCache.stableLen > 0 &&
                    stableEnd >= paraCache.stableLen &&
                    paraCache.stableTailSig.isNotEmpty() &&
                    clean.regionMatches(paraCache.stableLen - paraCache.stableTailSig.length, paraCache.stableTailSig, 0, paraCache.stableTailSig.length)
                if (matchesPrev && stableEnd > paraCache.stableLen) {
                    val delta = clean.substring(paraCache.stableLen, stableEnd)
                        .replace("\r\n", "\n")
                        .replace('\r', '\n')
                    val added = delta.split(THOUGHT_PARAGRAPH_SPLIT_REGEX)
                        .map { it.trim('\n') }
                        .filter { it.isNotEmpty() }
                    if (added.isNotEmpty()) {
                        paraCache.stableParas = paraCache.stableParas + added
                    }
                    paraCache.stableLen = stableEnd
                    paraCache.stableTailSig = clean.substring((stableEnd - 32).coerceAtLeast(0), stableEnd)
                } else if (!matchesPrev) {
                    val prefix = clean.substring(0, stableEnd)
                        .replace("\r\n", "\n")
                        .replace('\r', '\n')
                    paraCache.stableParas = prefix.split(THOUGHT_PARAGRAPH_SPLIT_REGEX)
                        .map { it.trim('\n') }
                        .filter { it.isNotEmpty() }
                    paraCache.stableLen = stableEnd
                    paraCache.stableTailSig = clean.substring((stableEnd - 32).coerceAtLeast(0), stableEnd)
                }
                if (tail.isEmpty()) paraCache.stableParas else paraCache.stableParas + tail
            }
        }
    }
    val fontScale = LocalNuwaFontScale.current
    Column(
        modifier = modifier,
        verticalArrangement = Arrangement.spacedBy((12f * fontScale).dp),
    ) {
        paragraphs.forEachIndexed { idx, para ->
            key(idx) {
                val isTail = isActive && idx == paragraphs.lastIndex
                InlineMarkdownText(
                    raw = para,
                    useClassicTextView = false,
                    baseTextSizeSp = fontSizeSp,
                    textColor = palette.labelSecondary,
                    selectable = false,
                    streamingFade = isTail,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
    }
}

/**
 * Lazy-flattened single Markdown block of an expanded historical thinking step.
 * Emitted as an individual LazyColumn row so 4,000–20,000+ char reasoning traces
 * compose, lay out, and issue Skia draw commands strictly for the 3–4 blocks visible on screen.
 */
@Composable
internal fun LazyThoughtBlockRow(
    block: NuwaMdBlock,
    isFirstInStep: Boolean,
    drawRailAbove: Boolean,
    drawRailBelow: Boolean,
    topPadding: Dp,
    baseFontSizeSp: Float,
    blinkAlphaProvider: (() -> Float)? = null,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val connectorColor = if (classicUi) palette.labelDimmed else palette.controlBorder
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .then(
                if (drawRailAbove || drawRailBelow) {
                    Modifier.drawBehind {
                        val lineX = if (classicUi) 7.5.dp.toPx() else 8.dp.toPx()
                        val topPadPx = topPadding.toPx()
                        val startY = if (drawRailAbove) 0f else (topPadPx + 22.dp.toPx())
                        val endY = if (drawRailBelow) size.height else (topPadPx + 10.dp.toPx())
                        if (endY > startY) {
                            drawLine(
                                color = connectorColor,
                                start = Offset(lineX, startY),
                                end = Offset(lineX, endY),
                                strokeWidth = 1.dp.toPx(),
                            )
                        }
                    }
                } else {
                    Modifier
                }
            )
            .padding(top = topPadding),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(top = if (isFirstInStep) 4.dp else 0.dp, bottom = 0.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.Top,
        ) {
            if (isFirstInStep) {
                Box(
                    modifier = Modifier.size(width = 16.dp, height = 21.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Box(
                        modifier = Modifier
                            .size(5.dp)
                            .clip(CircleShape)
                            .background(palette.labelTertiary)
                    )
                }
            } else {
                Spacer(modifier = Modifier.width(16.dp))
            }
            Box(
                modifier = Modifier
                    .weight(1f)
                    .then(
                        if (blinkAlphaProvider != null) {
                            Modifier.drawBehind {
                                val a = blinkAlphaProvider()
                                if (a > 0.004f) {
                                    val hPad = 8.dp.toPx()
                                    val vPad = 5.dp.toPx()
                                    val r = 10.dp.toPx()
                                    drawRoundRect(
                                        color = palette.brand.copy(alpha = (if (palette.isDark) 0.24f else 0.14f) * a),
                                        topLeft = Offset(-hPad, -vPad),
                                        size = androidx.compose.ui.geometry.Size(
                                            width = size.width + hPad * 2f,
                                            height = size.height + vPad * 2f,
                                        ),
                                        cornerRadius = androidx.compose.ui.geometry.CornerRadius(r, r),
                                    )
                                }
                            }
                        } else {
                            Modifier
                        }
                    ),
            ) {
                RenderNuwaMdBlock(
                    block = block,
                    baseTextSizeSp = baseFontSizeSp * 0.875f,
                    textColor = palette.labelSecondary,
                    selectable = false,
                )
            }
        }
    }
}

/**
 * Lazy-flattened Search / Pages tool step row inside an expanded historical thinking trace.
 */
@Composable
internal fun LazyToolStepRow(
    step: ReplyStep,
    hasNextStep: Boolean,
    topPadding: Dp,
    locale: AppLocale,
    baseFontSizeSp: Float,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val connectorColor = if (classicUi) palette.labelDimmed else palette.controlBorder
    val isSearchStep = step is ReplyStep.Search
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .then(
                if (hasNextStep) {
                    Modifier.drawBehind {
                        val lineX = if (classicUi) 7.5.dp.toPx() else 8.dp.toPx()
                        val topPadPx = topPadding.toPx()
                        val contentH = (size.height - topPadPx).coerceAtLeast(0f)
                        val startY = topPadPx + if (isSearchStep) {
                            (contentH / 2f + 10.dp.toPx()).coerceAtLeast(24.dp.toPx())
                        } else {
                            22.dp.toPx()
                        }
                        val endY = size.height
                        if (endY > startY) {
                            drawLine(
                                color = connectorColor,
                                start = Offset(lineX, startY),
                                end = Offset(lineX, endY),
                                strokeWidth = 1.dp.toPx(),
                            )
                        }
                    }
                } else {
                    Modifier
                }
            )
            .padding(top = topPadding),
    ) {
        when (step) {
            is ReplyStep.Search -> SearchStepRow(
                step = step,
                locale = locale,
                fontSizeSp = baseFontSizeSp * 0.875f,
                onOpenSources = { onOpenSources(step.results) },
            )
            is ReplyStep.Pages -> PageStepRow(
                step = step,
                locale = locale,
                fontSizeSp = baseFontSizeSp * 0.875f,
                onOpenUrl = onOpenUrl,
            )
            else -> Unit
        }
    }
}

@Composable
private fun SearchStepRow(
    step: ReplyStep.Search,
    locale: AppLocale,
    fontSizeSp: Float,
    onOpenSources: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    var queryIdx by remember(step.queries) { mutableIntStateOf(0) }
    LaunchedEffect(step.status, step.queries) {
        if (step.status == ToolStepStatus.ACTIVE && step.queries.size > 1) {
            while (true) {
                delay(2000)
                queryIdx = (queryIdx + 1) % step.queries.size
            }
        }
    }

    LaunchedEffect(step.status, step.results) {
        if (step.status == ToolStepStatus.DONE && step.results.isNotEmpty()) {
            prefetchFavicons(step.results.take(8))
        }
    }

    val clickableModifier = if (step.status == ToolStepStatus.DONE && step.results.isNotEmpty()) {
        Modifier
            .clip(RoundedCornerShape(8.dp))
            .clickable(onClick = onOpenSources)
    } else Modifier

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 34.dp)
            .then(clickableModifier)
            .padding(vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        val classicUi = LocalNuwaClassicUi.current
        Box(
            modifier = Modifier.width(16.dp),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = if (classicUi) {
                    if (step.status == ToolStepStatus.FAILED) ClassicWebViewIcons.SearchWarningOutline16 else ClassicWebViewIcons.SearchOutline16
                } else {
                    if (step.status == ToolStepStatus.FAILED) Icons.Rounded.WarningAmber else Icons.Rounded.Search
                },
                contentDescription = null,
                tint = if (!classicUi && step.status == ToolStepStatus.FAILED) palette.amber else palette.labelSecondary,
                modifier = Modifier.size(if (classicUi) 14.dp else 16.dp),
            )
        }
        when (step.status) {
            ToolStepStatus.ACTIVE -> {
                val activeQuery = step.queries.getOrNull(queryIdx)
                if (!activeQuery.isNullOrBlank()) {
                    ActivityShimmerText(
                        text = "${L10n.t("toolSearchIntro", locale)} $activeQuery",
                        shimmering = true,
                        fontSizeSp = fontSizeSp,
                    )
                } else {
                    ActivityShimmerText(
                        text = if (step.isImage) L10n.t("imageSearching", locale) else L10n.t("messageSearching", locale),
                        shimmering = true,
                        fontSizeSp = fontSizeSp,
                    )
                }
            }
            ToolStepStatus.FAILED -> {
                Text(
                    text = L10n.t("toolSearchFail", locale),
                    style = nuwaCenteredSingleLineStyle(fontSizeSp = fontSizeSp),
                    color = palette.labelSecondary,
                )
            }
            ToolStepStatus.DONE -> {
                if (step.results.isEmpty()) {
                    Text(
                        text = L10n.t("toolSearchNoResult", locale),
                        style = nuwaCenteredSingleLineStyle(fontSizeSp = fontSizeSp),
                        color = palette.labelSecondary,
                    )
                } else {
                    Text(
                        text = L10n.count(step.results.size, "toolSearch1Result", "toolSearchResults", locale),
                        style = nuwaCenteredSingleLineStyle(fontSizeSp = fontSizeSp),
                        color = palette.labelSecondary,
                    )
                    SourceBadgesOverlap(items = step.results.take(4))
                }
            }
        }
    }
}

@Composable
private fun PageStepRow(
    step: ReplyStep.Pages,
    locale: AppLocale,
    fontSizeSp: Float,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    var showAll by remember(step.id) { mutableStateOf(false) }
    val headerText = when (step.action) {
        PageAction.FIND -> L10n.t("toolFindIntro", locale)
        PageAction.READ -> L10n.t("readingLink", locale)
        PageAction.OPEN -> L10n.count(step.items.size, "toolOpenOneIntro", "toolOpensIntro", locale)
    }
    val allFailed = step.items.isNotEmpty() && step.items.all { it.status == ToolStepStatus.FAILED }
    val icon = if (classicUi) {
        when (step.action) {
            PageAction.FIND -> ClassicWebViewIcons.SearchOutline16
            PageAction.READ -> ClassicWebViewIcons.LinkOutline16
            PageAction.OPEN -> if (allFailed) ClassicWebViewIcons.BrowseWarningOutline16 else ClassicWebViewIcons.BrowseOutline16
        }
    } else {
        when (step.action) {
            PageAction.FIND -> Icons.Rounded.Search
            PageAction.READ -> Icons.Rounded.Link
            PageAction.OPEN -> Icons.Rounded.Language
        }
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Box(
            modifier = Modifier
                .width(16.dp)
                .padding(top = 2.dp),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = palette.labelSecondary,
                modifier = Modifier.size(if (classicUi) 14.dp else 16.dp),
            )
        }
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val anyActive = step.items.any { it.status == ToolStepStatus.ACTIVE }
            ActivityShimmerText(text = headerText, shimmering = anyActive, fontSizeSp = fontSizeSp)
            val displayed = if (showAll) step.items else step.items.take(5)
            for (item in displayed) {
                Row(
                    modifier = Modifier
                        .clip(RoundedCornerShape(6.dp))
                        .then(
                            if (classicUi && step.action == PageAction.FIND) {
                                Modifier
                                    .background(palette.markdownTag, RoundedCornerShape(6.dp))
                                    .padding(horizontal = 6.dp, vertical = 2.dp)
                            } else {
                                Modifier.padding(vertical = 1.dp)
                            }
                        )
                        .clickable(enabled = !item.url.isNullOrBlank()) {
                            item.url?.let(onOpenUrl)
                        },
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    if (classicUi && step.action == PageAction.FIND) {
                        if (item.status == ToolStepStatus.DONE) {
                            Icon(
                                imageVector = ClassicWebViewIcons.CheckedOutline14,
                                contentDescription = null,
                                tint = palette.labelSecondary,
                                modifier = Modifier.size(12.dp),
                            )
                        } else if (item.status == ToolStepStatus.FAILED) {
                            Icon(
                                imageVector = ClassicWebViewIcons.CloseFill14,
                                contentDescription = null,
                                tint = palette.labelTertiary,
                                modifier = Modifier.size(12.dp),
                            )
                        }
                    } else if (classicUi) {
                        Icon(
                            imageVector = ClassicWebViewIcons.RightUpOutline14,
                            contentDescription = null,
                            tint = palette.labelTertiary,
                            modifier = Modifier.size(width = 8.dp, height = 14.dp),
                        )
                    } else {
                        Icon(
                            imageVector = Icons.Rounded.NorthEast,
                            contentDescription = null,
                            tint = palette.labelTertiary,
                            modifier = Modifier.size(12.dp),
                        )
                    }
                    Text(
                        text = item.label.ifBlank { item.url.orEmpty() },
                        fontSize = (fontSizeSp - 1f).sp,
                        color = if (item.status == ToolStepStatus.FAILED) palette.labelCaption else palette.labelTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (!showAll && step.items.size > 5) {
                Text(
                    text = L10n.t("toolOpenViewAll", locale),
                    fontSize = 12.sp,
                    color = palette.brandText,
                    modifier = Modifier.clickable { showAll = true },
                )
            }
        }
    }
}

@Composable
private fun SourceFaviconBadge(
    item: WebSearchResultItem,
    sizeDp: Int = 18,
    ringColor: Color = LocalNuwaPalette.current.chatBackground,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val candidates = remember(item.siteIcon, item.url) {
        buildFaviconCandidateUrls(item.siteIcon, item.url)
    }
    val hostKey = remember(item.url) { faviconHostKey(item.url) }
    val cacheKey = candidates.firstOrNull() ?: hostKey ?: item.url
    val initialBitmap = remember(cacheKey) {
        faviconBitmapCache.get(cacheKey)
            ?: hostKey?.let { faviconBitmapCache.get(it) }
            ?: candidates.firstNotNullOfOrNull { faviconBitmapCache.get(it) }
    }
    var bitmap by remember(cacheKey) { mutableStateOf(initialBitmap) }
    var loading by remember(cacheKey) {
        mutableStateOf(initialBitmap == null && (candidates.isNotEmpty() || !item.siteIcon.isNullOrBlank()))
    }

    LaunchedEffect(cacheKey) {
        if (bitmap == null && (candidates.isNotEmpty() || !item.siteIcon.isNullOrBlank())) {
            loading = true
            val loaded = loadFaviconCoalesced(cacheKey, hostKey, item.siteIcon, candidates).await()
            if (loaded != null) {
                bitmap = loaded
            }
            loading = false
        } else {
            loading = false
        }
    }

    val neutralPlaceholderBg = if (palette.isDark) Color.White.copy(alpha = 0.09f) else Color(0xFFECEFF4)
    val hasRing = ringColor != Color.Transparent
    val bmp = bitmap

    Box(
        modifier = modifier
            .size(sizeDp.dp)
            .clip(CircleShape)
            .background(if (hasRing) ringColor else Color.Transparent)
            .then(if (hasRing) Modifier.padding(1.dp).clip(CircleShape) else Modifier)
            .background(if (bmp != null) Color.White else neutralPlaceholderBg),
        contentAlignment = Alignment.Center,
    ) {
        if (bmp != null) {
            Image(
                bitmap = bmp.asImageBitmap(),
                contentDescription = item.siteName,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )
        } else {
            val visualTier = com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier.current
            val iconAlpha = if (loading && visualTier != com.rankchord.nuwa.nativeapp.model.NuwaVisualTier.SMOOTH) {
                val pulse = rememberInfiniteTransition(label = "faviconPulse")
                val animated by pulse.animateFloat(
                    initialValue = 0.35f,
                    targetValue = 0.78f,
                    animationSpec = infiniteRepeatable(tween(800, easing = LinearEasing), RepeatMode.Reverse),
                    label = "faviconPulseAlpha",
                )
                animated
            } else {
                0.78f
            }
            Icon(
                imageVector = Icons.Rounded.Link,
                contentDescription = null,
                tint = palette.labelTertiary.copy(alpha = iconAlpha),
                modifier = Modifier.size((sizeDp * 0.56f).dp),
            )
        }
    }
}

/** 搜索结果前 4 个站点图标的负间距叠放徽标组。 */
@Composable
fun SourceBadgesOverlap(items: List<WebSearchResultItem>) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy((-4).dp),
    ) {
        items.forEach { item ->
            SourceFaviconBadge(
                item = item,
                sizeDp = if (classicUi) 16 else 18,
                ringColor = palette.chatBackground,
            )
        }
    }
}

/** 回复正文底部的联网搜索参考来源汇总胶囊按钮（点击唤起 [SearchSourcesSheet]）。 */
@Composable
fun SearchSourcesSummaryButton(
    results: List<WebSearchResultItem>,
    locale: AppLocale,
    providerTitle: String? = null,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    Row(
        modifier = Modifier
            .heightIn(min = if (classicUi) 28.dp else 32.dp)
            .clip(CircleShape)
            .then(
                if (classicUi) {
                    Modifier
                        .background(palette.bgBase, CircleShape)
                        .border(1.dp, palette.controlBorder, CircleShape)
                } else {
                    Modifier
                }
            )
            .clickable(onClick = onClick)
            .padding(
                start = 4.dp,
                end = if (classicUi) 10.dp else 4.dp,
                top = 4.dp,
                bottom = 4.dp,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(if (classicUi) 6.dp else 7.dp),
    ) {
        SourceBadgesOverlap(results.take(4))
        Text(
            text = providerTitle?.let { "$it · " }.orEmpty() +
                L10n.count(results.size, "messageSearchSummary", "messageSearchSummaries", locale),
            maxLines = 1,
            overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis,
            style = nuwaCenteredSingleLineStyle(fontSizeSp = if (classicUi) 14f else 13f),
            color = if (classicUi) palette.labelPrimary else palette.labelSecondary,
        )
    }
}

// MARK: - Search Sources Bottom Sheet

/** 联网搜索引用来源详情列表半屏抽屉（支持从正文角标点击自动滚动定位并高亮对应编号条目，列表挂载 [nuwaSheetTopDetent] 二段吸顶阻尼）。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SearchSourcesSheet(
    results: List<WebSearchResultItem>,
    locale: AppLocale,
    highlightedIndex: Int? = null,
    onDismiss: () -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val listState = rememberLazyListState()
    LaunchedEffect(highlightedIndex, results.size) {
        val idx = highlightedIndex?.minus(1)
        if (idx != null && idx in results.indices) {
            listState.scrollToItem(idx)
        }
    }
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
    ) {
        NuwaProvideFontScale {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(bottom = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    text = "${L10n.t("searchResults", locale)}（${results.size}）",
                    fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Box(
                    modifier = Modifier
                        .size(32.dp)
                        .nuwaPillSurface(palette)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        if (LocalNuwaClassicUi.current) ClassicWebViewIcons.CloseOutline16 else Icons.Rounded.Close,
                        contentDescription = "关闭",
                        tint = palette.labelSecondary,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }

            LazyColumn(
                state = listState,
                verticalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier
                    .heightIn(max = 520.dp)
                    .nuwaSheetTopDetent(),
            ) {
                itemsIndexed(results) { index, item ->
                    val num = index + 1
                    val isHighlighted = highlightedIndex == num
                    val host = remember(item.url, item.siteName) {
                        item.siteName?.takeIf { it.isNotBlank() }
                            ?: runCatching { URI(item.url).host?.removePrefix("www.") }.getOrNull()
                            ?: item.url
                    }
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(if (isHighlighted) palette.brand.copy(alpha = 0.08f) else palette.cardBg)
                            .border(
                                width = if (isHighlighted) 1.dp else 0.75.dp,
                                color = if (isHighlighted) palette.brand.copy(alpha = 0.45f) else palette.controlBorder,
                                shape = RoundedCornerShape(16.dp),
                            )
                            .clickable { onOpenUrl(item.url) }
                            .padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Box(
                                modifier = Modifier
                                    .size(19.dp)
                                    .clip(CircleShape)
                                    .background(if (isHighlighted) palette.brand else palette.brand.copy(alpha = 0.14f)),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = num.toString(),
                                    style = nuwaCenteredSingleLineStyle(
                                        fontSizeSp = 10.5f,
                                        fontWeight = FontWeight.Bold,
                                        lineHeightSp = 10.5f,
                                        textAlign = TextAlign.Center,
                                    ),
                                    color = if (isHighlighted) Color.White else palette.brandText,
                                    maxLines = 1,
                                )
                            }
                            SourceFaviconBadge(
                                item = item,
                                sizeDp = 17,
                                ringColor = Color.Transparent,
                            )
                            Text(
                                text = listOfNotNull(host, item.pageAge?.takeIf { it.isNotBlank() }).joinToString(" · "),
                                style = nuwaCenteredSingleLineStyle(fontSizeSp = 12f),
                                color = palette.labelTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        Text(
                            text = item.title,
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.labelPrimary,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                        if (!item.snippet.isNullOrBlank()) {
                            Text(
                                text = item.snippet,
                                fontSize = 13.sp,
                                color = palette.labelSecondary,
                                maxLines = 3,
                                overflow = TextOverflow.Ellipsis,
                                lineHeight = 19.sp,
                            )
                        }
                    }
                }
            }
        }
        }
    }
}

// MARK: - Branch Version Switcher (< 1/2 >)

/** 多分支对话树的兄弟版本切换胶囊（`< 1/2 >`），支持翻页及删除当前分支/仅保留当前分支（清理其余冗余分支）。 */
@Composable
fun BranchSwitcherPill(
    versionInfo: MessageVersionInfo,
    onSelect: (String) -> Unit,
    onDeleteCurrentBranch: ((String) -> Unit)? = null,
    onPruneOtherBranches: ((String) -> Unit)? = null,
    locale: AppLocale = AppLocale.ZH_CN,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    if (versionInfo.count <= 1) return
    val currentId = versionInfo.ids.getOrNull(versionInfo.index)
    val canManage = currentId != null && (onDeleteCurrentBranch != null || onPruneOtherBranches != null)
    val versionButtonSize = 24.dp
    var menuExpanded by remember { mutableStateOf(false) }
    var confirmAction by remember { mutableStateOf<String?>(null) } // "current" | "others"
    val isEn = locale == AppLocale.EN_US
    val otherCount = (versionInfo.count - 1).coerceAtLeast(1)

    Row(
        modifier = Modifier
            .heightIn(min = 28.dp)
            .then(
                if (classicUi) {
                    Modifier
                } else {
                    Modifier
                        .nuwaPillSurface(palette)
                        .padding(horizontal = 4.dp)
                }
            ),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .size(versionButtonSize)
                .clip(CircleShape)
                .clickable(enabled = versionInfo.canGoPrev) { versionInfo.prevId?.let(onSelect) },
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = if (classicUi) ClassicWebViewIcons.ChevronRightOutline14 else Icons.AutoMirrored.Rounded.KeyboardArrowLeft,
                contentDescription = if (isEn) "Previous version" else "上一版本",
                tint = if (versionInfo.canGoPrev) palette.labelSecondary else palette.labelTertiary.copy(alpha = 0.4f),
                modifier = Modifier
                    .size(if (classicUi) 14.dp else 16.dp)
                    .then(if (classicUi) Modifier.rotate(180f) else Modifier),
            )
        }
        Text(
            text = "${versionInfo.index + 1}/${versionInfo.count}",
            fontSize = if (classicUi) 15.sp else 12.sp,
            fontWeight = FontWeight.Medium,
            color = palette.labelSecondary,
            style = TextStyle(fontFeatureSettings = "tnum"),
            modifier = Modifier.padding(horizontal = if (classicUi) 4.dp else 2.dp),
        )
        Box(
            modifier = Modifier
                .size(versionButtonSize)
                .clip(CircleShape)
                .clickable(enabled = versionInfo.canGoNext) { versionInfo.nextId?.let(onSelect) },
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = if (classicUi) ClassicWebViewIcons.ChevronRightOutline14 else Icons.AutoMirrored.Rounded.KeyboardArrowRight,
                contentDescription = if (isEn) "Next version" else "下一版本",
                tint = if (versionInfo.canGoNext) palette.labelSecondary else palette.labelTertiary.copy(alpha = 0.4f),
                modifier = Modifier.size(if (classicUi) 14.dp else 16.dp),
            )
        }
        if (canManage) {
            Box {
                Box(
                    modifier = Modifier
                        .size(if (classicUi) 28.dp else versionButtonSize)
                        .clip(CircleShape)
                        .clickable { menuExpanded = true },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = if (classicUi) ClassicWebViewIcons.TrashOutline16 else Icons.Rounded.DeleteOutline,
                        contentDescription = if (isEn) "Manage branches" else "清理分支",
                        tint = if (classicUi) palette.labelSecondary else palette.labelTertiary,
                        modifier = Modifier.size(16.dp),
                    )
                }
                DropdownMenu(
                    expanded = menuExpanded,
                    onDismissRequest = { menuExpanded = false },
                ) {
                    if (onDeleteCurrentBranch != null) {
                        DropdownMenuItem(
                            text = {
                                Text(
                                    text = if (isEn) "Delete current branch" else "删除当前分支",
                                    color = palette.error,
                                    fontSize = 14.sp,
                                )
                            },
                            onClick = {
                                menuExpanded = false
                                confirmAction = "current"
                            },
                        )
                    }
                    if (onPruneOtherBranches != null) {
                        DropdownMenuItem(
                            text = {
                                Text(
                                    text = if (isEn) {
                                        "Keep only current (delete $otherCount)"
                                    } else {
                                        "仅保留当前分支（删其余 $otherCount 条）"
                                    },
                                    color = palette.labelPrimary,
                                    fontSize = 14.sp,
                                )
                            },
                            onClick = {
                                menuExpanded = false
                                confirmAction = "others"
                            },
                        )
                    }
                }
            }
        }
    }

    val pending = confirmAction
    if (pending != null && currentId != null) {
        val isCurrent = pending == "current"
        AlertDialog(
            onDismissRequest = { confirmAction = null },
            title = {
                Text(
                    text = when {
                        isCurrent && isEn -> "Delete current branch?"
                        isCurrent -> "删除当前分支？"
                        isEn -> "Keep only current branch?"
                        else -> "仅保留当前分支？"
                    },
                    fontWeight = FontWeight.SemiBold,
                )
            },
            text = {
                Text(
                    text = when {
                        isCurrent && isEn ->
                            "This will permanently delete this message version and all following replies under it, then switch to an adjacent branch."
                        isCurrent ->
                            "将永久删除该版本及其后续所有对话分支，并自动切换到相邻版本。此操作不可撤销。"
                        isEn ->
                            "This will permanently delete the other $otherCount sibling branch(es) and their following replies while keeping the current branch."
                        else ->
                            "将永久删除同级的其余 $otherCount 条分支及其后续对话，仅保留当前正在查看的分支。此操作不可撤销。"
                    },
                    fontSize = 14.sp,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmAction = null
                        if (isCurrent) onDeleteCurrentBranch?.invoke(currentId)
                        else onPruneOtherBranches?.invoke(currentId)
                    },
                ) {
                    Text(
                        text = if (isEn) "Delete" else "确认删除",
                        color = palette.error,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmAction = null }) {
                    Text(text = if (isEn) "Cancel" else "取消")
                }
            },
        )
    }
}

// MARK: - Inline Compaction Divider Card

/** Keep ordinary taps on the summary body inert and leave vertical dragging to its parent. */
@Composable
internal fun Modifier.summaryLongPress(label: String, action: () -> Unit): Modifier {
    val currentAction by rememberUpdatedState(action)
    return semantics {
        onLongClick(label) {
            currentAction()
            true
        }
    }.pointerInput(Unit) {
        detectTapGestures(onLongPress = { currentAction() })
    }
}

/** 时间线内嵌的上下文压缩摘要分隔卡片：支持展开查看摘要全文、在线编辑保存摘要以及一键停用压缩还原原始对话（角色单聊隐藏还原入口）。 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun CompactionDividerCard(
    span: CompactionSpan,
    locale: AppLocale,
    expanded: Boolean,
    allowRestore: Boolean = true,
    onToggleExpanded: () -> Unit,
    onSaveSummary: (String) -> Unit,
    onRestore: () -> Unit,
    memoryLabel: String,
    onRemember: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    var editing by remember(span.id) { mutableStateOf(false) }
    var draft by remember(span.id, span.summary) { mutableStateOf(span.summary) }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = 12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            HorizontalDivider(modifier = Modifier.weight(1f), thickness = 0.75.dp, color = palette.controlBorder)
            Row(
                modifier = Modifier
                    .nuwaPillSurface(palette)
                    .combinedClickable(
                        onClick = onToggleExpanded,
                        onLongClickLabel = memoryLabel,
                        onLongClick = if (editing) null else onRemember,
                    )
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                Text(span.title, fontSize = 12.sp, color = palette.labelSecondary)
                Text(
                    text = "· ${L10n.t("compactMemorySavedTokens", locale).replace("{rounds}", span.coveredRounds.toString())}",
                    fontSize = 12.sp,
                    color = palette.labelTertiary,
                )
                if (span.editedByUser == true) {
                    Text(
                        text = L10n.t("compactMemoryEditedBadge", locale),
                        fontSize = 10.sp,
                        color = palette.brandText,
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(palette.brand.copy(alpha = 0.12f))
                            .padding(horizontal = 5.dp, vertical = 1.dp),
                    )
                }
                Text(
                    text = L10n.t(if (expanded) "compactMemoryCollapse" else "compactMemoryExpand", locale),
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Medium,
                    color = palette.brandText,
                )
            }
            HorizontalDivider(modifier = Modifier.weight(1f), thickness = 0.75.dp, color = palette.controlBorder)
        }

        AnimatedVisibility(visible = expanded) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(palette.drawerCardFill)
                    .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
                    .padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                if (editing) {
                    BasicTextField(
                        value = draft,
                        onValueChange = { draft = it },
                        textStyle = TextStyle(color = palette.labelPrimary, fontSize = 13.sp, lineHeight = 20.sp),
                        cursorBrush = SolidColor(palette.brand),
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 140.dp, max = 240.dp)
                            .clip(RoundedCornerShape(12.dp))
                            .background(palette.sheetBg)
                            .padding(10.dp),
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
                    ) {
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette)
                                .clickable {
                                    draft = span.summary
                                    editing = false
                                }
                                .padding(horizontal = 14.dp, vertical = 6.dp),
                        ) {
                            Text(L10n.t("compactMemoryCancel", locale), fontSize = 13.sp, color = palette.labelSecondary)
                        }
                        Box(
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.brand)
                                .clickable {
                                    onSaveSummary(draft)
                                    editing = false
                                }
                                .padding(horizontal = 14.dp, vertical = 6.dp),
                        ) {
                            Text(L10n.t("compactMemorySave", locale), fontSize = 13.sp, fontWeight = FontWeight.Medium, color = Color.White)
                        }
                    }
                } else {
                    Text(
                        text = span.summary,
                        modifier = Modifier.fillMaxWidth().summaryLongPress(memoryLabel, onRemember),
                        fontSize = 13.sp,
                        lineHeight = 20.sp,
                        color = palette.labelSecondary,
                    )
                    if (allowRestore) {
                        Text(
                            text = L10n.t("compactMemoryRestoreHint", locale),
                            fontSize = 11.5.sp,
                            color = palette.labelTertiary,
                        )
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
                    ) {
                        if (allowRestore) {
                            Box(
                                modifier = Modifier
                                    .nuwaPillSurface(palette, destructive = true)
                                    .clickable(onClick = onRestore)
                                    .padding(horizontal = 12.dp, vertical = 5.dp),
                            ) {
                                Text(L10n.t("compactMemoryRestore", locale), fontSize = 12.5.sp, color = palette.error)
                            }
                        }
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette)
                                .clickable { editing = true }
                                .padding(horizontal = 12.dp, vertical = 5.dp),
                        ) {
                            Text(L10n.t("compactMemoryEdit", locale), fontSize = 12.5.sp, color = palette.labelPrimary)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Full-Screen Pinch-Zoom Image Lightbox

/** 全屏沉浸式图片预览灯箱对话框：支持 1x~4x 双指捏合缩放拖拽、双击 2.4x 放大/复位及单击背景关闭。 */
@Composable
fun ImageLightboxDialog(
    bitmap: Bitmap,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = 0.94f))
                .pointerInput(Unit) {
                    detectTransformGestures { _, pan, zoom, _ ->
                        val nextScale = (scale * zoom).coerceIn(1f, 4f)
                        scale = nextScale
                        offset = if (nextScale > 1f) offset + pan else Offset.Zero
                    }
                }
                .pointerInput(Unit) {
                    detectTapGestures(
                        onDoubleTap = {
                            if (scale > 1.2f) {
                                scale = 1f
                                offset = Offset.Zero
                            } else {
                                scale = 2.4f
                            }
                        },
                        onTap = { if (scale <= 1.05f) onDismiss() },
                    )
                },
        ) {
            Image(
                bitmap = bitmap.asImageBitmap(),
                contentDescription = "图片预览",
                contentScale = ContentScale.Fit,
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer(
                        scaleX = scale,
                        scaleY = scale,
                        translationX = offset.x,
                        translationY = offset.y,
                    ),
            )

            Box(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .statusBarsPadding()
                    .padding(16.dp)
                    .size(40.dp)
                    .nuwaGlassSurface(palette, CircleShape)
                    .clickable(onClick = onDismiss),
                contentAlignment = Alignment.Center,
            ) {
                Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelPrimary, modifier = Modifier.size(20.dp))
            }

            Row(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = 36.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Box(
                    modifier = Modifier
                        .nuwaGlassSurface(palette, CircleShape)
                        .clickable {
                            if (scale > 1.2f) {
                                scale = 1f
                                offset = Offset.Zero
                            } else {
                                scale = 2.2f
                            }
                        }
                        .padding(horizontal = 18.dp, vertical = 10.dp),
                ) {
                    Text(
                        text = if (scale > 1.2f) "适应屏幕" else "放大查看",
                        fontSize = 14.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.labelPrimary,
                    )
                }
                Box(
                    modifier = Modifier
                        .nuwaGlassSurface(palette, CircleShape)
                        .clickable(onClick = onDismiss)
                        .padding(horizontal = 18.dp, vertical = 10.dp),
                ) {
                    Text("关闭", fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                }
            }
        }
    }
}
