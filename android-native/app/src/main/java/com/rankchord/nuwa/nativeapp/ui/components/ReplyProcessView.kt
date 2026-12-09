package com.rankchord.nuwa.nativeapp.ui.components

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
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
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.NorthEast
import androidx.compose.material.icons.rounded.Psychology
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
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
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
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
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.contextPressureColor
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import kotlinx.coroutines.delay
import java.net.URI
import kotlin.math.max
import kotlin.math.roundToInt

// MARK: - Context Status Ring (Header Trigger)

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

// MARK: - Reply Process View (Thinking Disclosure + Search / Open / Find Steps)

@Composable
fun ReplyProcessView(
    presentation: ReplyPresentation,
    locale: AppLocale,
    baseFontSizeSp: Float,
    expandedOverride: Boolean?,
    onToggleExpanded: (Boolean) -> Unit,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    if (!presentation.hasDisclosure && presentation.steps.isEmpty()) return

    val expanded = expandedOverride ?: presentation.processing
    val chevronRotation by animateFloatAsState(
        targetValue = if (expanded) 90f else 0f,
        animationSpec = tween(160),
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
                    .clickable { onToggleExpanded(!expanded) }
                    .padding(vertical = 4.dp, horizontal = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.Psychology,
                    contentDescription = null,
                    tint = if (!presentation.processing && presentation.answer.isBlank()) palette.labelTertiary else palette.brandText,
                    modifier = Modifier.size(17.dp),
                )
                ActivityShimmerText(
                    text = headerLabel,
                    shimmering = presentation.processing,
                    fontSizeSp = baseFontSizeSp * 0.9375f,
                    fontWeight = FontWeight.Medium,
                )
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

        val showSteps = !presentation.hasDisclosure || expanded
        AnimatedVisibility(visible = showSteps && presentation.steps.isNotEmpty()) {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                presentation.steps.forEachIndexed { idx, step ->
                    val isLast = idx == presentation.steps.lastIndex
                    val hasNext = idx < presentation.steps.lastIndex
                    Box(modifier = Modifier.fillMaxWidth()) {
                        if (hasNext) {
                            Box(
                                modifier = Modifier
                                    .padding(start = 7.5.dp, top = 22.dp)
                                    .width(1.dp)
                                    .matchParentSize()
                                    .background(palette.controlBorder)
                            )
                        }
                        when (step) {
                            is ReplyStep.Thought -> {
                                ThoughtStepRow(
                                    text = step.text,
                                    isActive = presentation.processing && isLast,
                                    fontSizeSp = baseFontSizeSp * 0.875f,
                                )
                            }
                            is ReplyStep.Preamble -> {
                                ThoughtStepRow(
                                    text = step.text,
                                    isActive = presentation.processing && isLast,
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
        }
    }
}

@Composable
private fun ActivityShimmerText(
    text: String,
    shimmering: Boolean,
    fontSizeSp: Float,
    fontWeight: FontWeight = FontWeight.Normal,
) {
    val palette = LocalNuwaPalette.current
    if (!shimmering) {
        Text(
            text = text,
            fontSize = fontSizeSp.sp,
            fontWeight = fontWeight,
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
            fontSize = fontSizeSp.sp,
            fontWeight = fontWeight,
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
        style = TextStyle(
            brush = brush,
            fontSize = fontSizeSp.sp,
            fontWeight = fontWeight,
        ),
    )
}

@Composable
private fun ThoughtStepRow(
    text: String,
    isActive: Boolean,
    fontSizeSp: Float,
) {
    val palette = LocalNuwaPalette.current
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
            Box(
                modifier = Modifier
                    .size(5.dp)
                    .clip(CircleShape)
                    .background(if (isActive) palette.brandText else palette.labelTertiary)
            )
        }
        NativeMarkdownView(
            markdown = text,
            baseTextSizeSp = fontSizeSp,
            textColor = palette.labelSecondary,
            selectable = false,
            modifier = Modifier.weight(1f),
        )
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
        Icon(
            imageVector = if (step.status == ToolStepStatus.FAILED) Icons.Rounded.WarningAmber else Icons.Rounded.Search,
            contentDescription = null,
            tint = if (step.status == ToolStepStatus.FAILED) palette.amber else palette.labelSecondary,
            modifier = Modifier.size(16.dp),
        )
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
                    fontSize = fontSizeSp.sp,
                    color = palette.labelSecondary,
                )
            }
            ToolStepStatus.DONE -> {
                if (step.results.isEmpty()) {
                    Text(
                        text = L10n.t("toolSearchNoResult", locale),
                        fontSize = fontSizeSp.sp,
                        color = palette.labelSecondary,
                    )
                } else {
                    Text(
                        text = L10n.count(step.results.size, "toolSearch1Result", "toolSearchResults", locale),
                        fontSize = fontSizeSp.sp,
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
    var showAll by remember(step.id) { mutableStateOf(false) }
    val headerText = when (step.action) {
        PageAction.FIND -> L10n.t("toolFindIntro", locale)
        PageAction.READ -> L10n.t("readingLink", locale)
        PageAction.OPEN -> L10n.count(step.items.size, "toolOpenOneIntro", "toolOpensIntro", locale)
    }
    val icon = when (step.action) {
        PageAction.FIND -> Icons.Rounded.Search
        PageAction.READ -> Icons.Rounded.Link
        PageAction.OPEN -> Icons.Rounded.Language
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = palette.labelSecondary,
            modifier = Modifier
                .padding(top = 2.dp)
                .size(16.dp),
        )
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val anyActive = step.items.any { it.status == ToolStepStatus.ACTIVE }
            ActivityShimmerText(text = headerText, shimmering = anyActive, fontSizeSp = fontSizeSp)
            val displayed = if (showAll) step.items else step.items.take(5)
            for (item in displayed) {
                Row(
                    modifier = Modifier
                        .clip(RoundedCornerShape(6.dp))
                        .clickable(enabled = !item.url.isNullOrBlank()) {
                            item.url?.let(onOpenUrl)
                        }
                        .padding(vertical = 1.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Icon(
                        imageVector = Icons.Rounded.NorthEast,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(12.dp),
                    )
                    Text(
                        text = item.label.ifBlank { item.url.orEmpty() },
                        fontSize = (fontSizeSp - 1f).sp,
                        color = palette.labelTertiary,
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

private val faviconBitmapCache = object : LruCache<String, Bitmap>(64) {}

@Composable
private fun SourceFaviconBadge(
    item: WebSearchResultItem,
    sizeDp: Int = 17,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val iconUrl = item.siteIcon?.trim()?.takeIf { it.startsWith("http://") || it.startsWith("https://") }
    var bitmap by remember(iconUrl) { mutableStateOf(iconUrl?.let { faviconBitmapCache.get(it) }) }

    LaunchedEffect(iconUrl) {
        if (iconUrl != null && bitmap == null) {
            val loaded = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                runCatching {
                    val conn = (java.net.URL(iconUrl).openConnection() as java.net.HttpURLConnection).apply {
                        connectTimeout = 3500
                        readTimeout = 3500
                        instanceFollowRedirects = true
                    }
                    conn.inputStream.use { stream ->
                        val bytes = stream.readBytes()
                        if (bytes.size <= 512 * 1024) {
                            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                        } else null
                    }
                }.getOrNull()
            }
            if (loaded != null) {
                faviconBitmapCache.put(iconUrl, loaded)
                bitmap = loaded
            }
        }
    }

    val hostInitial = remember(item.url, item.siteName) {
        val base = item.siteName?.takeIf { it.isNotBlank() }
            ?: runCatching { URI(item.url).host?.removePrefix("www.") }.getOrNull()
            ?: "W"
        base.trim().firstOrNull()?.uppercase() ?: "W"
    }

    Box(
        modifier = modifier
            .size(sizeDp.dp)
            .clip(CircleShape)
            .background(palette.toggleActiveFill)
            .border(1.dp, palette.chatBackground, CircleShape),
        contentAlignment = Alignment.Center,
    ) {
        val bmp = bitmap
        if (bmp != null) {
            Image(
                bitmap = bmp.asImageBitmap(),
                contentDescription = item.siteName,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )
        } else {
            Text(
                text = hostInitial,
                fontSize = 9.sp,
                fontWeight = FontWeight.Bold,
                color = palette.brandText,
            )
        }
    }
}

@Composable
fun SourceBadgesOverlap(items: List<WebSearchResultItem>) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        items.forEachIndexed { idx, item ->
            SourceFaviconBadge(
                item = item,
                sizeDp = 17,
                modifier = Modifier.offset(x = (-4 * idx).dp),
            )
        }
    }
}

@Composable
fun SearchSourcesSummaryButton(
    results: List<WebSearchResultItem>,
    locale: AppLocale,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .heightIn(min = 32.dp)
            .clip(CircleShape)
            .clickable(onClick = onClick)
            .padding(horizontal = 4.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        SourceBadgesOverlap(results.take(4))
        Text(
            text = L10n.count(results.size, "messageSearchSummary", "messageSearchSummaries", locale),
            fontSize = 13.sp,
            color = palette.labelSecondary,
        )
    }
}

// MARK: - Search Sources Bottom Sheet

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SearchSourcesSheet(
    results: List<WebSearchResultItem>,
    locale: AppLocale,
    onDismiss: () -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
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
                    Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelSecondary, modifier = Modifier.size(16.dp))
                }
            }

            LazyColumn(
                verticalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier.heightIn(max = 520.dp),
            ) {
                itemsIndexed(results) { index, item ->
                    val host = remember(item.url, item.siteName) {
                        item.siteName?.takeIf { it.isNotBlank() }
                            ?: runCatching { URI(item.url).host?.removePrefix("www.") }.getOrNull()
                            ?: item.url
                    }
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.cardBg)
                            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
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
                                    .size(18.dp)
                                    .clip(CircleShape)
                                    .background(palette.brand.copy(alpha = 0.14f)),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = (index + 1).toString(),
                                    fontSize = 10.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = palette.brandText,
                                )
                            }
                            Text(
                                text = listOfNotNull(host, item.pageAge?.takeIf { it.isNotBlank() }).joinToString(" · "),
                                fontSize = 12.sp,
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

@Composable
fun BranchSwitcherPill(
    versionInfo: MessageVersionInfo,
    onSelect: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    if (versionInfo.count <= 1) return
    Row(
        modifier = Modifier
            .heightIn(min = 28.dp)
            .nuwaPillSurface(palette)
            .padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .size(24.dp)
                .clip(CircleShape)
                .clickable(enabled = versionInfo.canGoPrev) { versionInfo.prevId?.let(onSelect) },
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = Icons.AutoMirrored.Rounded.KeyboardArrowLeft,
                contentDescription = "上一版本",
                tint = if (versionInfo.canGoPrev) palette.labelSecondary else palette.labelTertiary.copy(alpha = 0.4f),
                modifier = Modifier.size(16.dp),
            )
        }
        Text(
            text = "${versionInfo.index + 1}/${versionInfo.count}",
            fontSize = 12.sp,
            fontWeight = FontWeight.Medium,
            color = palette.labelSecondary,
            style = TextStyle(fontFeatureSettings = "tnum"),
            modifier = Modifier.padding(horizontal = 2.dp),
        )
        Box(
            modifier = Modifier
                .size(24.dp)
                .clip(CircleShape)
                .clickable(enabled = versionInfo.canGoNext) { versionInfo.nextId?.let(onSelect) },
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = Icons.AutoMirrored.Rounded.KeyboardArrowRight,
                contentDescription = "下一版本",
                tint = if (versionInfo.canGoNext) palette.labelSecondary else palette.labelTertiary.copy(alpha = 0.4f),
                modifier = Modifier.size(16.dp),
            )
        }
    }
}

// MARK: - Inline Compaction Divider Card

@Composable
fun CompactionDividerCard(
    span: CompactionSpan,
    locale: AppLocale,
    expanded: Boolean,
    onToggleExpanded: () -> Unit,
    onSaveSummary: (String) -> Unit,
    onRestore: () -> Unit,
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
                    .clickable(onClick = onToggleExpanded)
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
                        fontSize = 13.sp,
                        lineHeight = 20.sp,
                        color = palette.labelSecondary,
                    )
                    Text(
                        text = L10n.t("compactMemoryRestoreHint", locale),
                        fontSize = 11.5.sp,
                        color = palette.labelTertiary,
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
                    ) {
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette, destructive = true)
                                .clickable(onClick = onRestore)
                                .padding(horizontal = 12.dp, vertical = 5.dp),
                        ) {
                            Text(L10n.t("compactMemoryRestore", locale), fontSize = 12.5.sp, color = palette.error)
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
