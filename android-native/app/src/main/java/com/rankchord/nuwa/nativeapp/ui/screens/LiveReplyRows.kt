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
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocks
import com.rankchord.nuwa.nativeapp.ui.components.splitStreamingMarkdownPrefix

internal fun advanceSafeCharIndex(text: String, current: Int, step: Int): Int {
    val rawNext = (current + step).coerceAtMost(text.length)
    if (rawNext in 1 until text.length && text[rawNext - 1].isHighSurrogate()) {
        return (rawNext + 1).coerceAtMost(text.length)
    }
    return rawNext
}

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
 * State for one live reply in one display mode. Each LazyColumn slot reads its own
 * rows so pacing a tail paragraph does not invalidate the entire timeline.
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

    private var stablePrefixLen = 0
    private var stablePrefixTailSig = ""

    fun publish(
        msg: ChatMessage,
        pres: ReplyPresentation,
        isFirst: Boolean,
        locale: AppLocale,
        classicUi: Boolean,
        compactProgress: CompactionProgress?,
        versionInfo: MessageVersionInfo?,
    ) {
        if (isCharacterSession) {
            publishCharacter(msg, pres, isFirst, locale)
            return
        }
        val msgTopPad = if (isFirst) 0.dp else 18.dp
        val compactingBefore = msg.isStreaming && compactProgress != null
        val showHeader = msg.recalledMemory != null ||
            pres.hasDisclosure ||
            pres.steps.isNotEmpty() ||
            (pres.answer.isEmpty() && (compactingBefore || msg.isStreaming))

        // Once the answer starts growing, keep the header stable until its own content changes.
        val previous = headerRow?.presentation
        if (!showHeader) {
            headerRow = null
        } else if (
            previous == null ||
            previous.hasDisclosure != pres.hasDisclosure ||
            previous.processing != pres.processing ||
            previous.totalThinkingSeconds != pres.totalThinkingSeconds ||
            previous.steps != pres.steps ||
            previous.answer.isEmpty() != pres.answer.isEmpty()
        ) {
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

        publishBlocks(msg.id, pres, if (showHeader) 12.dp else msgTopPad, classicUi)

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

    private fun publishBlocks(messageId: String, pres: ReplyPresentation, firstPadding: Dp, classicUi: Boolean) {
        val (stablePrefix, activeTail) = splitStreamingMarkdownPrefix(pres.answer)
        if (stablePrefix.length != stablePrefixLen) {
            val canAppendDelta = stablePrefixLen > 0 &&
                stablePrefix.length > stablePrefixLen &&
                stablePrefixTailSig.isNotEmpty() &&
                stablePrefix.regionMatches(
                    stablePrefixLen - stablePrefixTailSig.length,
                    stablePrefixTailSig,
                    0,
                    stablePrefixTailSig.length,
                )
            val kept = if (canAppendDelta) stableBlockRows else emptyList()
            val delta = if (canAppendDelta) stablePrefix.substring(stablePrefixLen) else stablePrefix
            if (delta.isBlank()) {
                stableBlockRows = kept
            } else {
                val blocks = parseMarkdownBlocks(delta)
                stableBlockRows = buildList(kept.size + blocks.size) {
                    addAll(kept)
                    appendAnswerBlocks(messageId, blocks, pres.sources, firstPadding, classicUi, kept.lastOrNull())
                }
            }
            stablePrefixLen = stablePrefix.length
            stablePrefixTailSig = stablePrefix.takeLast(48)
        }

        tailBlockRows = if (activeTail.isEmpty()) emptyList() else buildList {
            appendAnswerBlocks(
                messageId = messageId,
                blocks = parseMarkdownBlocks(activeTail),
                sources = pres.sources,
                firstPadding = firstPadding,
                classicUi = classicUi,
                previousRow = stableBlockRows.lastOrNull(),
                streaming = true,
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
