package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.runtime.Immutable
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode
import com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocksCached
import com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode

/**
 * 模块职责：聊天时间线消息树的块级扁平虚拟化行定义（[ChatListRow]）与会话级静态行增量投影缓存器（[ChatTimelineRows]）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 将滑动窗口截取后的历史静态消息传入 [ChatTimelineRows.project]，生成扁平 `List<ChatListRow>` 交由主 `LazyColumn` 渲染。
 * - 下游消费方：`ChatScreen`、`CharacterMessageRows`、`ChatTimelineSearch`、`LiveReplyRows` 共享统一的 `key` 与 `contentType` 协议。
 *
 * UI线程与虚拟化性能核心约束：
 * - 块级拍平虚拟化：绝不把整条数万字的助手回复塞进单个巨大的 `LazyColumn` Item（会导致 Compose 一次性测量数万像素并在滚动边界卡顿）；
 *   而是拆分为 `AssistantHeader` + 若干 `AssistantThoughtBlock` / `AssistantToolStep` + 若干 `AssistantBlock` + `AssistantFooter` 独立虚拟化行，仅测量屏幕可见段落。
 * - 流式转静态零跳动：[appendAnswerBlocks] 在流式阶段（[LiveReplyRows]）与历史固化阶段（[ChatTimelineRows]）生成完全一致的 `key`（`ab_<msgId>_<blockIdx>`）与段落间距，
 *   确保流式结束写入历史列表的那一帧滚动位置与节点复用 100% 平滑无缝。
 * - 引用相等增量缓存（`CachedStaticMessageRows`）：通过 `cached.message === msg` 等条件直接复用未变更消息的已解析行列表，并自动淘汰滑出当前窗口的消息缓存防止内存堆积。
 */

/** 聊天时间线 `LazyColumn` 共享的不可变多态扁平行模型（统一提供稳定 `key` 与 `contentType`）。 */
@Immutable
internal sealed class ChatListRow {
    abstract val key: String
    abstract val contentType: String

    @Immutable
    data class User(
        val message: ChatMessage,
        val versionInfo: MessageVersionInfo?,
        val topPadding: Dp,
    ) : ChatListRow() {
        override val key: String get() = "u_${message.id}"
        override val contentType: String get() = "user"
    }

    @Immutable
    data class AssistantHeader(
        val message: ChatMessage,
        val presentation: ReplyPresentation,
        val isLast: Boolean,
        val compactingBeforeReply: Boolean,
        val compactProgress: CompactionProgress?,
        val topPadding: Dp,
        val renderExpandedStepsInline: Boolean = false,
    ) : ChatListRow() {
        override val key: String get() = "ah_${message.id}"
        override val contentType: String get() = "asst_hdr"
    }

    @Immutable
    data class AssistantThoughtBlock(
        val messageId: String,
        val stepIndex: Int,
        val blockIndex: Int,
        val block: NuwaMdBlock,
        val isFirstInStep: Boolean,
        val drawRailAbove: Boolean,
        val drawRailBelow: Boolean,
        val topPadding: Dp,
    ) : ChatListRow() {
        override val key: String get() = "atb_${messageId}_${stepIndex}_$blockIndex"
        override val contentType: String get() = "atb_${block.typeTag}"
    }

    @Immutable
    data class AssistantToolStep(
        val messageId: String,
        val stepIndex: Int,
        val step: ReplyStep,
        val hasNextStep: Boolean,
        val topPadding: Dp,
    ) : ChatListRow() {
        override val key: String get() = "ats_${messageId}_$stepIndex"
        override val contentType: String get() = when (step) {
            is ReplyStep.Search -> "ats_search"
            is ReplyStep.Pages -> "ats_pages"
            else -> "ats_other"
        }
    }

    @Immutable
    data class AssistantBlock(
        val messageId: String,
        val blockIndex: Int,
        val block: NuwaMdBlock,
        val topPadding: Dp,
        val isStreamingTail: Boolean = false,
        val searchSources: List<WebSearchResultItem> = emptyList(),
    ) : ChatListRow() {
        override val key: String get() = "ab_${messageId}_$blockIndex"
        override val contentType: String get() = block.typeTag
    }

    @Immutable
    data class AssistantFooter(
        val message: ChatMessage,
        val presentation: ReplyPresentation,
        val isLast: Boolean,
        val versionInfo: MessageVersionInfo?,
        val topPadding: Dp,
    ) : ChatListRow() {
        override val key: String get() = "af_${message.id}"
        override val contentType: String get() = "asst_ftr"
    }

    @Immutable
    data class Compaction(
        val sessionId: String,
        val span: CompactionSpan,
    ) : ChatListRow() {
        override val key: String get() = "cp_${span.id}"
        override val contentType: String get() = "compaction"
    }

    /**
     * LINE / WeChat-style single chat bubble emitted per natural text segment in 1v1 Character Chat.
     * Hides all LLM thinking/process chrome so the conversation feels like messaging a real person.
     */
    @Immutable
    data class CharacterBubble(
        val message: ChatMessage,
        val presentation: ReplyPresentation,
        val bubbleIndex: Int,
        val text: String,
        val isFirstInGroup: Boolean,
        val isLastInGroup: Boolean,
        val isLastMessage: Boolean,
        val topPadding: Dp,
        val isStreamingTail: Boolean = false,
        val isLiveAppear: Boolean = false,
    ) : ChatListRow() {
        override val key: String get() = "cb_${message.id}_$bubbleIndex"
        override val contentType: String get() = "char_bubble"
    }

    /**
     * LINE-style animated `...` typing bubble shown while the character is thinking or composing the next bubble.
     */
    @Immutable
    data class CharacterTyping(
        val messageId: String,
        val showAvatar: Boolean,
        val topPadding: Dp,
        val searchStatusLabel: String? = null,
    ) : ChatListRow() {
        override val key: String get() = "ct_$messageId"
        override val contentType: String get() = "char_typing"
    }
}

/** 将解析后的助手正文 Markdown 块追加为扁平 `AssistantBlock` 行列表，严格对齐流式尾部与历史静态行的 `key` 及垂直段间距。 */
internal fun MutableList<in ChatListRow.AssistantBlock>.appendAnswerBlocks(
    messageId: String,
    blocks: List<NuwaMdBlock>,
    sources: List<WebSearchResultItem>,
    firstPadding: Dp,
    classicUi: Boolean,
    previousRow: ChatListRow.AssistantBlock? = null,
    streaming: Boolean = false,
) {
    val start = previousRow?.let { it.blockIndex + 1 } ?: 0
    blocks.forEachIndexed { index, block ->
        val previous = if (index == 0) previousRow?.block else blocks[index - 1]
        val padding = if (previous == null) firstPadding else {
            markdownBlockTopGapDp(block, previous, muted = false, classicUi = classicUi).dp
        }
        add(
            ChatListRow.AssistantBlock(
                messageId = messageId,
                blockIndex = start + index,
                block = block,
                topPadding = padding,
                isStreamingTail = streaming && index == blocks.lastIndex,
                searchSources = sources,
            )
        )
    }
}

private class CachedStaticMessageRows(
    val message: ChatMessage,
    val versionInfo: MessageVersionInfo?,
    val compactionSpan: CompactionSpan?,
    val isFirst: Boolean,
    val isLast: Boolean,
    val presentation: ReplyPresentation?,
    val compactProgress: CompactionProgress?,
    val thinkingExpanded: Boolean,
    val classicUi: Boolean,
    val hasCharCalls: Boolean,
    val isCharacterSession: Boolean,
    val rows: List<ChatListRow>,
)

/** 绑定单个活跃会话的静态消息扁平行投影缓存器：命中未变消息时 O(1) 复用行切片，并在每次投影末尾清理窗口外过期条目。 */
internal class ChatTimelineRows(private val activeSessionId: String?) {
    private val cache = HashMap<String, CachedStaticMessageRows>()

    fun project(
        messages: List<ChatMessage>,
        versions: Map<String, MessageVersionInfo> = emptyMap(),
        compactionAfterMessage: Map<String, CompactionSpan> = emptyMap(),
        prebuiltPresentations: Map<String, ReplyPresentation> = emptyMap(),
        compactProgress: CompactionProgress? = null,
        hasMoreBefore: Boolean = false,
        hasMoreAfter: Boolean = false,
        alwaysExpandThinking: Boolean = false,
        classicUi: Boolean = false,
        disclosureOverrides: Map<String, ThinkingDisplayMode> = emptyMap(),
        hasCharacterCallMessageIds: Set<String> = emptySet(),
        isCharacterSession: Boolean = false,
    ): List<ChatListRow> {
        if (messages.isEmpty()) {
            cache.clear()
            return emptyList()
        }
        val rows = ArrayList<ChatListRow>(messages.size * 4)
        val seenIds = HashSet<String>(messages.size * 2)
        messages.forEachIndexed { idx, msg ->
            seenIds.add(msg.id)
            val isFirst = !hasMoreBefore && idx == 0
            val isLast = !hasMoreAfter && idx == messages.lastIndex
            val versionInfo = versions[msg.id]
            val compactionSpan = compactionAfterMessage[msg.id]
            val effectiveCompact = if (isLast && msg.isStreaming) compactProgress else null
            val cached = cache[msg.id]
            val pres = if (msg.role == "user") null else {
                prebuiltPresentations[msg.id]
                    ?: cached?.takeIf { it.message === msg }?.presentation
                    ?: ReplyPresentation.build(msg)
            }
            val thinkingExpanded = if (pres != null && pres.steps.isNotEmpty()) {
                resolveThinkingDisplayMode(
                    presentation = pres,
                    modeOverride = disclosureOverrides[msg.id],
                    alwaysExpandThinking = alwaysExpandThinking,
                    classicUi = classicUi,
                ) == ThinkingDisplayMode.EXPANDED
            } else {
                false
            }

            val hasCharCalls = msg.id in hasCharacterCallMessageIds
            if (cached != null &&
                cached.message === msg &&
                cached.versionInfo == versionInfo &&
                cached.compactionSpan === compactionSpan &&
                cached.isFirst == isFirst &&
                cached.isLast == isLast &&
                cached.compactProgress == effectiveCompact &&
                cached.thinkingExpanded == thinkingExpanded &&
                cached.classicUi == classicUi &&
                cached.hasCharCalls == hasCharCalls &&
                cached.isCharacterSession == isCharacterSession
            ) {
                rows.addAll(cached.rows)
                return@forEachIndexed
            }

            val msgRows = ArrayList<ChatListRow>(6)
            val msgTopPad = when {
                isFirst && classicUi && msg.role == "user" -> 22.dp
                isFirst -> 0.dp
                isCharacterSession -> 14.dp
                else -> 18.dp
            }
            if (msg.role == "user") {
                msgRows.add(ChatListRow.User(msg, versionInfo, msgTopPad))
            } else if (isCharacterSession) {
                // Character 1v1 Messenger Mode: hide all thinking/recall/AI-disclaimer scaffolding,
                // split reply segments into natural stacked LINE/WeChat-style bubbles!
                val nonNullPres = pres!!
                val bubbles = CharacterCreationService.splitCharacterChatBubbles(nonNullPres.answer)
                bubbles.forEachIndexed { bIdx, seg ->
                    msgRows.add(
                        ChatListRow.CharacterBubble(
                            message = msg,
                            presentation = nonNullPres,
                            bubbleIndex = bIdx,
                            text = seg,
                            isFirstInGroup = bIdx == 0,
                            isLastInGroup = bIdx == bubbles.lastIndex,
                            isLastMessage = isLast,
                            topPadding = if (bIdx == 0) msgTopPad else 5.dp,
                        )
                    )
                }
                if (!msg.errorMessage.isNullOrBlank() || (bubbles.isEmpty() && !msg.isStreaming)) {
                    msgRows.add(
                        ChatListRow.AssistantFooter(
                            message = msg,
                            presentation = nonNullPres,
                            isLast = isLast,
                            versionInfo = null,
                            topPadding = if (bubbles.isNotEmpty()) 8.dp else msgTopPad,
                        )
                    )
                }
            } else {
                val nonNullPres = pres!!
                val compactingBefore = isLast && msg.isStreaming && effectiveCompact != null
                val showHeader = hasCharCalls ||
                    msg.recalledMemory != null ||
                    nonNullPres.hasDisclosure ||
                    nonNullPres.steps.isNotEmpty() ||
                    (nonNullPres.answer.isEmpty() && (compactingBefore || msg.isStreaming))

                if (showHeader) {
                    msgRows.add(
                        ChatListRow.AssistantHeader(
                            message = msg,
                            presentation = nonNullPres,
                            isLast = isLast,
                            compactingBeforeReply = compactingBefore,
                            compactProgress = effectiveCompact,
                            topPadding = msgTopPad,
                            renderExpandedStepsInline = false,
                        )
                    )
                }

                if (thinkingExpanded) {
                    nonNullPres.steps.forEachIndexed { sIdx, step ->
                        val hasNextStep = sIdx < nonNullPres.steps.lastIndex
                        when (step) {
                            is ReplyStep.Thought, is ReplyStep.Preamble -> {
                                val stepText = if (step is ReplyStep.Thought) step.text else (step as ReplyStep.Preamble).text
                                val tBlocks = parseMarkdownBlocksCached(stepText)
                                tBlocks.forEachIndexed { bIdx, tBlock ->
                                    val gapDp = if (bIdx == 0) 4.dp else markdownBlockTopGapDp(tBlock, tBlocks[bIdx - 1], muted = true, classicUi = classicUi).dp
                                    msgRows.add(
                                        ChatListRow.AssistantThoughtBlock(
                                            messageId = msg.id,
                                            stepIndex = sIdx,
                                            blockIndex = bIdx,
                                            block = tBlock,
                                            isFirstInStep = bIdx == 0,
                                            drawRailAbove = (hasNextStep || classicUi) && bIdx > 0,
                                            drawRailBelow = hasNextStep || classicUi,
                                            topPadding = gapDp,
                                        )
                                    )
                                }
                            }
                            is ReplyStep.Search, is ReplyStep.Pages -> {
                                msgRows.add(
                                    ChatListRow.AssistantToolStep(
                                        messageId = msg.id,
                                        stepIndex = sIdx,
                                        step = step,
                                        hasNextStep = hasNextStep,
                                        topPadding = 4.dp,
                                    )
                                )
                            }
                        }
                    }
                }

                val blocks = if (nonNullPres.answer.isNotEmpty()) parseMarkdownBlocksCached(nonNullPres.answer) else emptyList()
                msgRows.appendAnswerBlocks(
                    messageId = msg.id,
                    blocks = blocks,
                    sources = nonNullPres.sources,
                    firstPadding = if (showHeader) 12.dp else msgTopPad,
                    classicUi = classicUi,
                )

                val showFooter = nonNullPres.citations.isNotEmpty() ||
                    !msg.errorMessage.isNullOrBlank() ||
                    !msg.isStreaming
                if (showFooter) {
                    msgRows.add(
                        ChatListRow.AssistantFooter(
                            message = msg,
                            presentation = nonNullPres,
                            isLast = isLast,
                            versionInfo = versionInfo,
                            topPadding = if (blocks.isNotEmpty() || showHeader) 10.dp else msgTopPad,
                        )
                    )
                }
            }

            if (compactionSpan != null && activeSessionId != null && !isCharacterSession) {
                msgRows.add(ChatListRow.Compaction(activeSessionId, compactionSpan))
            }

            cache[msg.id] = CachedStaticMessageRows(
                message = msg,
                versionInfo = versionInfo,
                compactionSpan = compactionSpan,
                isFirst = isFirst,
                isLast = isLast,
                compactProgress = effectiveCompact,
                presentation = pres,
                thinkingExpanded = thinkingExpanded,
                classicUi = classicUi,
                hasCharCalls = hasCharCalls,
                isCharacterSession = isCharacterSession,
                rows = msgRows,
            )
            rows.addAll(msgRows)
        }
        if (cache.size > seenIds.size) {
            cache.keys.retainAll(seenIds)
        }
        return rows
    }
}
