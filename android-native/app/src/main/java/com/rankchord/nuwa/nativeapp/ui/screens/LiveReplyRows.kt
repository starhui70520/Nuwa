package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.ToolStepStatus
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.StreamingMarkdownPrefixSplitter
import com.rankchord.nuwa.nativeapp.ui.components.findSafeStreamingParagraphSplit
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocks

/**
 * 模块职责：正在流式生成的最后一条助手回复的自适应追帧吐字配速器（Adaptive Token Pacer）与细粒度 `LazyColumn` 槽位状态容器。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 监听高频 `ChatViewModel.liveReply` 流，通过 VSync 帧循环调用 [pacingSpeedForBacklog]、[advanceSafeCharIndex]、
 *   [buildPacedReplyPresentation] 平滑推进已显示字符游标，并将结果喂给 [LiveReplyRows.publish]。
 * - 下游消费方：`ChatScreen` 的主 `LazyColumn` 分别独立读取 `headerRow`、`stableBlockRows`、`tailBlockRows`（或角色单聊的 `characterBubbleRows`、`characterTypingRow`）与 `footerRow`。
 *
 * UI线程、UTF-16 安全与局部重组约束：
 * - 防半个 Emoji 与半截角标撕裂：[advanceSafeCharIndex] 检测到 UTF-16 高代理项（High Surrogate）时自动跨过完整代理对；
 *   [safePacedAnswerLength] 对末尾未闭合的 `[citation:N]` 标签自动暂缓到 `[` 之前，杜绝流式吐字途中闪出裸 `[citation:1` 源码。
 * - 增量前缀固化（`publishBlocks`）：利用 `splitStreamingMarkdownPrefix` 将已封口的前序 Markdown 块追加缓存至 `stableBlockRows`，
 *   每帧吐字仅更新 `tailBlockRows`，使上千字流式回复的前序段落与历史时间线保持 0% 重复重组。
 */

/** 按步长 `step` 安全推进字符串下标，若落点恰好切开 UTF-16 Emoji 代理对则自动补齐至完整码点边界。 */
internal fun advanceSafeCharIndex(text: String, current: Int, step: Int): Int {
    val rawNext = (current + step).coerceAtMost(text.length)
    if (rawNext in 1 until text.length && text[rawNext - 1].isHighSurrogate()) {
        return (rawNext + 1).coerceAtMost(text.length)
    }
    return rawNext
}

/** 根据待显示缓冲区积压字符数 `backlog` 动态计算平滑追帧吐字速率（字符/秒），兼顾少量 Token 时的匀速呼吸感与大块突发到达时的零延迟追平。 */
internal fun pacingSpeedForBacklog(backlog: Int): Float = when {
    backlog <= 4 -> 36f
    backlog <= 16 -> 52f + (backlog - 4) * 4.5f
    backlog <= 60 -> 106f + (backlog - 16) * 5.0f
    backlog <= 200 -> 326f + (backlog - 60) * 6.5f
    else -> backlog * 6.5f
}

private fun safePacedAnswerLength(answer: String, rawLen: Int): Int {
    val clamped = rawLen.coerceIn(0, answer.length)
    if (clamped >= answer.length) return clamped
    // Never slice mid-way through a `[citation:N]` token while streaming character-by-character.
    val lookbackStart = (clamped - 15).coerceAtLeast(0)
    val openIdx = answer.lastIndexOf('[', clamped - 1)
    if (openIdx >= lookbackStart) {
        val afterOpen = answer.substring(openIdx)
        val isCitationPrefix = "[citation:".startsWith(afterOpen.take(clamped - openIdx)) ||
            afterOpen.startsWith("[citation:")
        if (isCitationPrefix) {
            val closeIdx = answer.indexOf(']', openIdx)
            if (closeIdx in openIdx until (openIdx + 16)) {
                return openIdx
            }
        }
    }
    return clamped
}

/** 按当前已平滑推进的正文字符数与思考字符数裁剪构建供当前帧渲染的 [ReplyPresentation] 快照。 */
internal fun buildPacedReplyPresentation(
    target: ReplyPresentation,
    displayedAnswerLen: Int,
    displayedThoughtLen: Int,
): ReplyPresentation {
    val safeLen = safePacedAnswerLength(target.answer, displayedAnswerLen)
    val pacedAnswer = if (safeLen < target.answer.length) {
        target.answer.substring(0, safeLen)
    } else {
        target.answer
    }
    val lastStep = target.steps.lastOrNull()
    val pacedSteps = if (lastStep is ReplyStep.Thought && displayedThoughtLen < lastStep.text.length) {
        target.steps.dropLast(1) + lastStep.copy(
            text = lastStep.text.substring(0, displayedThoughtLen.coerceAtLeast(0)),
        )
    } else {
        target.steps
    }
    return if (pacedAnswer === target.answer && pacedSteps === target.steps) {
        target
    } else {
        target.copy(answer = pacedAnswer, steps = pacedSteps)
    }
}

/**
 * 单条活跃流式回复的分槽位 Compose 状态持有器（区分普通 Markdown 多块模式与角色单聊连发气泡模式）。
 * 每个 `LazyColumn` item 仅订阅各自对应的 `mutableStateOf` 属性，确保尾部单字推进绝不使头部或前序已完成段落失效重组。
 */
internal class LiveReplyRows(private val isCharacterSession: Boolean) {
    var headerRow by mutableStateOf<ChatListRow.AssistantHeader?>(null)
        private set
    var stableBlockRows by mutableStateOf<List<ChatListRow.AssistantBlock>>(emptyList())
        private set
    var tailBlockRows by mutableStateOf<List<ChatListRow.AssistantBlock>>(emptyList())
        private set
    var characterBubbleRows by mutableStateOf<List<ChatListRow.CharacterBubble>>(emptyList())
        private set
    var characterTypingRow by mutableStateOf<ChatListRow.CharacterTyping?>(null)
        private set
    var footerRow by mutableStateOf<ChatListRow.AssistantFooter?>(null)
        private set

    private val prefixSplitter = StreamingMarkdownPrefixSplitter()
    private var stablePrefixLen = 0
    private var stablePrefixTailSig = ""
    private var stableEndedMidParagraph = false
    private var lastHasCharCalls = false
    private var lastBlocksMessageId: String? = null
    private var lastBlocksAnswer: String? = null
    private var lastBlocksSources: List<WebSearchResultItem>? = null
    private var lastBlocksFirstPadding: Dp = (-1).dp
    private var lastBlocksClassicUi: Boolean = false
    private var lastBlocksStreaming: Boolean = false

    fun publish(
        msg: ChatMessage,
        pres: ReplyPresentation,
        isFirst: Boolean,
        locale: AppLocale,
        classicUi: Boolean,
        compactProgress: CompactionProgress?,
        versionInfo: MessageVersionInfo?,
        hasCharCalls: Boolean = false,
    ) {
        if (isCharacterSession) {
            publishCharacter(msg, pres, isFirst, locale)
            return
        }
        val msgTopPad = if (isFirst) 0.dp else 18.dp
        val compactingBefore = msg.isStreaming && compactProgress != null
        val showHeader = hasCharCalls ||
            msg.recalledMemory != null ||
            pres.hasDisclosure ||
            pres.steps.isNotEmpty() ||
            (pres.answer.isEmpty() && (compactingBefore || msg.isStreaming))

        // Once the answer starts growing, keep the header stable until its own content changes.
        val previousRow = headerRow
        val previous = previousRow?.presentation
        if (!showHeader) {
            headerRow = null
            lastHasCharCalls = false
        } else if (
            previousRow == null ||
            previous == null ||
            lastHasCharCalls != hasCharCalls ||
            previousRow.compactingBeforeReply != compactingBefore ||
            previousRow.compactProgress != compactProgress ||
            previousRow.message.recalledMemory != msg.recalledMemory ||
            previous.hasDisclosure != pres.hasDisclosure ||
            previous.processing != pres.processing ||
            previous.totalThinkingSeconds != pres.totalThinkingSeconds ||
            previous.steps != pres.steps ||
            previous.answer.isEmpty() != pres.answer.isEmpty()
        ) {
            lastHasCharCalls = hasCharCalls
            headerRow = ChatListRow.AssistantHeader(
                message = msg,
                presentation = pres,
                isLast = true,
                compactingBeforeReply = compactingBefore,
                compactProgress = compactProgress,
                topPadding = msgTopPad,
                renderExpandedStepsInline = true,
            )
        }

        publishBlocks(msg.id, pres, if (showHeader) 12.dp else msgTopPad, classicUi, msg.isStreaming)

        val showFooter = pres.citations.isNotEmpty() || !msg.errorMessage.isNullOrBlank() || !msg.isStreaming
        val previousFooter = footerRow
        if (!showFooter) {
            footerRow = null
        } else if (
            previousFooter == null ||
            previousFooter.message.errorMessage != msg.errorMessage ||
            previousFooter.presentation.citations.size != pres.citations.size
        ) {
            footerRow = ChatListRow.AssistantFooter(
                message = msg,
                presentation = pres,
                isLast = true,
                versionInfo = versionInfo,
                topPadding = if (stableBlockRows.isNotEmpty() || tailBlockRows.isNotEmpty() || showHeader) 10.dp else msgTopPad,
            )
        }
    }

    private fun publishBlocks(
        messageId: String,
        pres: ReplyPresentation,
        firstPadding: Dp,
        classicUi: Boolean,
        isStreaming: Boolean,
    ) {
        val answer = pres.answer
        if (lastBlocksMessageId == messageId &&
            lastBlocksAnswer == answer &&
            lastBlocksFirstPadding == firstPadding &&
            lastBlocksClassicUi == classicUi &&
            lastBlocksStreaming == isStreaming &&
            (lastBlocksSources === pres.sources || lastBlocksSources == pres.sources)
        ) {
            return
        }
        val sourcesChanged = lastBlocksSources !== pres.sources && lastBlocksSources != pres.sources
        val layoutChanged = lastBlocksMessageId != messageId ||
            lastBlocksFirstPadding != firstPadding ||
            lastBlocksClassicUi != classicUi ||
            sourcesChanged
        lastBlocksMessageId = messageId
        lastBlocksAnswer = answer
        lastBlocksSources = pres.sources
        lastBlocksFirstPadding = firstPadding
        lastBlocksClassicUi = classicUi
        lastBlocksStreaming = isStreaming

        val structuralSplit = prefixSplitter.findSplitIndex(answer)
        val canKeepCommitted = !layoutChanged &&
            stablePrefixLen > 0 &&
            answer.length >= stablePrefixLen &&
            stablePrefixTailSig.isNotEmpty() &&
            answer.regionMatches(
                stablePrefixLen - stablePrefixTailSig.length,
                stablePrefixTailSig,
                0,
                stablePrefixTailSig.length,
            ) &&
            (isStreaming || !stableEndedMidParagraph)

        if (!canKeepCommitted && (stablePrefixLen > 0 || stableEndedMidParagraph)) {
            stableBlockRows = emptyList()
            stablePrefixLen = 0
            stablePrefixTailSig = ""
            stableEndedMidParagraph = false
        }

        // 1. Commit any newly completed structural Markdown blocks (blank lines, compact list items, headings, fences).
        if (structuralSplit > stablePrefixLen) {
            val delta = answer.substring(stablePrefixLen, structuralSplit)
            if (delta.isNotBlank()) {
                val kept = stableBlockRows
                val blocks = parseMarkdownBlocks(delta)
                val continued = stableEndedMidParagraph && blocks.firstOrNull() is NuwaMdBlock.Paragraph
                stableBlockRows = buildList(kept.size + blocks.size) {
                    addAll(kept)
                    appendAnswerBlocksWithContinuation(
                        messageId = messageId,
                        blocks = blocks,
                        sources = pres.sources,
                        firstPadding = firstPadding,
                        classicUi = classicUi,
                        previousRow = kept.lastOrNull(),
                        streaming = false,
                        firstContinuesParagraph = continued,
                    )
                }
            }
            stablePrefixLen = structuralSplit
            stablePrefixTailSig = answer.substring((structuralSplit - 48).coerceAtLeast(0), structuralSplit)
            stableEndedMidParagraph = false
        }

        // 2. While streaming an ultra-long single paragraph without blank lines (e.g. 6,000-char continuous prose),
        // freeze completed ~480-char balanced-delimiter sentence chunks into LazyColumn with 0.dp continuation gap
        // so the active Text composable only shapes & lays out the last < 500 chars!
        if (isStreaming && answer.length - stablePrefixLen >= 544) {
            val initialRemaining = answer.substring(stablePrefixLen)
            val parsedCheck = parseMarkdownBlocks(initialRemaining)
            if (parsedCheck.size == 1 && parsedCheck[0] is NuwaMdBlock.Paragraph) {
                var remainingStart = stablePrefixLen
                var appended: MutableList<ChatListRow.AssistantBlock>? = null
                while (answer.length - remainingStart >= 544) {
                    val remaining = if (remainingStart == stablePrefixLen) initialRemaining else answer.substring(remainingStart)
                    val splitRel = findSafeStreamingParagraphSplit(remaining)
                    if (splitRel <= 0) break
                    val chunkText = remaining.substring(0, splitRel).trimEnd()
                    if (chunkText.isEmpty()) break
                    val targetList = appended ?: ArrayList(stableBlockRows).also { appended = it }
                    val prevRow = targetList.lastOrNull()
                    val pad = when {
                        prevRow == null -> firstPadding
                        stableEndedMidParagraph -> 0.dp
                        else -> com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(
                            NuwaMdBlock.Paragraph(chunkText), prevRow.block, muted = false, classicUi = classicUi,
                        ).dp
                    }
                    targetList.add(
                        ChatListRow.AssistantBlock(
                            messageId = messageId,
                            blockIndex = (prevRow?.blockIndex ?: -1) + 1,
                            block = NuwaMdBlock.Paragraph(chunkText),
                            topPadding = pad,
                            isStreamingTail = false,
                            searchSources = pres.sources,
                        )
                    )
                    remainingStart += splitRel
                    stableEndedMidParagraph = true
                }
                if (appended != null) {
                    stableBlockRows = appended!!
                    stablePrefixLen = remainingStart
                    stablePrefixTailSig = answer.substring((remainingStart - 48).coerceAtLeast(0), remainingStart)
                }
            }
        }

        val activeTail = if (stablePrefixLen > 0) answer.substring(stablePrefixLen) else answer
        tailBlockRows = if (activeTail.isEmpty()) emptyList() else buildList {
            val tailBlocks = parseMarkdownBlocks(activeTail)
            val continued = stableEndedMidParagraph && tailBlocks.firstOrNull() is NuwaMdBlock.Paragraph
            appendAnswerBlocksWithContinuation(
                messageId = messageId,
                blocks = tailBlocks,
                sources = pres.sources,
                firstPadding = firstPadding,
                classicUi = classicUi,
                previousRow = stableBlockRows.lastOrNull(),
                streaming = isStreaming,
                firstContinuesParagraph = continued,
            )
        }
    }

    private fun MutableList<ChatListRow.AssistantBlock>.appendAnswerBlocksWithContinuation(
        messageId: String,
        blocks: List<NuwaMdBlock>,
        sources: List<WebSearchResultItem>,
        firstPadding: Dp,
        classicUi: Boolean,
        previousRow: ChatListRow.AssistantBlock?,
        streaming: Boolean,
        firstContinuesParagraph: Boolean,
    ) {
        if (!firstContinuesParagraph || blocks.isEmpty() || previousRow == null) {
            appendAnswerBlocks(messageId, blocks, sources, firstPadding, classicUi, previousRow, streaming)
            return
        }
        val firstRow = ChatListRow.AssistantBlock(
            messageId = messageId,
            blockIndex = previousRow.blockIndex + 1,
            block = blocks[0],
            topPadding = 0.dp,
            isStreamingTail = streaming && blocks.size == 1,
            searchSources = sources,
        )
        add(firstRow)
        if (blocks.size > 1) {
            appendAnswerBlocks(
                messageId = messageId,
                blocks = blocks.subList(1, blocks.size),
                sources = sources,
                firstPadding = firstPadding,
                classicUi = classicUi,
                previousRow = firstRow,
                streaming = streaming,
            )
        }
    }

    private fun publishCharacter(msg: ChatMessage, pres: ReplyPresentation, isFirst: Boolean, locale: AppLocale) {
        val msgTopPad = if (isFirst) 0.dp else 14.dp
        val staged = CharacterCreationService.splitStreamingCharacterBubbles(
            text = pres.answer,
            isStreaming = msg.isStreaming,
        )
        val allTexts = buildList {
            addAll(staged.committedBubbles)
            staged.activeBubble?.let { add(it) }
        }
        characterBubbleRows = allTexts.mapIndexed { idx, seg ->
            val isTailActive = staged.activeBubble != null && idx == allTexts.lastIndex
            ChatListRow.CharacterBubble(
                message = msg,
                presentation = pres,
                bubbleIndex = idx,
                text = seg,
                isFirstInGroup = idx == 0,
                isLastInGroup = idx == allTexts.lastIndex && !staged.showTypingIndicator,
                isLastMessage = true,
                topPadding = if (idx == 0) msgTopPad else 5.dp,
                isStreamingTail = isTailActive,
                isLiveAppear = true,
            )
        }
        val activeSearchStep = pres.steps.lastOrNull { it is ReplyStep.Search || it is ReplyStep.Pages }
        val liveSearchLabel: String? = when (activeSearchStep) {
            is ReplyStep.Search -> if (activeSearchStep.status == ToolStepStatus.ACTIVE) {
                val q = activeSearchStep.queries.firstOrNull { it.isNotBlank() }?.take(14)
                if (locale == AppLocale.EN_US) {
                    if (q != null) "Searching \"$q\"" else "Searching web"
                } else {
                    if (q != null) "正在搜索「$q」" else "正在搜索网页"
                }
            } else null
            is ReplyStep.Pages -> if (activeSearchStep.items.any { it.status == ToolStepStatus.ACTIVE }) {
                if (locale == AppLocale.EN_US) "Reading pages" else "正在查阅网页"
            } else null
            else -> null
        }
        characterTypingRow = if (staged.showTypingIndicator || liveSearchLabel != null) {
            ChatListRow.CharacterTyping(
                messageId = msg.id,
                showAvatar = allTexts.isEmpty(),
                topPadding = if (allTexts.isEmpty()) msgTopPad else 5.dp,
                searchStatusLabel = liveSearchLabel,
            )
        } else null

        if (msg.errorMessage.isNullOrBlank()) {
            footerRow = null
        } else if (footerRow?.message?.errorMessage != msg.errorMessage) {
            footerRow = ChatListRow.AssistantFooter(
                message = msg,
                presentation = pres,
                isLast = true,
                versionInfo = null,
                topPadding = 8.dp,
            )
        }
    }
}
