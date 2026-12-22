package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.StopCircle
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import com.rankchord.nuwa.nativeapp.service.ReplyBillingEstimate
import com.rankchord.nuwa.nativeapp.ui.components.AdaptiveNuwaText
import com.rankchord.nuwa.nativeapp.ui.components.CoinsOutlineIcon
import com.rankchord.nuwa.nativeapp.ui.components.LocalOpenTextSelection
import com.rankchord.nuwa.nativeapp.ui.components.SelectTextOutlineIcon
import com.rankchord.nuwa.nativeapp.ui.components.RenderNuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.SearchSourcesSummaryButton
import com.rankchord.nuwa.nativeapp.ui.components.copyToClipboard
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocksCached
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import kotlin.math.PI
import kotlin.math.sin

/**
 * 模块职责：角色单聊（1v1 Character Chat）沉浸式即时通讯气泡行与实时输入跳跃三点气泡组件（LINE / iMessage Style Messenger Rows）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 在渲染 `ChatListRow.CharacterBubble` 与 `ChatListRow.CharacterTyping` 时分发至本模块。
 * - 沉浸式产品约束：隐藏一切 LLM 思考折叠框、记忆召回胶囊与模型免责提示；同一轮多段回复按首段/中段/尾段动态圆角（6dp 尖角指向左侧角色头像）堆叠成连发聊天气泡，
 *   平时保持绝对纯净界面，仅在用户长按某条气泡时平滑展开复制、朗读、计费明细与末条原地重生成胶囊栏。
 *
 * UI线程与渲染性能约束：
 * - 新流式气泡入场弹簧动画（`appearAnim`）与正在输入三点正弦波跳动完全运行在 `graphicsLayer` 绘制阶段（左中变换原点 `TransformOrigin(0f, 0.5f)`），120fps 零测量重排。
 * - 通过轻量正则 `CHARACTER_BUBBLE_MD_REGEX` 快速嗅探：纯口语对白走单组件 [AdaptiveNuwaText] 直出，仅在含有加粗/列表/链接或搜索来源角标时才降级解析 Markdown 块，大幅降低气泡组合开销。
 */

private val CHARACTER_BUBBLE_MD_REGEX = Regex("""(\*\*|__|`|~~|\[citation:\d+\]|\[.+]\(.+\)|^\s*(#{1,6}\s|[-*+]\s|\d+\.\s|>\s|\|))""", RegexOption.MULTILINE)
private val CHARACTER_CITATION_TAG_REGEX = Regex("""\[citation:\d+\]""")

/** 角色单聊单段对话气泡行：支持分组动态圆角、实时入场弹性动画、搜索跳转闪烁高亮遮罩及长按悬浮操作栏。 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun CharacterBubbleRow(
    row: ChatListRow.CharacterBubble,
    character: CharacterCard?,
    settings: AppSettings,
    locale: AppLocale,
    isGenerating: Boolean,
    speakingMessageId: String?,
    showActions: Boolean,
    blinkAlphaProvider: (() -> Float)?,
    onTapAvatar: () -> Unit = {},
    onTapBubble: () -> Unit,
    onLongPressBubble: () -> Unit,
    onCopyBubble: () -> Unit,
    onToggleSpeak: () -> Unit,
    onOpenBilling: (ReplyBillingEstimate) -> Unit,
    onOpenSources: (List<WebSearchResultItem>, Int?) -> Unit,
    onOpenUrl: ((String) -> Unit)? = null,
    onRegenerate: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val avatarSize = 34.dp
    val charName = character?.name?.ifBlank { "角色" } ?: "角色"
    val charPreset = character?.avatarPreset ?: CharacterAvatarPreset.INK_SWORD
    val charAvatarUri = character?.avatarUri

    val bubbleShape = remember(row.isFirstInGroup, row.isLastInGroup) {
        when {
            row.isFirstInGroup && row.isLastInGroup -> RoundedCornerShape(
                topStart = 6.dp,
                topEnd = 18.dp,
                bottomStart = 18.dp,
                bottomEnd = 18.dp,
            )
            row.isFirstInGroup -> RoundedCornerShape(
                topStart = 6.dp,
                topEnd = 18.dp,
                bottomStart = 12.dp,
                bottomEnd = 18.dp,
            )
            row.isLastInGroup -> RoundedCornerShape(
                topStart = 12.dp,
                topEnd = 18.dp,
                bottomStart = 18.dp,
                bottomEnd = 18.dp,
            )
            else -> RoundedCornerShape(
                topStart = 12.dp,
                topEnd = 18.dp,
                bottomStart = 12.dp,
                bottomEnd = 18.dp,
            )
        }
    }

    val appearAnim = remember(row.key) { Animatable(if (row.isLiveAppear) 0f else 1f) }
    LaunchedEffect(row.key, row.isLiveAppear) {
        if (row.isLiveAppear && appearAnim.value < 1f) {
            appearAnim.animateTo(
                targetValue = 1f,
                animationSpec = spring(
                    dampingRatio = 0.78f,
                    stiffness = 520f,
                ),
            )
        }
    }

    val bubbleBg = if (palette.isDark) palette.drawerCardFill else palette.sheetBg
    val hasSources = row.presentation.sources.isNotEmpty()
    val hasMarkdown = remember(row.text, hasSources) {
        hasSources || CHARACTER_BUBBLE_MD_REGEX.containsMatchIn(row.text)
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = row.topPadding),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(end = 44.dp),
            verticalAlignment = Alignment.Top,
            horizontalArrangement = Arrangement.Start,
        ) {
            if (row.isFirstInGroup) {
                CharacterAvatarBadge(
                    name = charName,
                    preset = charPreset,
                    avatarUri = charAvatarUri,
                    size = avatarSize,
                    modifier = Modifier
                        .padding(top = 1.dp)
                        .clip(CircleShape)
                        .clickable(enabled = character != null, onClick = onTapAvatar),
                )
            } else {
                Spacer(modifier = Modifier.width(avatarSize))
            }
            Spacer(modifier = Modifier.width(8.dp))

            Box(
                modifier = Modifier
                    .graphicsLayer {
                        val p = appearAnim.value
                        if (p < 0.999f) {
                            alpha = p.coerceIn(0f, 1f)
                            val sc = 0.94f + 0.06f * p
                            scaleX = sc
                            scaleY = sc
                            translationY = (1f - p) * 6.dp.toPx()
                            transformOrigin = TransformOrigin(0f, 0.5f)
                        }
                    }
                    .clip(bubbleShape)
                    .background(bubbleBg, bubbleShape)
                    .border(0.6.dp, palette.controlBorder, bubbleShape)
                    .then(
                        if (blinkAlphaProvider != null) {
                            Modifier.drawBehind {
                                val a = blinkAlphaProvider()
                                if (a > 0.004f) {
                                    drawRect(
                                        color = palette.brand.copy(alpha = (if (palette.isDark) 0.28f else 0.18f) * a),
                                    )
                                }
                            }
                        } else {
                            Modifier
                        }
                    )
                    .combinedClickable(
                        onClick = onTapBubble,
                        onLongClick = onLongPressBubble,
                    )
                    .padding(horizontal = 13.5.dp, vertical = 9.5.dp),
            ) {
                if (hasMarkdown) {
                    val blocks = remember(row.text) { parseMarkdownBlocksCached(row.text) }
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        blocks.forEachIndexed { idx, block ->
                            RenderNuwaMdBlock(
                                block = block,
                                baseTextSizeSp = 15.5f,
                                textColor = palette.labelPrimary,
                                selectable = false,
                                isStreamingTail = row.isStreamingTail && idx == blocks.lastIndex,
                                validCitationCount = row.presentation.sources.size,
                                onCitationClick = if (hasSources) {
                                    { citationIdx -> onOpenSources(row.presentation.sources, citationIdx) }
                                } else null,
                                onOpenUrl = onOpenUrl,
                            )
                        }
                    }
                } else {
                    AdaptiveNuwaText(
                        text = row.text,
                        baseTextSizeSp = 15.5f,
                        color = palette.labelPrimary,
                        selectable = false,
                    )
                }
            }
        }

        if (row.isLastInGroup && !row.message.isStreaming && hasSources) {
            Box(modifier = Modifier.padding(start = avatarSize + 8.dp)) {
                SearchSourcesSummaryButton(
                    results = row.presentation.sources,
                    locale = locale,
                    onClick = { onOpenSources(row.presentation.sources, null) },
                )
            }
        }

        // Sleek compact action bar revealed ONLY on long-press (zero clutter in resting chat view!)
        AnimatedVisibility(
            visible = showActions && !row.message.isStreaming,
            enter = fadeIn(tween(140)) + slideInVertically(tween(140)) { -it / 3 },
            exit = fadeOut(tween(110)),
        ) {
            val billingEstimate = remember(
                row.message.usage,
                row.message.model,
                row.message.billingSource,
                row.message.createdAt,
                row.message.thinkingEnabled,
                settings.authMode,
                settings.apiProtocol,
                settings.apiBaseUrl,
                settings.apiModel,
            ) {
                ReplyBilling.estimateForMessage(row.message, settings)
            }
            val isSpeakingThis = speakingMessageId == row.message.id
            Row(
                modifier = Modifier
                    .padding(start = avatarSize + 8.dp)
                    .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                    .padding(horizontal = 8.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                val openTextSelection = LocalOpenTextSelection.current
                val cleanBubbleText = row.text.replace(CHARACTER_CITATION_TAG_REGEX, "")
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .clickable {
                            copyToClipboard(context, cleanBubbleText)
                            onCopyBubble()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(Icons.Rounded.ContentCopy, contentDescription = "复制气泡", tint = palette.labelSecondary, modifier = Modifier.size(15.dp))
                }
                if (cleanBubbleText.isNotBlank()) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable {
                                onTapBubble()
                                openTextSelection?.invoke(cleanBubbleText)
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        SelectTextOutlineIcon(tint = palette.labelSecondary, modifier = Modifier.size(15.dp))
                    }
                }
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .clickable(onClick = onToggleSpeak),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = if (isSpeakingThis) Icons.Rounded.StopCircle else Icons.AutoMirrored.Rounded.VolumeUp,
                        contentDescription = "朗读",
                        tint = if (isSpeakingThis) palette.brandText else palette.labelSecondary,
                        modifier = Modifier.size(16.dp),
                    )
                }
                if (billingEstimate != null) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable { onOpenBilling(billingEstimate) },
                        contentAlignment = Alignment.Center,
                    ) {
                        CoinsOutlineIcon(tint = palette.labelSecondary, modifier = Modifier.size(15.dp))
                    }
                }
                if (row.isLastMessage && !isGenerating) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable(onClick = onRegenerate),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Rounded.Refresh, contentDescription = "重新生成", tint = palette.labelSecondary, modifier = Modifier.size(16.dp))
                    }
                }
            }
        }
    }
}

/**
 * 角色单聊“对方正在输入…”动态三点波浪气泡行（可选附带“正在搜索/查阅网页”实时状态文案），纯 `graphicsLayer` 驱动 120fps 相位错位弹跳。
 */
@Composable
internal fun CharacterTypingBubbleRow(
    character: CharacterCard?,
    showAvatar: Boolean,
    topPadding: Dp,
    searchStatusLabel: String? = null,
    onTapAvatar: () -> Unit = {},
) {
    val palette = LocalNuwaPalette.current
    val avatarSize = 34.dp
    val charName = character?.name?.ifBlank { "角色" } ?: "角色"
    val charPreset = character?.avatarPreset ?: CharacterAvatarPreset.INK_SWORD
    val charAvatarUri = character?.avatarUri

    val bubbleShape = remember(showAvatar) {
        if (showAvatar) {
            RoundedCornerShape(topStart = 6.dp, topEnd = 18.dp, bottomStart = 18.dp, bottomEnd = 18.dp)
        } else {
            RoundedCornerShape(topStart = 12.dp, topEnd = 18.dp, bottomStart = 18.dp, bottomEnd = 18.dp)
        }
    }
    val bubbleBg = if (palette.isDark) palette.drawerCardFill else palette.sheetBg
    val dotColor = palette.labelTertiary

    val infiniteTransition = rememberInfiniteTransition(label = "lineTypingBubble")
    val phase by infiniteTransition.animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 1050, easing = androidx.compose.animation.core.LinearEasing),
            repeatMode = RepeatMode.Restart,
        ),
        label = "lineTypingPhase",
    )

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = topPadding),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.Start,
    ) {
        if (showAvatar) {
            CharacterAvatarBadge(
                name = charName,
                preset = charPreset,
                avatarUri = charAvatarUri,
                size = avatarSize,
                modifier = Modifier
                    .clip(CircleShape)
                    .clickable(enabled = character != null, onClick = onTapAvatar),
            )
        } else {
            Spacer(modifier = Modifier.width(avatarSize))
        }
        Spacer(modifier = Modifier.width(8.dp))

        Row(
            modifier = Modifier
                .heightIn(min = 38.dp)
                .clip(bubbleShape)
                .background(bubbleBg, bubbleShape)
                .border(0.6.dp, palette.controlBorder, bubbleShape)
                .padding(horizontal = 14.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (!searchStatusLabel.isNullOrBlank()) {
                Icon(
                    imageVector = Icons.Rounded.Language,
                    contentDescription = null,
                    tint = palette.brandText,
                    modifier = Modifier.size(14.dp),
                )
                Text(
                    text = searchStatusLabel,
                    fontSize = 12.5.sp,
                    fontWeight = FontWeight.Medium,
                    color = palette.labelSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            for (idx in 0 until 3) {
                Box(
                    modifier = Modifier
                        .size(6.5.dp)
                        .graphicsLayer {
                            // Staggered smooth wave like LINE / iMessage typing dots
                            val local = ((phase - idx * 0.16f) % 1f + 1f) % 1f
                            val wave = if (local < 0.56f) {
                                sin((local / 0.56f) * PI).toFloat()
                            } else {
                                0f
                            }
                            translationY = -wave * 3.8.dp.toPx()
                            alpha = 0.36f + 0.64f * wave
                            val sc = 0.90f + 0.14f * wave
                            scaleX = sc
                            scaleY = sc
                        }
                        .clip(CircleShape)
                        .background(dotColor, CircleShape),
                )
            }
        }
    }
}
