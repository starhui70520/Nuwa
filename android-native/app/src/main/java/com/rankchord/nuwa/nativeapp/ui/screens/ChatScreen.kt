package com.rankchord.nuwa.nativeapp.ui.screens

import android.graphics.Bitmap
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.EaseInOut
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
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
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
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
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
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
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.SelectAll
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
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.NuwaVisualTier
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.ui.components.AdaptiveNuwaText
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactilePress
import com.rankchord.nuwa.nativeapp.ui.components.BranchSwitcherPill
import com.rankchord.nuwa.nativeapp.ui.components.ChatComposer
import com.rankchord.nuwa.nativeapp.ui.components.HoldToTalkAuroraOverlay
import com.rankchord.nuwa.nativeapp.ui.components.CitationChipsStrip
import com.rankchord.nuwa.nativeapp.ui.components.CompactionDividerCard
import com.rankchord.nuwa.nativeapp.ui.components.ContextStatusRing
import com.rankchord.nuwa.nativeapp.ui.components.ImageLightboxDialog
import com.rankchord.nuwa.nativeapp.ui.components.MessageTextSelectSheet
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.RecalledMemoryPill
import com.rankchord.nuwa.nativeapp.ui.components.RenderNuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.ReplyProcessView
import com.rankchord.nuwa.nativeapp.ui.components.SearchSourcesSheet
import com.rankchord.nuwa.nativeapp.ui.components.SearchSourcesSummaryButton
import com.rankchord.nuwa.nativeapp.ui.components.SessionDrawer
import com.rankchord.nuwa.nativeapp.ui.components.copyToClipboard
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocksCached
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaEdgeFade
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaSystemThemeFonts
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.viewmodel.ActiveTimeline
import com.rankchord.nuwa.nativeapp.viewmodel.ChatUiState
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.min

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
    ) : ChatListRow() {
        override val key: String get() = "ah_${message.id}"
        override val contentType: String get() = "asst_hdr"
    }

    @Immutable
    data class AssistantBlock(
        val messageId: String,
        val blockIndex: Int,
        val block: NuwaMdBlock,
        val topPadding: Dp,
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
}

private fun buildFlatChatRows(
    messages: List<ChatMessage>,
    timeline: ActiveTimeline?,
    activeSessionId: String?,
    compactProgress: CompactionProgress?,
): List<ChatListRow> {
    if (messages.isEmpty()) return emptyList()
    val rows = ArrayList<ChatListRow>(messages.size * 3)
    messages.forEachIndexed { idx, msg ->
        val isLast = idx == messages.lastIndex
        val msgTopPad = if (idx == 0) 0.dp else 18.dp
        val versionInfo = timeline?.versions?.get(msg.id)

        if (msg.role == "user") {
            rows.add(ChatListRow.User(msg, versionInfo, msgTopPad))
        } else {
            val pres = ReplyPresentation.build(msg)
            val compactingBefore = isLast && msg.isStreaming && compactProgress != null
            val showHeader = msg.recalledMemory != null ||
                pres.hasDisclosure ||
                pres.steps.isNotEmpty() ||
                (pres.answer.isEmpty() && (compactingBefore || msg.isStreaming))

            if (showHeader) {
                rows.add(
                    ChatListRow.AssistantHeader(
                        message = msg,
                        presentation = pres,
                        isLast = isLast,
                        compactingBeforeReply = compactingBefore,
                        compactProgress = compactProgress,
                        topPadding = msgTopPad,
                    )
                )
            }

            val blocks = if (pres.answer.isNotEmpty()) parseMarkdownBlocksCached(pres.answer) else emptyList()
            blocks.forEachIndexed { bIdx, block ->
                val pad = when {
                    bIdx == 0 && !showHeader -> msgTopPad
                    bIdx == 0 -> 10.dp
                    else -> 8.dp
                }
                rows.add(
                    ChatListRow.AssistantBlock(
                        messageId = msg.id,
                        blockIndex = bIdx,
                        block = block,
                        topPadding = pad,
                    )
                )
            }

            val showFooter = pres.citations.isNotEmpty() ||
                !msg.errorMessage.isNullOrBlank() ||
                !msg.isStreaming
            if (showFooter) {
                rows.add(
                    ChatListRow.AssistantFooter(
                        message = msg,
                        presentation = pres,
                        isLast = isLast,
                        versionInfo = versionInfo,
                        topPadding = if (blocks.isNotEmpty() || showHeader) 10.dp else msgTopPad,
                    )
                )
            }
        }

        val compactionSpan = timeline?.compactionAfterMessage?.get(msg.id)
        if (compactionSpan != null && activeSessionId != null) {
            rows.add(ChatListRow.Compaction(activeSessionId, compactionSpan))
        }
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
    onShareSessionDirectly: (ChatSession) -> Unit,
    onPickCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
    onStartVoiceWithPermission: () -> Unit,
    onStartHoldVoiceWithPermission: () -> Boolean = { false },
) {
    val state by viewModel.uiState.collectAsState()
    val speechState by viewModel.speechState.collectAsState()
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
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
    var previewBitmap by remember { mutableStateOf<Bitmap?>(null) }
    var renameTarget by remember { mutableStateOf<ChatSession?>(null) }
    var textToSelect by remember { mutableStateOf<String?>(null) }

    // Interactive Nuwa drawer reveal progress (0f = closed, 1f = open).
    // IMPORTANT: Never read `drawerProgress.value` directly in ChatScreen's composition body!
    val visualTier = com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier.current
    val haptics = androidx.compose.ui.platform.LocalHapticFeedback.current
    val drawerProgress = remember { Animatable(0f) }
    val drawerVisible by remember { derivedStateOf { drawerProgress.value > 0.002f } }
    var keepDrawerMounted by remember { mutableStateOf(false) }
    var wideSidebarOpen by remember { mutableStateOf(true) }
    var drawerAnimJob by remember { mutableStateOf<Job?>(null) }

    LaunchedEffect(drawerVisible) {
        if (drawerVisible) {
            keepDrawerMounted = true
        } else {
            kotlinx.coroutines.delay(380L)
            if (drawerProgress.value <= 0.002f) {
                keepDrawerMounted = false
            }
        }
    }

    fun animateDrawer(target: Float, initialVelocity: Float = 0f) {
        val wasOpen = drawerProgress.value > 0.5f
        val willOpen = target > 0.5f
        if (willOpen) {
            keepDrawerMounted = true
            focusManager.clearFocus(force = true)
            keyboard?.hide()
            isAttachmentPanelOpen = false
            isInlineCameraOpen = false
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
                    stiffness = Spring.StiffnessMedium,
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

        BackHandler(enabled = !isWide && drawerVisible) {
            closeDrawer()
        }

        val renderDrawer: @Composable () -> Unit = {
            SessionDrawer(
                sessions = state.sessions,
                activeSessionId = state.activeSessionId,
                searchQuery = state.searchQuery,
                searchMatchedIds = state.searchMatchedIds,
                isSearching = state.isSearching,
                settings = state.settings,
                onSearchChange = viewModel::updateSearchQuery,
                onNewChat = {
                    viewModel.newChat()
                    if (!isWide) closeDrawer()
                },
                onSelectSession = { id ->
                    editingMessageId = null
                    viewModel.selectSession(id)
                    if (!isWide) closeDrawer()
                },
                onTogglePin = viewModel::togglePin,
                onBatchSetPinned = viewModel::setSessionsPinned,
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
                    onShareSessionDirectly(s)
                },
                onDeleteSession = viewModel::deleteSession,
                onBatchDelete = viewModel::deleteSessions,
                onOpenSettings = {
                    if (!isWide) closeDrawer()
                    onOpenSettings(SettingsPage.ROOT)
                },
                onOpenBalance = {
                    if (!isWide) closeDrawer()
                    if (state.settings.isUsingRankAIFree) {
                        onOpenSettings(SettingsPage.BALANCE)
                    } else {
                        onOpenUrl(NuwaDefaults.DEEPSEEK_TOP_UP_URL)
                    }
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
                    speechState = speechState,
                    isWide = true,
                    drawerVisible = false,
                    drawerProgress = drawerProgress,
                    drawerWidthPx = drawerWidthPx,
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
                    onOpenSources = { searchSourcesToShow = it },
                    onPreviewBitmap = { previewBitmap = it },
                    onSelectText = { textToSelect = it },
                    onOpenUrl = onOpenUrl,
                    onPickCamera = onPickCamera,
                    onPickGallery = onPickGallery,
                    onPickFiles = onPickFiles,
                    onStartVoiceWithPermission = onStartVoiceWithPermission,
                    onStartHoldVoiceWithPermission = onStartHoldVoiceWithPermission,
                    modifier = Modifier.weight(1f),
                )
            }
        } else {
            val swipeEnabled = editingMessageId == null && previewBitmap == null && textToSelect == null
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
                        val flingThresholdPxPerSec = 320f * this.density
                        val velocityTracker = VelocityTracker()
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            velocityTracker.resetTracking()
                            velocityTracker.addPosition(down.uptimeMillis, down.position)

                            val pointerId = down.id
                            var locked = false
                            var totalDx = 0f
                            var totalDy = 0f
                            var currentProgress = drawerProgress.value

                            while (true) {
                                val event = awaitPointerEvent(PointerEventPass.Main)
                                val change = event.changes.firstOrNull { it.id == pointerId }
                                if (change == null || !change.pressed) {
                                    if (locked) {
                                        change?.consume()
                                        val vx = velocityTracker.calculateVelocity().x
                                        val vNorm = (vx / drawerWidthPx).coerceIn(-15f, 15f)
                                        val shouldOpen = when {
                                            vx > flingThresholdPxPerSec -> true
                                            vx < -flingThresholdPxPerSec -> false
                                            else -> currentProgress > 0.40f
                                        }
                                        if (shouldOpen) openDrawer(vNorm) else closeDrawer(vNorm)
                                    }
                                    break
                                }

                                val delta = change.positionChange()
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
                                    if (absX >= touchSlop && absX > absY * 1.25f) {
                                        currentProgress = drawerProgress.value
                                        val canEngage = (currentProgress > 0.01f) || (totalDx > 0f)
                                        if (!canEngage) break
                                        locked = true
                                        drawerAnimJob?.cancel()
                                        keyboard?.hide()
                                        isAttachmentPanelOpen = false
                                        isInlineCameraOpen = false
                                        currentProgress = (currentProgress + totalDx / drawerWidthPx).coerceIn(0f, 1f)
                                        val snapVal = currentProgress
                                        scope.launch(start = CoroutineStart.UNDISPATCHED) { drawerProgress.snapTo(snapVal) }
                                        change.consume()
                                        velocityTracker.addPosition(change.uptimeMillis, change.position)
                                    }
                                } else {
                                    if (delta.x != 0f) {
                                        currentProgress = (currentProgress + delta.x / drawerWidthPx).coerceIn(0f, 1f)
                                        val snapVal = currentProgress
                                        scope.launch(start = CoroutineStart.UNDISPATCHED) { drawerProgress.snapTo(snapVal) }
                                    }
                                    change.consume()
                                    velocityTracker.addPosition(change.uptimeMillis, change.position)
                                }
                            }
                        }
                    },
            ) {
                // Keep drawer mounted for 380ms after closing so quick re-swipes never rebuild the drawer mid-gesture
                if (drawerVisible || keepDrawerMounted) {
                    Box(
                        modifier = Modifier
                            .fillMaxHeight()
                            .graphicsLayer {
                                val p = drawerProgress.value
                                translationX = (p - 1f) * effectiveParallaxPx
                                alpha = if (isSmooth) 1f else (0.35f + 0.65f * p)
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
                    speechState = speechState,
                    isWide = false,
                    drawerVisible = drawerVisible,
                    drawerProgress = drawerProgress,
                    drawerWidthPx = drawerWidthPx,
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
                    onOpenSources = { searchSourcesToShow = it },
                    onPreviewBitmap = { previewBitmap = it },
                    onSelectText = { textToSelect = it },
                    onOpenUrl = onOpenUrl,
                    onPickCamera = onPickCamera,
                    onPickGallery = onPickGallery,
                    onPickFiles = onPickFiles,
                    onStartVoiceWithPermission = onStartVoiceWithPermission,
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
            onDismiss = { searchSourcesToShow = null },
            onOpenUrl = onOpenUrl,
        )
    }

    previewBitmap?.let { bmp ->
        ImageLightboxDialog(bitmap = bmp, onDismiss = { previewBitmap = null })
    }

    textToSelect?.let { sel ->
        MessageTextSelectSheet(
            text = sel,
            onDismiss = { textToSelect = null },
            onCopyAll = {
                copyToClipboard(context, sel)
                viewModel.showToast(L10n.t("copied", locale))
            },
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
}

@Composable
private fun ChatMainSurface(
    viewModel: ChatViewModel,
    state: ChatUiState,
    speechState: com.rankchord.nuwa.nativeapp.service.SpeechUiState,
    isWide: Boolean,
    drawerVisible: Boolean,
    drawerProgress: Animatable<Float, *>,
    drawerWidthPx: Float,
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
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onPreviewBitmap: (Bitmap?) -> Unit,
    onSelectText: (String) -> Unit,
    onOpenUrl: (String) -> Unit,
    onPickCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
    onStartVoiceWithPermission: () -> Unit,
    onStartHoldVoiceWithPermission: () -> Boolean,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    val density = LocalDensity.current
    val locale = state.settings.locale
    val isAttachmentPanelOpenState = rememberUpdatedState(isAttachmentPanelOpen)
    val isInlineCameraOpenState = rememberUpdatedState(isInlineCameraOpen)
    val listState = rememberLazyListState()
    val timeline = state.activeTimeline
    val hasMessages = !timeline?.messages.isNullOrEmpty()
    val compactProgress = state.activeSessionId?.let { state.compactingProgress[it] }

    // Live measured heights (header includes statusBar + import banner; composer includes IME/navBar + card + attachment drawer)
    var headerTotalHeightPx by remember { mutableIntStateOf(with(density) { 96.dp.roundToPx() }) }
    var composerTotalHeightPx by remember { mutableIntStateOf(with(density) { 148.dp.roundToPx() }) }
    val headerTotalHeightDp = with(density) { headerTotalHeightPx.toDp() }
    val composerTotalHeightDp = with(density) { composerTotalHeightPx.toDp() }

    val isAtBottom by remember {
        derivedStateOf {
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
        // Content Area — child-first tap-on-blank detection dismisses composer focus/IME without interfering with 120fps scroll, child buttons, or drawer swipe.
        Box(
            modifier = Modifier
                .fillMaxSize()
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
                                    focusManager.clearFocus(force = true)
                                    keyboard?.hide()
                                    if (isAttachmentPanelOpenState.value) {
                                        onSetAttachmentPanelOpen(false)
                                    }
                                    if (isInlineCameraOpenState.value) {
                                        onSetInlineCameraOpen(false)
                                    }
                                }
                                return@awaitEachGesture
                            }
                        }
                    }
                },
        ) {
        when {
            state.historyLoadFailed -> {
                CenterStatusMessage(
                    title = "无法读取对话记录",
                    subtitle = "数据未被修改，请重新打开 Nuwa 后重试。",
                    actionLabel = null,
                    onAction = null,
                )
            }
            state.activeSessionLoading -> {
                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(color = palette.brand, strokeWidth = 2.5.dp)
                }
            }
            state.activeSessionLoadFailed -> {
                CenterStatusMessage(
                    title = "无法打开此对话",
                    subtitle = "请点击重试加载本地历史记录。",
                    actionLabel = "重试",
                    onAction = viewModel::retryLoadActiveSession,
                )
            }
            !hasMessages -> {
                AuthenticWelcomeView(
                    locale = locale,
                    topClearance = headerTotalHeightDp,
                    bottomClearance = composerTotalHeightDp,
                )
            }
            else -> {
                ChatTimelinePane(
                    viewModel = viewModel,
                    listState = listState,
                    timeline = timeline,
                    activeSessionId = state.activeSessionId,
                    locale = locale,
                    isGenerating = state.isGenerating,
                    speakingMessageId = speechState.speakingMessageId,
                    compactProgress = compactProgress,
                    topContentPadding = headerTotalHeightDp + 12.dp,
                    bottomContentPadding = composerTotalHeightDp + 16.dp,
                    editingMessageId = editingMessageId,
                    isAtBottom = isAtBottom,
                    onSetEditingMessageId = onSetEditingMessageId,
                    onOpenSources = onOpenSources,
                    onPreviewBitmap = onPreviewBitmap,
                    onSelectText = onSelectText,
                    onOpenUrl = onOpenUrl,
                    onOpenApiKeySettings = { onOpenSettings(SettingsPage.ACCOUNT) },
                    onOpenTopUp = {
                        if (state.settings.isUsingRankAIFree) onOpenSettings(SettingsPage.BALANCE)
                        else onOpenUrl(NuwaDefaults.DEEPSEEK_TOP_UP_URL)
                    },
                )
            }
        }
        }

        // Top & bottom progressive edge fades tracking live header and IME/composer position
        if (hasMessages) {
            val bottomInsets = WindowInsets.navigationBars.union(WindowInsets.ime)
            val composerAboveInsetsDp = with(density) {
                (composerTotalHeightPx - bottomInsets.getBottom(density)).coerceAtLeast(0).toDp()
            }
            NuwaEdgeFade(
                topToBottom = true,
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .height(headerTotalHeightDp + 16.dp),
            )
            NuwaEdgeFade(
                topToBottom = false,
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    .windowInsetsPadding(bottomInsets)
                    .height(composerAboveInsetsDp + 18.dp),
            )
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

        // Top Import Progress Banner + Floating Glass Header
        Column(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .fillMaxWidth()
                .onSizeChanged { if (it.height > 0) headerTotalHeightPx = it.height }
                .statusBarsPadding(),
        ) {
            if (state.importingHistory) {
                val ip = state.importProgress
                val bannerText = when {
                    !state.shareImportStage.isNullOrBlank() -> state.shareImportStage!!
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

            NuwaFloatingHeader(
                isWide = isWide,
                hasMessages = hasMessages,
                sessionTitle = state.activeSession?.title?.ifBlank { L10n.t("untitledChat", locale) } ?: "",
                autoCompactEnabled = state.activeSession?.autoCompact ?: state.settings.autoCompactEnabled,
                locale = locale,
                timeline = timeline,
                compactProgress = compactProgress,
                isSpeaking = speechState.speakingMessageId != null,
                onOpenDrawer = onOpenDrawer,
                onDoubleTapTitle = {
                    if (hasMessages) scope.launch { listState.animateScrollToItem(0) }
                },
                onOpenContextSheet = {
                    focusManager.clearFocus(force = true)
                    keyboard?.hide()
                    onOpenContextSheet()
                },
                onNewChat = { viewModel.newChat() },
            )
        }

        // Floating Scroll-to-Bottom Glass Circle (rides cleanly 12dp above live composer / keyboard)
        AnimatedVisibility(
            visible = hasMessages && !isAtBottom,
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
                    .nuwaTactileClickable(pressedScale = 0.88f) {
                        val lastIdx = (listState.layoutInfo.totalItemsCount - 1).coerceAtLeast(0)
                        scope.launch { listState.animateScrollToItem(lastIdx) }
                    },
                contentAlignment = Alignment.Center,
            ) {
                Icon(Icons.Rounded.ArrowDownward, contentDescription = "跳到最新消息", tint = palette.labelPrimary, modifier = Modifier.size(17.dp))
            }
        }

        // Bottom Floating Composer
        ChatComposer(
            text = state.composerText,
            attachments = state.draftAttachments,
            thinkingEnabled = state.settings.thinkingEnabled,
            searchEnabled = state.settings.searchEnabled,
            isAttachmentPanelOpen = isAttachmentPanelOpen,
            isInlineCameraOpen = isInlineCameraOpen,
            locale = locale,
            hasActiveCredential = state.settings.hasActiveCredential,
            canSend = state.canSend,
            isGenerating = state.isGenerating,
            speechState = speechState,
            hapticEnabled = state.settings.hapticFeedbackEnabled,
            attachmentStore = viewModel.attachmentStore,
            onTextChange = viewModel::updateComposerText,
            onSend = viewModel::sendCurrentDraft,
            onStop = viewModel::stopGenerating,
            onToggleThinking = viewModel::toggleThinking,
            onToggleSearch = viewModel::toggleSearch,
            onToggleAttachmentPanel = { open ->
                if (open && !state.settings.hasActiveCredential) {
                    onOpenSettings(SettingsPage.ACCOUNT)
                } else {
                    if (open) onSetInlineCameraOpen(false)
                    onSetAttachmentPanelOpen(open)
                }
            },
            onToggleInlineCamera = { open ->
                if (open && !state.settings.hasActiveCredential) {
                    onOpenSettings(SettingsPage.ACCOUNT)
                } else {
                    if (open) onSetAttachmentPanelOpen(false)
                    onSetInlineCameraOpen(open)
                }
            },
            onPickInlineCameraBytes = { bytes, name ->
                viewModel.addCameraPhotoBytes(bytes, name)
            },
            onStartVoice = onStartVoiceWithPermission,
            onStartHoldVoice = onStartHoldVoiceWithPermission,
            onHoldCancelChange = { viewModel.speechService.setHoldCanceling(it) },
            onReleaseHoldVoice = { viewModel.speechService.releaseHoldRecording() },
            onFinishVoice = { viewModel.speechService.finishRecording() },
            onCancelVoice = { viewModel.speechService.cancelRecording() },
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
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .onSizeChanged { if (it.height > 0) composerTotalHeightPx = it.height },
        )

        // Full-width bottom glowing blue aurora overlay for Hold-to-Talk ("松手发送，上滑取消" -> "识别中")
        HoldToTalkAuroraOverlay(
            speechState = speechState,
            locale = locale,
            modifier = Modifier.align(Alignment.BottomCenter),
        )

        // Floating Glass Toast Pill
        AnimatedVisibility(
            visible = state.toastMessage != null,
            enter = fadeIn() + slideInVertically { -it / 2 },
            exit = fadeOut() + slideOutVertically { -it / 2 },
            modifier = Modifier
                .align(Alignment.TopCenter)
                .statusBarsPadding()
                .padding(top = 64.dp, start = 20.dp, end = 20.dp),
        ) {
            Box(
                modifier = Modifier
                    .nuwaGlassSurface(palette, CircleShape, elevation = 10.dp)
                    .padding(horizontal = 16.dp, vertical = 9.dp),
            ) {
                Text(
                    text = state.toastMessage.orEmpty(),
                    fontSize = 14.sp,
                    fontWeight = FontWeight.Medium,
                    color = palette.labelPrimary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        // Dimmed tap-to-close overlay + crisp hairline border when drawer is open on compact screens
        if (!isWide && drawerVisible) {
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
    }
}

/**
 * Isolated streaming message list: collects `liveReply` here ONLY so token ticks
 * never recompose the Drawer, Header, or Composer.
 */
@Composable
private fun ChatTimelinePane(
    viewModel: ChatViewModel,
    listState: LazyListState,
    timeline: ActiveTimeline?,
    activeSessionId: String?,
    locale: AppLocale,
    isGenerating: Boolean,
    speakingMessageId: String?,
    compactProgress: CompactionProgress?,
    topContentPadding: Dp,
    bottomContentPadding: Dp,
    editingMessageId: String?,
    isAtBottom: Boolean,
    onSetEditingMessageId: (String?) -> Unit,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onPreviewBitmap: (Bitmap?) -> Unit,
    onSelectText: (String) -> Unit,
    onOpenUrl: (String) -> Unit,
    onOpenApiKeySettings: () -> Unit,
    onOpenTopUp: () -> Unit,
) {
    val liveReply by viewModel.liveReply.collectAsState()
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()

    val disclosureOverrides = remember { mutableStateMapOf<String, Boolean>() }
    val expandedCompactions = remember { mutableStateMapOf<String, Boolean>() }

    val messages = remember(timeline, liveReply) {
        val base = timeline?.messages.orEmpty()
        if (liveReply != null && base.isNotEmpty() && base.last().id == liveReply!!.id) {
            base.dropLast(1) + liveReply!!
        } else base
    }

    val rows = remember(messages, timeline, activeSessionId, compactProgress) {
        buildFlatChatRows(messages, timeline, activeSessionId, compactProgress)
    }

    val rowsState = rememberUpdatedState(rows)
    // Remember whether the user is anchored to the bottom independently of sudden IME/composer height growth.
    var stickyAtBottom by remember(activeSessionId) { mutableStateOf(true) }
    val stickyAtBottomState = rememberUpdatedState(stickyAtBottom)

    LaunchedEffect(listState.isScrollInProgress, isAtBottom) {
        if (listState.isScrollInProgress || isAtBottom) {
            stickyAtBottom = isAtBottom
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
                val count = rowsState.value.size
                if (delta == 0 || count == 0) return@collect
                if (stickyAtBottomState.value) {
                    // Scroll to the bottom sentinel item (index == count) so the newest message stays 16dp above composer.
                    listState.scrollToItem(count)
                } else {
                    // Keep the content sitting above the composer visible instead of getting covered by the rising IME.
                    listState.scrollBy(delta.toFloat())
                }
            }
    }

    // Jump to bottom when switching sessions or when a new message is appended
    LaunchedEffect(activeSessionId, timeline?.sessionId, messages.size) {
        if (rows.isNotEmpty()) {
            stickyAtBottom = true
            listState.scrollToItem(rows.size)
        }
    }

    // Auto-follow bottom during streaming when user is anchored to bottom
    LaunchedEffect(rows.size, liveReply?.content?.length, liveReply?.reasoning?.length) {
        if (rows.isNotEmpty() && stickyAtBottom) {
            listState.scrollToItem(rows.size)
        }
    }

    LazyColumn(
        state = listState,
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(
            top = topContentPadding,
            bottom = bottomContentPadding,
            start = 20.dp,
            end = 20.dp,
        ),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        items(
            items = rows,
            key = { it.key },
            contentType = { it.contentType },
        ) { row ->
            Box(modifier = Modifier.widthIn(max = 748.dp).fillMaxWidth()) {
                when (row) {
                    is ChatListRow.User -> {
                        Box(modifier = Modifier.fillMaxWidth().padding(top = row.topPadding)) {
                            UserMessageRow(
                                message = row.message,
                                versionInfo = row.versionInfo,
                                locale = locale,
                                isEditing = editingMessageId == row.message.id,
                                isGenerating = isGenerating,
                                attachmentStore = viewModel.attachmentStore,
                                onStartEdit = { onSetEditingMessageId(row.message.id) },
                                onCancelEdit = { onSetEditingMessageId(null) },
                                onSubmitEdit = { updated ->
                                    onSetEditingMessageId(null)
                                    viewModel.editUserMessage(row.message.id, updated)
                                },
                                onSelectVersion = viewModel::selectVersion,
                                onPreviewImage = { att ->
                                    scope.launch {
                                        onPreviewBitmap(viewModel.attachmentStore.loadDisplayImage(att))
                                    }
                                },
                                onSelectText = { onSelectText(row.message.content) },
                                onCopyToast = { viewModel.showToast(L10n.t("copied", locale)) },
                            )
                        }
                    }

                    is ChatListRow.AssistantHeader -> {
                        Column(
                            modifier = Modifier.fillMaxWidth().padding(top = row.topPadding),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            row.message.recalledMemory?.let { RecalledMemoryPill(it, locale) }

                            ReplyProcessView(
                                presentation = row.presentation,
                                locale = locale,
                                baseFontSizeSp = 16f,
                                expandedOverride = disclosureOverrides[row.message.id],
                                onToggleExpanded = { disclosureOverrides[row.message.id] = it },
                                onOpenSources = onOpenSources,
                                onOpenUrl = onOpenUrl,
                            )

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
                                    row.message.isStreaming && !row.presentation.hasDisclosure && row.presentation.steps.isEmpty() -> {
                                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                            CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp, color = palette.brand)
                                            Text(L10n.t("thinkingNow", locale), fontSize = 14.sp, color = palette.labelSecondary)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    is ChatListRow.AssistantBlock -> {
                        Box(modifier = Modifier.fillMaxWidth().padding(top = row.topPadding)) {
                            RenderNuwaMdBlock(
                                block = row.block,
                                baseTextSizeSp = 16f,
                                textColor = palette.labelPrimary,
                                selectable = false,
                            )
                        }
                    }

                    is ChatListRow.AssistantFooter -> {
                        Box(modifier = Modifier.fillMaxWidth().padding(top = row.topPadding)) {
                            AssistantFooterRow(
                                message = row.message,
                                presentation = row.presentation,
                                isLast = row.isLast,
                                versionInfo = row.versionInfo,
                                locale = locale,
                                isGenerating = isGenerating,
                                speakingMessageId = speakingMessageId,
                                onOpenSources = onOpenSources,
                                onOpenUrl = onOpenUrl,
                                onToggleSpeak = {
                                    viewModel.speechService.toggleSpeak(row.message.id, row.message.fullTextContent, viewModel.uiState.value.settings) {
                                        viewModel.showToast(it)
                                    }
                                },
                                onSelectText = { onSelectText(row.presentation.answer) },
                                onRegenerate = { viewModel.regenerateReply(row.message.id) },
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
                }
            }
        }
        // Bottom sentinel anchor so scrollToItem(rows.size) always aligns the exact bottom of the last message above the composer
        item(key = "__bottom_anchor__", contentType = "bottom_anchor") {
            Spacer(modifier = Modifier.height(1.dp))
        }
    }
}

// MARK: - Authentic Nuwa Symmetric Floating Header Bar (Left Circle | Center Glass Capsule | Right Circle)

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun NuwaFloatingHeader(
    isWide: Boolean,
    hasMessages: Boolean,
    sessionTitle: String,
    autoCompactEnabled: Boolean,
    locale: AppLocale,
    timeline: ActiveTimeline?,
    compactProgress: CompactionProgress?,
    isSpeaking: Boolean,
    onOpenDrawer: () -> Unit,
    onDoubleTapTitle: () -> Unit,
    onOpenContextSheet: () -> Unit,
    onNewChat: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val stats = timeline?.contextStats
    val compacting = compactProgress != null
    val pillLabel = if (hasMessages) {
        sessionTitle.ifBlank { L10n.t("untitledChat", locale) }
    } else {
        if (locale == AppLocale.EN_US) "Chat Settings" else "会话设置"
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp)
            .padding(top = 8.dp, bottom = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        // Left: 42dp Glass Circle Drawer Button (works on both compact & wide/tablet screens to toggle sidebar!)
        Box(
            modifier = Modifier
                .size(42.dp)
                .nuwaGlassSurface(palette, CircleShape)
                .nuwaTactileClickable(pressedScale = 0.90f, onClick = onOpenDrawer),
            contentAlignment = Alignment.Center,
        ) {
            Column(
                horizontalAlignment = Alignment.Start,
                verticalArrangement = Arrangement.spacedBy(5.5.dp),
            ) {
                Box(modifier = Modifier.width(16.dp).height(1.8.dp).clip(CircleShape).background(palette.labelPrimary))
                Box(modifier = Modifier.width(10.dp).height(1.8.dp).clip(CircleShape).background(palette.labelPrimary))
            }
        }

        // Center: Pure Floating Glass Capsule (Instant 0ms single-tap: Session Settings; Long-press: Scroll to Top)
        Box(
            modifier = Modifier.weight(1f),
            contentAlignment = Alignment.Center,
        ) {
            Row(
                modifier = Modifier
                    .height(42.dp)
                    .widthIn(min = 112.dp)
                    .nuwaTactilePress(pressedScale = 0.95f)
                    .nuwaGlassSurface(palette, CircleShape)
                    .combinedClickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = onOpenContextSheet,
                        onLongClick = if (hasMessages) onDoubleTapTitle else null,
                    )
                    .padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(7.dp, Alignment.CenterHorizontally),
            ) {
                if ((hasMessages && stats != null) || autoCompactEnabled) {
                    HeaderContextStatusDot(
                        pressure = stats?.pressure ?: 0.0,
                        autoCompactEnabled = autoCompactEnabled,
                        compacting = compacting,
                    )
                }
                if (isSpeaking) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.VolumeUp,
                        contentDescription = null,
                        tint = palette.brandText,
                        modifier = Modifier.size(14.dp),
                    )
                }
                Text(
                    text = pillLabel,
                    fontSize = 14.5.sp,
                    fontWeight = FontWeight.SemiBold,
                    fontFamily = NuwaSystemThemeFonts.semiBold,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    softWrap = false,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        // Right: Symmetric 42dp Glass Circle New Chat Button (crisp outlined speech bubble + inner plus)
        Box(
            modifier = Modifier
                .size(42.dp)
                .nuwaGlassSurface(palette, CircleShape)
                .nuwaTactileClickable(pressedScale = 0.90f, onClick = onNewChat),
            contentAlignment = Alignment.Center,
        ) {
            NuwaNewChatBubbleIcon(
                tint = palette.labelPrimary,
                modifier = Modifier.size(19.dp),
            )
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

/**
 * 6.5dp minimalist 4-color context pressure dot inside the centered top glass capsule.
 * Pulses smoothly ONLY while compacting is active (zero idle frame cost).
 */
@Composable
private fun HeaderContextStatusDot(
    pressure: Double,
    autoCompactEnabled: Boolean,
    compacting: Boolean,
) {
    val palette = LocalNuwaPalette.current
    val dotColor = when {
        pressure >= 0.90 -> Color(0xFFEF4444)
        pressure >= 0.75 -> Color(0xFFF97316)
        pressure >= 0.50 -> Color(0xFFF59E0B)
        autoCompactEnabled -> palette.brand
        else -> Color(0xFF10B981)
    }
    if (compacting) {
        val infinite = rememberInfiniteTransition(label = "headerDotPulse")
        val phase by infinite.animateFloat(
            initialValue = 0f,
            targetValue = 1f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 550, easing = EaseInOut),
                repeatMode = RepeatMode.Reverse,
            ),
            label = "headerDotPulsePhase",
        )
        Box(
            modifier = Modifier
                .size(6.5.dp)
                .graphicsLayer {
                    val s = 0.85f + 0.25f * phase
                    scaleX = s
                    scaleY = s
                    alpha = 0.35f + 0.65f * phase
                }
                .clip(CircleShape)
                .background(dotColor),
        )
    } else {
        Box(
            modifier = Modifier
                .size(6.5.dp)
                .clip(CircleShape)
                .background(dotColor),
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
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(top = topClearance, bottom = bottomClearance)
            .padding(horizontal = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.CenterVertically),
    ) {
        Image(
            painter = painterResource(R.drawable.nuwa_logo),
            contentDescription = "Nuwa",
            modifier = Modifier
                .size(46.dp)
                .shadow(8.dp, RoundedCornerShape(12.dp), ambientColor = Color.Black.copy(alpha = 0.08f))
                .clip(RoundedCornerShape(12.dp)),
        )
        AdaptiveNuwaText(
            text = L10n.t("welcome", locale),
            baseTextSizeSp = 19f,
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
    attachmentStore: AttachmentStore,
    onStartEdit: () -> Unit,
    onCancelEdit: () -> Unit,
    onSubmitEdit: (String) -> Unit,
    onSelectVersion: (String) -> Unit,
    onPreviewImage: (FileAttachment) -> Unit,
    onSelectText: () -> Unit,
    onCopyToast: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current

    Column(
        modifier = Modifier.fillMaxWidth(),
        horizontalAlignment = Alignment.End,
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        if (message.files.isNotEmpty()) {
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                for (file in message.files) {
                    MessageAttachmentPreview(
                        file = file,
                        attachmentStore = attachmentStore,
                        onPreviewImage = { onPreviewImage(file) },
                    )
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
                    Spacer(modifier = Modifier.width(64.dp))
                    val bubbleFocusManager = LocalFocusManager.current
                    val bubbleKeyboard = LocalSoftwareKeyboardController.current
                    Box(
                        modifier = Modifier
                            .clip(RoundedCornerShape(topStart = 22.dp, topEnd = 22.dp, bottomStart = 22.dp, bottomEnd = 6.dp))
                            .background(palette.bubbleFill)
                            .combinedClickable(
                                onClick = {
                                    bubbleFocusManager.clearFocus(force = true)
                                    bubbleKeyboard?.hide()
                                },
                                onLongClick = onSelectText,
                            )
                            .padding(horizontal = 16.dp, vertical = 10.dp),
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

            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (versionInfo != null && versionInfo.count > 1) {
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
                    Icon(Icons.Rounded.ContentCopy, contentDescription = "复制", tint = palette.labelTertiary, modifier = Modifier.size(14.dp))
                }
                if (!isGenerating) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable(onClick = onStartEdit),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Rounded.Edit, contentDescription = "编辑", tint = palette.labelTertiary, modifier = Modifier.size(15.dp))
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
    onPreviewImage: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    var bmp by remember(file.localFileName) { mutableStateOf<Bitmap?>(null) }
    LaunchedEffect(file.localFileName) {
        if (file.isImage) bmp = attachmentStore.loadThumbnail(file, 200)
    }

    if (file.isImage && bmp != null) {
        Image(
            bitmap = bmp!!.asImageBitmap(),
            contentDescription = file.name,
            contentScale = ContentScale.Crop,
            modifier = Modifier
                .size(72.dp)
                .clip(RoundedCornerShape(14.dp))
                .clickable(onClick = onPreviewImage),
        )
    } else {
        Row(
            modifier = Modifier
                .clip(RoundedCornerShape(12.dp))
                .background(palette.bubbleFill)
                .padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Icon(Icons.Rounded.Description, contentDescription = null, tint = palette.brandText, modifier = Modifier.size(16.dp))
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
    var draft by remember(initialText) { mutableStateOf(initialText) }
    val canSave = !isGenerating && (draft.trim().isNotEmpty() || hasFiles)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(20.dp))
            .background(palette.drawerCardFill)
            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(20.dp))
            .padding(12.dp),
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
                lineHeight = 23.sp,
                fontFamily = NuwaSystemThemeFonts.regular,
            ),
            cursorBrush = SolidColor(palette.brand),
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(16.dp))
                .background(palette.sheetBg)
                .padding(12.dp),
            decorationBox = { inner ->
                if (draft.isEmpty()) Text("修改提问内容", fontSize = 16.sp, color = palette.labelTertiary)
                inner()
            },
        )
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Box(
                modifier = Modifier
                    .nuwaPillSurface(palette)
                    .clickable(onClick = onCancel)
                    .padding(horizontal = 14.dp, vertical = 7.dp),
            ) {
                Text(L10n.t("cancel", locale), fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelSecondary)
            }
            Box(
                modifier = Modifier
                    .clip(CircleShape)
                    .background(if (canSave) palette.brand else palette.brand.copy(alpha = 0.4f))
                    .clickable(enabled = canSave) { onSubmit(draft) }
                    .padding(horizontal = 16.dp, vertical = 7.dp),
            ) {
                Text(if (locale == AppLocale.EN_US) "Send" else "发送", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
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
    locale: AppLocale,
    isGenerating: Boolean,
    speakingMessageId: String?,
    onOpenSources: (List<WebSearchResultItem>) -> Unit,
    onOpenUrl: (String) -> Unit,
    onToggleSpeak: () -> Unit,
    onSelectText: () -> Unit,
    onRegenerate: () -> Unit,
    onContinue: () -> Unit,
    onSelectVersion: (String) -> Unit,
    onOpenApiKeySettings: () -> Unit,
    onOpenTopUp: () -> Unit,
    onCopyToast: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current

    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        if (presentation.citations.isNotEmpty()) {
            CitationChipsStrip(
                citations = presentation.citations.take(8),
                onOpenUrl = onOpenUrl,
            )
        }

        if (!message.errorMessage.isNullOrBlank()) {
            val err = message.errorMessage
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

        if (!message.isStreaming) {
            if (!presentation.refused && presentation.results.isNotEmpty()) {
                SearchSourcesSummaryButton(
                    results = presentation.results,
                    locale = locale,
                    onClick = { onOpenSources(presentation.results) },
                )
            }

            if (presentation.answer.isNotEmpty()) {
                Text(
                    text = L10n.t("aiDisclaimer", locale),
                    fontSize = 12.sp,
                    fontStyle = FontStyle.Italic,
                    color = palette.labelTertiary,
                )
            }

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
                                copyToClipboard(context, presentation.answer)
                                onCopyToast()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Rounded.ContentCopy, contentDescription = "复制", tint = palette.labelTertiary, modifier = Modifier.size(16.dp))
                    }
                    Box(
                        modifier = Modifier
                            .size(30.dp)
                            .clip(CircleShape)
                            .clickable(onClick = onSelectText),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Rounded.SelectAll, contentDescription = "自由选择文本", tint = palette.labelTertiary, modifier = Modifier.size(17.dp))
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

                if (versionInfo != null && versionInfo.count > 1) {
                    BranchSwitcherPill(versionInfo = versionInfo, onSelect = onSelectVersion)
                }

                Spacer(modifier = Modifier.weight(1f))

                if (!presentation.refused && !isGenerating) {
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
