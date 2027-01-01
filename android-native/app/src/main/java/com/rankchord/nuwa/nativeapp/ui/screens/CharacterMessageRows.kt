package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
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
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.service.IndependentSearch
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import com.rankchord.nuwa.nativeapp.service.ReplyBillingEstimate
import com.rankchord.nuwa.nativeapp.ui.components.AdaptiveNuwaText
import com.rankchord.nuwa.nativeapp.ui.components.CoinsOutlineIcon
import com.rankchord.nuwa.nativeapp.ui.components.MessageTextBody
import com.rankchord.nuwa.nativeapp.ui.components.RenderNuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.SearchSourcesSummaryButton
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocksCached
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import kotlin.math.PI
import kotlin.math.sin

/**
 * 模块职责：角色单聊（1v1 Character Chat）沉浸式即时通讯气泡行与实时输入跳跃三点气泡组件（LINE / iMessage Style Messenger Rows）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 在渲染 `ChatListRow.CharacterBubble` 与 `ChatListRow.CharacterTyping` 时分发至本模块。
 * - 沉浸式产品约束：隐藏一切 LLM 思考折叠框、记忆召回胶囊与模型免责提示；同一轮多段回复按首段/中段/尾段动态圆角堆叠成连发聊天气泡，
 *   长按直接选中原文。朗读、计费明细与末条重新生成共用选区浮栏，不改变消息高度。
 *
 * UI线程与渲染性能约束：
 * - 新气泡以淡入和轻微上移入场。动画只更新绘制层，文本追加与流式结束均不重启动画。
 * - 通过轻量正则 `CHARACTER_BUBBLE_MD_REGEX` 快速嗅探：纯口语对白走单组件 [AdaptiveNuwaText] 直出，仅在含有加粗/列表/链接或搜索来源角标时才降级解析 Markdown 块，大幅降低气泡组合开销。
 */

private val CHARACTER_BUBBLE_MD_REGEX = Regex("""(\*\*|__|`|~~|\[citation:\d+\]|\[.+]\(.+\)|^\s*(#{1,6}\s|[-*+]\s|\d+\.\s|>\s|\|))""", RegexOption.MULTILINE)

/** 角色单聊单段对话气泡行：支持分组动态圆角、淡入上移动画、搜索跳转闪烁高亮遮罩及长按悬浮操作栏。 */
@Composable
internal fun CharacterBubbleRow(
    row: ChatListRow.CharacterBubble,
    onEdit: (ChatMessage) -> Unit,
    character: CharacterCard?,
    locale: AppLocale,
    blinkAlphaProvider: (() -> Float)?,
    onTapAvatar: () -> Unit = {},
    onTapBubble: () -> Unit,
    onOpenSources: (List<WebSearchResultItem>, Int?) -> Unit,
    onOpenUrl: ((String) -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    val avatarSize = 34.dp
    val charName = character?.name?.ifBlank { "角色" } ?: "角色"
    val charPreset = character?.avatarPreset ?: CharacterAvatarPreset.INK_SWORD
    val charAvatarUri = character?.avatarUri

    val bubbleShape = ChatBubbleStyle.received(row.isFirstInGroup, row.isLastInGroup)
    // A live row can settle before the entrance finishes. Keep the animation tied to the
    // stable bubble key so that the last frame cannot be left partially transparent.
    val appearAnim = remember(row.key) { Animatable(if (row.isLiveAppear) 0f else 1f) }
    LaunchedEffect(row.key) {
        if (appearAnim.value < 1f) appearAnim.animateTo(1f, tween(180))
    }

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
                        .padding(top = 4.dp)
                        .clip(CircleShape)
                        .clickable(enabled = character != null, onClick = onTapAvatar),
                )
            } else {
                Spacer(modifier = Modifier.width(avatarSize))
            }
            Spacer(modifier = Modifier.width(8.dp))

            Box(
                modifier = Modifier
                    .widthIn(max = ChatBubbleStyle.MaxWidth)
                    .graphicsLayer {
                        val progress = appearAnim.value
                        alpha = progress
                        translationY = (1f - progress) * 4.dp.toPx()
                    }
                    .clip(bubbleShape)
                    .background(palette.replyBubbleBg)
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
                    .clickable(onClick = onTapBubble)
                    .padding(
                        horizontal = ChatBubbleStyle.HorizontalPadding,
                        vertical = ChatBubbleStyle.VerticalPadding,
                    ),
            ) {
                if (hasMarkdown) {
                    val blocks = remember(row.text) { parseMarkdownBlocksCached(row.text) }
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        blocks.forEachIndexed { idx, block ->
                            MessageTextBody(row.key, idx, longPress = !row.isStreamingTail) {
                                RenderNuwaMdBlock(
                                    block = block,
                                    fitTextWidth = true,
                                    baseTextSizeSp = ChatBubbleStyle.TextSize,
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
                    }
                } else {
                    MessageTextBody(row.key, longPress = !row.isStreamingTail) {
                        AdaptiveNuwaText(
                            text = row.text,
                            baseTextSizeSp = ChatBubbleStyle.TextSize,
                            lineSpacingMultiplier = ChatBubbleStyle.LineSpacing,
                            color = palette.labelPrimary,
                            selectable = false,
                        )
                    }
                }
            }
        }

        if (row.isLastInGroup && !row.message.isStreaming && row.message.replyEdit != null) {
            ReplyEditMark(row.message, locale, onEdit, Modifier.padding(start = avatarSize + 8.dp))
        }
        if (row.isLastInGroup && !row.message.isStreaming && hasSources) {
            Box(modifier = Modifier.padding(start = avatarSize + 8.dp)) {
                SearchSourcesSummaryButton(
                    results = row.presentation.sources,
                    providerTitle = IndependentSearch.sourceTitle(row.message, locale),
                    locale = locale,
                    onClick = { onOpenSources(row.presentation.sources, null) },
                )
            }
        }
    }
}

/** Keep the original role-specific operations on the selection toolbar, outside the message layout. */
@Composable
internal fun CharacterSelectionActions(
    row: ChatListRow.CharacterBubble,
    settings: AppSettings,
    isGenerating: Boolean,
    speakingMessageId: String?,
    onToggleSpeak: () -> Unit,
    onOpenBilling: (ReplyBillingEstimate) -> Unit,
    onContinue: () -> Unit,
    onRegenerate: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val speaking = speakingMessageId == row.message.id
    val english = settings.locale == AppLocale.EN_US
    val estimate = remember(row.message, settings) {
        ReplyBilling.estimateForMessage(row.message, settings)
    }
    val button = Modifier.size(40.dp).clip(CircleShape)
    Box(button.clickable(onClick = onToggleSpeak), contentAlignment = Alignment.Center) {
        Icon(
            imageVector = if (speaking) Icons.Rounded.StopCircle else Icons.AutoMirrored.Rounded.VolumeUp,
            contentDescription = when {
                speaking -> if (english) "Stop reading" else "停止朗读"
                english -> "Read aloud"
                else -> "朗读"
            },
            tint = if (speaking) palette.brandText else palette.labelSecondary,
            modifier = Modifier.size(18.dp),
        )
    }
    if (estimate != null) {
        Box(
            button.clickable { onOpenBilling(estimate) }.semantics {
                contentDescription = if (english) "Billing details" else "计费明细"
            },
            contentAlignment = Alignment.Center,
        ) {
            CoinsOutlineIcon(tint = palette.labelSecondary, modifier = Modifier.size(17.dp))
        }
    }
    if (row.isLastMessage && !isGenerating) {
        if (row.message.canContinueReply) {
            androidx.compose.material3.Text(
                if (english) "Continue" else "继续生成", color = palette.brandText, fontSize = 14.sp, maxLines = 1,
                modifier = Modifier.clickable(onClick = onContinue).padding(12.dp),
            )
        }
        Box(button.clickable(onClick = onRegenerate), contentAlignment = Alignment.Center) {
            Icon(
                Icons.Rounded.Refresh, contentDescription = L10n.t("regenerate", settings.locale),
                tint = palette.labelSecondary, modifier = Modifier.size(18.dp),
            )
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

    val bubbleShape = ChatBubbleStyle.received(first = showAvatar, last = true)
    val dotColor = palette.brandText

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
                .heightIn(min = 43.dp)
                .background(palette.replyBubbleBg, bubbleShape)
                .padding(horizontal = ChatBubbleStyle.HorizontalPadding, vertical = 8.dp),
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
                    modifier = Modifier.weight(1f, fill = false),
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
                        .size(5.5.dp)
                        .graphicsLayer {
                            // Staggered smooth wave like LINE / iMessage typing dots
                            val local = ((phase - idx * 0.16f) % 1f + 1f) % 1f
                            val wave = if (local < 0.56f) {
                                sin((local / 0.56f) * PI).toFloat()
                            } else {
                                0f
                            }
                            translationY = -wave * 2.8.dp.toPx()
                            alpha = 0.35f + 0.50f * wave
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
