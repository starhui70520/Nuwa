package com.rankchord.nuwa.nativeapp.ui.screens

import android.content.Intent
import android.graphics.Bitmap
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.EaseInOut
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsDraggedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsBottomHeight
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.ArrowDownward
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.StopCircle
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.input.pointer.util.addPointerInputChange
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ImportProgress
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.NuwaVisualTier
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import com.rankchord.nuwa.nativeapp.service.ReplyBillingEstimate
import com.rankchord.nuwa.nativeapp.ui.components.CoinsOutlineIcon
import com.rankchord.nuwa.nativeapp.ui.components.ReplyBillingSheet
import com.rankchord.nuwa.nativeapp.ui.components.ActivityShimmerText
import com.rankchord.nuwa.nativeapp.ui.components.AdaptiveNuwaText
import com.rankchord.nuwa.nativeapp.ui.components.NuwaThinkingSparkles
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactilePress
import com.rankchord.nuwa.nativeapp.ui.components.BranchSwitcherPill
import com.rankchord.nuwa.nativeapp.ui.components.ChatComposer
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWaitingDots
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.components.HoldToTalkAuroraOverlay
import com.rankchord.nuwa.nativeapp.ui.components.CitationChipsStrip
import com.rankchord.nuwa.nativeapp.ui.components.CompactionDividerCard
import com.rankchord.nuwa.nativeapp.ui.components.ContextStatusRing
import com.rankchord.nuwa.nativeapp.ui.components.ImageLightboxDialog
import com.rankchord.nuwa.nativeapp.ui.components.LazyThoughtBlockRow
import com.rankchord.nuwa.nativeapp.ui.components.LazyToolStepRow
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.RecalledMemoryPill
import com.rankchord.nuwa.nativeapp.ui.components.RenderNuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.ReplyProcessView
import com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode
import com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode
import com.rankchord.nuwa.nativeapp.ui.components.SearchSourcesSheet
import com.rankchord.nuwa.nativeapp.ui.components.SearchSourcesSummaryButton
import com.rankchord.nuwa.nativeapp.ui.components.DrawerRow
import com.rankchord.nuwa.nativeapp.ui.components.SessionDrawer
import com.rankchord.nuwa.nativeapp.ui.components.copyToClipboard
import com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocks
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocksCached
import com.rankchord.nuwa.nativeapp.ui.components.splitStreamingMarkdownPrefix
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaBrandLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaEdgeFade
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaGesturePhysics
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaSystemThemeFonts
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.viewmodel.ActiveTimeline
import com.rankchord.nuwa.nativeapp.viewmodel.ChatUiState
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.min
import kotlin.math.sin

/**
 * Flattened LazyColumn row model so long Markdown replies recycle block-by-block
 * at 120fps instead of measuring 30+ paragraphs inside one giant item.
 */
@Immutable
private sealed class ChatListRow {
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

private class CachedStaticMessageRows(
    val message: ChatMessage,
    val versionInfo: MessageVersionInfo?,
    val compactionSpan: CompactionSpan?,
    val isFirst: Boolean,
    val isLast: Boolean,
    val compactProgress: CompactionProgress?,
    val thinkingExpanded: Boolean,
    val classicUi: Boolean,
    val hasCharCalls: Boolean,
    val isCharacterSession: Boolean,
    val rows: List<ChatListRow>,
)

private fun buildFlatChatRowsMemoized(
    messages: List<ChatMessage>,
    timeline: ActiveTimeline?,
    activeSessionId: String?,
    compactProgress: CompactionProgress?,
    cache: HashMap<String, CachedStaticMessageRows>,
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
        val versionInfo = timeline?.versions?.get(msg.id)
        val compactionSpan = timeline?.compactionAfterMessage?.get(msg.id)
        val effectiveCompact = if (isLast && msg.isStreaming) compactProgress else null
        val pres = if (msg.role == "user") null else {
            timeline?.prebuiltPresentations?.get(msg.id) ?: ReplyPresentation.build(msg)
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
        val cached = cache[msg.id]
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
            blocks.forEachIndexed { bIdx, block ->
                val pad = when {
                    bIdx == 0 && !showHeader -> msgTopPad
                    bIdx == 0 -> 12.dp
                    else -> markdownBlockTopGapDp(block, blocks[bIdx - 1], muted = false, classicUi = classicUi).dp
                }
                msgRows.add(
                    ChatListRow.AssistantBlock(
                        messageId = msg.id,
                        blockIndex = bIdx,
                        block = block,
                        topPadding = pad,
                        searchSources = nonNullPres.sources,
                    )
                )
            }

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
            thinkingExpanded = thinkingExpanded,
            classicUi = classicUi,
            hasCharCalls = hasCharCalls,
            isCharacterSession = isCharacterSession,
            rows = msgRows,
        )
        rows.addAll(msgRows)
    }
    if (cache.size > seenIds.size + 16) {
        cache.keys.retainAll(seenIds)
    }
    return rows
}

@Composable
fun ChatScreen(
    viewModel: ChatViewModel,
    onOpenSettings: (SettingsPage) -> Unit,
    onOpenContextSheet: () -> Unit,
    onOpenRankChordLogin: () -> Unit,
    onOpenUrl: (String) -> Unit,
    onRequestExportSessions: (Set<String>?, String) -> Unit,
    onShareSessionDirectly: (String) -> Unit,
    onPickCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
    onStartHoldVoiceWithPermission: () -> Boolean = { false },
) {
    val state by viewModel.uiState.collectAsState()
    val speechState by viewModel.speechState.collectAsState()
    val studioState by viewModel.creationStudioState.collectAsState()
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    val density = LocalDensity.current
    val locale = state.settings.locale

    var isAttachmentPanelOpen by remember { mutableStateOf(false) }
    var isInlineCameraOpen by remember { mutableStateOf(false) }
    var editingMessageId by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(state.activeSessionId) {
        isAttachmentPanelOpen = false
        isInlineCameraOpen = false
    }
    var searchSourcesToShow by remember { mutableStateOf<List<WebSearchResultItem>?>(null) }
    var searchSourcesHighlightIndex by remember { mutableStateOf<Int?>(null) }
    var previewBitmap by remember { mutableStateOf<Bitmap?>(null) }
    var renameTarget by remember { mutableStateOf<SessionSummary?>(null) }
    var billingEstimateToShow by remember { mutableStateOf<ReplyBillingEstimate?>(null) }

    // Standalone Character Card & Creation Group / Worldbook modal states
    var showCharacterSheet by remember { mutableStateOf(false) }
    var editingCharacterTarget by remember { mutableStateOf<CharacterCard?>(null) }
    var createCharacterImmediately by remember { mutableStateOf(false) }
    var attachCharacterToGroupId by remember { mutableStateOf<String?>(null) }
    var showCreationGroupSheet by remember { mutableStateOf(false) }
    var editingCreationGroupTarget by remember { mutableStateOf<CreationGroup?>(null) }
    var newInGroupChoiceTarget by remember { mutableStateOf<CreationGroup?>(null) }

    fun openCharacterStudio(target: CharacterCard?, createImmediately: Boolean = false, attachGroupId: String? = null) {
        editingCharacterTarget = target
        createCharacterImmediately = createImmediately
        attachCharacterToGroupId = attachGroupId
        showCharacterSheet = true
    }

    fun openCreationGroupStudio(target: CreationGroup?) {
        editingCreationGroupTarget = target
        showCreationGroupSheet = true
    }

    // Intercept Back for transient composer/inline-edit panels before MainActivity's root moveTaskToBack(true).
    BackHandler(enabled = editingMessageId != null) {
        editingMessageId = null
    }
    BackHandler(enabled = isInlineCameraOpen) {
        isInlineCameraOpen = false
    }
    BackHandler(enabled = isAttachmentPanelOpen) {
        isAttachmentPanelOpen = false
    }

    // Interactive Nuwa drawer reveal progress (0f = closed, 1f = open).
    // IMPORTANT: Never read `drawerProgress.value` or `drawerVisible` directly in ChatScreen's composition body!
    val visualTier = com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier.current
    val haptics = androidx.compose.ui.platform.LocalHapticFeedback.current
    val drawerProgress = remember { Animatable(0f) }
    var drawerMounted by remember { mutableStateOf(false) }
    var wideSidebarOpen by remember { mutableStateOf(true) }
    var drawerAnimJob by remember { mutableStateOf<Job?>(null) }

    // Lazily pre-warm the drawer once after startup settles so even the very first swipe has zero cold-mount jank,
    // and keep it warm-mounted (with alpha = 0f when closed -> zero overdraw) so scroll position & LazyColumn pool stay hot!
    LaunchedEffect(state.historyLoaded) {
        if (state.historyLoaded && !drawerMounted) {
            kotlinx.coroutines.delay(260L)
            drawerMounted = true
        }
    }

    fun animateDrawer(target: Float, initialVelocity: Float = 0f) {
        val wasOpen = drawerProgress.value > 0.5f
        val willOpen = target > 0.5f
        if (willOpen) {
            if (!drawerMounted) drawerMounted = true
            focusManager.clearFocus(force = true)
            keyboard?.hide()
            isAttachmentPanelOpen = false
            isInlineCameraOpen = false
        } else {
            focusManager.clearFocus(force = true)
            keyboard?.hide()
        }
        if (wasOpen != willOpen && state.settings.hapticFeedbackEnabled) {
            haptics.performHapticFeedback(androidx.compose.ui.hapticfeedback.HapticFeedbackType.TextHandleMove)
        }
        drawerAnimJob?.cancel()
        drawerAnimJob = scope.launch {
            drawerProgress.animateTo(
                targetValue = target,
                animationSpec = spring(
                    dampingRatio = Spring.DampingRatioNoBouncy,
                    stiffness = 460f,
                ),
                initialVelocity = initialVelocity,
            )
        }
    }

    fun openDrawer(initialVelocity: Float = 0f) = animateDrawer(1f, initialVelocity)
    fun closeDrawer(initialVelocity: Float = 0f) = animateDrawer(0f, initialVelocity)

    BoxWithConstraints(
        modifier = Modifier
            .fillMaxSize()
            .background(palette.sidebarFill),
    ) {
        val isWide = maxWidth >= 680.dp
        val drawerWidthDp = if (isWide) min(maxWidth.value * 0.35f, 300f).dp else min(maxWidth.value * 0.82f, 310f).dp
        val drawerWidthPx = with(density) { drawerWidthDp.toPx() }
        val parallaxPx = with(density) { 24.dp.toPx() }
        val maxShadowPx = with(density) { 20.dp.toPx() }

        if (!isWide) {
            DrawerBackHandler(
                drawerProgress = drawerProgress,
                onCloseDrawer = { closeDrawer() },
            )
        }

        val renderDrawer: @Composable () -> Unit = {
            SessionDrawerHost(
                viewModel = viewModel,
                studioState = studioState,
                settings = state.settings,
                onCloseDrawer = {
                    if (isWide) wideSidebarOpen = false else closeDrawer()
                },
                onNewChat = {
                    viewModel.newChat()
                    if (!isWide) closeDrawer()
                },
                onSelectSession = { id, targetMsgId ->
                    focusManager.clearFocus(force = true)
                    keyboard?.hide()
                    editingMessageId = null
                    viewModel.selectSession(id, targetMessageId = targetMsgId)
                    if (!isWide) closeDrawer()
                },
                onBranchSession = { id ->
                    viewModel.branchSession(id)
                    if (!isWide) closeDrawer()
                },
                onRequestRename = { renameTarget = it },
                onExportSession = { s ->
                    if (!isWide) closeDrawer()
                    onRequestExportSessions(setOf(s.id), L10n.t("exportSession", locale))
                },
                onBatchExport = { ids ->
                    if (!isWide) closeDrawer()
                    onRequestExportSessions(ids, "导出选中的 ${ids.size} 个对话")
                },
                onShareSession = { s ->
                    if (!isWide) closeDrawer()
                    onShareSessionDirectly(s.id)
                },
                onOpenSettings = {
                    if (!isWide) closeDrawer()
                    onOpenSettings(SettingsPage.ROOT)
                },
                onOpenBalance = {
                    if (!isWide) closeDrawer()
                    if (viewModel.uiState.value.settings.isUsingRankAIFree) {
                        onOpenSettings(SettingsPage.BALANCE)
                    } else {
                        onOpenUrl(NuwaDefaults.DEEPSEEK_TOP_UP_URL)
                    }
                },
                onOpenCharacterHub = { target ->
                    openCharacterStudio(target = target, createImmediately = false)
                },
                onCreateCharacter = { groupId ->
                    openCharacterStudio(target = null, createImmediately = true, attachGroupId = groupId)
                },
                onStartCharacterChat = { charId, groupId ->
                    focusManager.clearFocus(force = true)
                    keyboard?.hide()
                    editingMessageId = null
                    viewModel.startNewCharacterSession(charId, groupId)
                    if (!isWide) closeDrawer()
                },
                onStartCreationSession = { groupId ->
                    focusManager.clearFocus(force = true)
                    keyboard?.hide()
                    editingMessageId = null
                    viewModel.startNewCreationSession(groupId)
                    if (!isWide) closeDrawer()
                },
                onOpenCreationGroupSheet = { group ->
                    openCreationGroupStudio(group)
                },
                onOpenNewInGroupChoice = { group ->
                    newInGroupChoiceTarget = group
                },
                modifier = Modifier.width(drawerWidthDp),
            )
        }

        if (isWide) {
            Row(modifier = Modifier.fillMaxSize()) {
                AnimatedVisibility(visible = wideSidebarOpen) {
                    Row(modifier = Modifier.fillMaxHeight()) {
                        renderDrawer()
                        Box(modifier = Modifier.width(0.75.dp).fillMaxHeight().background(palette.controlBorder))
                    }
                }
                ChatMainSurface(
                    viewModel = viewModel,
                    state = state,
                    studioState = studioState,
                    speechState = speechState,
                    isWide = true,
                    drawerProgress = drawerProgress,
                    isAttachmentPanelOpen = isAttachmentPanelOpen,
                    isInlineCameraOpen = isInlineCameraOpen,
                    editingMessageId = editingMessageId,
                    onSetAttachmentPanelOpen = { isAttachmentPanelOpen = it },
                    onSetInlineCameraOpen = { isInlineCameraOpen = it },
                    onSetEditingMessageId = { editingMessageId = it },
                    onOpenDrawer = { wideSidebarOpen = !wideSidebarOpen },
                    onCloseDrawer = { wideSidebarOpen = false },
                    onOpenSettings = onOpenSettings,
                    onOpenContextSheet = onOpenContextSheet,
                    onOpenCharacterHub = { openCharacterStudio(it) },
                    onOpenCreationGroupSheet = { openCreationGroupStudio(it) },
                    onOpenSources = { list, hi ->
                        searchSourcesHighlightIndex = hi
                        searchSourcesToShow = list
                    },
                    onPreviewBitmap = { previewBitmap = it },
                    onOpenBilling = { billingEstimateToShow = it },
                    onOpenUrl = onOpenUrl,
                    onPickCamera = onPickCamera,
                    onPickGallery = onPickGallery,
                    onPickFiles = onPickFiles,
                    onStartHoldVoiceWithPermission = onStartHoldVoiceWithPermission,
                    modifier = Modifier.weight(1f),
                )
            }
        } else {
            val swipeEnabled = editingMessageId == null &&
                previewBitmap == null &&
                billingEstimateToShow == null &&
                !showCharacterSheet &&
                !showCreationGroupSheet &&
                newInGroupChoiceTarget == null
            val isSmooth = visualTier == NuwaVisualTier.SMOOTH
            val effectiveParallaxPx = if (isSmooth) with(density) { 16.dp.toPx() } else parallaxPx
            // Stationary gesture container: handles full-screen right-swipe to open drawer AND
            // full-screen left-swipe (over sidebar or chat card) to close with real VelocityTracker inertia.
            // Uses child-first Main pass + strict vertical bailout so LazyColumn scrolling & code/table
            // horizontal scrolling have ZERO interference.
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .pointerInput(drawerWidthPx, swipeEnabled) {
                        if (!swipeEnabled) return@pointerInput
                        val touchSlop = viewConfiguration.touchSlop
                        val rightEdgeExclusionPx = 36f * this.density
                        val velocityTracker = VelocityTracker()
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            velocityTracker.resetTracking()
                            velocityTracker.addPointerInputChange(down)

                            val pointerId = down.id
                            val startedNearRightEdge = down.position.x >= (size.width - rightEdgeExclusionPx)
                            val startProgress = drawerProgress.value
                            val startedOpen = startProgress > 0.5f
                            var locked = false
                            var totalDx = 0f
                            var totalDy = 0f
                            var currentProgress = startProgress

                            while (true) {
                                // Before locking: child-first Main pass so LazyColumn & horizontal code blocks win cleanly.
                                // Once locked: parent-first Initial pass so every move & release is consumed before children
                                // (prevents accidental clicks on sidebar rows / scrim and preserves clean 120Hz velocity!).
                                val pass = if (locked) PointerEventPass.Initial else PointerEventPass.Main
                                val event = awaitPointerEvent(pass)
                                val change = event.changes.firstOrNull { it.id == pointerId }
                                if (change == null || !change.pressed) {
                                    if (locked) {
                                        change?.consume()
                                        val vx = velocityTracker.calculateVelocity().x
                                        val vNorm = (vx / drawerWidthPx).coerceIn(-16f, 16f)
                                        val shouldOpen = NuwaGesturePhysics.shouldDrawerSettleOpen(
                                            startedOpen = startedOpen,
                                            currentProgress = currentProgress,
                                            totalDxPx = totalDx,
                                            velocityXPxPerSec = vx,
                                            density = this.density,
                                        )
                                        if (shouldOpen) openDrawer(vNorm) else closeDrawer(vNorm)
                                    }
                                    break
                                }

                                val delta = change.positionChange()
                                velocityTracker.addPointerInputChange(change)
                                if (!locked) {
                                    // Child already consumed (e.g. horizontalScroll code/table or vertical LazyColumn)
                                    if (change.isConsumed) break
                                    totalDx += delta.x
                                    totalDy += delta.y
                                    val absX = abs(totalDx)
                                    val absY = abs(totalDy)
                                    if (absY >= touchSlop && absY >= absX) {
                                        // Vertical scroll intent -> immediately bail out for 120fps LazyColumn
                                        break
                                    }
                                    currentProgress = drawerProgress.value
                                    val isCurrentlyClosed = currentProgress <= 0.01f
                                    // Avoid hijacking Android predictive-back swipes starting from the far right edge while closed
                                    if (isCurrentlyClosed && startedNearRightEdge) break
                                    val requiredSlop = if (isCurrentlyClosed) touchSlop * 1.15f else touchSlop * 0.85f
                                    val requiredAxisRatio = if (isCurrentlyClosed) 1.55f else 1.15f
                                    if (absX >= requiredSlop && absX > absY * requiredAxisRatio) {
                                        val canEngage = !isCurrentlyClosed || (totalDx > 0f)
                                        if (!canEngage) break
                                        locked = true
                                        if (!drawerMounted) drawerMounted = true
                                        drawerAnimJob?.cancel()
                                        keyboard?.hide()
                                        isAttachmentPanelOpen = false
                                        isInlineCameraOpen = false
                                        currentProgress = (currentProgress + totalDx / drawerWidthPx).coerceIn(0f, 1f)
                                        val snapVal = currentProgress
                                        scope.launch(start = CoroutineStart.UNDISPATCHED) { drawerProgress.snapTo(snapVal) }
                                        change.consume()
                                    }
                                } else {
                                    totalDx += delta.x
                                    totalDy += delta.y
                                    if (delta.x != 0f) {
                                        currentProgress = (currentProgress + delta.x / drawerWidthPx).coerceIn(0f, 1f)
                                        val snapVal = currentProgress
                                        scope.launch(start = CoroutineStart.UNDISPATCHED) { drawerProgress.snapTo(snapVal) }
                                    }
                                    change.consume()
                                }
                            }
                        }
                    },
            ) {
                // Keep drawer warm-mounted once ready; alpha=0f when closed skips GPU draw with zero overdraw
                // and eliminates 100% of frame-1 cold-mount jank on drawer swipe!
                // Hide closed drawer from Accessibility/TalkBack so ghost search fields never leak through chat.
                val drawerAccessibilityVisible by remember { derivedStateOf { drawerProgress.value > 0.01f } }
                if (drawerMounted) {
                    Box(
                        modifier = Modifier
                            .fillMaxHeight()
                            .then(if (drawerAccessibilityVisible) Modifier else Modifier.clearAndSetSemantics {})
                            .graphicsLayer {
                                val p = drawerProgress.value
                                translationX = (p - 1f) * effectiveParallaxPx
                                alpha = if (p <= 0.001f) 0f else if (isSmooth) 1f else (0.35f + 0.65f * p)
                            },
                    ) {
                        renderDrawer()
                    }
                }

                // Shifted chat surface — Smooth tier skips full-screen scale, dynamic clip & shadow rasterization!
                val surfaceModifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer {
                        val p = drawerProgress.value
                        translationX = drawerWidthPx * p
                        if (isSmooth) {
                            scaleX = 1f
                            scaleY = 1f
                            clip = false
                            shadowElevation = 0f
                        } else {
                            val scale = 1f - 0.055f * p
                            scaleX = scale
                            scaleY = scale
                            transformOrigin = TransformOrigin(0f, 0.5f)
                            if (p > 0.005f) {
                                val cornerPx = (28f * p).dp.toPx()
                                shape = RoundedCornerShape(cornerPx)
                                clip = true
                                shadowElevation = maxShadowPx * p
                            } else {
                                clip = false
                                shadowElevation = 0f
                            }
                        }
                    }

                ChatMainSurface(
                    viewModel = viewModel,
                    state = state,
                    studioState = studioState,
                    speechState = speechState,
                    isWide = false,
                    drawerProgress = drawerProgress,
                    isAttachmentPanelOpen = isAttachmentPanelOpen,
                    isInlineCameraOpen = isInlineCameraOpen,
                    editingMessageId = editingMessageId,
                    onSetAttachmentPanelOpen = { isAttachmentPanelOpen = it },
                    onSetInlineCameraOpen = { isInlineCameraOpen = it },
                    onSetEditingMessageId = { editingMessageId = it },
                    onOpenDrawer = { openDrawer() },
                    onCloseDrawer = { closeDrawer() },
                    onOpenSettings = onOpenSettings,
                    onOpenContextSheet = onOpenContextSheet,
                    onOpenCharacterHub = { openCharacterStudio(it) },
                    onOpenCreationGroupSheet = { openCreationGroupStudio(it) },
                    onOpenSources = { list, hi ->
                        searchSourcesHighlightIndex = hi
                        searchSourcesToShow = list
                    },
                    onPreviewBitmap = { previewBitmap = it },
                    onOpenBilling = { billingEstimateToShow = it },
                    onOpenUrl = onOpenUrl,
                    onPickCamera = onPickCamera,
                    onPickGallery = onPickGallery,
                    onPickFiles = onPickFiles,
                    onStartHoldVoiceWithPermission = onStartHoldVoiceWithPermission,
                    modifier = surfaceModifier,
                )
            }
        }
    }

    searchSourcesToShow?.let { list ->
        SearchSourcesSheet(
            results = list,
            locale = locale,
            highlightedIndex = searchSourcesHighlightIndex,
            onDismiss = {
                searchSourcesToShow = null
                searchSourcesHighlightIndex = null
            },
            onOpenUrl = onOpenUrl,
        )
    }

    previewBitmap?.let { bmp ->
        ImageLightboxDialog(bitmap = bmp, onDismiss = { previewBitmap = null })
    }

    billingEstimateToShow?.let { estimate ->
        ReplyBillingSheet(
            estimate = estimate,
            locale = locale,
            onDismiss = { billingEstimateToShow = null },
        )
    }

    renameTarget?.let { target ->
        var titleDraft by remember(target.id) { mutableStateOf(target.title) }
        AlertDialog(
            onDismissRequest = { renameTarget = null },
            title = { Text(L10n.t("rename", locale)) },
            text = {
                OutlinedTextField(
                    value = titleDraft,
                    onValueChange = { titleDraft = it },
                    singleLine = true,
                    placeholder = { Text("输入对话标题") },
                )
            },
            confirmButton = {
                TextButton(
                    enabled = titleDraft.trim().isNotEmpty(),
                    onClick = {
                        viewModel.renameSession(target.id, titleDraft)
                        renameTarget = null
                    },
                ) { Text(L10n.t("confirm", locale)) }
            },
            dismissButton = {
                TextButton(onClick = { renameTarget = null }) { Text(L10n.t("cancel", locale)) }
            },
        )
    }

    if (state.showLegacyFreeUpgrade) {
        AlertDialog(
            onDismissRequest = viewModel::dismissLegacyFreeUpgrade,
            title = { Text(L10n.t("legacyFreeUpgradeTitle", locale)) },
            text = { Text(L10n.t("legacyFreeUpgradeDesc", locale)) },
            confirmButton = {
                TextButton(onClick = {
                    viewModel.dismissLegacyFreeUpgrade()
                    onOpenRankChordLogin()
                }) { Text(L10n.t("legacyFreeUpgradeLogin", locale)) }
            },
            dismissButton = {
                TextButton(onClick = viewModel::dismissLegacyFreeUpgrade) {
                    Text(L10n.t("legacyFreeUpgradeLater", locale))
                }
            },
        )
    }

    newInGroupChoiceTarget?.let { group ->
        val groupChars = remember(group.characterIds, studioState.characters) {
            group.characterIds.mapNotNull { cid -> studioState.characters.firstOrNull { it.id == cid } }
        }
        NewInCreationGroupChoiceDialog(
            group = group,
            charactersInGroup = groupChars,
            allCharacters = studioState.characters,
            onDismiss = { newInGroupChoiceTarget = null },
            onStartCreationSession = { gid ->
                newInGroupChoiceTarget = null
                focusManager.clearFocus(force = true)
                keyboard?.hide()
                editingMessageId = null
                viewModel.startNewCreationSession(gid)
                if (drawerProgress.value > 0.01f) closeDrawer()
            },
            onStartCharacterChat = { charId, gid ->
                newInGroupChoiceTarget = null
                focusManager.clearFocus(force = true)
                keyboard?.hide()
                editingMessageId = null
                viewModel.startNewCharacterSession(charId, gid)
                if (drawerProgress.value > 0.01f) closeDrawer()
            },
            onCreateNewCharacterForGroup = { gid ->
                newInGroupChoiceTarget = null
                openCharacterStudio(target = null, createImmediately = true, attachGroupId = gid)
            },
        )
    }

    if (showCharacterSheet) {
        CharacterStudioSheet(
            studioState = studioState,
            initialEditingCharacter = editingCharacterTarget,
            createNewImmediately = createCharacterImmediately,
            attachToGroupIdOnSave = attachCharacterToGroupId,
            hasActiveSessionMessages = !state.activeTimeline?.messages.isNullOrEmpty(),
            onDismiss = {
                showCharacterSheet = false
                editingCharacterTarget = null
                createCharacterImmediately = false
                attachCharacterToGroupId = null
            },
            onSaveCharacter = { card, attachGid, embeddedLore, loreName ->
                viewModel.saveCharacterCard(
                    card = card,
                    attachToGroupId = attachGid,
                    embeddedWorldbook = embeddedLore,
                    embeddedWorldbookName = loreName,
                )
            },
            onDeleteCharacter = { charId ->
                viewModel.deleteCharacterCard(charId)
            },
            onImportAvatarUri = { uri, cb ->
                viewModel.importCharacterAvatar(uri, cb)
            },
            onImportCharacterCardUri = { uri, onProgress, onResult ->
                viewModel.importCharacterCardFromUri(uri, onProgress, onResult)
            },
            onSaveMemory = { mem ->
                viewModel.saveCharacterMemory(mem)
            },
            onDeleteMemory = { memId ->
                viewModel.deleteCharacterMemory(memId)
            },
            onExtractMemoriesFromSession = { charId ->
                viewModel.extractCharacterMemoriesFromActiveSession(charId)
            },
            onStartChatWithCharacter = { charId ->
                showCharacterSheet = false
                focusManager.clearFocus(force = true)
                keyboard?.hide()
                editingMessageId = null
                viewModel.startNewCharacterSession(charId, attachCharacterToGroupId)
                if (drawerProgress.value > 0.01f) closeDrawer()
            },
        )
    }

    if (showCreationGroupSheet) {
        val hostContext = androidx.compose.ui.platform.LocalContext.current
        CreationGroupWorldbookSheet(
            studioState = studioState,
            initialGroup = editingCreationGroupTarget,
            onDismiss = {
                showCreationGroupSheet = false
                editingCreationGroupTarget = null
            },
            onSaveGroup = { group ->
                viewModel.saveCreationGroup(group)
            },
            onDeleteGroup = { gid ->
                viewModel.deleteCreationGroup(gid)
            },
            onSaveWorldbookEntry = { entry ->
                viewModel.saveWorldbookEntry(entry)
            },
            onDeleteWorldbookEntry = { eid ->
                viewModel.deleteWorldbookEntry(eid)
            },
            onRequestCreateCharacterForGroup = { gid ->
                openCharacterStudio(target = null, createImmediately = true, attachGroupId = gid)
            },
            onStartCreationSession = { gid ->
                showCreationGroupSheet = false
                focusManager.clearFocus(force = true)
                keyboard?.hide()
                editingMessageId = null
                viewModel.startNewCreationSession(gid)
                if (drawerProgress.value > 0.01f) closeDrawer()
            },
            onPreviewKnowledge = { gid, query, charId ->
                viewModel.previewLocalKnowledge(groupId = gid, queryText = query, forCharacterId = charId)
            },
            onExportPackage = { gid ->
                viewModel.exportCreationGroupPackage(gid) { file ->
                    val intent = viewModel.buildShareIntentForFile(file, "application/json")
                    runCatching { hostContext.startActivity(Intent.createChooser(intent, "导出项目与世界书 JSON")) }
                }
            },
            onImportPackageUri = { uri, gid ->
                viewModel.importStudioPackageFromUri(uri, targetGroupId = gid)
            },
        )
    }
}

@Composable
private fun DrawerBackHandler(
    drawerProgress: Animatable<Float, *>,
    onCloseDrawer: () -> Unit,
) {
    val drawerOpen by remember(drawerProgress) { derivedStateOf { drawerProgress.value > 0.002f } }
    BackHandler(enabled = drawerOpen, onBack = onCloseDrawer)
}

/**
 * Isolated drawer host: collects `viewModel.drawerState` ONLY here so searching,
 * active highlight switching, or catalog updates never recompose ChatScreen or ChatTimelinePane.
 */
@Composable
private fun SessionDrawerHost(
    viewModel: ChatViewModel,
    studioState: CreationStudioUiState,
    settings: AppSettings,
    onCloseDrawer: () -> Unit,
    onNewChat: () -> Unit,
    onSelectSession: (String, String?) -> Unit,
    onBranchSession: (String) -> Unit,
    onRequestRename: (SessionSummary) -> Unit,
    onExportSession: (SessionSummary) -> Unit,
    onBatchExport: (Set<String>) -> Unit,
    onShareSession: (SessionSummary) -> Unit,
    onOpenSettings: () -> Unit,
    onOpenBalance: () -> Unit,
    onOpenCharacterHub: (CharacterCard?) -> Unit,
    onCreateCharacter: (String?) -> Unit,
    onStartCharacterChat: (String, String?) -> Unit,
    onStartCreationSession: (String) -> Unit,
    onOpenCreationGroupSheet: (CreationGroup?) -> Unit,
    onOpenNewInGroupChoice: (CreationGroup) -> Unit,
    modifier: Modifier = Modifier,
) {
    val drawer by viewModel.drawerState.collectAsState()
    SessionDrawer(
        snapshot = drawer.snapshot,
        paging = drawer.paging,
        onPage = viewModel::loadHistoryPage,
        onShowProjects = viewModel::showProjectWindows,
        onProjectPage = viewModel::loadProjectPage,
        totalSessionCount = drawer.totalSessionCount,
        activeSessionId = drawer.activeSessionId,
        searchQuery = drawer.searchQuery,
        isSearching = drawer.isSearching,
        searchHitsBySessionId = drawer.searchHitsBySessionId,
        searchNotice = drawer.searchNotice,
        settings = settings,
        studioState = studioState,
        onSearchChange = viewModel::updateSearchQuery,
        onCloseDrawer = onCloseDrawer,
        onNewChat = onNewChat,
        onSelectSession = onSelectSession,
        onTogglePin = viewModel::togglePin,
        onBatchSetPinned = viewModel::setSessionsPinned,
        onBranchSession = onBranchSession,
        onRequestRename = onRequestRename,
        onExportSession = onExportSession,
        onBatchExport = onBatchExport,
        onShareSession = onShareSession,
        onDeleteSession = viewModel::deleteSession,
        onBatchDelete = viewModel::deleteSessions,
        onOpenSettings = onOpenSettings,
        onOpenBalance = onOpenBalance,
        onOpenCharacterHub = onOpenCharacterHub,
        onCreateCharacter = onCreateCharacter,
        onStartCharacterChat = onStartCharacterChat,
        onDeleteCharacter = viewModel::deleteCharacterCard,
        onOpenCreationGroupSheet = onOpenCreationGroupSheet,
        onOpenNewInGroupChoice = onOpenNewInGroupChoice,
        onStartCreationSession = onStartCreationSession,
        onDeleteCreationGroup = viewModel::deleteCreationGroup,
        modifier = modifier,
    )
}

/**
 * Isolated composer host: collects `viewModel.composerDraft` ONLY here so typing
 * keystrokes or staging attachments NEVER recomposes ChatMainSurface, Header, Drawer, or Timeline!
 */
@Composable
private fun ChatComposerHost(
    viewModel: ChatViewModel,
    settings: AppSettings,
    isGenerating: Boolean,
    importingHistory: Boolean,
    isAttachmentPanelOpen: Boolean,
    isInlineCameraOpen: Boolean,
    speechState: com.rankchord.nuwa.nativeapp.service.SpeechUiState,
    onOpenSettings: (SettingsPage) -> Unit,
    onSetAttachmentPanelOpen: (Boolean) -> Unit,
    onSetInlineCameraOpen: (Boolean) -> Unit,
    onPickCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
    onStartHoldVoiceWithPermission: () -> Boolean,
    modifier: Modifier = Modifier,
) {
    val draft by viewModel.composerDraft.collectAsState()
    ChatComposer(
        text = draft.text,
        attachments = draft.attachments,
        thinkingEnabled = settings.thinkingEnabled,
        searchEnabled = settings.searchEnabled,
        isAttachmentPanelOpen = isAttachmentPanelOpen,
        isInlineCameraOpen = isInlineCameraOpen,
        locale = settings.locale,
        hasActiveCredential = settings.hasActiveCredential,
        canSend = draft.canSend(isGenerating, importingHistory),
        isGenerating = isGenerating,
        speechState = speechState,
        hapticEnabled = settings.hapticFeedbackEnabled,
        attachmentStore = viewModel.attachmentStore,
        onTextChange = viewModel::updateComposerText,
        onSend = viewModel::sendCurrentDraft,
        onStop = viewModel::stopGenerating,
        onToggleThinking = viewModel::toggleThinking,
        onToggleSearch = viewModel::toggleSearch,
        onToggleAttachmentPanel = { open ->
            if (open && !settings.hasActiveCredential) {
                onOpenSettings(SettingsPage.ACCOUNT)
            } else {
                if (open) onSetInlineCameraOpen(false)
                onSetAttachmentPanelOpen(open)
            }
        },
        onToggleInlineCamera = { open ->
            if (open && !settings.hasActiveCredential) {
                onOpenSettings(SettingsPage.ACCOUNT)
            } else {
                if (open) onSetAttachmentPanelOpen(false)
                onSetInlineCameraOpen(open)
            }
        },
        onPickInlineCameraBytes = { bytes, name ->
            viewModel.addCameraPhotoBytes(bytes, name)
        },
        onStartHoldVoice = onStartHoldVoiceWithPermission,
        onHoldCancelChange = { viewModel.speechService.setHoldCanceling(it) },
        onReleaseHoldVoice = { viewModel.speechService.releaseHoldRecording() },
        onPickCamera = {
            onSetAttachmentPanelOpen(false)
            onPickCamera()
        },
        onPickGallery = {
            onSetAttachmentPanelOpen(false)
            onPickGallery()
        },
        onPickFiles = {
            onSetAttachmentPanelOpen(false)
            onPickFiles()
        },
        onPickRecentPhoto = viewModel::toggleRecentPhoto,
        onRetryAttachment = viewModel::retryDraftAttachment,
        onRemoveAttachment = viewModel::removeDraftAttachment,
        modifier = modifier,
    )
}

@Composable
private fun FloatingToastOverlay(
    viewModel: ChatViewModel,
    modifier: Modifier = Modifier,
) {
    val toast by viewModel.toastState.collectAsState()
    val palette = LocalNuwaPalette.current
    AnimatedVisibility(
        visible = toast != null,
        enter = fadeIn() + slideInVertically { -it / 2 },
        exit = fadeOut() + slideOutVertically { -it / 2 },
        modifier = modifier,
    ) {
        Box(
            modifier = Modifier
                .nuwaGlassSurface(palette, CircleShape, elevation = 10.dp)
                .padding(horizontal = 16.dp, vertical = 9.dp),
        ) {
            Text(
                text = toast?.message.orEmpty(),
                fontSize = 14.sp,
                fontWeight = FontWeight.Medium,
                color = palette.labelPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun BottomComposerEdgeFade(
    composerTotalHeightPx: Int,
    isPushingUpNewChat: Boolean,
    pushUpProgress: Animatable<Float, *>,
    modifier: Modifier = Modifier,
) {
    val density = LocalDensity.current
    val bottomInsets = WindowInsets.navigationBars.union(WindowInsets.ime)
    val composerAboveInsetsDp = with(density) {
        (composerTotalHeightPx - bottomInsets.getBottom(density)).coerceAtLeast(0).toDp()
    }
    val palette = LocalNuwaPalette.current
    val fadeLipDp = 24.dp
    Column(
        modifier = modifier
            .fillMaxWidth()
            .graphicsLayer {
                if (isPushingUpNewChat) alpha = (1f - pushUpProgress.value).coerceIn(0f, 1f)
            },
    ) {
        NuwaEdgeFade(
            topToBottom = false,
            solidFraction = 0.08f,
            modifier = Modifier
                .fillMaxWidth()
                .height(fadeLipDp),
        )
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(composerAboveInsetsDp)
                .background(palette.chatBackground),
        )
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .windowInsetsBottomHeight(bottomInsets)
                .background(palette.chatBackground),
        )
    }
}

@Composable
private fun DrawerScrimOverlay(
    drawerProgress: Animatable<Float, *>,
    onCloseDrawer: () -> Unit,
) {
    val visible by remember(drawerProgress) { derivedStateOf { drawerProgress.value > 0.002f } }
    if (!visible) return
    val palette = LocalNuwaPalette.current
    val maxScrimAlpha = if (palette.isDark) 0.34f else 0.14f
    Box(
        modifier = Modifier
            .fillMaxSize()
            .graphicsLayer { alpha = drawerProgress.value }
            .background(Color.Black.copy(alpha = maxScrimAlpha))
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                onClick = onCloseDrawer,
            ),
    ) {
        Box(
            modifier = Modifier
                .align(Alignment.CenterStart)
                .width(0.75.dp)
                .fillMaxHeight()
                .background(palette.controlBorder),
        )
    }
}

@Composable
private fun ChatMainSurface(
    viewModel: ChatViewModel,
    state: ChatUiState,
    studioState: CreationStudioUiState,
    speechState: com.rankchord.nuwa.nativeapp.service.SpeechUiState,
    isWide: Boolean,
    drawerProgress: Animatable<Float, *>,
    isAttachmentPanelOpen: Boolean,
    isInlineCameraOpen: Boolean,
    editingMessageId: String?,
    onSetAttachmentPanelOpen: (Boolean) -> Unit,
    onSetInlineCameraOpen: (Boolean) -> Unit,
    onSetEditingMessageId: (String?) -> Unit,
    onOpenDrawer: () -> Unit,
    onCloseDrawer: () -> Unit,
    onOpenSettings: (SettingsPage) -> Unit,
    onOpenContextSheet: () -> Unit,
    onOpenCharacterHub: (CharacterCard?) -> Unit,
    onOpenCreationGroupSheet: (CreationGroup?) -> Unit,
    onOpenSources: (List<WebSearchResultItem>, Int?) -> Unit,
    onPreviewBitmap: (Bitmap?) -> Unit,
    onOpenBilling: (ReplyBillingEstimate) -> Unit,
    onOpenUrl: (String) -> Unit,
    onPickCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
    onStartHoldVoiceWithPermission: () -> Boolean,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    val density = LocalDensity.current
    val locale = state.settings.locale
    val activeRoleBinding = studioState.activeBinding(state.activeSessionId)
    val isCharacterSession = activeRoleBinding?.mode == SessionRoleMode.CHARACTER_CHAT
    val isCreationSession = activeRoleBinding?.mode == SessionRoleMode.CREATION_SESSION
    val activeCharacter = remember(activeRoleBinding, studioState.characters) {
        if (activeRoleBinding?.mode == SessionRoleMode.CHARACTER_CHAT) {
            activeRoleBinding.characterId?.let { cid -> studioState.characters.firstOrNull { it.id == cid } }
        } else null
    }
    val listState = rememberLazyListState()
    val timeline = state.activeTimeline
    val hasMessages = !timeline?.messages.isNullOrEmpty()
    val compactProgress = state.activeSessionId?.let { state.compactingProgress[it] }
    val isActiveSessionGenerating = state.isGenerating &&
        state.streamingSessionId != null &&
        state.streamingSessionId == state.activeSessionId

    val measurements = remember { ChatSurfaceMeasurements(density) }
    val pushUp = remember { NewChatTransition(scope) }
    val isPushingUpNewChat by pushUp.running

    fun triggerPushUpNewChat(startVisualPullPx: Float) {
        focusManager.clearFocus(force = true)
        keyboard?.hide()
        pushUp.start(state, viewModel, startVisualPullPx)
    }

    LaunchedEffect(isPushingUpNewChat, state.activeSessionId, hasMessages) {
        pushUp.onSessionChanged(state.activeSessionId, hasMessages)
    }

    val displayTimeline = if (isPushingUpNewChat) pushUp.outgoingTimeline else timeline
    val displaySessionId = if (isPushingUpNewChat) pushUp.outgoingSessionId else state.activeSessionId
    // A search can select the id before its messages arrive. Set up the
    // opening window once the matching timeline becomes available.
    val windowState = remember(displaySessionId, displayTimeline?.sessionId) {
        ChatHistoryWindowState(
            openingTimeline = displayTimeline?.takeIf { it.sessionId == displaySessionId },
            openingTarget = if (isPushingUpNewChat) null else state.pendingJumpMessageId,
        )
    }
    val displayStaticCount = remember(displayTimeline) {
        val msgs = displayTimeline?.messages.orEmpty()
        val last = msgs.lastOrNull()
        if (last != null && last.isStreaming) (msgs.size - 1).coerceAtLeast(0) else msgs.size
    }
    val displayStaticCountState = rememberUpdatedState(displayStaticCount)
    var jumpScrollJob by remember(displaySessionId) { mutableStateOf<Job?>(null) }
    var jumpScrollToken by remember(displaySessionId) { mutableIntStateOf(0) }

    fun triggerJumpToVeryTop() {
        if (!hasMessages || isPushingUpNewChat) return
        jumpScrollJob?.cancel()
        val token = ++jumpScrollToken
        jumpScrollJob = scope.launch {
            windowState.isProgrammaticJumping = true
            try {
                val range = computeHistoryWindow(
                    totalCount = displayStaticCountState.value,
                    tailAnchored = windowState.tailAnchored,
                    tailVisibleCount = windowState.tailVisibleCount,
                    headVisibleCount = windowState.headVisibleCount,
                    customStartIndex = windowState.customStartIndex,
                    customEndIndexExclusive = windowState.customEndIndexExclusive,
                )
                if (range.hiddenBefore > 0) {
                    if (listState.canScrollBackward) {
                        listState.glideUpLaunch(durationSec = 0.085f)
                    }
                    val prevGen = windowState.appliedWindowGeneration
                    windowState.jumpToHeadWindow()
                    snapshotFlow { windowState.appliedWindowGeneration }.first { it != prevGen }
                    withFrameNanos { }
                    val totalAfter = listState.layoutInfo.totalItemsCount
                    val landingIdx = minOf(10, (totalAfter - 1).coerceAtLeast(0))
                    if (landingIdx > 0) {
                        listState.scrollToItem(landingIdx)
                    }
                    listState.smoothScrollToTop(initialCruise = landingIdx > 0, allowLeapfrog = false)
                    if (listState.firstVisibleItemIndex > 0 || listState.firstVisibleItemScrollOffset > 0) {
                        listState.scrollToItem(0, 0)
                    }
                } else {
                    listState.smoothScrollToTop()
                    if (listState.firstVisibleItemIndex > 0 || listState.firstVisibleItemScrollOffset > 0) {
                        listState.scrollToItem(0, 0)
                    }
                }
            } finally {
                if (jumpScrollToken == token) {
                    windowState.isProgrammaticJumping = false
                }
            }
        }
    }

    fun triggerJumpToVeryBottom() {
        if (!hasMessages || isPushingUpNewChat) return
        jumpScrollJob?.cancel()
        val token = ++jumpScrollToken
        jumpScrollJob = scope.launch {
            windowState.isProgrammaticJumping = true
            try {
                val range = computeHistoryWindow(
                    totalCount = displayStaticCountState.value,
                    tailAnchored = windowState.tailAnchored,
                    tailVisibleCount = windowState.tailVisibleCount,
                    headVisibleCount = windowState.headVisibleCount,
                    customStartIndex = windowState.customStartIndex,
                    customEndIndexExclusive = windowState.customEndIndexExclusive,
                )
                if (range.hiddenAfter > 0) {
                    if (listState.canScrollForward) {
                        listState.glideDownLaunch(durationSec = 0.085f)
                    }
                    val prevGen = windowState.appliedWindowGeneration
                    windowState.jumpToTailWindow()
                    snapshotFlow { windowState.appliedWindowGeneration }.first { it != prevGen }
                    withFrameNanos { }
                    val totalAfter = listState.layoutInfo.totalItemsCount
                    val landingIdx = (totalAfter - 11).coerceAtLeast(0)
                    if (landingIdx > 0) {
                        listState.scrollToItem(landingIdx)
                    }
                    listState.smoothScrollToBottom(initialCruise = landingIdx > 0, allowLeapfrog = false)
                } else {
                    listState.smoothScrollToBottom()
                }
            } finally {
                if (jumpScrollToken == token) {
                    windowState.isProgrammaticJumping = false
                }
            }
        }
    }

    val isAtBottom = remember(windowState) {
        derivedStateOf {
            val range = computeHistoryWindow(
                totalCount = displayStaticCountState.value,
                tailAnchored = windowState.tailAnchored,
                tailVisibleCount = windowState.tailVisibleCount,
                headVisibleCount = windowState.headVisibleCount,
                customStartIndex = windowState.customStartIndex,
                customEndIndexExclusive = windowState.customEndIndexExclusive,
            )
            if (range.hiddenAfter > 0) return@derivedStateOf false
            val info = listState.layoutInfo
            val total = info.totalItemsCount
            if (total == 0) true
            else if (!listState.canScrollForward) true
            else {
                val lastVisible = info.visibleItemsInfo.lastOrNull() ?: return@derivedStateOf true
                val visibleContentEnd = info.viewportEndOffset - info.afterContentPadding
                lastVisible.index >= total - 1 &&
                    (lastVisible.offset + lastVisible.size) <= visibleContentEnd + 96
            }
        }
    }

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(palette.chatBackground),
    ) {
        ChatContentViewport(
            measurements = measurements,
            historyLoadFailed = state.historyLoadFailed,
            sessionLoading = state.activeSessionLoading,
            sessionLoadFailed = state.activeSessionLoadFailed,
            onRetry = viewModel::retryLoadActiveSession,
            onBlankTap = {
                focusManager.clearFocus(force = true)
                keyboard?.hide()
                if (isAttachmentPanelOpen) onSetAttachmentPanelOpen(false)
                if (isInlineCameraOpen) onSetInlineCameraOpen(false)
            },
        ) {
            val headerTotalHeightDp = with(density) { measurements.headerPx.toDp() }
            val composerTotalHeightDp = with(density) { measurements.composerPx.toDp() }
            val showTimelineLayer = displayTimeline != null && displayTimeline.messages.isNotEmpty()
            val showWelcomeLayer = !hasMessages || isPushingUpNewChat

            // Incoming / Empty New Chat Welcome Layer: rises smoothly upward from bottom during push-up transition
            if (showWelcomeLayer) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .graphicsLayer {
                            if (isPushingUpNewChat) {
                                val p = pushUp.progress.value
                                val h = measurements.contentPx.toFloat().coerceAtLeast(1200f)
                                translationY = h * 0.72f * (1f - p)
                                alpha = ((p - 0.05f) / 0.45f).coerceIn(0f, 1f)
                                val s = 0.95f + 0.05f * p
                                scaleX = s
                                scaleY = s
                            }
                        },
                ) {
                    if (activeRoleBinding != null && !isPushingUpNewChat) {
                        RoleCreationWelcomeOverlay(
                            binding = activeRoleBinding,
                            studioState = studioState,
                            topClearance = headerTotalHeightDp,
                            bottomClearance = composerTotalHeightDp,
                            onFillStarterPrompt = { prompt ->
                                viewModel.updateComposerText(prompt)
                            },
                            onOpenCharacterCard = { ch ->
                                onOpenCharacterHub(ch)
                            },
                            onOpenWorldbook = { grp ->
                                onOpenCreationGroupSheet(grp)
                            },
                        )
                    } else {
                        AuthenticWelcomeView(
                            locale = locale,
                            topClearance = headerTotalHeightDp,
                            bottomClearance = composerTotalHeightDp,
                        )
                    }
                }
            }

            // Active / Outgoing Chat Timeline Layer: stays intact during push-up and glides continuously upward off-screen
            if (showTimelineLayer) {
                ChatTimelinePane(
                    viewModel = viewModel,
                    studioState = studioState,
                    listState = listState,
                    windowState = windowState,
                    timeline = displayTimeline,
                    activeSessionId = displaySessionId,
                    settings = state.settings,
                    locale = locale,
                    isGenerating = isActiveSessionGenerating && !isPushingUpNewChat,
                    anySessionGenerating = state.isGenerating,
                    pendingJumpMessageId = if (isPushingUpNewChat) null else state.pendingJumpMessageId,
                    pendingJumpQuery = if (isPushingUpNewChat) null else state.pendingJumpQuery,
                    pendingJumpToken = state.pendingJumpToken,
                    speakingMessageId = speechState.speakingMessageId,
                    compactProgress = if (isPushingUpNewChat) null else compactProgress,
                    topContentPadding = headerTotalHeightDp + 12.dp,
                    bottomContentPadding = composerTotalHeightDp + 16.dp,
                    editingMessageId = if (isPushingUpNewChat || isCharacterSession) null else editingMessageId,
                    isCharacterSession = isCharacterSession,
                    activeCharacter = activeCharacter,
                    isAtBottom = isAtBottom.value,
                    canPullUpNewChat = activeRoleBinding == null &&
                        state.settings.pullUpNewChatEnabled && hasMessages &&
                        !isPushingUpNewChat && !isActiveSessionGenerating &&
                        !isAttachmentPanelOpen && !isInlineCameraOpen && editingMessageId == null,
                    isDrawerOpenProvider = { !isWide && drawerProgress.value > 0.002f },
                    isPushingUpOut = isPushingUpNewChat,
                    pushUpStartOffsetPx = pushUp.startOffsetPx,
                    contentAreaHeightPx = measurements.contentPx,
                    pushUpProgressProvider = { pushUp.progress.value },
                    hapticEnabled = state.settings.hapticFeedbackEnabled,
                    onPullUpNewChat = { visualPullPx ->
                        triggerPushUpNewChat(visualPullPx)
                    },
                    onSetEditingMessageId = onSetEditingMessageId,
                    onOpenSources = onOpenSources,
                    onPreviewBitmap = onPreviewBitmap,
                    onOpenBilling = onOpenBilling,
                    onOpenUrl = onOpenUrl,
                    onOpenApiKeySettings = { onOpenSettings(SettingsPage.ACCOUNT) },
                    onOpenTopUp = {
                        if (state.settings.isUsingRankAIFree) onOpenSettings(SettingsPage.BALANCE)
                        else onOpenUrl(NuwaDefaults.DEEPSEEK_TOP_UP_URL)
                    },
                    onOpenCharacterCard = { card -> onOpenCharacterHub(card) },
                )
            }
        }

        if (hasMessages || isPushingUpNewChat) {
            ChatSurfaceEdgeFades(measurements, pushUp)
        }

        // Tap-to-dismiss scrim ONLY while the attachment panel is open
        if (isAttachmentPanelOpen) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = {
                            focusManager.clearFocus(force = true)
                            keyboard?.hide()
                            onSetAttachmentPanelOpen(false)
                        },
                    ),
            )
        }

        ChatHeaderArea(
            measurements = measurements,
            importingHistory = state.importingHistory,
            importProgress = state.importProgress,
            shareImportStage = state.shareImportStage,
        ) {
            val pendingRoleTitle = remember(activeRoleBinding, studioState.characters, studioState.creationGroups) {
                when (activeRoleBinding?.mode) {
                    SessionRoleMode.CHARACTER_CHAT -> {
                        val ch = activeRoleBinding.characterId?.let { cid -> studioState.characters.firstOrNull { it.id == cid } }
                        ch?.name.orEmpty()
                    }
                    SessionRoleMode.CREATION_SESSION -> {
                        val grp = activeRoleBinding.groupId?.let { gid -> studioState.creationGroups.firstOrNull { it.id == gid } }
                        if (grp != null) "项目 · ${grp.name}" else ""
                    }
                    null -> ""
                }
            }

            NuwaFloatingHeader(
                isWide = isWide,
                isCharacterSession = isCharacterSession,
                isCharacterTyping = isCharacterSession && isActiveSessionGenerating && !isPushingUpNewChat,
                hasMessages = hasMessages || isPushingUpNewChat || pendingRoleTitle.isNotBlank(),
                sessionTitle = when {
                    isPushingUpNewChat -> pushUp.outgoingTitle
                    isCharacterSession && pendingRoleTitle.isNotBlank() -> pendingRoleTitle
                    state.activeSession != null -> state.activeSession.title.ifBlank { L10n.t("untitledChat", locale) }
                    pendingRoleTitle.isNotBlank() -> pendingRoleTitle
                    else -> ""
                },
                titlePushOutProgressProvider = { if (isPushingUpNewChat) pushUp.progress.value else 0f },
                autoCompactEnabled = state.activeSession?.autoCompact == true,
                locale = locale,
                timeline = timeline,
                compactProgress = compactProgress,
                ttsMuted = state.settings.ttsMuted,
                isSpeaking = speechState.speakingMessageId != null,
                onOpenDrawer = onOpenDrawer,
                onDoubleTapTitle = {
                    triggerJumpToVeryTop()
                },
                onOpenContextSheet = {
                    focusManager.clearFocus(force = true)
                    keyboard?.hide()
                    onOpenContextSheet()
                },
                onToggleTtsMute = viewModel::toggleTtsMuted,
                onNewChat = {
                    if (isCreationSession && !activeRoleBinding?.groupId.isNullOrBlank()) {
                        viewModel.startNewCreationSession(activeRoleBinding!!.groupId!!)
                    } else if (!isCharacterSession) {
                        triggerPushUpNewChat(0f)
                    }
                },
            )
        }

        ChatJumpToBottomButton(
            hasMessages = hasMessages,
            isAtBottom = isAtBottom,
            measurements = measurements,
            onJump = { triggerJumpToVeryBottom() },
        )

        val classicUi = LocalNuwaClassicUi.current
        // Bottom Floating Composer + Optional Role/Creation Mode Strip
        Column(
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .then(if (classicUi) Modifier.background(palette.bgBase) else Modifier)
                .onSizeChanged { if (it.height > 0) measurements.composerPx = it.height },
        ) {
            if (activeRoleBinding != null && activeRoleBinding.mode == SessionRoleMode.CREATION_SESSION && !isPushingUpNewChat) {
                ActiveRoleCreationComposerBar(
                    binding = activeRoleBinding,
                    studioState = studioState,
                    hasMessages = hasMessages,
                    onOpenCharacterCard = { onOpenCharacterHub(it) },
                    onExtractCharacterMemory = { charId ->
                        viewModel.extractCharacterMemoriesFromActiveSession(charId)
                    },
                    onOpenWorldbook = { onOpenCreationGroupSheet(it) },
                    onMentionCharacter = { charName ->
                        viewModel.insertCharacterMentionToDraft(charName)
                    },
                )
            }
            ChatComposerHost(
                viewModel = viewModel,
                settings = state.settings,
                isGenerating = isActiveSessionGenerating,
                importingHistory = state.importingHistory,
                isAttachmentPanelOpen = isAttachmentPanelOpen,
                isInlineCameraOpen = isInlineCameraOpen,
                speechState = speechState,
                onOpenSettings = onOpenSettings,
                onSetAttachmentPanelOpen = onSetAttachmentPanelOpen,
                onSetInlineCameraOpen = onSetInlineCameraOpen,
                onPickCamera = onPickCamera,
                onPickGallery = onPickGallery,
                onPickFiles = onPickFiles,
                onStartHoldVoiceWithPermission = onStartHoldVoiceWithPermission,
                modifier = Modifier.fillMaxWidth(),
            )
        }

        // Full-width bottom glowing blue aurora overlay for Hold-to-Talk ("松手发送，上滑取消" -> "识别中")
        HoldToTalkAuroraOverlay(
            speechState = speechState,
            locale = locale,
            modifier = Modifier.align(Alignment.BottomCenter),
        )

        // Floating Glass Toast Pill (isolated flow so toasts never recompose the chat tree)
        FloatingToastOverlay(
            viewModel = viewModel,
            modifier = Modifier
                .align(Alignment.TopCenter)
                .statusBarsPadding()
                .padding(top = 64.dp, start = 20.dp, end = 20.dp),
        )

        // Dimmed tap-to-close overlay + crisp hairline border when drawer is open on compact screens
        if (!isWide) {
            DrawerScrimOverlay(
                drawerProgress = drawerProgress,
                onCloseDrawer = onCloseDrawer,
            )
        }
    }
}

// These measurements follow the surface across session switches. Only the content,
// fades and jump button read them during composition.
@Stable
private class ChatSurfaceMeasurements(density: Density) {
    var headerPx by mutableIntStateOf(with(density) { 96.dp.roundToPx() })
    var composerPx by mutableIntStateOf(with(density) { 148.dp.roundToPx() })
    var contentPx by mutableIntStateOf(with(density) { 760.dp.roundToPx() })
}

// The outgoing chat stays mounted while newChat() clears the active session.
@Stable
private class NewChatTransition(private val scope: CoroutineScope) {
    private val runningState = mutableStateOf(false)
    val running: State<Boolean> get() = runningState
    val progress = Animatable(0f)
    var startOffsetPx by mutableFloatStateOf(0f)
        private set
    var outgoingTimeline by mutableStateOf<ActiveTimeline?>(null)
        private set
    var outgoingSessionId by mutableStateOf<String?>(null)
        private set
    var outgoingTitle by mutableStateOf("")
        private set

    private var sawEmptySession = false
    private var animation: Job? = null

    fun start(state: ChatUiState, viewModel: ChatViewModel, visualPullPx: Float) {
        if (state.activeTimeline?.messages.isNullOrEmpty()) {
            viewModel.newChat()
            return
        }
        if (running.value) return
        outgoingTimeline = state.activeTimeline
        outgoingSessionId = state.activeSessionId
        outgoingTitle = state.activeSession?.title?.ifBlank { L10n.t("untitledChat", state.settings.locale) } ?: ""
        startOffsetPx = visualPullPx.coerceAtLeast(0f)
        sawEmptySession = false
        runningState.value = true
        viewModel.newChat()
        animation?.cancel()
        animation = scope.launch {
            progress.snapTo(0f)
            progress.animateTo(
                targetValue = 1f,
                animationSpec = tween(
                    durationMillis = 440,
                    easing = CubicBezierEasing(0.22f, 1f, 0.36f, 1f),
                ),
            )
            reset()
        }
    }

    suspend fun onSessionChanged(sessionId: String?, hasMessages: Boolean) {
        if (!running.value) return
        if (!hasMessages && sessionId == null) {
            sawEmptySession = true
        } else if (sawEmptySession && (hasMessages || sessionId != null)) {
            // Another chat opened, or the first new message arrived mid-animation.
            animation?.cancel()
            animation = null
            reset()
        }
    }

    private suspend fun reset() {
        runningState.value = false
        sawEmptySession = false
        startOffsetPx = 0f
        outgoingTimeline = null
        outgoingSessionId = null
        outgoingTitle = ""
        progress.snapTo(0f)
    }
}

@Composable
private fun ChatContentViewport(
    measurements: ChatSurfaceMeasurements,
    historyLoadFailed: Boolean,
    sessionLoading: Boolean,
    sessionLoadFailed: Boolean,
    onRetry: () -> Unit,
    onBlankTap: () -> Unit,
    content: @Composable () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    // Keep the gesture alive across panel changes, but dismiss the current panels on release.
    val currentBlankTap by rememberUpdatedState(onBlankTap)

    // Content Area — child-first tap-on-blank detection dismisses composer focus/IME without interfering with 120fps scroll, child buttons, or drawer swipe.
    Box(
        modifier = Modifier
            .fillMaxSize()
            .onSizeChanged { if (it.height > 0) measurements.contentPx = it.height }
            .pointerInput(Unit) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Main)
                    if (down.isConsumed) return@awaitEachGesture
                    val downPos = down.position
                    val downTime = down.uptimeMillis
                    val slopSq = viewConfiguration.touchSlop * viewConfiguration.touchSlop
                    while (true) {
                        val event = awaitPointerEvent(PointerEventPass.Main)
                        val change = event.changes.firstOrNull { it.id == down.id } ?: return@awaitEachGesture
                        if (change.isConsumed) return@awaitEachGesture
                        val dx = change.position.x - downPos.x
                        val dy = change.position.y - downPos.y
                        if (dx * dx + dy * dy > slopSq) return@awaitEachGesture
                        if (!change.pressed) {
                            if ((change.uptimeMillis - downTime) < 400L) {
                                currentBlankTap()
                            }
                            return@awaitEachGesture
                        }
                    }
                }
            },
    ) {
        when {
            historyLoadFailed -> {
                CenterStatusMessage(
                    title = "无法读取对话记录",
                    subtitle = "请重新打开 Nuwa 后重试。若仍无法读取，请保留应用数据，不要卸载或清除存储。",
                    actionLabel = null,
                    onAction = null,
                )
            }
            sessionLoading -> {
                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(color = palette.brand, strokeWidth = 2.5.dp)
                }
            }
            sessionLoadFailed -> {
                CenterStatusMessage(
                    title = "无法打开此对话",
                    subtitle = "请点击重试加载本地历史记录。",
                    actionLabel = "重试",
                    onAction = onRetry,
                )
            }
            else -> content()
        }
    }
}

@Composable
private fun BoxScope.ChatSurfaceEdgeFades(
    measurements: ChatSurfaceMeasurements,
    pushUp: NewChatTransition,
) {
    val density = LocalDensity.current
    val headerTotalHeightDp = with(density) { measurements.headerPx.toDp() }
    val isPushingUpNewChat by pushUp.running
    val pushUpProgress = pushUp.progress
    // Top & bottom progressive edge fades:
    // - Modern: solid backdrop behind status bar/header & composer + 24dp smooth gradient lip (zero text ghosting!).
    // - Classic: crisp solid bgBase header & composer bars + subtle 10dp soft edge lip so scrolled bubbles never hard-slice.
    val classicUi = LocalNuwaClassicUi.current
    if (!classicUi) {
        val topFadeLip = 24.dp
        val topTotal = headerTotalHeightDp + topFadeLip
        val topSolidFraction = (headerTotalHeightDp.value / topTotal.value.coerceAtLeast(1f)).coerceIn(0.55f, 0.88f)
        NuwaEdgeFade(
            topToBottom = true,
            solidFraction = topSolidFraction,
            modifier = Modifier
                .align(Alignment.TopCenter)
                .fillMaxWidth()
                .height(topTotal)
                .graphicsLayer {
                    if (isPushingUpNewChat) alpha = (1f - pushUpProgress.value).coerceIn(0f, 1f)
                },
        )
        BottomComposerEdgeFade(
            composerTotalHeightPx = measurements.composerPx,
            isPushingUpNewChat = isPushingUpNewChat,
            pushUpProgress = pushUpProgress,
            modifier = Modifier.align(Alignment.BottomCenter),
        )
    } else {
        val composerTotalHeightDp = with(density) { measurements.composerPx.toDp() }
        NuwaEdgeFade(
            topToBottom = true,
            modifier = Modifier
                .align(Alignment.TopCenter)
                .fillMaxWidth()
                .padding(top = headerTotalHeightDp)
                .height(10.dp)
                .graphicsLayer {
                    if (isPushingUpNewChat) alpha = (1f - pushUpProgress.value).coerceIn(0f, 1f)
                },
        )
        NuwaEdgeFade(
            topToBottom = false,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .padding(bottom = composerTotalHeightDp)
                .height(10.dp)
                .graphicsLayer {
                    if (isPushingUpNewChat) alpha = (1f - pushUpProgress.value).coerceIn(0f, 1f)
                },
        )
    }
}

@Composable
private fun BoxScope.ChatHeaderArea(
    measurements: ChatSurfaceMeasurements,
    importingHistory: Boolean,
    importProgress: ImportProgress?,
    shareImportStage: String?,
    content: @Composable () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    // Top Import Progress Banner + Floating Glass Header (solid bgBase in Classic v0.1.39)
    Column(
        modifier = Modifier
            .align(Alignment.TopCenter)
            .fillMaxWidth()
            .then(if (classicUi) Modifier.background(palette.bgBase) else Modifier)
            .onSizeChanged { if (it.height > 0) measurements.headerPx = it.height }
            .statusBarsPadding(),
    ) {
        if (importingHistory) {
            val ip = importProgress
            val bannerText = when {
                !shareImportStage.isNullOrBlank() -> shareImportStage
                ip?.stage == "saving" -> "正在写入本地数据库（共 ${ip.sessionCount} 个会话）..."
                ip != null && ip.sessionCount > 0 -> "正在导入：已读取 ${ip.sessionCount} 个会话，${ip.attachmentCount} 个附件..."
                else -> "正在导入并合并历史对话，请稍候..."
            }
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(palette.brand)
                    .padding(horizontal = 14.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = Color.White)
                Text(bannerText, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        content()
    }
}

@Composable
private fun BoxScope.ChatJumpToBottomButton(
    hasMessages: Boolean,
    isAtBottom: State<Boolean>,
    measurements: ChatSurfaceMeasurements,
    onJump: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val composerTotalHeightDp = with(LocalDensity.current) { measurements.composerPx.toDp() }
    // Floating Scroll-to-Bottom Glass Circle (rides cleanly 12dp above live composer / keyboard)
    AnimatedVisibility(
        visible = hasMessages && !isAtBottom.value,
        enter = fadeIn(),
        exit = fadeOut(),
        modifier = Modifier
            .align(Alignment.BottomEnd)
            .padding(end = 16.dp, bottom = composerTotalHeightDp + 12.dp),
    ) {
        Box(
            modifier = Modifier
                .size(36.dp)
                .nuwaGlassSurface(palette, CircleShape)
                .nuwaTactileClickable(pressedScale = 0.88f, onClick = onJump),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = if (classicUi) ClassicWebViewIcons.ArrowUpBold16 else Icons.Rounded.ArrowDownward,
                contentDescription = "跳到最新消息",
                tint = palette.labelPrimary,
                modifier = Modifier
                    .size(if (classicUi) 16.dp else 17.dp)
                    .then(if (classicUi) Modifier.graphicsLayer { rotationZ = 180f } else Modifier),
            )
        }
    }
}

/**
 * Brief upward cruise launch used before an O(1) window leapfrog to Message #1
 * so double-tapping the top bar on 1,000+ round sessions starts gliding on frame 1 with zero pause.
 */
private suspend fun LazyListState.glideUpLaunch(durationSec: Float = 0.085f) {
    if (!canScrollBackward) return
    scroll {
        val viewportH = layoutInfo.viewportSize.height.coerceAtLeast(900).toFloat()
        val cruiseSpeed = viewportH * 3.2f
        var currentSpeed = 0f
        var prevNanos = 0L
        var elapsedSec = 0f
        while (canScrollBackward && elapsedSec < durationSec) {
            val frameNanos = withFrameNanos { it }
            val dt = if (prevNanos == 0L) 0.016f else ((frameNanos - prevNanos) / 1_000_000_000f).coerceIn(0.004f, 0.05f)
            prevNanos = frameNanos
            elapsedSec += dt
            val ramp = (elapsedSec / 0.075f).coerceIn(0.25f, 1f)
            val targetSpeed = cruiseSpeed * ramp
            currentSpeed += (targetSpeed - currentSpeed) * (1f - exp(-18f * dt))
            val consumed = scrollBy(-currentSpeed * dt)
            if (abs(consumed) < 0.5f) break
        }
    }
}

/**
 * Brief downward cruise launch used before an O(1) window leapfrog back to the latest round.
 */
private suspend fun LazyListState.glideDownLaunch(durationSec: Float = 0.085f) {
    if (!canScrollForward) return
    scroll {
        val viewportH = layoutInfo.viewportSize.height.coerceAtLeast(900).toFloat()
        val cruiseSpeed = viewportH * 3.2f
        var currentSpeed = 0f
        var prevNanos = 0L
        var elapsedSec = 0f
        while (canScrollForward && elapsedSec < durationSec) {
            val frameNanos = withFrameNanos { it }
            val dt = if (prevNanos == 0L) 0.016f else ((frameNanos - prevNanos) / 1_000_000_000f).coerceIn(0.004f, 0.05f)
            prevNanos = frameNanos
            elapsedSec += dt
            val ramp = (elapsedSec / 0.075f).coerceIn(0.25f, 1f)
            val targetSpeed = cruiseSpeed * ramp
            currentSpeed += (targetSpeed - currentSpeed) * (1f - exp(-18f * dt))
            val consumed = scrollBy(currentSpeed * dt)
            if (abs(consumed) < 0.5f) break
        }
    }
}

/**
 * Continuous zero-pause scroll-to-top for variable-height chat lists.
 * Replaces Compose's built-in `animateScrollToItem(0)` which estimates distance from visible average item height
 * and frequently decelerates to a halt mid-scroll whenever taller items (code blocks, long replies) lie above.
 */
private suspend fun LazyListState.smoothScrollToTop(
    initialCruise: Boolean = false,
    allowLeapfrog: Boolean = true,
) {
    if (!canScrollBackward) return

    suspend fun glideUp(startCruise: Boolean, enableLeapfrog: Boolean): Boolean {
        var needsLeapfrog = false
        scroll {
            val viewportH = layoutInfo.viewportSize.height.coerceAtLeast(900).toFloat()
            val cruiseSpeed = viewportH * 3.2f
            val minSpeed = viewportH * 0.28f
            var currentSpeed = if (startCruise) cruiseSpeed else 0f
            var prevNanos = 0L
            var elapsedSec = 0f

            while (canScrollBackward) {
                val frameNanos = withFrameNanos { it }
                val dt = if (prevNanos == 0L) 0.016f else ((frameNanos - prevNanos) / 1_000_000_000f).coerceIn(0.004f, 0.05f)
                prevNanos = frameNanos
                elapsedSec += dt

                val firstVisible = layoutInfo.visibleItemsInfo.firstOrNull()
                val knownRemainingPx: Float? = if (firstVisible != null && firstVisible.index == 0) {
                    (-firstVisible.offset).coerceAtLeast(0).toFloat()
                } else {
                    null
                }

                if (knownRemainingPx != null) {
                    if (knownRemainingPx <= 1f) break
                    val easeStep = knownRemainingPx * (1f - exp(-11f * dt))
                    val maxStep = currentSpeed.coerceAtLeast(cruiseSpeed * 0.45f) * dt
                    val step = easeStep.coerceAtMost(maxStep).coerceAtLeast(minSpeed * dt).coerceAtMost(knownRemainingPx)
                    val consumed = scrollBy(-step)
                    if (abs(consumed) < 0.5f) break
                } else {
                    val ramp = if (startCruise) 1f else (elapsedSec / 0.075f).coerceIn(0.25f, 1f)
                    val targetSpeed = cruiseSpeed * ramp
                    currentSpeed += (targetSpeed - currentSpeed) * (1f - exp(-18f * dt))
                    val consumed = scrollBy(-currentSpeed * dt)
                    if (abs(consumed) < 0.5f) break

                    if (enableLeapfrog && elapsedSec >= 0.085f && firstVisibleItemIndex > 14) {
                        needsLeapfrog = true
                        break
                    }
                }
            }
        }
        return needsLeapfrog
    }

    val leapfrog = glideUp(startCruise = initialCruise, enableLeapfrog = allowLeapfrog && firstVisibleItemIndex > 18)
    if (leapfrog && firstVisibleItemIndex > 12) {
        scrollToItem(10)
        glideUp(startCruise = true, enableLeapfrog = false)
    }
}

/**
 * Continuous zero-pause scroll-to-bottom matching [smoothScrollToTop].
 */
private suspend fun LazyListState.smoothScrollToBottom(
    initialCruise: Boolean = false,
    allowLeapfrog: Boolean = true,
) {
    if (!canScrollForward) return

    suspend fun glideDown(startCruise: Boolean, enableLeapfrog: Boolean): Boolean {
        var needsLeapfrog = false
        scroll {
            val viewportH = layoutInfo.viewportSize.height.coerceAtLeast(900).toFloat()
            val cruiseSpeed = viewportH * 3.2f
            val minSpeed = viewportH * 0.28f
            var currentSpeed = if (startCruise) cruiseSpeed else 0f
            var prevNanos = 0L
            var elapsedSec = 0f

            while (canScrollForward) {
                val frameNanos = withFrameNanos { it }
                val dt = if (prevNanos == 0L) 0.016f else ((frameNanos - prevNanos) / 1_000_000_000f).coerceIn(0.004f, 0.05f)
                prevNanos = frameNanos
                elapsedSec += dt

                val info = layoutInfo
                val total = info.totalItemsCount
                val lastVisible = info.visibleItemsInfo.lastOrNull()
                val visibleBottom = info.viewportEndOffset - info.afterContentPadding
                val knownRemainingPx: Float? = if (total > 0 && lastVisible != null && lastVisible.index >= total - 1) {
                    ((lastVisible.offset + lastVisible.size) - visibleBottom).coerceAtLeast(0).toFloat()
                } else {
                    null
                }

                if (knownRemainingPx != null) {
                    if (knownRemainingPx <= 1f) break
                    val easeStep = knownRemainingPx * (1f - exp(-11f * dt))
                    val maxStep = currentSpeed.coerceAtLeast(cruiseSpeed * 0.45f) * dt
                    val step = easeStep.coerceAtMost(maxStep).coerceAtLeast(minSpeed * dt).coerceAtMost(knownRemainingPx)
                    val consumed = scrollBy(step)
                    if (abs(consumed) < 0.5f) break
                } else {
                    val ramp = if (startCruise) 1f else (elapsedSec / 0.075f).coerceIn(0.25f, 1f)
                    val targetSpeed = cruiseSpeed * ramp
                    currentSpeed += (targetSpeed - currentSpeed) * (1f - exp(-18f * dt))
                    val consumed = scrollBy(currentSpeed * dt)
                    if (abs(consumed) < 0.5f) break

                    val remainingItems = (total - 1 - (lastVisible?.index ?: 0)).coerceAtLeast(0)
                    if (enableLeapfrog && elapsedSec >= 0.085f && remainingItems > 14) {
                        needsLeapfrog = true
                        break
                    }
                }
            }
        }
        return needsLeapfrog
    }

    val totalStart = layoutInfo.totalItemsCount
    val lastIdxStart = layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0
    val leapfrog = glideDown(startCruise = initialCruise, enableLeapfrog = allowLeapfrog && (totalStart - 1 - lastIdxStart) > 18)
    val totalNow = layoutInfo.totalItemsCount
    if (leapfrog && totalNow > 12) {
        scrollToItem((totalNow - 11).coerceAtLeast(0))
        glideDown(startCruise = true, enableLeapfrog = false)
    }
}

/**
 * Isolated streaming message list: collects `liveReply` here ONLY so token ticks
 * never recompose the Drawer, Header, or Composer.
 */
private fun advanceSafeCharIndex(text: String, current: Int, step: Int): Int {
    val rawNext = (current + step).coerceAtMost(text.length)
    if (rawNext in 1 until text.length && text[rawNext - 1].isHighSurrogate()) {
        return (rawNext + 1).coerceAtMost(text.length)
    }
    return rawNext
}

private fun pacingSpeedForBacklog(backlog: Int): Float = when {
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

private fun buildPacedReplyPresentation(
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
 * Isolated mutable snapshot state for the single actively streaming reply.
 * Reading [tailBlockRows] and [headerRow] ONLY inside their tiny leaf LazyColumn items guarantees
 * that 60-120fps character pacing NEVER recomposes [ChatTimelinePane] or diffs hundreds of historical rows!
 */
private class LiveStreamUiState {
    var headerRow by mutableStateOf<ChatListRow.AssistantHeader?>(null)
    var stableBlockRows by mutableStateOf<List<ChatListRow.AssistantBlock>>(emptyList())
    var tailBlockRows by mutableStateOf<List<ChatListRow.AssistantBlock>>(emptyList())
    var characterBubbleRows by mutableStateOf<List<ChatListRow.CharacterBubble>>(emptyList())
    var characterTypingRow by mutableStateOf<ChatListRow.CharacterTyping?>(null)
    var footerRow by mutableStateOf<ChatListRow.AssistantFooter?>(null)
}

private const val VISIBLE_HISTORY_INITIAL = 40
private const val VISIBLE_HISTORY_PAGE_SIZE = 40

internal data class ChatHistoryWindowRange(
    val startIndex: Int,
    val endIndexExclusive: Int,
    val hiddenBefore: Int,
    val hiddenAfter: Int,
)

internal fun computeHistoryWindow(
    totalCount: Int,
    tailAnchored: Boolean,
    tailVisibleCount: Int,
    headVisibleCount: Int,
    customStartIndex: Int? = null,
    customEndIndexExclusive: Int? = null,
): ChatHistoryWindowRange {
    val safeTotal = totalCount.coerceAtLeast(0)
    if (safeTotal == 0) {
        return ChatHistoryWindowRange(0, 0, 0, 0)
    }
    if (customStartIndex != null && customEndIndexExclusive != null) {
        val start = customStartIndex.coerceIn(0, safeTotal - 1)
        val end = customEndIndexExclusive.coerceIn(start + 1, safeTotal)
        return ChatHistoryWindowRange(
            startIndex = start,
            endIndexExclusive = end,
            hiddenBefore = start,
            hiddenAfter = (safeTotal - end).coerceAtLeast(0),
        )
    }
    return if (tailAnchored) {
        val count = tailVisibleCount.coerceAtLeast(1).coerceAtMost(safeTotal)
        val start = (safeTotal - count).coerceAtLeast(0)
        ChatHistoryWindowRange(
            startIndex = start,
            endIndexExclusive = safeTotal,
            hiddenBefore = start,
            hiddenAfter = 0,
        )
    } else {
        val count = headVisibleCount.coerceAtLeast(1).coerceAtMost(safeTotal)
        val hiddenAfter = (safeTotal - count).coerceAtLeast(0)
        ChatHistoryWindowRange(
            startIndex = 0,
            endIndexExclusive = count,
            hiddenBefore = 0,
            hiddenAfter = hiddenAfter,
        )
    }
}

@Stable
private class ChatHistoryWindowState(
    openingTimeline: ActiveTimeline?,
    openingTarget: String?,
) {
    /** True = tail-anchored [max(0, N - tailVisibleCount), N); False = head-anchored [0, min(N, headVisibleCount)). */
    var tailAnchored by mutableStateOf(true)
    var tailVisibleCount by mutableIntStateOf(VISIBLE_HISTORY_INITIAL)
    var headVisibleCount by mutableIntStateOf(VISIBLE_HISTORY_INITIAL)
    /** Optional centered O(1) window used when jumping directly to a matched search round in a mega-novel. */
    var customStartIndex by mutableStateOf<Int?>(null)
    var customEndIndexExclusive by mutableStateOf<Int?>(null)
    var isProgrammaticJumping by mutableStateOf(false)
    var appliedWindowGeneration by mutableIntStateOf(0)
    private var positionedToken: Long? = null

    // On same-chat jumps the first composition can still contain the old
    // window. Wait until this target belongs to the incoming set of rows.
    fun requestJumpPosition(
        token: Long,
        list: LazyListState,
        rows: List<ChatListRow>,
        targetId: String,
        clauses: List<String>,
        headerSlots: Int,
        offset: Int,
    ) {
        if (positionedToken == token) return
        val row = findBestSearchJumpRowIndex(rows, targetId, clauses)
        if (row < 0) return
        positionedToken = token
        if (list.isScrollInProgress || list.layoutInfo.visibleItemsInfo.any { it.key == rows[row].key }) return
        list.requestScrollToItem(row + headerSlots, offset)
    }

    // Avoid building the newest 40 messages only to discard them for a distant
    // match. Live sessions keep the existing streaming and tail-scroll behavior.
    private val openingIndex = if (openingTarget != null && openingTimeline != null &&
        openingTimeline.messages.size > VISIBLE_HISTORY_INITIAL && !openingTimeline.messages.last().isStreaming
    ) {
        openingTimeline.messages.indexOfFirst { it.id == openingTarget }
    } else -1

    init {
        if (openingIndex >= 0 && openingTimeline != null &&
            openingIndex < openingTimeline.messages.size - VISIBLE_HISTORY_INITIAL
        ) {
            jumpToCenterAround(openingIndex, openingTimeline.messages.size)
        }
    }

    fun jumpIndex(messages: List<ChatMessage>, targetId: String): Int {
        if (openingIndex >= 0 && messages.getOrNull(openingIndex)?.id == targetId) return openingIndex
        return messages.indexOfFirst { it.id == targetId }
    }

    fun resetToTail() {
        customStartIndex = null
        customEndIndexExclusive = null
        tailAnchored = true
        tailVisibleCount = VISIBLE_HISTORY_INITIAL
        headVisibleCount = VISIBLE_HISTORY_INITIAL
    }

    fun jumpToHeadWindow() {
        customStartIndex = null
        customEndIndexExclusive = null
        tailAnchored = false
        headVisibleCount = VISIBLE_HISTORY_INITIAL
    }

    fun jumpToTailWindow() {
        customStartIndex = null
        customEndIndexExclusive = null
        tailAnchored = true
        tailVisibleCount = VISIBLE_HISTORY_INITIAL
    }

    fun jumpToCenterAround(targetIndex: Int, totalCount: Int) {
        if (totalCount <= VISIBLE_HISTORY_INITIAL) {
            resetToTail()
            return
        }
        val half = VISIBLE_HISTORY_INITIAL / 2
        val start = (targetIndex - half).coerceIn(0, (totalCount - VISIBLE_HISTORY_INITIAL).coerceAtLeast(0))
        val end = (start + VISIBLE_HISTORY_INITIAL).coerceAtMost(totalCount)
        if (end >= totalCount) {
            customStartIndex = null
            customEndIndexExclusive = null
            tailAnchored = true
            tailVisibleCount = (totalCount - start).coerceAtLeast(VISIBLE_HISTORY_INITIAL)
        } else {
            customStartIndex = start
            customEndIndexExclusive = end
        }
    }
}

private fun nuwaMdBlockSearchText(block: NuwaMdBlock): String = when (block) {
    is NuwaMdBlock.Heading -> block.text
    is NuwaMdBlock.Paragraph -> block.text
    is NuwaMdBlock.Blockquote -> block.text
    is NuwaMdBlock.ListItem -> block.text
    is NuwaMdBlock.Code -> block.code
    is NuwaMdBlock.MathBlock -> block.formula
    is NuwaMdBlock.Table -> buildString {
        for (h in block.headers) {
            append(h); append(' ')
        }
        for (r in block.rows) {
            for (cell in r) {
                append(cell); append(' ')
            }
        }
    }
    NuwaMdBlock.Divider -> ""
}

private fun findBestSearchJumpRowIndex(
    rows: List<ChatListRow>,
    targetId: String,
    clauses: List<String>,
): Int {
    if (clauses.isNotEmpty()) {
        // 1. Prefer exact all-clauses match inside an answer paragraph block or character chat bubble
        val exactAnswer = rows.indexOfFirst { row ->
            (row is ChatListRow.AssistantBlock && row.messageId == targetId &&
                SearchTokenizer.matchesAllClauses(nuwaMdBlockSearchText(row.block), clauses)) ||
                (row is ChatListRow.CharacterBubble && row.message.id == targetId &&
                    SearchTokenizer.matchesAllClauses(row.text, clauses))
        }
        if (exactAnswer >= 0) return exactAnswer

        // 2. Partial clause match inside an answer paragraph block or character bubble
        val partialAnswer = rows.indexOfFirst { row ->
            when {
                row is ChatListRow.AssistantBlock && row.messageId == targetId -> {
                    val norm = SearchTokenizer.normalizeForMatch(nuwaMdBlockSearchText(row.block))
                    clauses.any { norm.contains(it) }
                }
                row is ChatListRow.CharacterBubble && row.message.id == targetId -> {
                    val norm = SearchTokenizer.normalizeForMatch(row.text)
                    clauses.any { norm.contains(it) }
                }
                else -> false
            }
        }
        if (partialAnswer >= 0) return partialAnswer

        // 3. Exact or partial match inside expanded thinking/reasoning blocks
        val exactThought = rows.indexOfFirst { row ->
            row is ChatListRow.AssistantThoughtBlock && row.messageId == targetId &&
                SearchTokenizer.matchesAllClauses(nuwaMdBlockSearchText(row.block), clauses)
        }
        if (exactThought >= 0) return exactThought

        val partialThought = rows.indexOfFirst { row ->
            if (row is ChatListRow.AssistantThoughtBlock && row.messageId == targetId) {
                val norm = SearchTokenizer.normalizeForMatch(nuwaMdBlockSearchText(row.block))
                clauses.any { norm.contains(it) }
            } else false
        }
        if (partialThought >= 0) return partialThought
    }

    // 4. Fallback: first visible row of the target message (prefer User or first Answer block/bubble over collapsed Header)
    val firstUserOrAnswer = rows.indexOfFirst { row ->
        (row is ChatListRow.User && row.message.id == targetId) ||
            (row is ChatListRow.AssistantBlock && row.messageId == targetId) ||
            (row is ChatListRow.CharacterBubble && row.message.id == targetId)
    }
    if (firstUserOrAnswer >= 0) return firstUserOrAnswer

    return rows.indexOfFirst { row ->
        when (row) {
            is ChatListRow.AssistantHeader -> row.message.id == targetId
            is ChatListRow.AssistantThoughtBlock -> row.messageId == targetId
            is ChatListRow.AssistantFooter -> row.message.id == targetId
            else -> false
        }
    }
}

private fun Density.estimatedSearchOffset(height: Int, top: Int, bottom: Int): Int {
    // A dismissing drawer IME can temporarily inflate the bottom padding.
    val usable = (height - top - bottom.coerceAtMost(180.dp.roundToPx())).coerceAtLeast(0)
    return -(usable * 0.42f).toInt().coerceAtLeast(24.dp.roundToPx())
}

private suspend fun LazyListState.centerSearchRow(index: Int, key: String, offset: Int) {
    // Both settling passes use the latest measured row. A boundary can make
    // a requested center unreachable even on a long timeline.
    val row = layoutInfo.visibleItemsInfo.firstOrNull { it.index == index && it.key == key }
    if (row != null && !isScrollInProgress) {
        val desiredTop = -offset
        when {
            row.offset == desiredTop -> return
            row.offset > desiredTop && !canScrollForward -> return
            row.offset < desiredTop && !canScrollBackward -> return
        }
    }
    scrollToItem(index, scrollOffset = offset)
}

private data class ExpandEarlierAnchor(
    val key: String,
    val scrollOffset: Int,
    val prevFirstKey: String?,
    val prevHiddenBefore: Int,
    val fromUserClick: Boolean,
    val requestId: Long,
)

@Composable
private fun ChatTimelinePane(
    viewModel: ChatViewModel,
    studioState: CreationStudioUiState,
    listState: LazyListState,
    windowState: ChatHistoryWindowState,
    timeline: ActiveTimeline?,
    activeSessionId: String?,
    settings: AppSettings,
    locale: AppLocale,
    isGenerating: Boolean,
    anySessionGenerating: Boolean,
    pendingJumpMessageId: String?,
    pendingJumpQuery: String?,
    pendingJumpToken: Long,
    speakingMessageId: String?,
    compactProgress: CompactionProgress?,
    topContentPadding: Dp,
    bottomContentPadding: Dp,
    editingMessageId: String?,
    isCharacterSession: Boolean,
    activeCharacter: CharacterCard?,
    isAtBottom: Boolean,
    canPullUpNewChat: Boolean,
    isDrawerOpenProvider: () -> Boolean,
    isPushingUpOut: Boolean,
    pushUpStartOffsetPx: Float,
    contentAreaHeightPx: Int,
    pushUpProgressProvider: () -> Float,
    hapticEnabled: Boolean,
    onPullUpNewChat: (Float) -> Unit,
    onSetEditingMessageId: (String?) -> Unit,
    onOpenSources: (List<WebSearchResultItem>, Int?) -> Unit,
    onPreviewBitmap: (Bitmap?) -> Unit,
    onOpenBilling: (ReplyBillingEstimate) -> Unit,
    onOpenUrl: (String) -> Unit,
    onOpenApiKeySettings: () -> Unit,
    onOpenTopUp: () -> Unit,
    onOpenCharacterCard: (CharacterCard) -> Unit = {},
) {
    val palette = LocalNuwaPalette.current
    val visualTier = com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier.current
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current
    val haptics = LocalHapticFeedback.current
    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current

    val disclosureOverrides = remember { mutableStateMapOf<String, ThinkingDisplayMode>() }
    var disclosureVersion by remember(activeSessionId) { mutableIntStateOf(0) }
    val expandedCompactions = remember { mutableStateMapOf<String, Boolean>() }
    var pendingHistoricalRegenerate by remember(activeSessionId) { mutableStateOf<Pair<String, Int>?>(null) }
    var activeCharacterActionBubbleKey by remember(activeSessionId) { mutableStateOf<String?>(null) }

    val baseMessages = timeline?.messages.orEmpty()
    val lastBaseMsg = baseMessages.lastOrNull()
    val liveId = if (lastBaseMsg != null && lastBaseMsg.isStreaming) lastBaseMsg.id else null

    // Bidirectional O(1) windowed rendering for ultra-scale sessions (1,500+ rounds / 3,000+ messages):
    // Opening a session renders the newest 40 messages (<20ms); double-tapping the top bar leaps O(1)
    // straight to Message #1..#40 without blocking Main Thread or spiking RAM, and tapping ↓ leaps right back!
    var pendingExpandAnchor by remember(activeSessionId) { mutableStateOf<ExpandEarlierAnchor?>(null) }
    var isExpandingHistory by remember(activeSessionId) { mutableStateOf(false) }
    var expandEarlierRequestSeq by remember(activeSessionId) { mutableLongStateOf(0L) }
    var initialBottomSettled by remember(activeSessionId) { mutableStateOf(false) }

    // Per-message memoized static rows: previous chapters hit referential O(1) cache on every turn!
    val staticRowCache = remember(activeSessionId) { HashMap<String, CachedStaticMessageRows>() }
    val staticMessages = remember(baseMessages, liveId) {
        if (liveId != null && baseMessages.isNotEmpty()) baseMessages.dropLast(1) else baseMessages
    }
    val windowRange = computeHistoryWindow(
        totalCount = staticMessages.size,
        tailAnchored = windowState.tailAnchored,
        tailVisibleCount = windowState.tailVisibleCount,
        headVisibleCount = windowState.headVisibleCount,
        customStartIndex = windowState.customStartIndex,
        customEndIndexExclusive = windowState.customEndIndexExclusive,
    )
    val hiddenBeforeCount = windowRange.hiddenBefore
    val hiddenAfterCount = windowRange.hiddenAfter
    val windowedStaticMessages = remember(staticMessages, windowRange.startIndex, windowRange.endIndexExclusive) {
        if (windowRange.startIndex == 0 && windowRange.endIndexExclusive == staticMessages.size) {
            staticMessages
        } else {
            staticMessages.subList(windowRange.startIndex, windowRange.endIndexExclusive)
        }
    }
    val hasCharCallMsgIds = remember(studioState.invocationsByMessageId.keys.size, activeSessionId) {
        studioState.invocationsByMessageId.filterValues { it.isNotEmpty() }.keys.toSet()
    }
    val staticRows = remember(
        windowedStaticMessages,
        timeline,
        activeSessionId,
        compactProgress,
        hiddenBeforeCount,
        hiddenAfterCount,
        settings.alwaysExpandThinking,
        settings.uiStyle,
        disclosureVersion,
        hasCharCallMsgIds,
        isCharacterSession,
    ) {
        buildFlatChatRowsMemoized(
            messages = windowedStaticMessages,
            timeline = timeline,
            activeSessionId = activeSessionId,
            compactProgress = compactProgress,
            cache = staticRowCache,
            hasMoreBefore = hiddenBeforeCount > 0,
            hasMoreAfter = hiddenAfterCount > 0 || liveId != null,
            alwaysExpandThinking = settings.alwaysExpandThinking,
            classicUi = settings.isClassicUi,
            disclosureOverrides = disclosureOverrides,
            hasCharacterCallMessageIds = hasCharCallMsgIds,
            isCharacterSession = isCharacterSession,
        )
    }

    val jumpClauses = if (pendingJumpMessageId == null) emptyList() else remember(pendingJumpQuery) {
        pendingJumpQuery?.let { SearchTokenizer.parseQuery(it)?.clauses }.orEmpty()
    }
    // Position the first measure of a fresh static window near the hit.
    // Retain both settling passes for disclosure, IME and exact row height.
    if (pendingJumpMessageId != null && timeline?.sessionId == activeSessionId && liveId == null) {
        SideEffect {
            val offset = with(density) {
                estimatedSearchOffset(contentAreaHeightPx, topContentPadding.roundToPx(), bottomContentPadding.roundToPx())
            }
            windowState.requestJumpPosition(
                pendingJumpToken, listState, staticRows, pendingJumpMessageId, jumpClauses,
                headerSlots = if (hiddenBeforeCount > 0) 1 else 0, offset = offset,
            )
        }
    }

    LaunchedEffect(windowRange.startIndex, windowRange.endIndexExclusive, staticRows.firstOrNull()?.key, staticRows.lastOrNull()?.key) {
        windowState.appliedWindowGeneration += 1
    }

    val liveHiddenBeforeState = rememberUpdatedState(hiddenBeforeCount)
    val liveHiddenAfterState = rememberUpdatedState(hiddenAfterCount)
    val liveStaticRowsForExpandState = rememberUpdatedState(staticRows)
    val liveStaticMessagesSizeState = rememberUpdatedState(staticMessages.size)

    fun requestExpandEarlierHistory(fromUserClick: Boolean = false) {
        val curHiddenBefore = liveHiddenBeforeState.value
        if (curHiddenBefore <= 0 || windowState.isProgrammaticJumping) return
        if (isExpandingHistory && !fromUserClick) return
        val curRows = liveStaticRowsForExpandState.value
        val firstRealVisible = listState.layoutInfo.visibleItemsInfo
            .firstOrNull { (it.key as? String) != "__load_earlier__" }
        val anchorKey = (firstRealVisible?.key as? String) ?: curRows.firstOrNull()?.key
        val anchorScrollOffset = if (firstRealVisible != null) -firstRealVisible.offset else 0

        val cStart = windowState.customStartIndex
        if (cStart != null) {
            val nextStart = (cStart - VISIBLE_HISTORY_PAGE_SIZE).coerceAtLeast(0)
            if (nextStart == cStart) return
            if (anchorKey != null) {
                isExpandingHistory = true
                expandEarlierRequestSeq += 1L
                pendingExpandAnchor = ExpandEarlierAnchor(
                    key = anchorKey,
                    scrollOffset = anchorScrollOffset,
                    prevFirstKey = curRows.firstOrNull()?.key,
                    prevHiddenBefore = curHiddenBefore,
                    fromUserClick = fromUserClick,
                    requestId = expandEarlierRequestSeq,
                )
            }
            windowState.customStartIndex = nextStart
        } else {
            val curTotal = liveStaticMessagesSizeState.value
            val curRange = computeHistoryWindow(
                totalCount = curTotal,
                tailAnchored = windowState.tailAnchored,
                tailVisibleCount = windowState.tailVisibleCount,
                headVisibleCount = windowState.headVisibleCount,
            )
            if (curRange.hiddenBefore <= 0) return
            if (anchorKey != null) {
                isExpandingHistory = true
                expandEarlierRequestSeq += 1L
                pendingExpandAnchor = ExpandEarlierAnchor(
                    key = anchorKey,
                    scrollOffset = anchorScrollOffset,
                    prevFirstKey = curRows.firstOrNull()?.key,
                    prevHiddenBefore = curHiddenBefore,
                    fromUserClick = fromUserClick,
                    requestId = expandEarlierRequestSeq,
                )
            }
            windowState.tailVisibleCount = (windowState.tailVisibleCount + VISIBLE_HISTORY_PAGE_SIZE).coerceAtMost(curTotal)
        }
    }

    fun requestExpandLaterHistory() {
        val curHiddenAfter = liveHiddenAfterState.value
        val curTotal = liveStaticMessagesSizeState.value
        if (curHiddenAfter <= 0 || windowState.isProgrammaticJumping) return
        val cEnd = windowState.customEndIndexExclusive
        if (cEnd != null) {
            val nextEnd = (cEnd + VISIBLE_HISTORY_PAGE_SIZE).coerceAtMost(curTotal)
            if (nextEnd >= curTotal) {
                val keepCount = (curTotal - (windowState.customStartIndex ?: 0))
                    .coerceAtLeast(VISIBLE_HISTORY_INITIAL)
                windowState.customStartIndex = null
                windowState.customEndIndexExclusive = null
                windowState.tailAnchored = true
                windowState.tailVisibleCount = keepCount
            } else {
                windowState.customEndIndexExclusive = nextEnd
            }
        } else {
            val nextCount = windowState.headVisibleCount + VISIBLE_HISTORY_PAGE_SIZE
            if (nextCount >= curTotal) {
                windowState.tailAnchored = true
                windowState.tailVisibleCount = curTotal.coerceAtLeast(VISIBLE_HISTORY_INITIAL)
            } else {
                windowState.headVisibleCount = nextCount
            }
        }
    }

    // Restore visual anchor after prepending earlier history rows.
    // Uses non-suspending `requestScrollToItem` + `try/finally` so active user drags/flings
    // NEVER throw MutationInterruptedException and NEVER deadlock `isExpandingHistory`!
    LaunchedEffect(staticRows.firstOrNull()?.key, hiddenBeforeCount, expandEarlierRequestSeq) {
        val anchor = pendingExpandAnchor ?: return@LaunchedEffect
        val windowActuallyShrank = hiddenBeforeCount < anchor.prevHiddenBefore ||
            staticRows.firstOrNull()?.key != anchor.prevFirstKey
        if (!windowActuallyShrank) {
            withFrameNanos { }
            if (liveHiddenBeforeState.value >= anchor.prevHiddenBefore &&
                liveStaticRowsForExpandState.value.firstOrNull()?.key == anchor.prevFirstKey
            ) {
                pendingExpandAnchor = null
                isExpandingHistory = false
            }
            return@LaunchedEffect
        }
        try {
            if (!windowState.isProgrammaticJumping) {
                val targetRowIdx = staticRows.indexOfFirst { it.key == anchor.key }
                if (targetRowIdx >= 0) {
                    val headerSlots = if (hiddenBeforeCount > 0) 1 else 0
                    val targetLazyIdx = targetRowIdx + headerSlots
                    if (anchor.fromUserClick) {
                        // Reveal ~160dp of the newly loaded earlier message immediately above the prior top item
                        val revealPx = with(density) { 160.dp.roundToPx() }
                        listState.requestScrollToItem(targetLazyIdx, anchor.scrollOffset - revealPx)
                    } else {
                        listState.requestScrollToItem(targetLazyIdx, anchor.scrollOffset)
                    }
                }
            }
        } finally {
            pendingExpandAnchor = null
            isExpandingHistory = false
        }
    }

    val liveStreamState = remember(liveId) { LiveStreamUiState() }
    val timelineState = rememberUpdatedState(timeline)
    val compactProgressState = rememberUpdatedState(compactProgress)
    val isFirstLiveState = rememberUpdatedState(windowedStaticMessages.isEmpty())
    val visualTierState = rememberUpdatedState(visualTier)
    val isCharacterSessionState = rememberUpdatedState(isCharacterSession)

    // O(1) isolated VSync streaming pipeline: collects `liveReply` WITHOUT recomposing ChatTimelinePane,
    // appends newly completed paragraphs incrementally in O(1), and updates ONLY the tiny active tail slot!
    LaunchedEffect(liveId, isCharacterSession) {
        if (liveId == null) return@LaunchedEffect

        var targetMsg: ChatMessage = viewModel.liveReply.value?.takeIf { it.id == liveId } ?: lastBaseMsg!!
        var targetPres: ReplyPresentation = ReplyPresentation.build(targetMsg)
        var targetAnswer = targetPres.answer
        var targetThought = (targetPres.steps.lastOrNull() as? ReplyStep.Thought)?.text.orEmpty()

        var displayedAnswerLen = if (targetAnswer.length > 64) targetAnswer.length else 0
        var displayedThoughtLen = if (targetThought.length > 64) targetThought.length else 0
        var answerCarry = 0f
        var thoughtCarry = 0f
        var prevFrameNanos = 0L
        var lastPublishNanos = 0L
        var smoothedDtSec = 0.016f

        var stablePrefixLen = 0
        var stablePrefixTailSig = ""
        var stableBlocks: List<NuwaMdBlock> = emptyList()
        var lastHeaderPres: ReplyPresentation? = null
        var lastHeaderShow = false
        var lastFooterShow = false
        var lastFooterErr: String? = null
        var lastFooterCitCount = -1

        val wakeChannel = Channel<Unit>(Channel.CONFLATED)

        fun publishPacedFrame() {
            val msg = targetMsg
            val pres = buildPacedReplyPresentation(targetPres, displayedAnswerLen, displayedThoughtLen)
            val isFirst = isFirstLiveState.value

            if (isCharacterSessionState.value) {
                // LINE / WeChat Messenger Streaming: hide thinking completely, show bouncing `...` bubble
                // while thinking or composing short segments, and pop finished segments in bubble-by-bubble!
                val msgTopPad = if (isFirst) 0.dp else 14.dp
                liveStreamState.headerRow = null
                liveStreamState.stableBlockRows = emptyList()
                liveStreamState.tailBlockRows = emptyList()

                val staged = CharacterCreationService.splitStreamingCharacterBubbles(
                    text = pres.answer,
                    isStreaming = msg.isStreaming,
                )
                val allTexts = buildList {
                    addAll(staged.committedBubbles)
                    staged.activeBubble?.let { add(it) }
                }
                liveStreamState.characterBubbleRows = allTexts.mapIndexed { idx, seg ->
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
                    is ReplyStep.Search -> if (activeSearchStep.status == com.rankchord.nuwa.nativeapp.model.ToolStepStatus.ACTIVE) {
                        val q = activeSearchStep.queries.firstOrNull { it.isNotBlank() }?.take(14)
                        if (locale == AppLocale.EN_US) {
                            if (q != null) "Searching \"$q\"" else "Searching web"
                        } else {
                            if (q != null) "正在搜索「$q」" else "正在搜索网页"
                        }
                    } else null
                    is ReplyStep.Pages -> if (activeSearchStep.items.any { it.status == com.rankchord.nuwa.nativeapp.model.ToolStepStatus.ACTIVE }) {
                        if (locale == AppLocale.EN_US) "Reading pages" else "正在查阅网页"
                    } else null
                    else -> null
                }
                liveStreamState.characterTypingRow = if (staged.showTypingIndicator || liveSearchLabel != null) {
                    ChatListRow.CharacterTyping(
                        messageId = msg.id,
                        showAvatar = allTexts.isEmpty(),
                        topPadding = if (allTexts.isEmpty()) msgTopPad else 5.dp,
                        searchStatusLabel = liveSearchLabel,
                    )
                } else null

                val showErrFooter = !msg.errorMessage.isNullOrBlank()
                if (showErrFooter != lastFooterShow || msg.errorMessage != lastFooterErr) {
                    lastFooterShow = showErrFooter
                    lastFooterErr = msg.errorMessage
                    liveStreamState.footerRow = if (showErrFooter) {
                        ChatListRow.AssistantFooter(
                            message = msg,
                            presentation = pres,
                            isLast = true,
                            versionInfo = null,
                            topPadding = 8.dp,
                        )
                    } else null
                }
                return
            }

            liveStreamState.characterBubbleRows = emptyList()
            liveStreamState.characterTypingRow = null
            val msgTopPad = if (isFirst) 0.dp else 18.dp
            val compactProg = compactProgressState.value
            val compactingBefore = msg.isStreaming && compactProg != null
            val showHeader = msg.recalledMemory != null ||
                pres.hasDisclosure ||
                pres.steps.isNotEmpty() ||
                (pres.answer.isEmpty() && (compactingBefore || msg.isStreaming))

            // Only update header slot when header content actually changes (stops updating once answer streams!)
            val headerChanged = showHeader != lastHeaderShow ||
                (showHeader && (
                    lastHeaderPres == null ||
                        lastHeaderPres!!.hasDisclosure != pres.hasDisclosure ||
                        lastHeaderPres!!.processing != pres.processing ||
                        lastHeaderPres!!.totalThinkingSeconds != pres.totalThinkingSeconds ||
                        lastHeaderPres!!.steps != pres.steps ||
                        (lastHeaderPres!!.answer.isEmpty() != pres.answer.isEmpty())
                    ))
            if (headerChanged) {
                lastHeaderShow = showHeader
                lastHeaderPres = pres
                liveStreamState.headerRow = if (showHeader) {
                    ChatListRow.AssistantHeader(
                        message = msg,
                        presentation = pres,
                        isLast = true,
                        compactingBeforeReply = compactingBefore,
                        compactProgress = compactProg,
                        topPadding = msgTopPad,
                        renderExpandedStepsInline = true,
                    )
                } else null
            }

            // O(1) incremental stable paragraph parsing: parse ONLY the newly finished delta paragraph!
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
                if (canAppendDelta) {
                    val delta = stablePrefix.substring(stablePrefixLen)
                    val deltaBlocks = if (delta.isBlank()) emptyList() else parseMarkdownBlocks(delta)
                    if (deltaBlocks.isNotEmpty()) {
                        val startIndex = stableBlocks.size
                        val prevStableBlock = stableBlocks.lastOrNull()
                        stableBlocks = stableBlocks + deltaBlocks
                        val addedRows = deltaBlocks.mapIndexed { offset, block ->
                            val bIdx = startIndex + offset
                            val prev = if (offset == 0) prevStableBlock else deltaBlocks[offset - 1]
                            val pad = when {
                                bIdx == 0 && !showHeader -> msgTopPad
                                bIdx == 0 -> 12.dp
                                else -> markdownBlockTopGapDp(block, prev, muted = false, classicUi = settings.isClassicUi).dp
                            }
                            ChatListRow.AssistantBlock(
                                messageId = msg.id,
                                blockIndex = bIdx,
                                block = block,
                                topPadding = pad,
                                isStreamingTail = false,
                                searchSources = pres.sources,
                            )
                        }
                        liveStreamState.stableBlockRows = liveStreamState.stableBlockRows + addedRows
                    }
                } else {
                    stableBlocks = if (stablePrefix.isEmpty()) emptyList() else parseMarkdownBlocks(stablePrefix)
                    liveStreamState.stableBlockRows = stableBlocks.mapIndexed { bIdx, block ->
                        val pad = when {
                            bIdx == 0 && !showHeader -> msgTopPad
                            bIdx == 0 -> 12.dp
                            else -> markdownBlockTopGapDp(block, stableBlocks[bIdx - 1], muted = false, classicUi = settings.isClassicUi).dp
                        }
                        ChatListRow.AssistantBlock(
                            messageId = msg.id,
                            blockIndex = bIdx,
                            block = block,
                            topPadding = pad,
                            isStreamingTail = false,
                            searchSources = pres.sources,
                        )
                    }
                }
                stablePrefixLen = stablePrefix.length
                stablePrefixTailSig = if (stablePrefixLen > 0) {
                    stablePrefix.substring((stablePrefixLen - 48).coerceAtLeast(0), stablePrefixLen)
                } else ""
            }

            // Tiny active tail (< 150 chars typically): updates ONLY the isolated `live_tail` item!
            val tailBlocks = if (activeTail.isEmpty()) emptyList() else parseMarkdownBlocks(activeTail)
            val baseIdx = stableBlocks.size
            val prevBeforeTail = stableBlocks.lastOrNull()
            liveStreamState.tailBlockRows = tailBlocks.mapIndexed { offset, block ->
                val bIdx = baseIdx + offset
                val prev = if (offset == 0) prevBeforeTail else tailBlocks[offset - 1]
                val pad = when {
                    bIdx == 0 && !showHeader -> msgTopPad
                    bIdx == 0 -> 12.dp
                    else -> markdownBlockTopGapDp(block, prev, muted = false, classicUi = settings.isClassicUi).dp
                }
                ChatListRow.AssistantBlock(
                    messageId = msg.id,
                    blockIndex = bIdx,
                    block = block,
                    topPadding = pad,
                    isStreamingTail = offset == tailBlocks.lastIndex,
                    searchSources = pres.sources,
                )
            }

            val showFooter = pres.citations.isNotEmpty() || !msg.errorMessage.isNullOrBlank() || !msg.isStreaming
            val footerChanged = showFooter != lastFooterShow ||
                msg.errorMessage != lastFooterErr ||
                pres.citations.size != lastFooterCitCount
            if (footerChanged) {
                lastFooterShow = showFooter
                lastFooterErr = msg.errorMessage
                lastFooterCitCount = pres.citations.size
                val totalBlocks = stableBlocks.size + tailBlocks.size
                liveStreamState.footerRow = if (showFooter) {
                    ChatListRow.AssistantFooter(
                        message = msg,
                        presentation = pres,
                        isLast = true,
                        versionInfo = timelineState.value?.versions?.get(msg.id),
                        topPadding = if (totalBlocks > 0 || showHeader) 10.dp else msgTopPad,
                    )
                } else null
            }
        }

        // Seed initial state immediately on mount (zero flicker on Continue Reply or initial Thinking)
        publishPacedFrame()

        coroutineScope {
            val collectorJob = launch {
                viewModel.liveReply.collect { incoming ->
                    if (incoming != null && incoming.id == liveId) {
                        targetMsg = incoming
                        targetPres = ReplyPresentation.build(incoming)
                        targetAnswer = targetPres.answer
                        targetThought = (targetPres.steps.lastOrNull() as? ReplyStep.Thought)?.text.orEmpty()
                        wakeChannel.trySend(Unit)
                    }
                }
            }

            try {
                while (true) {
                    if (displayedAnswerLen > targetAnswer.length) displayedAnswerLen = targetAnswer.length
                    if (displayedThoughtLen > targetThought.length) displayedThoughtLen = targetThought.length

                    val ansBacklog = targetAnswer.length - displayedAnswerLen
                    val thoBacklog = targetThought.length - displayedThoughtLen
                    if (ansBacklog <= 0 && thoBacklog <= 0) {
                        // Publish metadata updates (e.g., BlockStop thinking duration or citations) then suspend at 0% CPU!
                        publishPacedFrame()
                        prevFrameNanos = 0L
                        answerCarry = 0f
                        thoughtCarry = 0f
                        wakeChannel.receive()
                        continue
                    }

                    val frameNanos = withFrameNanos { it }
                    val dtSec = if (prevFrameNanos == 0L) {
                        0.016f
                    } else {
                        ((frameNanos - prevFrameNanos) / 1_000_000_000f).coerceIn(0.004f, 0.05f)
                    }
                    prevFrameNanos = frameNanos

                    var advanced = false
                    val curAnsBacklog = targetAnswer.length - displayedAnswerLen
                    if (curAnsBacklog > 0) {
                        answerCarry += pacingSpeedForBacklog(curAnsBacklog) * dtSec
                        val step = answerCarry.toInt()
                        if (step >= 1) {
                            answerCarry -= step
                            displayedAnswerLen = advanceSafeCharIndex(targetAnswer, displayedAnswerLen, step)
                            advanced = true
                        }
                    } else if (curAnsBacklog < 0) {
                        displayedAnswerLen = targetAnswer.length
                        answerCarry = 0f
                        advanced = true
                    }

                    val curThoBacklog = targetThought.length - displayedThoughtLen
                    if (curThoBacklog > 0) {
                        thoughtCarry += pacingSpeedForBacklog(curThoBacklog) * dtSec
                        val step = thoughtCarry.toInt()
                        if (step >= 1) {
                            thoughtCarry -= step
                            displayedThoughtLen = advanceSafeCharIndex(targetThought, displayedThoughtLen, step)
                            advanced = true
                        }
                    } else if (curThoBacklog < 0) {
                        displayedThoughtLen = targetThought.length
                        thoughtCarry = 0f
                        advanced = true
                    }

                    if (advanced) {
                        smoothedDtSec = smoothedDtSec * 0.8f + dtSec * 0.2f
                        val adaptive30Hz = visualTierState.value == NuwaVisualTier.SMOOTH || smoothedDtSec > 0.024f
                        val minPublishIntervalNanos = if (adaptive30Hz) 32_000_000L else 0L
                        val backlogCleared = displayedAnswerLen >= targetAnswer.length && displayedThoughtLen >= targetThought.length
                        if (backlogCleared || minPublishIntervalNanos == 0L || (frameNanos - lastPublishNanos) >= minPublishIntervalNanos) {
                            lastPublishNanos = frameNanos
                            publishPacedFrame()
                        }
                    }
                }
            } finally {
                collectorJob.cancel()
            }
        }
    }

    // Remember whether the user is anchored to the bottom independently of sudden IME/composer height growth
    // or programmatic auto-scroll jumps. ONLY genuine user drag/fling gestures can detach stickyAtBottom!
    var stickyAtBottom by remember(activeSessionId) { mutableStateOf(true) }
    val stickyAtBottomState = rememberUpdatedState(stickyAtBottom)
    val isUserDragging by listState.interactionSource.collectIsDraggedAsState()
    var userScrollActive by remember(activeSessionId) { mutableStateOf(false) }
    val userScrollActiveState = rememberUpdatedState(userScrollActive)
    val isGeneratingState = rememberUpdatedState(isGenerating)
    val liveIdState = rememberUpdatedState(liveId)
    val latestStaticRowsState = rememberUpdatedState(staticRows)
    val latestHiddenBeforeState = rememberUpdatedState(hiddenBeforeCount)
    val pendingJumpIdState = rememberUpdatedState(pendingJumpMessageId)
    var jumpSettleUntilMs by remember(activeSessionId) { mutableLongStateOf(0L) }
    val jumpSettleUntilMsState = rememberUpdatedState(jumpSettleUntilMs)
    var blinkingRowKey by remember(activeSessionId) { mutableStateOf<String?>(null) }
    var blinkTriggerToken by remember(activeSessionId) { mutableLongStateOf(0L) }
    val blinkAlpha = remember(activeSessionId) { Animatable(0f) }

    // Independent 3-pulse paragraph blink after search jump settles at visual center.
    // Keyed strictly on `blinkTriggerToken` so `consumePendingJump()` NEVER cancels the flash!
    LaunchedEffect(activeSessionId, blinkTriggerToken) {
        if (blinkTriggerToken == 0L || blinkingRowKey == null) return@LaunchedEffect
        blinkAlpha.snapTo(0f)
        kotlinx.coroutines.delay(240L)
        repeat(3) {
            blinkAlpha.animateTo(1f, animationSpec = tween(durationMillis = 180, easing = FastOutSlowInEasing))
            kotlinx.coroutines.delay(60L)
            blinkAlpha.animateTo(0f, animationSpec = tween(durationMillis = 210, easing = FastOutSlowInEasing))
        }
        blinkingRowKey = null
    }

    LaunchedEffect(isUserDragging, listState.isScrollInProgress) {
        if (isUserDragging) {
            userScrollActive = true
        } else if (!listState.isScrollInProgress) {
            userScrollActive = false
        }
    }

    LaunchedEffect(userScrollActive, isAtBottom, windowState.isProgrammaticJumping) {
        if (userScrollActive) {
            stickyAtBottom = isAtBottom
        } else if (isAtBottom && !windowState.isProgrammaticJumping && pendingJumpIdState.value == null && System.currentTimeMillis() >= jumpSettleUntilMsState.value) {
            stickyAtBottom = true
        }
    }

    // Push messages up / restore down in lockstep with live bottom padding (IME, multiline input, attachment panel)
    // Observe layoutInfo.afterContentPadding so scroll executes ONLY AFTER LazyColumn measured the new padding.
    LaunchedEffect(listState) {
        var lastAfterPaddingPx = -1
        snapshotFlow { listState.layoutInfo.afterContentPadding }
            .collect { newPadPx ->
                if (lastAfterPaddingPx < 0) {
                    lastAfterPaddingPx = newPadPx
                    return@collect
                }
                val delta = newPadPx - lastAfterPaddingPx
                lastAfterPaddingPx = newPadPx
                val lastIdx = (listState.layoutInfo.totalItemsCount - 1).coerceAtLeast(0)
                if (delta == 0 || lastIdx == 0) return@collect
                // Never let the closing sidebar search IME yank the viewport away from a search jump!
                if (windowState.isProgrammaticJumping || pendingJumpIdState.value != null || System.currentTimeMillis() < jumpSettleUntilMsState.value) {
                    return@collect
                }
                if (stickyAtBottomState.value) {
                    // Scroll to the bottom sentinel item so the newest message stays 16dp above composer.
                    listState.scrollToItem(lastIdx)
                } else if (delta > 0 || (!isGeneratingState.value && liveIdState.value == null)) {
                    // Keep historical content visible when IME rises; never yank upward when IME closes right after Send!
                    listState.scrollBy(delta.toFloat())
                }
            }
    }

    // Jump to bottom when switching sessions, appending a message, or starting regeneration/continuation (liveId != null).
    // Skip when a search hit jump (`pendingJumpMessageId`) is active so we land directly on the matched round without flicker!
    var prevLiveId by remember(activeSessionId) { mutableStateOf<String?>(null) }
    LaunchedEffect(activeSessionId, timeline?.sessionId, baseMessages.size, liveId) {
        val wasLive = prevLiveId != null
        val isStartingLive = liveId != null && liveId != prevLiveId
        val isFinishingLive = wasLive && liveId == null
        prevLiveId = liveId

        if (timeline == null || timeline.sessionId != activeSessionId || baseMessages.isEmpty()) return@LaunchedEffect
        if ((pendingJumpMessageId != null || System.currentTimeMillis() < jumpSettleUntilMsState.value) && !isStartingLive && !isFinishingLive) {
            stickyAtBottom = false
            return@LaunchedEffect
        }

        if (isFinishingLive) {
            if (stickyAtBottomState.value && !userScrollActiveState.value) {
                withFrameNanos { }
                val totalAfter = listState.layoutInfo.totalItemsCount
                if (totalAfter > 0) {
                    listState.scrollToItem(totalAfter - 1)
                }
            }
            return@LaunchedEffect
        }

        if (!windowState.tailAnchored || windowState.customStartIndex != null || windowState.customEndIndexExclusive != null) {
            val prevGen = windowState.appliedWindowGeneration
            windowState.resetToTail()
            snapshotFlow { windowState.appliedWindowGeneration }.first { it != prevGen }
        }
        stickyAtBottom = true
        try {
            // Wait one layout frame when starting a live turn (send/regenerate) so LazyColumn includes live_hdr & __bottom_anchor__!
            if (isStartingLive || listState.layoutInfo.totalItemsCount == 0) {
                withFrameNanos { }
            }
            val headerSlots = if (latestHiddenBeforeState.value > 0) 1 else 0
            val lastIdx = (listState.layoutInfo.totalItemsCount - 1).coerceAtLeast(latestStaticRowsState.value.size + headerSlots)
            listState.scrollToItem(lastIdx)
            withFrameNanos { }
            if (stickyAtBottomState.value && !userScrollActiveState.value) {
                val settledTotal = listState.layoutInfo.totalItemsCount
                if (settledTotal > 0 && !isAtBottom) {
                    listState.scrollToItem(settledTotal - 1)
                }
            }
        } finally {
            initialBottomSettled = true
        }
    }

    // O(1) Search Hit Jump-to-Round:
    // 1. Waits until the target session's timeline is actually loaded (never consumes jump on previous session!).
    // 2. Centers the history window around the matched message and reads FRESH recomposed `latestStaticRowsState`.
    // 3. Lands squarely on the exact matched paragraph (`AssistantBlock` / `AssistantThoughtBlock`, auto-expanding
    //    thinking only when the match lives solely inside reasoning) and shields scroll position from drawer IME dismiss.
    LaunchedEffect(activeSessionId, timeline?.sessionId, pendingJumpToken, pendingJumpMessageId) {
        val targetId = pendingJumpMessageId ?: return@LaunchedEffect
        if (timeline == null || timeline.sessionId != activeSessionId || baseMessages.isEmpty()) {
            return@LaunchedEffect
        }
        val targetIdx = windowState.jumpIndex(baseMessages, targetId)
        if (targetIdx < 0) {
            viewModel.consumePendingJump()
            return@LaunchedEffect
        }
        val clauses = jumpClauses
        stickyAtBottom = false
        windowState.isProgrammaticJumping = true
        jumpSettleUntilMs = System.currentTimeMillis() + 750L
        try {
            if (liveId != null && targetId == liveId) {
                val prevGen = windowState.appliedWindowGeneration
                windowState.resetToTail()
                snapshotFlow { windowState.appliedWindowGeneration }.first { it != prevGen }
                withFrameNanos { }
                val total = listState.layoutInfo.totalItemsCount
                if (total > 0) listState.scrollToItem(total - 1)
            } else {
                val curRange = computeHistoryWindow(
                    totalCount = staticMessages.size,
                    tailAnchored = windowState.tailAnchored,
                    tailVisibleCount = windowState.tailVisibleCount,
                    headVisibleCount = windowState.headVisibleCount,
                    customStartIndex = windowState.customStartIndex,
                    customEndIndexExclusive = windowState.customEndIndexExclusive,
                )
                if (targetIdx !in curRange.startIndex until curRange.endIndexExclusive) {
                    val prevGen = windowState.appliedWindowGeneration
                    windowState.jumpToCenterAround(targetIdx, staticMessages.size)
                    snapshotFlow { windowState.appliedWindowGeneration }.first { it != prevGen }
                }
                withFrameNanos { }

                // Scan the full answer for disclosure only when a collapsed thought could match.
                if (clauses.isNotEmpty() && !settings.alwaysExpandThinking) {
                    val targetMsg = baseMessages[targetIdx]
                    if (targetMsg.reasoning.isNotEmpty() && disclosureOverrides[targetId] != ThinkingDisplayMode.EXPANDED &&
                        !SearchTokenizer.matchesAllClauses(targetMsg.content, clauses) &&
                        SearchTokenizer.matchesAllClauses(targetMsg.reasoning, clauses)
                    ) {
                        disclosureOverrides[targetId] = ThinkingDisplayMode.EXPANDED
                        disclosureVersion += 1
                        withFrameNanos { }
                        withFrameNanos { }
                    }
                }

                val rowsNow = latestStaticRowsState.value
                val rowIdx = findBestSearchJumpRowIndex(rowsNow, targetId, clauses)
                if (rowIdx >= 0) {
                    val minTopMarginPx = with(density) { 24.dp.roundToPx() }
                    val maxRestingBottomPx = with(density) { 180.dp.roundToPx() }
                    val targetRowKey = rowsNow[rowIdx].key
                    val headerSlots = if (latestHiddenBeforeState.value > 0) 1 else 0
                    val lazyIdx = (rowIdx + headerSlots).coerceAtLeast(0)
                    stickyAtBottom = false

                    // Pass 1: estimate visual center between top header and resting bottom composer
                    // (cap afterContentPadding so a dismissing sidebar IME never skews the center upward!)
                    val initInfo = listState.layoutInfo
                    val initFullH = (initInfo.viewportEndOffset - initInfo.viewportStartOffset).coerceAtLeast(0)
                    val estimatedCenterOffset = density.estimatedSearchOffset(
                        initFullH, initInfo.beforeContentPadding, initInfo.afterContentPadding,
                    )
                    listState.centerSearchRow(lazyIdx, targetRowKey, estimatedCenterOffset)

                    // Wait 2 frames for newly composed Markdown blocks & drawer/IME layout to settle,
                    // then center using the paragraph's EXACT measured pixel height!
                    withFrameNanos { }
                    withFrameNanos { }
                    val settledRows = latestStaticRowsState.value
                    // The static row builder returns a new list when the displayed blocks change.
                    val settledRowIdx = if (settledRows === rowsNow) rowIdx
                        else findBestSearchJumpRowIndex(settledRows, targetId, clauses)
                    if (settledRowIdx >= 0) {
                        val settledKey = settledRows[settledRowIdx].key
                        val settledHeaderSlots = if (latestHiddenBeforeState.value > 0) 1 else 0
                        val settledLazyIdx = (settledRowIdx + settledHeaderSlots).coerceAtLeast(0)
                        val info = listState.layoutInfo
                        val fullH = (info.viewportEndOffset - info.viewportStartOffset).coerceAtLeast(0)
                        val restingBottom = info.afterContentPadding.coerceAtMost(maxRestingBottomPx)
                        val usableH = (fullH - info.beforeContentPadding - restingBottom).coerceAtLeast(0)
                        val measuredItem = info.visibleItemsInfo.firstOrNull { it.key == settledKey }
                            ?: info.visibleItemsInfo.firstOrNull { it.index == settledLazyIdx }
                        val exactCenterOffset = if (usableH > 0) {
                            val itemH = measuredItem?.size ?: (usableH / 6)
                            -(((usableH - itemH) / 2).coerceAtLeast(minTopMarginPx))
                        } else {
                            -minTopMarginPx
                        }
                        listState.centerSearchRow(settledLazyIdx, settledKey, exactCenterOffset)
                        blinkingRowKey = settledKey
                        blinkTriggerToken += 1L
                    } else {
                        blinkingRowKey = targetRowKey
                        blinkTriggerToken += 1L
                    }
                }
            }
            initialBottomSettled = true
            jumpSettleUntilMs = System.currentTimeMillis() + 500L
            viewModel.consumePendingJump()
        } finally {
            windowState.isProgrammaticJumping = false
        }
    }

    // Automatically expand earlier history pages when scrolling near the top of the current window.
    // Tracks (firstIdx, isScrollInProgress, isExpandingHistory) and waits out any post-jump settle window
    // so reaching index 0 during a search-jump settle NEVER drops the expansion trigger!
    LaunchedEffect(activeSessionId, hiddenBeforeCount, initialBottomSettled) {
        if (hiddenBeforeCount <= 0 || !initialBottomSettled) return@LaunchedEffect
        snapshotFlow {
            Triple(listState.firstVisibleItemIndex, listState.isScrollInProgress, isExpandingHistory)
        }.collect { (firstIdx, _, expanding) ->
            if (firstIdx <= 3 && !expanding && !windowState.isProgrammaticJumping && liveHiddenBeforeState.value > 0) {
                val settleWait = jumpSettleUntilMsState.value - System.currentTimeMillis()
                if (settleWait > 0L) {
                    kotlinx.coroutines.delay(settleWait + 16L)
                }
                if (listState.firstVisibleItemIndex <= 3 &&
                    !isExpandingHistory &&
                    !windowState.isProgrammaticJumping &&
                    liveHiddenBeforeState.value > 0
                ) {
                    requestExpandEarlierHistory(fromUserClick = false)
                }
            }
        }
    }

    // Automatically expand later history pages when scrolling down near the bottom in head/centered window mode
    LaunchedEffect(activeSessionId, hiddenAfterCount, initialBottomSettled) {
        if (hiddenAfterCount <= 0 || !initialBottomSettled) return@LaunchedEffect
        snapshotFlow {
            val info = listState.layoutInfo
            val lastIdx = info.visibleItemsInfo.lastOrNull()?.index ?: -1
            Triple(lastIdx, info.totalItemsCount, listState.isScrollInProgress)
        }.collect { (lastIdx, total, _) ->
            if (total > 0 && lastIdx >= total - 5 && !windowState.isProgrammaticJumping && liveHiddenAfterState.value > 0) {
                val settleWait = jumpSettleUntilMsState.value - System.currentTimeMillis()
                if (settleWait > 0L) {
                    kotlinx.coroutines.delay(settleWait + 16L)
                }
                val infoNow = listState.layoutInfo
                val lastNow = infoNow.visibleItemsInfo.lastOrNull()?.index ?: -1
                if (infoNow.totalItemsCount > 0 &&
                    lastNow >= infoNow.totalItemsCount - 5 &&
                    !windowState.isProgrammaticJumping &&
                    liveHiddenAfterState.value > 0
                ) {
                    requestExpandLaterHistory()
                }
            }
        }
    }

    // Oil-smooth VSync auto-scroll follower during streaming (glides upward frame-by-frame instead of jarring line teleports!)
    LaunchedEffect(liveId, stickyAtBottom) {
        if (liveId == null || !stickyAtBottom) return@LaunchedEffect
        while (true) {
            withFrameNanos { }
            if (!stickyAtBottomState.value) break
            if (userScrollActiveState.value) continue
            val info = listState.layoutInfo
            val total = info.totalItemsCount
            if (total == 0) continue
            val visibleBottom = info.viewportEndOffset - info.afterContentPadding
            val lastVisible = info.visibleItemsInfo.lastOrNull()
            if (lastVisible != null && lastVisible.index >= total - 1) {
                val overflow = (lastVisible.offset + lastVisible.size) - visibleBottom
                if (overflow > 1) {
                    val step = (overflow * 0.25f).coerceAtLeast(1.5f).coerceAtMost(overflow.toFloat())
                    listState.dispatchRawDelta(step)
                }
            } else if (listState.canScrollForward) {
                listState.scrollToItem(total - 1)
            }
        }
    }

    val renderRow: @Composable (ChatListRow) -> Unit = { row ->
        Box(
            modifier = Modifier
                .widthIn(max = 748.dp)
                .fillMaxWidth(),
        ) {
            when (row) {
                is ChatListRow.User -> {
                    val userBlinkProvider: (() -> Float)? = if (blinkingRowKey == row.key) {
                        { blinkAlpha.value }
                    } else null
                    Box(modifier = Modifier.fillMaxWidth().padding(top = row.topPadding)) {
                        UserMessageRow(
                            message = row.message,
                            versionInfo = if (isCharacterSession) null else row.versionInfo,
                            locale = locale,
                            isEditing = !isCharacterSession && editingMessageId == row.message.id,
                            isGenerating = isGenerating,
                            allowEdit = !isCharacterSession,
                            isCharacterMessengerMode = isCharacterSession,
                            attachmentStore = viewModel.attachmentStore,
                            blinkAlphaProvider = userBlinkProvider,
                            onStartEdit = { onSetEditingMessageId(row.message.id) },
                            onCancelEdit = {
                                focusManager.clearFocus(force = true)
                                keyboard?.hide()
                                onSetEditingMessageId(null)
                            },
                            onSubmitEdit = { updated ->
                                focusManager.clearFocus(force = true)
                                keyboard?.hide()
                                onSetEditingMessageId(null)
                                viewModel.editUserMessage(row.message.id, updated)
                            },
                            onSelectVersion = viewModel::selectVersion,
                            onPreviewImage = { att ->
                                scope.launch {
                                    onPreviewBitmap(viewModel.attachmentStore.loadDisplayImage(att))
                                }
                            },
                            onCopyToast = { viewModel.showToast(L10n.t("copied", locale)) },
                        )
                    }
                }

                is ChatListRow.AssistantHeader -> {
                    val charCalls = studioState.invocationsByMessageId[row.message.id].orEmpty()
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(top = row.topPadding),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        row.message.recalledMemory?.let { RecalledMemoryPill(it, locale) }

                        ReplyProcessView(
                            presentation = row.presentation,
                            locale = locale,
                            baseFontSizeSp = 16f,
                            modeOverride = disclosureOverrides[row.message.id],
                            alwaysExpandThinking = settings.alwaysExpandThinking,
                            renderExpandedStepsInline = row.renderExpandedStepsInline,
                            onChangeMode = {
                                disclosureOverrides[row.message.id] = it
                                disclosureVersion += 1
                            },
                            onOpenSources = { onOpenSources(it, null) },
                            onOpenUrl = onOpenUrl,
                        )

                        if (charCalls.isNotEmpty()) {
                            CharacterInvocationTimelineList(
                                records = charCalls,
                                extractingCharacterId = studioState.extractingMemoryCharacterId,
                                onExtractMemoryFromRecord = { rec ->
                                    viewModel.extractCharacterMemoriesFromActiveSession(
                                        rec.characterId,
                                        "【情境】${rec.promptToCharacter}\n【${rec.characterName}回应】${rec.characterReply}",
                                    )
                                },
                            )
                        }

                        if (row.presentation.answer.isEmpty()) {
                            when {
                                row.compactingBeforeReply -> {
                                    val label = if (row.compactProgress != null && row.compactProgress.total > 1) {
                                        L10n.t("replyCompactingContextProgress", locale)
                                            .replace("{done}", row.compactProgress.done.toString())
                                            .replace("{total}", row.compactProgress.total.toString())
                                    } else {
                                        L10n.t("replyCompactingContext", locale)
                                    }
                                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = palette.brand)
                                        Text(label, fontSize = 14.sp, color = palette.labelSecondary)
                                    }
                                }
                                row.message.isStreaming && !row.presentation.hasDisclosure && row.presentation.steps.isEmpty() && charCalls.isEmpty() -> {
                                    if (LocalNuwaClassicUi.current) {
                                        ClassicWaitingDots()
                                    } else {
                                        Row(
                                            modifier = Modifier
                                                .heightIn(min = 34.dp)
                                                .padding(vertical = 4.dp, horizontal = 2.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            NuwaThinkingSparkles(
                                                animating = true,
                                                size = 20.dp,
                                            )
                                            ActivityShimmerText(
                                                text = L10n.t("thinkingNow", locale),
                                                shimmering = true,
                                                fontSizeSp = 15f,
                                                fontWeight = FontWeight.Medium,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                is ChatListRow.AssistantThoughtBlock -> {
                    val scale = LocalNuwaFontScale.current
                    val scaledPad = if (row.blockIndex == 0) row.topPadding else (row.topPadding.value * scale).dp
                    val thoughtBlinkProvider: (() -> Float)? = if (blinkingRowKey == row.key) {
                        { blinkAlpha.value }
                    } else null
                    LazyThoughtBlockRow(
                        block = row.block,
                        isFirstInStep = row.isFirstInStep,
                        drawRailAbove = row.drawRailAbove,
                        drawRailBelow = row.drawRailBelow,
                        topPadding = scaledPad,
                        baseFontSizeSp = 16f,
                        blinkAlphaProvider = thoughtBlinkProvider,
                    )
                }

                is ChatListRow.AssistantToolStep -> {
                    LazyToolStepRow(
                        step = row.step,
                        hasNextStep = row.hasNextStep,
                        topPadding = row.topPadding,
                        locale = locale,
                        baseFontSizeSp = 16f,
                        onOpenSources = { onOpenSources(it, null) },
                        onOpenUrl = onOpenUrl,
                    )
                }

                is ChatListRow.AssistantBlock -> {
                    val scale = LocalNuwaFontScale.current
                    val scaledPad = if (row.blockIndex == 0) row.topPadding else (row.topPadding.value * scale).dp
                    val isBlinking = blinkingRowKey == row.key
                    Box(modifier = Modifier.fillMaxWidth().padding(top = scaledPad)) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .then(
                                    if (isBlinking) {
                                        Modifier.drawBehind {
                                            val a = blinkAlpha.value
                                            if (a > 0.004f) {
                                                val hPad = 8.dp.toPx()
                                                val vPad = 5.dp.toPx()
                                                val r = 10.dp.toPx()
                                                drawRoundRect(
                                                    color = palette.brand.copy(alpha = (if (palette.isDark) 0.24f else 0.14f) * a),
                                                    topLeft = Offset(-hPad, -vPad),
                                                    size = Size(
                                                        width = size.width + hPad * 2f,
                                                        height = size.height + vPad * 2f,
                                                    ),
                                                    cornerRadius = CornerRadius(r, r),
                                                )
                                            }
                                        }
                                    } else {
                                        Modifier
                                    }
                                ),
                        ) {
                            RenderNuwaMdBlock(
                                block = row.block,
                                baseTextSizeSp = 16f,
                                textColor = palette.labelPrimary,
                                selectable = false,
                                isStreamingTail = row.isStreamingTail,
                                validCitationCount = row.searchSources.size,
                                onCitationClick = if (row.searchSources.isNotEmpty()) {
                                    { citationIndex -> onOpenSources(row.searchSources, citationIndex) }
                                } else null,
                            )
                        }
                    }
                }

                is ChatListRow.AssistantFooter -> {
                    Box(modifier = Modifier.fillMaxWidth().padding(top = row.topPadding)) {
                        AssistantFooterRow(
                            message = row.message,
                            presentation = row.presentation,
                            isLast = row.isLast,
                            versionInfo = if (isCharacterSession) null else row.versionInfo,
                            allowBranching = !isCharacterSession,
                            settings = settings,
                            locale = locale,
                            isGenerating = isGenerating,
                            speakingMessageId = speakingMessageId,
                            onOpenSources = { onOpenSources(it, null) },
                            onOpenUrl = onOpenUrl,
                            onToggleSpeak = {
                                val speakText = row.presentation.copyAnswer.ifBlank { row.message.fullTextContent }
                                viewModel.speechService.toggleSpeak(row.message.id, speakText, viewModel.uiState.value.settings) {
                                    viewModel.showToast(it)
                                }
                            },
                            onOpenBilling = onOpenBilling,
                            onRegenerate = {
                                if (isCharacterSession) {
                                    if (row.isLast) viewModel.regenerateReply(row.message.id)
                                } else if (anySessionGenerating) {
                                    viewModel.regenerateReply(row.message.id)
                                } else {
                                    val followingRounds = if (row.isLast) {
                                        0
                                    } else {
                                        countFollowingRoundsAfter(baseMessages, row.message.id)
                                    }
                                    if (followingRounds > 0) {
                                        pendingHistoricalRegenerate = row.message.id to followingRounds
                                    } else {
                                        viewModel.regenerateReply(row.message.id)
                                    }
                                }
                            },
                            onContinue = { viewModel.continueReply(row.message.id) },
                            onSelectVersion = viewModel::selectVersion,
                            onOpenApiKeySettings = onOpenApiKeySettings,
                            onOpenTopUp = onOpenTopUp,
                            onCopyToast = { viewModel.showToast(L10n.t("copied", locale)) },
                        )
                    }
                }

                is ChatListRow.Compaction -> {
                    CompactionDividerCard(
                        span = row.span,
                        locale = locale,
                        expanded = expandedCompactions[row.span.id] == true,
                        allowRestore = !isCharacterSession,
                        onToggleExpanded = {
                            expandedCompactions[row.span.id] = !(expandedCompactions[row.span.id] == true)
                        },
                        onSaveSummary = { text ->
                            viewModel.updateCompactionSummary(row.sessionId, row.span.id, text)
                        },
                        onRestore = {
                            viewModel.disableCompactionSpan(row.sessionId, row.span.id)
                        },
                    )
                }

                is ChatListRow.CharacterBubble -> {
                    val bubbleBlinkProvider: (() -> Float)? = if (blinkingRowKey == row.key) {
                        { blinkAlpha.value }
                    } else null
                    val showActions = activeCharacterActionBubbleKey == row.key
                    CharacterBubbleRow(
                        row = row,
                        character = activeCharacter,
                        settings = settings,
                        locale = locale,
                        isGenerating = isGenerating,
                        speakingMessageId = speakingMessageId,
                        showActions = showActions,
                        blinkAlphaProvider = bubbleBlinkProvider,
                        onTapAvatar = {
                            activeCharacter?.let(onOpenCharacterCard)
                        },
                        onTapBubble = {
                            focusManager.clearFocus(force = true)
                            keyboard?.hide()
                            if (activeCharacterActionBubbleKey != null) {
                                activeCharacterActionBubbleKey = null
                            }
                        },
                        onLongPressBubble = {
                            if (hapticEnabled) {
                                haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            }
                            activeCharacterActionBubbleKey = if (showActions) null else row.key
                        },
                        onCopyBubble = {
                            activeCharacterActionBubbleKey = null
                            viewModel.showToast(L10n.t("copied", locale))
                        },
                        onToggleSpeak = {
                            activeCharacterActionBubbleKey = null
                            val speakText = row.presentation.copyAnswer.ifBlank { row.message.fullTextContent }
                            viewModel.speechService.toggleSpeak(row.message.id, speakText, viewModel.uiState.value.settings) {
                                viewModel.showToast(it)
                            }
                        },
                        onOpenBilling = { estimate ->
                            activeCharacterActionBubbleKey = null
                            onOpenBilling(estimate)
                        },
                        onOpenSources = onOpenSources,
                        onRegenerate = {
                            activeCharacterActionBubbleKey = null
                            if (row.isLastMessage && !isGenerating) {
                                viewModel.regenerateReply(row.message.id)
                            }
                        },
                    )
                }

                is ChatListRow.CharacterTyping -> {
                    CharacterTypingBubbleRow(
                        character = activeCharacter,
                        showAvatar = row.showAvatar,
                        topPadding = row.topPadding,
                        searchStatusLabel = row.searchStatusLabel,
                        onTapAvatar = { activeCharacter?.let(onOpenCharacterCard) },
                    )
                }
            }
        }
    }

    // Viscous rubber-band pull-up at bottom to start a new chat ("继续上滑创建新对话" -> "松手创建新对话")
    // Strict anti-accidental-trigger tuning:
    // 1. Gesture MUST begin while already resting at true bottom (!canScrollForward && !isScrollInProgress);
    // 2. Any >6dp real content scroll immediately latches the gesture as normal reading;
    // 3. 28dp silent deadzone + progressive heavy viscous damping (168dp effective charge ~ 250dp finger drag) + 180ms min hold.
    val maxVisualPullPx = with(density) { 56.dp.toPx() }
    val deadzoneRawPx = with(density) { 28.dp.toPx() }
    val pillRevealExtraPx = with(density) { 6.dp.toPx() }
    val triggerEffectivePullPx = with(density) { 168.dp.toPx() }
    val scrollLatchSlopPx = with(density) { 6.dp.toPx() }
    val subPixelBottomTolerancePx = with(density) { 4.dp.toPx() }
    val rawPullUpAnim = remember(activeSessionId) { Animatable(0f) }
    var pullUpReady by remember(activeSessionId) { mutableStateOf(false) }
    val canPullUpNewChatState = rememberUpdatedState(canPullUpNewChat)
    val isDrawerOpenProviderState = rememberUpdatedState(isDrawerOpenProvider)
    val hapticEnabledState = rememberUpdatedState(hapticEnabled)
    val onPullUpNewChatState = rememberUpdatedState(onPullUpNewChat)
    val pullState = remember(activeSessionId) {
        object {
            var startedRestingAtBottom = false
            var pullChargeStartMs = 0L
            var holdArmJob: kotlinx.coroutines.Job? = null
            var innerScrolledDistancePx = 0f
            var innerScrolledThisGesture = false
            var pullingUpActive = false
            var handledRelease = false
            var consumedPullFlingThisGesture = false
        }
    }

    fun isStrictlyRestingAtBottom(): Boolean {
        if (listState.isScrollInProgress || liveHiddenAfterState.value > 0) return false
        if (!listState.canScrollForward) return true
        val info = listState.layoutInfo
        val total = info.totalItemsCount
        if (total == 0) return true
        val lastVisible = info.visibleItemsInfo.lastOrNull() ?: return false
        val visibleContentEnd = info.viewportEndOffset - info.afterContentPadding
        return lastVisible.index >= total - 1 &&
            (lastVisible.offset + lastVisible.size) <= visibleContentEnd + subPixelBottomTolerancePx
    }

    LaunchedEffect(canPullUpNewChat, isPushingUpOut) {
        if (!canPullUpNewChat && !isPushingUpOut && rawPullUpAnim.value > 0f) {
            pullState.holdArmJob?.cancel()
            pullState.holdArmJob = null
            pullState.pullingUpActive = false
            pullUpReady = false
            rawPullUpAnim.animateTo(
                targetValue = 0f,
                animationSpec = spring(dampingRatio = 0.78f, stiffness = 460f),
            )
        }
    }

    fun effectivePullOffset(rawPx: Float): Float =
        (rawPx - deadzoneRawPx).coerceAtLeast(0f)

    fun rubberBandPullOffset(rawPx: Float): Float {
        val eff = effectivePullOffset(rawPx)
        if (eff <= 0f) return 0f
        val coeff = 0.30f
        return (eff * coeff * maxVisualPullPx) / (eff * coeff + maxVisualPullPx)
    }

    fun settlePullUp(allowTrigger: Boolean) {
        if (pullState.handledRelease) return
        pullState.holdArmJob?.cancel()
        pullState.holdArmJob = null
        val curRaw = rawPullUpAnim.value
        if (curRaw <= 0.5f && !pullState.pullingUpActive) return
        pullState.handledRelease = true
        pullState.consumedPullFlingThisGesture = true
        val heldLongEnough = pullState.pullChargeStartMs > 0L &&
            (System.currentTimeMillis() - pullState.pullChargeStartMs) >= 180L
        val shouldCreate = allowTrigger &&
            (pullUpReady || heldLongEnough) &&
            heldLongEnough &&
            canPullUpNewChatState.value &&
            !isDrawerOpenProviderState.value() &&
            effectivePullOffset(curRaw) >= triggerEffectivePullPx
        pullState.pullingUpActive = false
        pullUpReady = false
        pullState.pullChargeStartMs = 0L
        if (shouldCreate) {
            if (hapticEnabledState.value) {
                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            }
            // Hand off the exact current visual pull offset so the push-up animation continues upward with zero snap-back!
            onPullUpNewChatState.value(rubberBandPullOffset(curRaw))
        } else {
            scope.launch {
                rawPullUpAnim.animateTo(
                    targetValue = 0f,
                    animationSpec = spring(
                        dampingRatio = 0.76f,
                        stiffness = 440f,
                    ),
                )
            }
        }
    }

    val pullUpNewChatNestedScroll = remember(activeSessionId, deadzoneRawPx, triggerEffectivePullPx, scrollLatchSlopPx) {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (source != NestedScrollSource.UserInput) return Offset.Zero
                val cur = rawPullUpAnim.value
                // Retract viscous pull smoothly when user drags back down
                if (cur > 0f && available.y > 0f) {
                    val next = (cur - available.y).coerceAtLeast(0f)
                    val consumedY = cur - next
                    scope.launch(start = CoroutineStart.UNDISPATCHED) {
                        rawPullUpAnim.snapTo(next)
                    }
                    if (effectivePullOffset(next) < triggerEffectivePullPx) {
                        pullState.holdArmJob?.cancel()
                        pullState.holdArmJob = null
                        pullUpReady = false
                    }
                    if (next <= deadzoneRawPx) {
                        pullState.pullChargeStartMs = 0L
                    }
                    if (next <= 0.5f) {
                        pullState.pullingUpActive = false
                    }
                    return Offset(0f, consumedY)
                }
                return Offset.Zero
            }

            override fun onPostScroll(
                consumed: Offset,
                available: Offset,
                source: NestedScrollSource,
            ): Offset {
                if (abs(consumed.y) > 0.5f) {
                    pullState.innerScrolledDistancePx += abs(consumed.y)
                    if (pullState.innerScrolledDistancePx > scrollLatchSlopPx) {
                        pullState.innerScrolledThisGesture = true
                    }
                }
                if (source != NestedScrollSource.UserInput) return Offset.Zero
                // Pulling further at the top boundary when earlier messages remain -> expand immediately!
                if (available.y > 0f && liveHiddenBeforeState.value > 0 && listState.firstVisibleItemIndex <= 1 && !windowState.isProgrammaticJumping) {
                    requestExpandEarlierHistory(fromUserClick = false)
                    return Offset.Zero
                }
                // Pulling further at the bottom boundary of a mid-history window -> expand later messages!
                if (available.y < 0f && liveHiddenAfterState.value > 0 && !windowState.isProgrammaticJumping) {
                    requestExpandLaterHistory()
                    return Offset.Zero
                }
                if (pullState.startedRestingAtBottom &&
                    canPullUpNewChatState.value &&
                    !isDrawerOpenProviderState.value() &&
                    !pullState.innerScrolledThisGesture &&
                    available.y < 0f
                ) {
                    pullState.pullingUpActive = true
                    val cur = rawPullUpAnim.value
                    val rawDelta = -available.y
                    val next = if (cur < deadzoneRawPx) {
                        val toDeadzone = (deadzoneRawPx - cur).coerceAtMost(rawDelta)
                        val remAfterDeadzone = (rawDelta - toDeadzone).coerceAtLeast(0f)
                        cur + toDeadzone + remAfterDeadzone * 0.85f
                    } else {
                        val effRatio = (effectivePullOffset(cur) / triggerEffectivePullPx).coerceIn(0f, 1.4f)
                        val progressiveGain = 1f / (1f + effRatio * 0.72f)
                        cur + rawDelta * progressiveGain
                    }.coerceAtMost(deadzoneRawPx + triggerEffectivePullPx * 2.2f)

                    if (next > deadzoneRawPx && pullState.pullChargeStartMs == 0L) {
                        pullState.pullChargeStartMs = System.currentTimeMillis()
                    }
                    scope.launch(start = CoroutineStart.UNDISPATCHED) {
                        rawPullUpAnim.snapTo(next)
                    }
                    val elapsedChargeMs = if (pullState.pullChargeStartMs > 0L) {
                        System.currentTimeMillis() - pullState.pullChargeStartMs
                    } else 0L
                    val reachedDistance = effectivePullOffset(next) >= triggerEffectivePullPx
                    val readyNow = reachedDistance && elapsedChargeMs >= 180L
                    if (readyNow && !pullUpReady) {
                        pullState.holdArmJob?.cancel()
                        pullState.holdArmJob = null
                        pullUpReady = true
                        if (hapticEnabledState.value) {
                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        }
                    } else if (reachedDistance && !pullUpReady && pullState.holdArmJob?.isActive != true) {
                        val remainingMs = (180L - elapsedChargeMs).coerceAtLeast(16L)
                        pullState.holdArmJob = scope.launch {
                            kotlinx.coroutines.delay(remainingMs)
                            if (pullState.pullingUpActive &&
                                !pullState.handledRelease &&
                                !pullUpReady &&
                                canPullUpNewChatState.value &&
                                !isDrawerOpenProviderState.value() &&
                                effectivePullOffset(rawPullUpAnim.value) >= triggerEffectivePullPx
                            ) {
                                pullUpReady = true
                                if (hapticEnabledState.value) {
                                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                }
                            }
                        }
                    } else if (!reachedDistance) {
                        pullState.holdArmJob?.cancel()
                        pullState.holdArmJob = null
                        if (pullUpReady) pullUpReady = false
                    }
                    return Offset(0f, available.y)
                }
                return Offset.Zero
            }

            override suspend fun onPreFling(available: Velocity): Velocity {
                if (pullState.pullingUpActive || rawPullUpAnim.value > 0.5f || pullState.consumedPullFlingThisGesture) {
                    settlePullUp(allowTrigger = true)
                    return available
                }
                return Velocity.Zero
            }

            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                if (pullState.pullingUpActive || rawPullUpAnim.value > 0.5f || pullState.consumedPullFlingThisGesture) {
                    settlePullUp(allowTrigger = true)
                    return available
                }
                return Velocity.Zero
            }
        }
    }

    val showPullUpPill by remember(activeSessionId, deadzoneRawPx, pillRevealExtraPx) {
        derivedStateOf { rawPullUpAnim.value > deadzoneRawPx + pillRevealExtraPx }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .pointerInput(activeSessionId) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    pullState.holdArmJob?.cancel()
                    pullState.holdArmJob = null
                    pullState.startedRestingAtBottom = isStrictlyRestingAtBottom()
                    pullState.pullChargeStartMs = 0L
                    pullState.innerScrolledDistancePx = 0f
                    pullState.innerScrolledThisGesture = false
                    pullState.pullingUpActive = false
                    pullUpReady = false
                    pullState.handledRelease = false
                    pullState.consumedPullFlingThisGesture = false
                    try {
                        var anyDown = true
                        while (anyDown) {
                            val ev = awaitPointerEvent(PointerEventPass.Initial)
                            anyDown = ev.changes.any { it.pressed }
                        }
                        if (!pullState.handledRelease && (pullState.pullingUpActive || rawPullUpAnim.value > 0.5f)) {
                            settlePullUp(allowTrigger = true)
                        }
                    } catch (cancelEx: kotlinx.coroutines.CancellationException) {
                        if (!pullState.handledRelease && (pullState.pullingUpActive || rawPullUpAnim.value > 0.5f)) {
                            settlePullUp(allowTrigger = false)
                        }
                        throw cancelEx
                    }
                }
            },
    ) {
        LazyColumn(
            state = listState,
            userScrollEnabled = !isPushingUpOut,
            modifier = Modifier
                .fillMaxSize()
                .nestedScroll(pullUpNewChatNestedScroll)
                .graphicsLayer {
                    if (isPushingUpOut) {
                        val p = pushUpProgressProvider()
                        val h = contentAreaHeightPx.toFloat().coerceAtLeast(1200f)
                        translationY = -pushUpStartOffsetPx - (h * 0.90f) * p
                        alpha = 1f - ((p - 0.12f) / 0.68f).coerceIn(0f, 1f)
                        val s = 1f - 0.025f * p
                        scaleX = s
                        scaleY = s
                    } else {
                        val visual = rubberBandPullOffset(rawPullUpAnim.value)
                        translationY = -visual
                    }
                },
            contentPadding = PaddingValues(
                top = topContentPadding,
                bottom = bottomContentPadding,
                start = 20.dp,
                end = 20.dp,
            ),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            if (hiddenBeforeCount > 0) {
                item(key = "__load_earlier__", contentType = "load_earlier") {
                    Box(
                        modifier = Modifier
                            .widthIn(max = 748.dp)
                            .fillMaxWidth()
                            .padding(bottom = 12.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette)
                                .clickable { requestExpandEarlierHistory(fromUserClick = true) }
                                .padding(horizontal = 14.dp, vertical = 7.dp),
                        ) {
                            Text(
                                text = if (locale == AppLocale.EN_US) {
                                    "Load earlier messages ($hiddenBeforeCount more)"
                                } else {
                                    "上滑或点击加载更早记录（还有 $hiddenBeforeCount 条）"
                                },
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelSecondary,
                            )
                        }
                    }
                }
            }
            items(
                items = staticRows,
                key = { it.key },
                contentType = { it.contentType },
            ) { row ->
                renderRow(row)
            }
            if (hiddenAfterCount > 0) {
                val remainingWithLive = hiddenAfterCount + if (liveId != null) 1 else 0
                item(key = "__load_later__", contentType = "load_later") {
                    Box(
                        modifier = Modifier
                            .widthIn(max = 748.dp)
                            .fillMaxWidth()
                            .padding(top = 12.dp, bottom = 6.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette)
                                .clickable { requestExpandLaterHistory() }
                                .padding(horizontal = 14.dp, vertical = 7.dp),
                        ) {
                            Text(
                                text = if (locale == AppLocale.EN_US) {
                                    "Load later messages ($remainingWithLive more)"
                                } else {
                                    "下滑或点击加载后续记录（还有 $remainingWithLive 条）"
                                },
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelSecondary,
                            )
                        }
                    }
                }
            }
            if (liveId != null && hiddenAfterCount == 0) {
                if (isCharacterSession) {
                    // Character 1v1 Messenger Streaming: popped bubbles + LINE-style bouncing `...` typing bubble!
                    items(
                        items = liveStreamState.characterBubbleRows,
                        key = { it.key },
                        contentType = { it.contentType },
                    ) { row ->
                        renderRow(row)
                    }
                    item(key = "live_char_typing_$liveId", contentType = "char_typing") {
                        val typingRow = liveStreamState.characterTypingRow
                        if (typingRow != null) {
                            renderRow(typingRow)
                        }
                    }
                    item(key = "live_ftr_$liveId", contentType = "asst_ftr") {
                        val ftr = liveStreamState.footerRow
                        if (ftr != null) renderRow(ftr)
                    }
                } else {
                    // Isolated live header slot: only recomposes while thinking/tool/character-call steps update
                    item(key = "live_hdr_$liveId", contentType = "asst_hdr") {
                        val hdr = liveStreamState.headerRow
                        val liveCalls = studioState.invocationsByMessageId[liveId].orEmpty()
                        if (hdr != null) {
                            renderRow(hdr)
                        } else if (liveCalls.isNotEmpty()) {
                            Column(
                                modifier = Modifier
                                    .widthIn(max = 748.dp)
                                    .fillMaxWidth()
                                    .padding(top = if (windowedStaticMessages.isEmpty()) 0.dp else 18.dp),
                            ) {
                                CharacterInvocationTimelineList(
                                    records = liveCalls,
                                    extractingCharacterId = studioState.extractingMemoryCharacterId,
                                    onExtractMemoryFromRecord = { rec ->
                                        viewModel.extractCharacterMemoriesFromActiveSession(
                                            rec.characterId,
                                            "【情境】${rec.promptToCharacter}\n【${rec.characterName}回应】${rec.characterReply}",
                                        )
                                    },
                                )
                            }
                        }
                    }
                    // Completed paragraphs of the streaming chapter: only appends once per finished paragraph!
                    items(
                        items = liveStreamState.stableBlockRows,
                        key = { it.key },
                        contentType = { it.contentType },
                    ) { row ->
                        renderRow(row)
                    }
                    // Isolated active tail slot: 120fps character pacing recomposes ONLY this tiny leaf!
                    item(key = "live_tail_$liveId", contentType = "live_tail") {
                        val tails = liveStreamState.tailBlockRows
                        if (tails.isNotEmpty()) {
                            Column(modifier = Modifier.widthIn(max = 748.dp).fillMaxWidth()) {
                                for (row in tails) {
                                    renderRow(row)
                                }
                            }
                        }
                    }
                    item(key = "live_ftr_$liveId", contentType = "asst_ftr") {
                        val ftr = liveStreamState.footerRow
                        if (ftr != null) renderRow(ftr)
                    }
                }
            }
            // Bottom sentinel anchor so scrollToItem always aligns the exact bottom of the last message above the composer
            item(key = "__bottom_anchor__", contentType = "bottom_anchor") {
                Spacer(modifier = Modifier.height(1.dp))
            }
        }

        if (showPullUpPill) {
            PullUpNewChatPill(
                rawPullProvider = { effectivePullOffset(rawPullUpAnim.value) },
                triggerThresholdPx = triggerEffectivePullPx,
                isReadyProvider = { pullUpReady },
                visualPullProvider = { rubberBandPullOffset(rawPullUpAnim.value) },
                pushUpProgressProvider = { if (isPushingUpOut) pushUpProgressProvider() else 0f },
                locale = locale,
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = (bottomContentPadding - 6.dp).coerceAtLeast(16.dp)),
            )
        }
    }

    pendingHistoricalRegenerate?.let { (targetMessageId, followingRounds) ->
        val isEn = locale == AppLocale.EN_US
        AlertDialog(
            onDismissRequest = { pendingHistoricalRegenerate = null },
            title = {
                Text(if (isEn) "Regenerate earlier reply?" else "重新生成该历史回复？")
            },
            text = {
                Text(
                    if (isEn) {
                        "There are $followingRounds later turn(s) below this reply. Regenerating creates a new branch and temporarily hides later turns (nothing is lost — tap \"< 1/2 >\" below the message anytime to switch back)."
                    } else {
                        "该条回复下方还有 $followingRounds 轮后续对话。重新生成将创建新分支并暂时折叠后续内容（原剧情不会丢失，随时可点击消息下方的「< 1/2 >」切回原分支）。"
                    }
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingHistoricalRegenerate = null
                        viewModel.regenerateReply(targetMessageId)
                    },
                ) {
                    Text(if (isEn) "Regenerate" else "继续重新生成")
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingHistoricalRegenerate = null }) {
                    Text(L10n.t("cancel", locale))
                }
            },
        )
    }
}

/**
 * Counts how many subsequent conversation rounds lie after [messageId] on the active visible timeline.
 * Returns 0 when [messageId] is the newest message (so normal 1-tap regeneration stays frictionless).
 */
internal fun countFollowingRoundsAfter(messages: List<ChatMessage>, messageId: String): Int {
    val idx = messages.indexOfFirst { it.id == messageId }
    if (idx < 0 || idx >= messages.lastIndex) return 0
    var userTurns = 0
    for (i in (idx + 1) until messages.size) {
        if (messages[i].role == "user") userTurns += 1
    }
    return userTurns.coerceAtLeast(1)
}

@Composable
private fun PullUpNewChatPill(
    rawPullProvider: () -> Float,
    triggerThresholdPx: Float,
    isReadyProvider: () -> Boolean,
    visualPullProvider: () -> Float,
    pushUpProgressProvider: () -> Float,
    locale: AppLocale,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val raw = rawPullProvider()
    val progress = (raw / triggerThresholdPx).coerceIn(0f, 1f)
    val isReady = isReadyProvider()
    val readyScale by animateFloatAsState(
        targetValue = if (isReady) 1.04f else 0.94f + 0.06f * progress,
        animationSpec = spring(dampingRatio = 0.65f, stiffness = 560f),
        label = "pullNewChatScale",
    )
    val accentColor by animateColorAsState(
        targetValue = if (isReady) palette.brandText else palette.labelSecondary,
        animationSpec = tween(140),
        label = "pullNewChatColor",
    )
    val borderColor by animateColorAsState(
        targetValue = if (isReady) palette.brand.copy(alpha = 0.55f) else palette.glassBorder,
        animationSpec = tween(140),
        label = "pullNewChatBorder",
    )
    val bgColor by animateColorAsState(
        targetValue = if (isReady) palette.toggleActiveFill else palette.glassFill,
        animationSpec = tween(140),
        label = "pullNewChatBg",
    )

    Row(
        modifier = modifier
            .graphicsLayer {
                val pushP = pushUpProgressProvider()
                val baseAlpha = (progress * 1.45f).coerceIn(0f, 1f)
                val pushFade = if (pushP > 0f) (1f - pushP * 2.4f).coerceIn(0f, 1f) else 1f
                alpha = baseAlpha * pushFade
                scaleX = readyScale
                scaleY = readyScale
                translationY = (1f - progress) * 16.dp.toPx() -
                    visualPullProvider() * 0.22f -
                    pushP * 220.dp.toPx()
            }
            .shadow(
                elevation = 6.dp,
                shape = CircleShape,
                ambientColor = palette.glassShadow,
                spotColor = palette.glassShadow,
            )
            .clip(CircleShape)
            .background(bgColor, CircleShape)
            .border(0.85.dp, borderColor, CircleShape)
            .padding(horizontal = 14.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        Box(
            modifier = Modifier.size(16.dp),
            contentAlignment = Alignment.Center,
        ) {
            if (isReady) {
                NuwaNewChatBubbleIcon(
                    tint = accentColor,
                    modifier = Modifier.size(15.dp),
                )
            } else {
                Canvas(modifier = Modifier.size(15.dp)) {
                    val strokeW = 1.8.dp.toPx()
                    drawCircle(
                        color = palette.controlBorder,
                        style = Stroke(width = strokeW),
                    )
                    drawArc(
                        color = palette.brand,
                        startAngle = -90f,
                        sweepAngle = 360f * progress,
                        useCenter = false,
                        style = Stroke(width = strokeW, cap = StrokeCap.Round),
                    )
                }
            }
        }
        AnimatedContent(
            targetState = isReady,
            transitionSpec = {
                (fadeIn(tween(130)) + scaleIn(initialScale = 0.92f, animationSpec = tween(130))) togetherWith
                    (fadeOut(tween(90)) + scaleOut(targetScale = 0.92f, animationSpec = tween(90)))
            },
            label = "pullNewChatText",
        ) { ready ->
            Text(
                text = when {
                    ready && locale == AppLocale.EN_US -> "Release to start new chat"
                    ready -> "松手创建新对话"
                    locale == AppLocale.EN_US -> "Pull up for new chat"
                    else -> "继续上滑创建新对话"
                },
                fontSize = 13.sp,
                fontWeight = if (ready) FontWeight.SemiBold else FontWeight.Medium,
                color = accentColor,
                maxLines = 1,
                softWrap = false,
            )
        }
    }
}

// MARK: - Authentic Nuwa Floating Header Bar (Left Circle | Plain Title | Right Glass Capsule)

@Composable
private fun NuwaFloatingHeader(
    isWide: Boolean,
    isCharacterSession: Boolean = false,
    isCharacterTyping: Boolean = false,
    hasMessages: Boolean,
    sessionTitle: String,
    titlePushOutProgressProvider: () -> Float = { 0f },
    autoCompactEnabled: Boolean,
    locale: AppLocale,
    timeline: ActiveTimeline?,
    compactProgress: CompactionProgress?,
    ttsMuted: Boolean,
    isSpeaking: Boolean,
    onOpenDrawer: () -> Unit,
    onDoubleTapTitle: () -> Unit,
    onOpenContextSheet: () -> Unit,
    onToggleTtsMute: () -> Unit,
    onNewChat: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val stats = timeline?.contextStats
    // Character sessions keep context compaction fixed ON with no user toggle/ring shown
    val showContextRing = !classicUi && !isCharacterSession && (
        (stats != null && (stats.totalRounds >= 1 || stats.activeCompactions.isNotEmpty())) ||
            compactProgress != null || autoCompactEnabled
        )

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (classicUi) 58.dp else 0.dp)
            .padding(horizontal = 16.dp)
            .padding(top = if (classicUi) 10.dp else 8.dp, bottom = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        // Left: 42dp Circle Drawer Button
        Box(
            modifier = Modifier
                .size(42.dp)
                .semantics { contentDescription = "打开边栏" }
                .nuwaGlassSurface(palette, CircleShape)
                .nuwaTactileClickable(pressedScale = 0.90f, onClick = onOpenDrawer),
            contentAlignment = Alignment.Center,
        ) {
            if (classicUi) {
                Icon(
                    imageVector = ClassicWebViewIcons.NativeMenu20,
                    contentDescription = "打开边栏",
                    tint = palette.labelPrimary,
                    modifier = Modifier.size(20.dp),
                )
            } else {
                Column(
                    horizontalAlignment = Alignment.Start,
                    verticalArrangement = Arrangement.spacedBy(5.5.dp),
                ) {
                    Box(modifier = Modifier.width(16.dp).height(1.8.dp).clip(CircleShape).background(palette.labelPrimary))
                    Box(modifier = Modifier.width(10.dp).height(1.8.dp).clip(CircleShape).background(palette.labelPrimary))
                }
            }
        }

        // Center: Session Title (Classic v0.1.39 centers 14sp Medium; Modern left-aligns 17sp SemiBold)
        if (hasMessages) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .graphicsLayer {
                        val p = titlePushOutProgressProvider()
                        if (p > 0f) {
                            translationY = -20.dp.toPx() * p
                            alpha = (1f - p * 2.2f).coerceIn(0f, 1f)
                        }
                    }
                    .pointerInput(Unit) {
                        detectTapGestures(onDoubleTap = { onDoubleTapTitle() })
                    },
                horizontalAlignment = if (classicUi) Alignment.CenterHorizontally else Alignment.Start,
            ) {
                Text(
                    text = sessionTitle.ifBlank { L10n.t("untitledChat", locale) },
                    fontSize = if (classicUi) 14.sp else 17.sp,
                    lineHeight = if (classicUi) 20.sp else 22.sp,
                    fontWeight = if (classicUi) FontWeight.Medium else FontWeight.SemiBold,
                    fontFamily = if (classicUi) NuwaSystemThemeFonts.medium else NuwaSystemThemeFonts.semiBold,
                    color = palette.labelPrimary,
                    textAlign = if (classicUi) TextAlign.Center else TextAlign.Start,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                AnimatedVisibility(
                    visible = isCharacterSession && isCharacterTyping,
                    enter = fadeIn(tween(180)),
                    exit = fadeOut(tween(160)),
                ) {
                    Text(
                        text = if (locale == AppLocale.EN_US) "Typing..." else "对方正在输入...",
                        fontSize = 11.5.sp,
                        lineHeight = 14.sp,
                        fontWeight = FontWeight.Normal,
                        color = palette.labelTertiary,
                        maxLines = 1,
                    )
                }
            }
        } else {
            Spacer(modifier = Modifier.weight(1f))
        }

        // Right: Unified 42dp Capsule (Classic v0.1.39 uses 38x34dp buttons + exact 20dp SVG icons)
        val capsuleBtnWidth = if (classicUi) 38.dp else 34.dp
        Row(
            modifier = Modifier
                .height(42.dp)
                .nuwaGlassSurface(palette, CircleShape)
                .padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            AnimatedVisibility(
                visible = showContextRing,
                enter = fadeIn(tween(180)) + expandHorizontally(expandFrom = Alignment.End, animationSpec = tween(220)),
                exit = fadeOut(tween(160)) + shrinkHorizontally(shrinkTowards = Alignment.End, animationSpec = tween(220)),
            ) {
                Box(
                    modifier = Modifier
                        .size(width = capsuleBtnWidth, height = 34.dp)
                        .clip(CircleShape)
                        .nuwaTactileClickable(pressedScale = 0.88f, onClick = onOpenContextSheet),
                    contentAlignment = Alignment.Center,
                ) {
                    ContextStatusRing(
                        pressure = stats?.pressure ?: 0.0,
                        compacting = compactProgress != null,
                    )
                }
            }
            Box(
                modifier = Modifier
                    .size(width = capsuleBtnWidth, height = 34.dp)
                    .clip(CircleShape)
                    .nuwaTactileClickable(pressedScale = 0.88f, onClick = onToggleTtsMute),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = if (classicUi) {
                        if (isSpeaking || !ttsMuted) ClassicWebViewIcons.SpeakerOutline20 else ClassicWebViewIcons.SpeakerMutedOutline20
                    } else {
                        if (isSpeaking || !ttsMuted) Icons.AutoMirrored.Rounded.VolumeUp else Icons.AutoMirrored.Rounded.VolumeOff
                    },
                    contentDescription = "朗读开关",
                    tint = if (isSpeaking) palette.brandText else palette.labelPrimary,
                    modifier = Modifier.size(if (classicUi) 20.dp else 18.dp),
                )
            }
            if (!isCharacterSession) {
                Box(
                    modifier = Modifier
                        .size(width = capsuleBtnWidth, height = 34.dp)
                        .clip(CircleShape)
                        .nuwaTactileClickable(pressedScale = 0.88f, onClick = onNewChat),
                    contentAlignment = Alignment.Center,
                ) {
                    if (classicUi) {
                        Icon(
                            imageVector = ClassicWebViewIcons.NewChatBubble20,
                            contentDescription = L10n.t("newChat", locale),
                            tint = palette.labelPrimary,
                            modifier = Modifier.size(20.dp),
                        )
                    } else {
                        NuwaNewChatBubbleIcon(
                            tint = palette.labelPrimary,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun NuwaNewChatBubbleIcon(
    tint: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier) {
        val stroke = 1.65.dp.toPx()
        val w = size.width
        val h = size.height
        val cx = w * 0.50f
        val cy = h * 0.48f
        val r = minOf(w, h) * 0.44f

        // Outlined circular speech bubble with crisp bottom-left tail matching DeepSeek / iOS plus.bubble
        val path = Path().apply {
            val rect = androidx.compose.ui.geometry.Rect(cx - r, cy - r, cx + r, cy + r)
            // Arc from bottom-left tail gap (148 deg) clockwise around to tail base (116 deg)
            arcTo(rect, startAngleDegrees = 148f, sweepAngleDegrees = 326f, forceMoveTo = true)
            lineTo(cx - r * 0.84f, cy + r * 0.95f)
            close()
        }
        drawPath(
            path = path,
            color = tint,
            style = Stroke(width = stroke, cap = StrokeCap.Round, join = StrokeJoin.Round),
        )

        val arm = r * 0.40f
        drawLine(
            color = tint,
            start = Offset(cx - arm, cy),
            end = Offset(cx + arm, cy),
            strokeWidth = stroke,
            cap = StrokeCap.Round,
        )
        drawLine(
            color = tint,
            start = Offset(cx, cy - arm),
            end = Offset(cx, cy + arm),
            strokeWidth = stroke,
            cap = StrokeCap.Round,
        )
    }
}

// MARK: - Authentic Nuwa Welcome Screen (46dp Rounded Logo + Greeting)

@Composable
private fun AuthenticWelcomeView(
    locale: AppLocale,
    topClearance: Dp,
    bottomClearance: Dp,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val logoSize = if (classicUi) 52.dp else 46.dp
    val logoRadius = if (classicUi) 14.dp else 12.dp
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(top = topClearance, bottom = bottomClearance)
            .padding(horizontal = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(if (classicUi) 16.dp else 14.dp, Alignment.CenterVertically),
    ) {
        NuwaBrandLogoImage(
            contentDescription = "Nuwa",
            modifier = Modifier
                .size(logoSize)
                .shadow(
                    elevation = if (classicUi) 6.dp else 8.dp,
                    shape = RoundedCornerShape(logoRadius),
                    ambientColor = Color.Black.copy(alpha = if (classicUi) 0.12f else 0.08f),
                )
                .clip(RoundedCornerShape(logoRadius)),
        )
        AdaptiveNuwaText(
            text = if (classicUi) {
                if (locale == AppLocale.EN_US) "Hello, let's start chatting" else "你好，让我们开始聊天吧"
            } else {
                L10n.t("welcome", locale)
            },
            baseTextSizeSp = if (classicUi) 20f else 19f,
            color = palette.labelPrimary,
            bold = true,
        )
    }
}

@Composable
private fun CenterStatusMessage(
    title: String,
    subtitle: String,
    actionLabel: String?,
    onAction: (() -> Unit)?,
) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(32.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterVertically),
    ) {
        Icon(Icons.Rounded.WarningAmber, contentDescription = null, tint = palette.labelSecondary, modifier = Modifier.size(36.dp))
        Text(title, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
        Text(subtitle, fontSize = 14.sp, color = palette.labelSecondary, textAlign = TextAlign.Center)
        if (actionLabel != null && onAction != null) {
            Box(
                modifier = Modifier
                    .padding(top = 6.dp)
                    .nuwaPillSurface(palette, selected = true)
                    .clickable(onClick = onAction)
                    .padding(horizontal = 20.dp, vertical = 9.dp),
            ) {
                Text(actionLabel, fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
            }
        }
    }
}

// MARK: - User Message Row (Uneven 22/22/22/6dp Bubble + Inline Editor + Attachments + Branch Switcher)

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun UserMessageRow(
    message: ChatMessage,
    versionInfo: MessageVersionInfo?,
    locale: AppLocale,
    isEditing: Boolean,
    isGenerating: Boolean,
    allowEdit: Boolean = true,
    isCharacterMessengerMode: Boolean = false,
    attachmentStore: AttachmentStore,
    blinkAlphaProvider: (() -> Float)? = null,
    onStartEdit: () -> Unit,
    onCancelEdit: () -> Unit,
    onSubmitEdit: (String) -> Unit,
    onSelectVersion: (String) -> Unit,
    onPreviewImage: (FileAttachment) -> Unit,
    onCopyToast: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val context = LocalContext.current
    val hasMixedNonImageFiles = remember(message.files) { message.files.any { !it.isImage } }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .then(if (classicUi) Modifier.padding(bottom = 10.dp) else Modifier),
        horizontalAlignment = Alignment.End,
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        if (message.files.isNotEmpty()) {
            if (message.files.size > 4) {
                LazyRow(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
                    contentPadding = PaddingValues(start = 32.dp),
                ) {
                    items(
                        items = message.files,
                        key = { it.id },
                    ) { file ->
                        MessageAttachmentPreview(
                            file = file,
                            attachmentStore = attachmentStore,
                            hasMixedNonImage = hasMixedNonImageFiles,
                            onPreviewImage = { onPreviewImage(file) },
                        )
                    }
                }
            } else {
                Row(
                    modifier = Modifier.horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    for (file in message.files) {
                        MessageAttachmentPreview(
                            file = file,
                            attachmentStore = attachmentStore,
                            hasMixedNonImage = hasMixedNonImageFiles,
                            onPreviewImage = { onPreviewImage(file) },
                        )
                    }
                }
            }
        }

        if (isEditing) {
            InlineUserMessageEditor(
                initialText = message.content,
                hasFiles = message.files.isNotEmpty(),
                locale = locale,
                isGenerating = isGenerating,
                onCancel = onCancelEdit,
                onSubmit = onSubmitEdit,
            )
        } else {
            if (message.content.isNotBlank()) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.End,
                ) {
                    Spacer(modifier = Modifier.width(if (classicUi) 68.dp else 64.dp))
                    val bubbleFocusManager = LocalFocusManager.current
                    val bubbleKeyboard = LocalSoftwareKeyboardController.current
                    val bubbleShape = when {
                        isCharacterMessengerMode -> RoundedCornerShape(
                            topStart = 18.dp,
                            topEnd = 6.dp,
                            bottomStart = 18.dp,
                            bottomEnd = 18.dp,
                        )
                        classicUi -> RoundedCornerShape(22.dp)
                        else -> RoundedCornerShape(topStart = 22.dp, topEnd = 22.dp, bottomStart = 22.dp, bottomEnd = 6.dp)
                    }
                    val userBubbleBg = if (isCharacterMessengerMode && palette.isDark) {
                        palette.toggleActiveFill
                    } else {
                        palette.bubbleFill
                    }
                    val userHaptics = LocalHapticFeedback.current
                    Box(
                        modifier = Modifier
                            .clip(bubbleShape)
                            .background(userBubbleBg)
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
                                onClick = {
                                    bubbleFocusManager.clearFocus(force = true)
                                    bubbleKeyboard?.hide()
                                },
                                onLongClick = if (isCharacterMessengerMode) {
                                    {
                                        userHaptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                        copyToClipboard(context, message.content)
                                        onCopyToast()
                                    }
                                } else null,
                            )
                            .padding(
                                horizontal = if (isCharacterMessengerMode) 14.dp else 16.dp,
                                vertical = if (isCharacterMessengerMode) 9.5.dp else 10.dp,
                            ),
                    ) {
                        AdaptiveNuwaText(
                            text = message.content,
                            baseTextSizeSp = 16f,
                            color = palette.labelPrimary,
                            selectable = false,
                        )
                    }
                }
            }

            if (!isCharacterMessengerMode) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(if (classicUi) 10.dp else 6.dp),
                ) {
                    if (!classicUi && versionInfo != null && versionInfo.count > 1) {
                        BranchSwitcherPill(versionInfo = versionInfo, onSelect = onSelectVersion)
                    }
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable {
                                copyToClipboard(context, message.content)
                                onCopyToast()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = if (classicUi) ClassicWebViewIcons.CopyOutline16 else Icons.Rounded.ContentCopy,
                            contentDescription = "复制",
                            tint = if (classicUi) palette.labelSecondary else palette.labelTertiary,
                            modifier = Modifier.size(if (classicUi) 16.dp else 14.dp),
                        )
                    }
                    if (allowEdit && !isGenerating) {
                        Box(
                            modifier = Modifier
                                .size(28.dp)
                                .clip(CircleShape)
                                .clickable(onClick = onStartEdit),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = if (classicUi) ClassicWebViewIcons.EditOutline16 else Icons.Rounded.Edit,
                                contentDescription = "编辑",
                                tint = if (classicUi) palette.labelSecondary else palette.labelTertiary,
                                modifier = Modifier.size(if (classicUi) 16.dp else 15.dp),
                            )
                        }
                    }
                    if (classicUi && versionInfo != null && versionInfo.count > 1) {
                        BranchSwitcherPill(versionInfo = versionInfo, onSelect = onSelectVersion)
                    }
                }
            }
        }
    }
}

@Composable
private fun MessageAttachmentPreview(
    file: FileAttachment,
    attachmentStore: AttachmentStore,
    hasMixedNonImage: Boolean = false,
    onPreviewImage: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val thumbSize = if (classicUi) (if (hasMixedNonImage) 64.dp else 120.dp) else 72.dp
    val thumbRadius = if (classicUi) 16.dp else 14.dp
    var bmp by remember(file.localFileName) {
        mutableStateOf(if (file.isImage) attachmentStore.peekThumbnail(file, if (classicUi && !hasMixedNonImage) 320 else 200) else null)
    }
    LaunchedEffect(file.localFileName) {
        if (file.isImage && bmp == null) {
            bmp = attachmentStore.loadThumbnail(file, if (classicUi && !hasMixedNonImage) 320 else 200)
        }
    }

    if (file.isImage && bmp != null) {
        Image(
            bitmap = bmp!!.asImageBitmap(),
            contentDescription = file.name,
            contentScale = ContentScale.Crop,
            modifier = Modifier
                .size(thumbSize)
                .clip(RoundedCornerShape(thumbRadius))
                .then(if (classicUi) Modifier.border(1.dp, palette.controlBorder, RoundedCornerShape(thumbRadius)) else Modifier)
                .clickable(onClick = onPreviewImage),
        )
    } else if (file.isImage && !file.localFileName.isNullOrBlank()) {
        // Fixed-size placeholder prevents horizontal layout jitter while decoding thumbnails in 400+ image chats
        Box(
            modifier = Modifier
                .size(thumbSize)
                .clip(RoundedCornerShape(thumbRadius))
                .background(palette.bubbleFill)
                .then(if (classicUi) Modifier.border(1.dp, palette.controlBorder, RoundedCornerShape(thumbRadius)) else Modifier)
                .clickable(onClick = onPreviewImage),
        )
    } else {
        Row(
            modifier = Modifier
                .clip(RoundedCornerShape(if (classicUi) 16.dp else 12.dp))
                .background(palette.bubbleFill)
                .then(if (classicUi) Modifier.border(1.dp, palette.controlBorder, RoundedCornerShape(16.dp)) else Modifier)
                .padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Icon(
                imageVector = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.Description,
                contentDescription = null,
                tint = palette.brandText,
                modifier = Modifier.size(16.dp),
            )
            Column {
                Text(file.name, fontSize = 12.sp, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = 160.dp))
                Text(AttachmentStore.formatFileSize(file.size), fontSize = 10.sp, color = palette.labelTertiary)
            }
        }
    }
}

@Composable
private fun InlineUserMessageEditor(
    initialText: String,
    hasFiles: Boolean,
    locale: AppLocale,
    isGenerating: Boolean,
    onCancel: () -> Unit,
    onSubmit: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    var draft by remember(initialText) { mutableStateOf(initialText) }
    val canSave = !isGenerating && (draft.trim().isNotEmpty() || hasFiles)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(if (classicUi) 22.dp else 20.dp))
            .background(if (classicUi) palette.bgBase else palette.drawerCardFill)
            .border(
                width = if (classicUi) 1.dp else 0.75.dp,
                color = if (classicUi) palette.brand else palette.controlBorder,
                shape = RoundedCornerShape(if (classicUi) 22.dp else 20.dp),
            )
            .padding(if (classicUi) 14.dp else 12.dp),
        horizontalAlignment = Alignment.End,
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        BasicTextField(
            value = draft,
            onValueChange = { draft = it },
            maxLines = 8,
            textStyle = TextStyle(
                color = palette.labelPrimary,
                fontSize = 16.sp,
                lineHeight = if (classicUi) 24.sp else 23.sp,
                fontFamily = NuwaSystemThemeFonts.regular,
            ),
            cursorBrush = SolidColor(palette.brand),
            modifier = Modifier
                .fillMaxWidth()
                .then(
                    if (classicUi) {
                        Modifier.padding(horizontal = 2.dp, vertical = 2.dp)
                    } else {
                        Modifier
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.sheetBg)
                            .padding(12.dp)
                    }
                ),
            decorationBox = { inner ->
                if (draft.isEmpty()) Text("修改提问内容", fontSize = 16.sp, color = palette.labelTertiary)
                inner()
            },
        )
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Box(
                modifier = Modifier
                    .heightIn(min = if (classicUi) 32.dp else 0.dp)
                    .then(
                        if (classicUi) {
                            Modifier
                                .clip(CircleShape)
                                .border(1.dp, palette.controlBorder, CircleShape)
                        } else {
                            Modifier.nuwaPillSurface(palette)
                        }
                    )
                    .clickable(onClick = onCancel)
                    .padding(horizontal = 14.dp, vertical = if (classicUi) 6.dp else 7.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = L10n.t("cancel", locale),
                    fontSize = if (classicUi) 14.sp else 13.sp,
                    fontWeight = FontWeight.Medium,
                    color = if (classicUi) palette.labelPrimary else palette.labelSecondary,
                )
            }
            Box(
                modifier = Modifier
                    .heightIn(min = if (classicUi) 32.dp else 0.dp)
                    .clip(CircleShape)
                    .background(if (canSave) palette.brand else palette.brand.copy(alpha = 0.4f))
                    .clickable(enabled = canSave) { onSubmit(draft) }
                    .padding(horizontal = 16.dp, vertical = if (classicUi) 6.dp else 7.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = if (locale == AppLocale.EN_US) "Send" else "发送",
                    fontSize = if (classicUi) 14.sp else 13.sp,
                    fontWeight = FontWeight.Medium,
                    color = Color.White,
                )
            }
        }
    }
}

// MARK: - Assistant Footer Row (Citations, Error Banner, Sources, Disclaimer, Actions)

@Composable
private fun AssistantFooterRow(
    message: ChatMessage,
    presentation: ReplyPresentation,
    isLast: Boolean,
    versionInfo: MessageVersionInfo?,
    allowBranching: Boolean = true,
    settings: AppSettings,
    locale: AppLocale,
    isGenerating: Boolean,
    speakingMessageId: String?,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onOpenUrl: (String) -> Unit,
    onToggleSpeak: () -> Unit,
    onOpenBilling: (ReplyBillingEstimate) -> Unit,
    onRegenerate: () -> Unit,
    onContinue: () -> Unit,
    onSelectVersion: (String) -> Unit,
    onOpenApiKeySettings: () -> Unit,
    onOpenTopUp: () -> Unit,
    onCopyToast: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val billingEstimate = remember(
        message.usage,
        message.model,
        message.billingSource,
        message.createdAt,
        message.thinkingEnabled,
        settings.authMode,
        settings.apiProtocol,
        settings.apiBaseUrl,
        settings.apiModel,
        settings.dshToken,
        settings.rcRefreshToken,
        settings.rcAccessToken,
        settings.rcUser?.id,
    ) {
        ReplyBilling.estimateForMessage(message, settings)
    }

    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        if (presentation.results.isEmpty() && presentation.citations.isNotEmpty()) {
            CitationChipsStrip(
                citations = presentation.citations.take(8),
                onOpenUrl = onOpenUrl,
            )
        }

        val classicUi = LocalNuwaClassicUi.current
        if (!message.errorMessage.isNullOrBlank()) {
            val err = message.errorMessage
            if (classicUi) {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(top = 2.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Row(verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Icon(
                            imageVector = ClassicWebViewIcons.WarningOutline14,
                            contentDescription = null,
                            tint = palette.error,
                            modifier = Modifier.padding(top = 4.dp).size(14.dp),
                        )
                        Text(err, fontSize = 14.sp, color = palette.error, lineHeight = 22.sp)
                    }
                    Row(
                        modifier = Modifier.padding(start = 20.dp),
                        horizontalArrangement = Arrangement.spacedBy(14.dp),
                    ) {
                        if (err.contains("401") || err.contains("API Key", ignoreCase = true)) {
                            Text(
                                text = "更换 API Key",
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.brandText,
                                modifier = Modifier.clickable(onClick = onOpenApiKeySettings),
                            )
                        }
                        if (err.contains("402") || err.contains("余额不足")) {
                            Text(
                                text = "前往充值",
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.brandText,
                                modifier = Modifier.clickable(onClick = onOpenTopUp),
                            )
                        }
                        if (!isGenerating) {
                            if (isLast && message.canContinueReply) {
                                Text(
                                    text = L10n.t("continueGen", locale),
                                    fontSize = 14.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.brandText,
                                    modifier = Modifier.clickable(onClick = onContinue),
                                )
                            }
                            if (allowBranching || isLast) {
                                Text(
                                    text = "重试",
                                    fontSize = 14.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.brandText,
                                    modifier = Modifier.clickable(onClick = onRegenerate),
                                )
                            }
                        }
                    }
                }
            } else {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .background(palette.error.copy(alpha = 0.08f))
                        .padding(10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Row(verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Icon(Icons.Rounded.WarningAmber, contentDescription = null, tint = palette.error, modifier = Modifier.size(16.dp))
                        Text(err, fontSize = 13.sp, color = palette.error, lineHeight = 19.sp)
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                        if (err.contains("401") || err.contains("API Key", ignoreCase = true)) {
                            Text(
                                text = "更换 API Key",
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.brandText,
                                modifier = Modifier.clickable(onClick = onOpenApiKeySettings),
                            )
                        }
                        if (err.contains("402") || err.contains("余额不足")) {
                            Text(
                                text = "前往充值",
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.brandText,
                                modifier = Modifier.clickable(onClick = onOpenTopUp),
                            )
                        }
                        if (!isGenerating) {
                            if (isLast && message.canContinueReply) {
                                Text(
                                    text = L10n.t("continueGen", locale),
                                    fontSize = 12.5.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.brandText,
                                    modifier = Modifier.clickable(onClick = onContinue),
                                )
                            }
                            if (allowBranching || isLast) {
                                Text(
                                    text = "重试",
                                    fontSize = 12.5.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.brandText,
                                    modifier = Modifier.clickable(onClick = onRegenerate),
                                )
                            }
                        }
                    }
                }
            }
        }

        if (!message.isStreaming) {
            if (!presentation.refused && presentation.results.isNotEmpty()) {
                Box(modifier = if (classicUi) Modifier.padding(top = 6.dp) else Modifier) {
                    SearchSourcesSummaryButton(
                        results = presentation.results,
                        locale = locale,
                        onClick = { onOpenSources(presentation.results) },
                    )
                }
            }

            if (presentation.answer.isNotEmpty() && !classicUi) {
                Text(
                    text = L10n.t("aiDisclaimer", locale),
                    fontSize = 12.sp,
                    fontStyle = FontStyle.Italic,
                    color = palette.labelTertiary,
                )
            }

            if (classicUi) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .offset(x = (-6).dp)
                        .padding(top = 2.dp, bottom = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (versionInfo != null && versionInfo.count > 1) {
                        BranchSwitcherPill(versionInfo = versionInfo, onSelect = onSelectVersion)
                    }
                    if (presentation.answer.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .size(28.dp)
                                .clip(CircleShape)
                                .clickable {
                                    copyToClipboard(context, presentation.copyAnswer.ifBlank { presentation.answer })
                                    onCopyToast()
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = ClassicWebViewIcons.CopyOutline16,
                                contentDescription = "复制",
                                tint = palette.labelSecondary,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                        if (!presentation.refused) {
                            val isSpeakingThis = speakingMessageId == message.id
                            Box(
                                modifier = Modifier
                                    .size(28.dp)
                                    .clip(CircleShape)
                                    .clickable(onClick = onToggleSpeak),
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    imageVector = if (isSpeakingThis) ClassicWebViewIcons.StopFill16 else ClassicWebViewIcons.PlayMediaOutline16,
                                    contentDescription = "朗读",
                                    tint = if (isSpeakingThis) palette.brandText else palette.labelSecondary,
                                    modifier = Modifier.size(if (isSpeakingThis) 14.dp else 16.dp),
                                )
                            }
                        }
                    }
                    if (billingEstimate != null) {
                        Box(
                            modifier = Modifier
                                .size(28.dp)
                                .clip(CircleShape)
                                .clickable { onOpenBilling(billingEstimate) },
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = ClassicWebViewIcons.CoinsOutline16,
                                contentDescription = "预估消耗",
                                tint = palette.labelSecondary,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                    if (allowBranching && !presentation.refused && !isGenerating) {
                        Box(
                            modifier = Modifier
                                .size(28.dp)
                                .clip(CircleShape)
                                .clickable(onClick = onRegenerate),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = ClassicWebViewIcons.RefreshOutline16,
                                contentDescription = "重新生成",
                                tint = palette.labelSecondary,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                    Spacer(modifier = Modifier.weight(1f))
                    if (isLast && message.canContinueReply && !isGenerating) {
                        Box(
                            modifier = Modifier
                                .heightIn(min = 32.dp)
                                .clip(CircleShape)
                                .background(palette.bgBase, CircleShape)
                                .border(1.dp, palette.controlBorder, CircleShape)
                                .clickable(onClick = onContinue)
                                .padding(horizontal = 14.dp, vertical = 6.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = L10n.t("continueGen", locale),
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Normal,
                                color = palette.labelPrimary,
                            )
                        }
                    }
                }
            } else {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    if (presentation.answer.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .size(30.dp)
                                .clip(CircleShape)
                                .clickable {
                                    copyToClipboard(context, presentation.copyAnswer.ifBlank { presentation.answer })
                                    onCopyToast()
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(Icons.Rounded.ContentCopy, contentDescription = "复制", tint = palette.labelTertiary, modifier = Modifier.size(16.dp))
                        }
                        if (!presentation.refused) {
                            val isSpeakingThis = speakingMessageId == message.id
                            Box(
                                modifier = Modifier
                                    .size(30.dp)
                                    .clip(CircleShape)
                                    .clickable(onClick = onToggleSpeak),
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    imageVector = if (isSpeakingThis) Icons.Rounded.StopCircle else Icons.AutoMirrored.Rounded.VolumeUp,
                                    contentDescription = "朗读",
                                    tint = if (isSpeakingThis) palette.brandText else palette.labelTertiary,
                                    modifier = Modifier.size(17.dp),
                                )
                            }
                        }
                    }

                    if (billingEstimate != null) {
                        Box(
                            modifier = Modifier
                                .size(30.dp)
                                .clip(CircleShape)
                                .clickable { onOpenBilling(billingEstimate) },
                            contentAlignment = Alignment.Center,
                        ) {
                            CoinsOutlineIcon(
                                tint = palette.labelTertiary,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }

                    if (versionInfo != null && versionInfo.count > 1) {
                        BranchSwitcherPill(versionInfo = versionInfo, onSelect = onSelectVersion)
                    }

                    if (isLast && message.canContinueReply && !isGenerating) {
                        Box(
                            modifier = Modifier
                                .heightIn(min = 28.dp)
                                .nuwaPillSurface(palette, selected = true)
                                .clickable(onClick = onContinue)
                                .padding(horizontal = 10.dp, vertical = 4.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(L10n.t("continueGen", locale), fontSize = 12.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                        }
                    }

                    Spacer(modifier = Modifier.weight(1f))

                    if (allowBranching && !presentation.refused && !isGenerating) {
                        Box(
                            modifier = Modifier
                                .size(30.dp)
                                .clip(CircleShape)
                                .clickable(onClick = onRegenerate),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(Icons.Rounded.Refresh, contentDescription = "重新生成", tint = palette.labelTertiary, modifier = Modifier.size(17.dp))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Character 1v1 Messenger Bubbles (LINE / WeChat Multi-Bubble + Typing Indicator)

private val CHARACTER_BUBBLE_MD_REGEX = Regex("""(\*\*|__|`|~~|\[.+]\(.+\)|^\s*(#{1,6}\s|[-*+]\s|\d+\.\s|>\s|\|))""", RegexOption.MULTILINE)

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun CharacterBubbleRow(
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
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .clickable {
                            copyToClipboard(context, row.text)
                            onCopyBubble()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(Icons.Rounded.ContentCopy, contentDescription = "复制气泡", tint = palette.labelSecondary, modifier = Modifier.size(15.dp))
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
 * LINE / iMessage-style animated `...` typing bubble shown while the character is thinking silently
 * or composing the next message segment. Driven purely via `graphicsLayer` at 120fps.
 */
@Composable
private fun CharacterTypingBubbleRow(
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
