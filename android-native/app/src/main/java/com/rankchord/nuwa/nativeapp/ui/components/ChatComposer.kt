package com.rankchord.nuwa.nativeapp.ui.components

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ArrowUpward
import androidx.compose.material.icons.rounded.AttachFile
import androidx.compose.material.icons.rounded.CameraAlt
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.PhotoLibrary
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.core.content.ContextCompat
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.DraftAttachment
import com.rankchord.nuwa.nativeapp.model.DraftAttachmentStatus
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.RecentPhotoItem
import com.rankchord.nuwa.nativeapp.service.SpeechUiState
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaSystemThemeFonts
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactilePress
import kotlinx.coroutines.delay
import kotlin.math.abs
import kotlin.math.sin

/**
 * 模块职责：聊天主界面底部悬浮多功能输入栏组件（Floating Multimodal & Hold-to-Talk Chat Composer）。
 *
 * 状态流与事件调用链：
 * - 上游状态源：仅订阅隔离的高频 `ChatViewModel.composerDraft`、`speechState` 与必要的布尔控制开关，使打字与语音电平刷新完全与上方消息列表解耦。
 * - 核心交互链路：
 *   1. 多行文本输入与草稿附件横滑条（支持上传中遮罩、失败点击重试、右上角移除）；
 *   2. 深度思考（DeepThink）与联网搜索（Smart Search）开关胶囊（角色单聊等受控模式下可隐藏）；
 *   3. 三重语音输入入口：右侧声波按钮短按（< 185ms）收起键盘切入独立“按住说话”长条模式；声波按钮长按（>= 185ms）或未聚焦空输入框稳按（>= 340ms）直接唤起底部极光录音浮层，上滑超过 62dp 切换取消发送，松手自动转写并提交；
 *   4. 可展开 24dp 附件抽屉（Android 13/14 分级媒体权限引导 + 最近 16 张相册缩略图快选 + 相机/相册/文件三联磁贴）与内嵌实时相机托盘 [InlineCameraTray] 联动。
 *
 * UI线程、手势冲突与重组性能约束：
 * - 软键盘（IME）弹出时自动互斥收起附件抽屉并将内嵌相机中未提交的冻结样张安全转入草稿；系统返回收起软键盘时自动清理输入框焦点。
 * - 右侧“语音/键盘切换”与“发送/停止”双按钮置于弹性宽度变形槽（`clusterWidth` 弹簧动画），保证左侧胶囊窄屏横滑而不挤压右侧圆形按钮尺寸。
 * - 录音极光浮层激活期间通过 `graphicsLayer { alpha = composerAlpha }` 平滑隐去输入栏，保持手势协程存活而不销毁组合节点（否则 `pointerInput` 取消将提前中断按住说话）。
 */
@Composable
fun ChatComposer(
    showModelControls: Boolean = true,
    text: String,
    attachments: List<DraftAttachment>,
    thinkingEnabled: Boolean,
    searchEnabled: Boolean,
    isAttachmentPanelOpen: Boolean,
    isInlineCameraOpen: Boolean = false,
    sessionKey: String? = null,
    pendingReads: Int = 0,
    locale: AppLocale,
    hasActiveCredential: Boolean = true,
    canSend: Boolean,
    isGenerating: Boolean,
    speechState: SpeechUiState,
    hapticEnabled: Boolean,
    attachmentStore: AttachmentStore,
    onTextChange: (String) -> Unit,
    onSend: () -> Unit,
    onStop: () -> Unit,
    onToggleThinking: () -> Unit,
    onToggleSearch: () -> Unit,
    onToggleAttachmentPanel: (Boolean) -> Unit,
    onToggleInlineCamera: (Boolean) -> Unit = {},
    onPickInlineCameraBytes: (ByteArray, String) -> Boolean = { _, _ -> true },
    onStartHoldVoice: () -> Boolean = { false },
    onHoldCancelChange: (Boolean) -> Unit = {},
    onReleaseHoldVoice: () -> Unit = {},
    onPickCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
    onPickRecentPhoto: (RecentPhotoItem) -> Unit,
    onRetryAttachment: (String) -> Unit,
    onRemoveAttachment: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val context = LocalContext.current
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val haptics = LocalHapticFeedback.current
    val keyboard = LocalSoftwareKeyboardController.current
    var recentPhotos by remember { mutableStateOf<List<RecentPhotoItem>>(emptyList()) }
    var loadingPhotos by remember { mutableStateOf(false) }
    var hasPhotoPermission by remember { mutableStateOf(hasGalleryReadPermission(context)) }
    var requestedPermOnce by remember { mutableStateOf(false) }
    var permReloadTick by remember { mutableStateOf(0) }
    var pendingCapturedPhoto by remember { mutableStateOf<InlineCapturedPhotoData?>(null) }
    var autoSendTicket by remember { mutableStateOf<Triple<String?, Int, Boolean>?>(null) }
    var isTextFieldFocused by remember { mutableStateOf(false) }
    var isHoldBarMode by remember { mutableStateOf(false) }
    var requestKeyboardAfterExitHoldBar by remember { mutableStateOf(false) }
    val textFieldFocusRequester = remember { FocusRequester() }

    LaunchedEffect(isHoldBarMode, requestKeyboardAfterExitHoldBar) {
        if (!isHoldBarMode && requestKeyboardAfterExitHoldBar) {
            requestKeyboardAfterExitHoldBar = false
            runCatching { textFieldFocusRequester.requestFocus() }
            keyboard?.show()
        }
    }

    val isHoldOverlayVisible = speechState.isHoldToTalk && (speechState.isRecording || speechState.isTranscribing)
    val composerAlpha by animateFloatAsState(
        targetValue = if (isHoldOverlayVisible) 0f else 1f,
        animationSpec = tween(160),
        label = "holdComposerAlpha",
    )
    val onStartHoldVoiceState = rememberUpdatedState(onStartHoldVoice)
    val onHoldCancelChangeState = rememberUpdatedState(onHoldCancelChange)
    val onReleaseHoldVoiceState = rememberUpdatedState(onReleaseHoldVoice)
    val speechStateUpdated = rememberUpdatedState(speechState)

    val effectiveCanSend = canSend || (
        pendingCapturedPhoto != null &&
            !isGenerating &&
            hasActiveCredential &&
            attachments.all { it.status == DraftAttachmentStatus.READY }
        )

    fun commitCapturedPhoto(captured: InlineCapturedPhotoData, autoSend: Boolean) {
        pendingCapturedPhoto = null
        onToggleInlineCamera(false)
        val expected = attachments.size + 1
        val accepted = onPickInlineCameraBytes(captured.jpegBytes, captured.fileName)
        autoSendTicket = if (autoSend && accepted) Triple(sessionKey, expected, pendingReads > 0) else null
    }

    LaunchedEffect(sessionKey) {
        autoSendTicket = null
        pendingCapturedPhoto = null
    }

    LaunchedEffect(isInlineCameraOpen) {
        if (isInlineCameraOpen) {
            focusManager.clearFocus(force = true)
            keyboard?.hide()
            if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
        } else {
            pendingCapturedPhoto = null
        }
    }

    LaunchedEffect(sessionKey, canSend, attachments, pendingReads, isGenerating, autoSendTicket) {
        val ticket = autoSendTicket ?: return@LaunchedEffect
        val (ticketSessionKey, expectedCount, sawReadStart) = ticket
        if (ticketSessionKey != sessionKey || isGenerating || attachments.any { it.status == DraftAttachmentStatus.FAILED }) {
            autoSendTicket = null
            return@LaunchedEffect
        }
        if (attachments.size >= expectedCount && canSend) {
            autoSendTicket = null
            focusManager.clearFocus(force = true)
            keyboard?.hide()
            onToggleAttachmentPanel(false)
            onSend()
            return@LaunchedEffect
        }
        if (pendingReads > 0 && !sawReadStart) {
            autoSendTicket = Triple(ticketSessionKey, expectedCount, true)
            return@LaunchedEffect
        }
        if (pendingReads == 0 && attachments.size < expectedCount) {
            if (sawReadStart) {
                autoSendTicket = null
            } else {
                // Allow StateFlow.collectAsState() one settle window to deliver pendingReads/attachments;
                // if IO already aborted before emitting pendingReads > 0, disarm cleanly.
                delay(250L)
                autoSendTicket = null
            }
        }
    }

    // Clear composer text field focus automatically when user collapses the IME via system back / keyboard down arrow
    val imeVisible = WindowInsets.ime.getBottom(density) > 0
    var wasImeVisible by remember { mutableStateOf(false) }
    LaunchedEffect(imeVisible) {
        if (imeVisible) {
            if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
            if (isInlineCameraOpen) {
                val captured = pendingCapturedPhoto
                if (captured != null) {
                    commitCapturedPhoto(captured, autoSend = false)
                } else {
                    onToggleInlineCamera(false)
                }
            }
        } else if (wasImeVisible) {
            focusManager.clearFocus(force = true)
        }
        wasImeVisible = imeVisible
    }

    val photoPermLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        hasPhotoPermission = hasGalleryReadPermission(context)
        permReloadTick += 1
    }

    LaunchedEffect(isAttachmentPanelOpen, permReloadTick) {
        if (isAttachmentPanelOpen) {
            focusManager.clearFocus(force = true)
            keyboard?.hide()
            val granted = hasGalleryReadPermission(context)
            hasPhotoPermission = granted
            if (granted) {
                loadingPhotos = true
                recentPhotos = attachmentStore.loadRecentGalleryPhotos(16)
                loadingPhotos = false
            } else {
                recentPhotos = emptyList()
                if (!requestedPermOnce) {
                    requestedPermOnce = true
                    photoPermLauncher.launch(requiredGalleryPermissions())
                }
            }
        } else {
            recentPhotos = emptyList()
        }
    }

    val plusRotation by animateFloatAsState(
        targetValue = if (isAttachmentPanelOpen) 45f else 0f,
        animationSpec = tween(180),
        label = "plusRot",
    )

    Box(
        modifier = modifier
            .fillMaxWidth()
            .graphicsLayer { alpha = composerAlpha }
            .windowInsetsPadding(WindowInsets.navigationBars.union(WindowInsets.ime)),
        contentAlignment = Alignment.BottomCenter,
    ) {
        Column(
            modifier = Modifier
                .widthIn(max = 680.dp)
                .fillMaxWidth()
                .padding(horizontal = if (classicUi) 14.dp else 12.dp)
                .padding(top = 6.dp, bottom = if (classicUi) 14.dp else 10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            // Main floating 24dp rounded composer card (Classic v0.1.39 solid bgLayer2 + focus-aware 1dp border + soft elevation)
            val classicInputBorder = when {
                palette.isDark && isTextFieldFocused -> Color(0x33FFFFFF)
                palette.isDark -> Color(0x17FFFFFF)
                isTextFieldFocused -> Color(0x24000000)
                else -> Color(0x12000000)
            }
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .then(
                        if (classicUi) {
                            Modifier
                                .shadow(
                                    elevation = if (palette.isDark) 6.dp else 4.dp,
                                    shape = RoundedCornerShape(24.dp),
                                    ambientColor = if (palette.isDark) Color(0x47000000) else Color(0x0D000000),
                                    spotColor = if (palette.isDark) Color(0x47000000) else Color(0x0F000000),
                                )
                                .clip(RoundedCornerShape(24.dp))
                                .background(palette.glassFill, RoundedCornerShape(24.dp))
                                .border(1.dp, classicInputBorder, RoundedCornerShape(24.dp))
                        } else {
                            Modifier.nuwaGlassSurface(palette, shape = RoundedCornerShape(24.dp), elevation = 8.dp)
                        }
                    ),
            ) {
                // Row 1: Draft attachments strip
                if (attachments.isNotEmpty()) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .horizontalScroll(rememberScrollState())
                            .padding(start = 12.dp, end = 12.dp, top = 12.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        for (item in attachments) {
                            DraftAttachmentChip(
                                item = item,
                                attachmentStore = attachmentStore,
                                onRetry = { onRetryAttachment(item.id) },
                                onRemove = { onRemoveAttachment(item.id) },
                            )
                        }
                    }
                }

                val cancelThresholdPx = with(density) { 62.dp.toPx() }

                // Row 2: Dedicated "按住说话" bar mode OR inline spectrum OR multiline text input
                if (isHoldBarMode) {
                    ChatComposerHoldBar(
                        locale = locale,
                        isGenerating = isGenerating,
                        hapticEnabled = hapticEnabled,
                        cancelThresholdPx = cancelThresholdPx,
                        isAttachmentPanelOpen = isAttachmentPanelOpen,
                        isInlineCameraOpen = isInlineCameraOpen,
                        pendingCapturedPhoto = pendingCapturedPhoto,
                        speechStateUpdated = speechStateUpdated,
                        onStartHoldVoiceState = onStartHoldVoiceState,
                        onHoldCancelChangeState = onHoldCancelChangeState,
                        onReleaseHoldVoiceState = onReleaseHoldVoiceState,
                        onToggleAttachmentPanel = onToggleAttachmentPanel,
                        onToggleInlineCamera = onToggleInlineCamera,
                        onCommitCapturedPhoto = { commitCapturedPhoto(it, autoSend = false) },
                    )
                } else {
                    ChatComposerTextInput(
                        text = text,
                        locale = locale,
                        classicUi = classicUi,
                        isGenerating = isGenerating,
                        speechState = speechState,
                        isTextFieldFocused = isTextFieldFocused,
                        isHoldOverlayVisible = isHoldOverlayVisible,
                        hapticEnabled = hapticEnabled,
                        cancelThresholdPx = cancelThresholdPx,
                        isAttachmentPanelOpen = isAttachmentPanelOpen,
                        isInlineCameraOpen = isInlineCameraOpen,
                        pendingCapturedPhoto = pendingCapturedPhoto,
                        textFieldFocusRequester = textFieldFocusRequester,
                        speechStateUpdated = speechStateUpdated,
                        onStartHoldVoiceState = onStartHoldVoiceState,
                        onHoldCancelChangeState = onHoldCancelChangeState,
                        onReleaseHoldVoiceState = onReleaseHoldVoiceState,
                        onFocusChanged = { isTextFieldFocused = it },
                        onTextChange = onTextChange,
                        onToggleAttachmentPanel = onToggleAttachmentPanel,
                        onToggleInlineCamera = onToggleInlineCamera,
                        onCommitCapturedPhoto = { commitCapturedPhoto(it, autoSend = false) },
                    )
                }

                // Row 3: Bottom control bar — Classic v0.1.39 uses 34dp toggles (10dp gap) & 34dp right buttons (6dp gap)
                ChatComposerControlBar(
                    showModelControls = showModelControls,
                    text = text,
                    attachments = attachments,
                    thinkingEnabled = thinkingEnabled,
                    searchEnabled = searchEnabled,
                    isAttachmentPanelOpen = isAttachmentPanelOpen,
                    isInlineCameraOpen = isInlineCameraOpen,
                    isHoldBarMode = isHoldBarMode,
                    locale = locale,
                    classicUi = classicUi,
                    effectiveCanSend = effectiveCanSend,
                    isGenerating = isGenerating,
                    speechState = speechState,
                    hapticEnabled = hapticEnabled,
                    cancelThresholdPx = cancelThresholdPx,
                    plusRotation = plusRotation,
                    pendingCapturedPhoto = pendingCapturedPhoto,
                    speechStateUpdated = speechStateUpdated,
                    onStartHoldVoiceState = onStartHoldVoiceState,
                    onHoldCancelChangeState = onHoldCancelChangeState,
                    onReleaseHoldVoiceState = onReleaseHoldVoiceState,
                    onToggleThinking = onToggleThinking,
                    onToggleSearch = onToggleSearch,
                    onToggleAttachmentPanel = onToggleAttachmentPanel,
                    onToggleInlineCamera = onToggleInlineCamera,
                    onEnterHoldBarMode = { isHoldBarMode = true },
                    onExitHoldBarMode = {
                        isHoldBarMode = false
                        requestKeyboardAfterExitHoldBar = true
                    },
                    onCommitCapturedPhoto = { captured, autoSend -> commitCapturedPhoto(captured, autoSend) },
                    onSend = onSend,
                    onStop = onStop,
                )
            }

            // Inline Docked 28dp Rounded Live Camera & Photo Review Card
            AnimatedVisibility(
                visible = isInlineCameraOpen,
                enter = expandVertically() + fadeIn(),
                exit = shrinkVertically() + fadeOut(),
            ) {
                InlineCameraTray(
                    capturedPhoto = pendingCapturedPhoto,
                    onCapturedPhotoChange = { pendingCapturedPhoto = it },
                    locale = locale,
                    hapticEnabled = hapticEnabled,
                    onUsePhoto = { captured ->
                        commitCapturedPhoto(captured, autoSend = false)
                    },
                    onClose = {
                        pendingCapturedPhoto = null
                        onToggleInlineCamera(false)
                    },
                    onOpenSystemCamera = {
                        pendingCapturedPhoto = null
                        onToggleInlineCamera(false)
                        onPickCamera()
                    },
                )
            }

            // Expandable 24dp Attachment Drawer Panel
            AnimatedVisibility(
                visible = isAttachmentPanelOpen && !isInlineCameraOpen,
                enter = expandVertically() + fadeIn(),
                exit = shrinkVertically() + fadeOut(),
            ) {
                ChatComposerAttachmentDrawer(
                    hasPhotoPermission = hasPhotoPermission,
                    loadingPhotos = loadingPhotos,
                    recentPhotos = recentPhotos,
                    attachments = attachments,
                    attachmentStore = attachmentStore,
                    locale = locale,
                    classicUi = classicUi,
                    onRequestPhotoPermission = {
                        photoPermLauncher.launch(requiredGalleryPermissions())
                    },
                    onPickRecentPhoto = onPickRecentPhoto,
                    onOpenInlineCamera = {
                        onToggleAttachmentPanel(false)
                        onToggleInlineCamera(true)
                    },
                    onPickGallery = onPickGallery,
                    onPickFiles = onPickFiles,
                )
            }
        }
    }
}

@Composable
private fun ChatComposerHoldBar(
    locale: AppLocale,
    isGenerating: Boolean,
    hapticEnabled: Boolean,
    cancelThresholdPx: Float,
    isAttachmentPanelOpen: Boolean,
    isInlineCameraOpen: Boolean,
    pendingCapturedPhoto: InlineCapturedPhotoData?,
    speechStateUpdated: androidx.compose.runtime.State<SpeechUiState>,
    onStartHoldVoiceState: androidx.compose.runtime.State<() -> Boolean>,
    onHoldCancelChangeState: androidx.compose.runtime.State<(Boolean) -> Unit>,
    onReleaseHoldVoiceState: androidx.compose.runtime.State<() -> Unit>,
    onToggleAttachmentPanel: (Boolean) -> Unit,
    onToggleInlineCamera: (Boolean) -> Unit,
    onCommitCapturedPhoto: (InlineCapturedPhotoData) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val haptics = LocalHapticFeedback.current
    var holdBarPressing by remember { mutableStateOf(false) }
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .height(48.dp)
            .background(if (holdBarPressing) palette.controlFill else Color.Transparent)
            .pointerInput(isGenerating, cancelThresholdPx, hapticEnabled) {
                if (isGenerating) return@pointerInput
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    val downPos = down.position
                    if (speechStateUpdated.value.isTranscribing) return@awaitEachGesture
                    holdBarPressing = true
                    if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
                    if (isInlineCameraOpen) {
                        val captured = pendingCapturedPhoto
                        if (captured != null) {
                            onCommitCapturedPhoto(captured)
                        } else {
                            onToggleInlineCamera(false)
                        }
                    }
                    if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                    val started = onStartHoldVoiceState.value()
                    if (!started) {
                        holdBarPressing = false
                        return@awaitEachGesture
                    }
                    down.consume()

                    var lastCancel = false
                    var released = false
                    try {
                        while (true) {
                            val ev = awaitPointerEvent()
                            val ch = ev.changes.firstOrNull { it.id == down.id }
                            if (ch == null || !ch.pressed) {
                                ch?.consume()
                                released = true
                                holdBarPressing = false
                                onReleaseHoldVoiceState.value()
                                break
                            }
                            val dy = ch.position.y - downPos.y
                            val cancelNow = dy < -cancelThresholdPx
                            if (cancelNow != lastCancel) {
                                lastCancel = cancelNow
                                if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                onHoldCancelChangeState.value(cancelNow)
                            }
                            ch.consume()
                        }
                    } finally {
                        holdBarPressing = false
                        if (!released) {
                            onReleaseHoldVoiceState.value()
                        }
                    }
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = if (locale == AppLocale.EN_US) "Hold to Talk" else "按住说话",
            fontSize = 16.sp,
            fontWeight = FontWeight.Medium,
            color = if (isGenerating) palette.labelTertiary else palette.labelPrimary,
        )
    }
    // Crisp edge-to-edge hairline divider matching DeepSeek Hold-to-Talk bar mode
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .height(0.6.dp)
            .background(palette.controlBorder),
    )
}

@Composable
private fun ChatComposerTextInput(
    text: String,
    locale: AppLocale,
    classicUi: Boolean,
    isGenerating: Boolean,
    speechState: SpeechUiState,
    isTextFieldFocused: Boolean,
    isHoldOverlayVisible: Boolean,
    hapticEnabled: Boolean,
    cancelThresholdPx: Float,
    isAttachmentPanelOpen: Boolean,
    isInlineCameraOpen: Boolean,
    pendingCapturedPhoto: InlineCapturedPhotoData?,
    textFieldFocusRequester: FocusRequester,
    speechStateUpdated: androidx.compose.runtime.State<SpeechUiState>,
    onStartHoldVoiceState: androidx.compose.runtime.State<() -> Boolean>,
    onHoldCancelChangeState: androidx.compose.runtime.State<(Boolean) -> Unit>,
    onReleaseHoldVoiceState: androidx.compose.runtime.State<() -> Unit>,
    onFocusChanged: (Boolean) -> Unit,
    onTextChange: (String) -> Unit,
    onToggleAttachmentPanel: (Boolean) -> Unit,
    onToggleInlineCamera: (Boolean) -> Unit,
    onCommitCapturedPhoto: (InlineCapturedPhotoData) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val haptics = LocalHapticFeedback.current
    val keyboard = LocalSoftwareKeyboardController.current
    val enableInputHoldToTalk = !isTextFieldFocused && text.isEmpty() && !isGenerating &&
        !speechState.isRecording && !speechState.isTranscribing

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .padding(
                start = if (classicUi) 16.dp else 14.dp,
                end = if (classicUi) 12.dp else 14.dp,
                top = if (classicUi) 12.dp else 14.dp,
            ),
    ) {
        BasicTextField(
            value = text,
            onValueChange = {
                if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
                onTextChange(it)
            },
            maxLines = 6,
            textStyle = TextStyle(
                color = palette.labelPrimary,
                fontSize = 16.sp,
                lineHeight = if (classicUi) 24.sp else 23.sp,
                fontFamily = NuwaSystemThemeFonts.regular,
            ),
            cursorBrush = SolidColor(palette.brand),
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = if (classicUi) 42.dp else 36.dp)
                .padding(horizontal = if (classicUi) 0.dp else 2.dp, vertical = if (classicUi) 0.dp else 2.dp)
                .focusRequester(textFieldFocusRequester)
                .onFocusChanged { focusState ->
                    onFocusChanged(focusState.isFocused)
                    if (focusState.isFocused) {
                        if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
                        if (isInlineCameraOpen) {
                            val captured = pendingCapturedPhoto
                            if (captured != null) {
                                onCommitCapturedPhoto(captured)
                            } else {
                                onToggleInlineCamera(false)
                            }
                        }
                    }
                },
            decorationBox = { inner ->
                Box(contentAlignment = Alignment.TopStart) {
                    if (text.isEmpty()) {
                        Text(
                            text = if (classicUi) {
                                if (locale == AppLocale.EN_US) "Send a message or speak" else "发消息或语音输入"
                            } else {
                                L10n.t("placeholder", locale)
                            },
                            fontSize = 16.sp,
                            lineHeight = if (classicUi) 24.sp else 23.sp,
                            color = if (classicUi) {
                                palette.labelCaption
                            } else {
                                palette.labelTertiary.copy(alpha = if (palette.isDark) 0.80f else 0.72f)
                            },
                        )
                    }
                    inner()
                }
            },
        )

        if (enableInputHoldToTalk || isHoldOverlayVisible) {
            Box(
                modifier = Modifier
                    .matchParentSize()
                    .pointerInput(cancelThresholdPx, hapticEnabled) {
                        val touchSlop = viewConfiguration.touchSlop
                        val tapFocusSlopSq = (touchSlop * 1.5f) * (touchSlop * 1.5f)
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            val downPos = down.position
                            var movedPastHoldSlop = false
                            var movedPastTapSlop = false
                            val releasedEarly = withTimeoutOrNull(340L) {
                                while (true) {
                                    val ev = awaitPointerEvent()
                                    val ch = ev.changes.firstOrNull { it.id == down.id } ?: return@withTimeoutOrNull true
                                    if (!ch.pressed) return@withTimeoutOrNull true
                                    val dx = ch.position.x - downPos.x
                                    val dy = ch.position.y - downPos.y
                                    val distSq = dx * dx + dy * dy
                                    if (distSq > tapFocusSlopSq) {
                                        movedPastTapSlop = true
                                        movedPastHoldSlop = true
                                        return@withTimeoutOrNull true
                                    } else if (distSq > touchSlop * touchSlop) {
                                        movedPastHoldSlop = true
                                    }
                                }
                                @Suppress("UNREACHABLE_CODE")
                                false
                            }

                            if (releasedEarly == true || movedPastHoldSlop) {
                                if (!movedPastTapSlop && !speechStateUpdated.value.isHoldToTalk) {
                                    textFieldFocusRequester.requestFocus()
                                    keyboard?.show()
                                }
                                return@awaitEachGesture
                            }

                            // Held >= 340ms with steady thumb -> trigger Hold-to-Talk ("按住说话")
                            if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
                            if (isInlineCameraOpen) {
                                val captured = pendingCapturedPhoto
                                if (captured != null) {
                                    onCommitCapturedPhoto(captured)
                                } else {
                                    onToggleInlineCamera(false)
                                }
                            }
                            if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            val started = onStartHoldVoiceState.value()
                            if (!started) return@awaitEachGesture

                            var lastCancel = false
                            var released = false
                            try {
                                while (true) {
                                    val ev = awaitPointerEvent()
                                    val ch = ev.changes.firstOrNull { it.id == down.id }
                                    if (ch == null || !ch.pressed) {
                                        ch?.consume()
                                        released = true
                                        onReleaseHoldVoiceState.value()
                                        break
                                    }
                                    val dy = ch.position.y - downPos.y
                                    val cancelNow = dy < -cancelThresholdPx
                                    if (cancelNow != lastCancel) {
                                        lastCancel = cancelNow
                                        if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                        onHoldCancelChangeState.value(cancelNow)
                                    }
                                    ch.consume()
                                }
                            } finally {
                                if (!released) {
                                    onReleaseHoldVoiceState.value()
                                }
                            }
                        }
                    },
            )
        }
    }
}

@Composable
private fun ChatComposerControlBar(
    showModelControls: Boolean,
    text: String,
    attachments: List<DraftAttachment>,
    thinkingEnabled: Boolean,
    searchEnabled: Boolean,
    isAttachmentPanelOpen: Boolean,
    isInlineCameraOpen: Boolean,
    isHoldBarMode: Boolean,
    locale: AppLocale,
    classicUi: Boolean,
    effectiveCanSend: Boolean,
    isGenerating: Boolean,
    speechState: SpeechUiState,
    hapticEnabled: Boolean,
    cancelThresholdPx: Float,
    plusRotation: Float,
    pendingCapturedPhoto: InlineCapturedPhotoData?,
    speechStateUpdated: androidx.compose.runtime.State<SpeechUiState>,
    onStartHoldVoiceState: androidx.compose.runtime.State<() -> Boolean>,
    onHoldCancelChangeState: androidx.compose.runtime.State<(Boolean) -> Unit>,
    onReleaseHoldVoiceState: androidx.compose.runtime.State<() -> Unit>,
    onToggleThinking: () -> Unit,
    onToggleSearch: () -> Unit,
    onToggleAttachmentPanel: (Boolean) -> Unit,
    onToggleInlineCamera: (Boolean) -> Unit,
    onEnterHoldBarMode: () -> Unit,
    onExitHoldBarMode: () -> Unit,
    onCommitCapturedPhoto: (InlineCapturedPhotoData, Boolean) -> Unit,
    onSend: () -> Unit,
    onStop: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val focusManager = LocalFocusManager.current
    val haptics = LocalHapticFeedback.current
    val keyboard = LocalSoftwareKeyboardController.current

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(
                start = 12.dp,
                end = 12.dp,
                top = if (classicUi || isHoldBarMode) 10.dp else 8.dp,
                bottom = 12.dp,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        // Left toggle pills: DeepThink & Smart Search (flex container so right circular buttons NEVER squish!)
        Row(
            modifier = Modifier
                .weight(1f)
                .horizontalScroll(rememberScrollState()),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(if (classicUi) 10.dp else 8.dp),
        ) {
            if (showModelControls) {
                ComposerTogglePill(
                    label = L10n.t("thinking", locale),
                    iconKind = ComposerPillIconKind.DEEP_THINK,
                    selected = thinkingEnabled,
                    onClick = {
                        if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        onToggleThinking()
                    },
                )
                ComposerTogglePill(
                    label = L10n.t("search", locale),
                    iconKind = ComposerPillIconKind.SMART_SEARCH,
                    selected = searchEnabled,
                    onClick = {
                        if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        onToggleSearch()
                    },
                )
            }
        }

        // Right action cluster (Modern: 30dp w/ 10dp gap; Classic v0.1.39: 34dp w/ 6dp gap + exact SVG icons)
        val actionBtnSize = if (classicUi) 34.dp else 30.dp
        val actionBtnGap = if (classicUi) 6.dp else 10.dp
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(actionBtnGap),
        ) {
            val isBusySpeech = speechState.isRecording || speechState.isTranscribing
            val hasText = text.trim().isNotEmpty()
            val hasAttachmentOrPhoto = attachments.isNotEmpty() || pendingCapturedPhoto != null

            val showVoiceOrKeyboardBtn = isHoldBarMode || isGenerating || isBusySpeech || !hasText
            val showSendOrStopBtn = isGenerating || (!isHoldBarMode && hasText) || hasAttachmentOrPhoto

            // 1. Circled Attachment (⊕) button
            Box(
                modifier = Modifier
                    .requiredSize(actionBtnSize)
                    .clip(CircleShape)
                    .nuwaTactileClickable(enabled = !isBusySpeech, pressedScale = 0.88f) {
                        if (isInlineCameraOpen) {
                            val captured = pendingCapturedPhoto
                            if (captured != null) {
                                onCommitCapturedPhoto(captured, false)
                            } else {
                                onToggleInlineCamera(false)
                            }
                            onToggleAttachmentPanel(true)
                        } else {
                            onToggleAttachmentPanel(!isAttachmentPanelOpen)
                        }
                    },
                contentAlignment = Alignment.Center,
            ) {
                val plusTint = when {
                    isBusySpeech -> palette.labelTertiary
                    isAttachmentPanelOpen -> palette.brandText
                    else -> palette.labelPrimary
                }
                if (classicUi) {
                    Icon(
                        imageVector = ClassicWebViewIcons.PlusCircleOutline22,
                        contentDescription = L10n.t("uploadFile", locale),
                        tint = plusTint,
                        modifier = Modifier
                            .size(22.dp)
                            .rotate(plusRotation),
                    )
                } else {
                    NuwaCircledPlusIcon(
                        tint = plusTint,
                        modifier = Modifier
                            .size(30.dp)
                            .rotate(plusRotation),
                    )
                }
            }

            // 2 & 3. Unified Morphing Action Slot
            val clusterWidth by animateDpAsState(
                targetValue = if (showVoiceOrKeyboardBtn && showSendOrStopBtn) {
                    actionBtnSize * 2 + actionBtnGap
                } else {
                    actionBtnSize
                },
                animationSpec = spring(
                    dampingRatio = 0.84f,
                    stiffness = 520f,
                ),
                label = "actionClusterWidth",
            )
            val voiceScale by animateFloatAsState(
                targetValue = if (showVoiceOrKeyboardBtn) 1f else 0.56f,
                animationSpec = if (showVoiceOrKeyboardBtn) {
                    spring(dampingRatio = 0.72f, stiffness = 620f)
                } else {
                    tween(durationMillis = 120)
                },
                label = "voiceBtnScale",
            )
            val voiceAlpha by animateFloatAsState(
                targetValue = if (showVoiceOrKeyboardBtn) 1f else 0f,
                animationSpec = tween(durationMillis = if (showVoiceOrKeyboardBtn) 150 else 100),
                label = "voiceBtnAlpha",
            )
            val sendScale by animateFloatAsState(
                targetValue = if (showSendOrStopBtn) 1f else 0.56f,
                animationSpec = if (showSendOrStopBtn) {
                    spring(dampingRatio = 0.72f, stiffness = 620f)
                } else {
                    tween(durationMillis = 120)
                },
                label = "sendBtnScale",
            )
            val sendAlpha by animateFloatAsState(
                targetValue = if (showSendOrStopBtn) 1f else 0f,
                animationSpec = tween(durationMillis = if (showSendOrStopBtn) 150 else 100),
                label = "sendBtnAlpha",
            )

            Box(
                modifier = Modifier
                    .width(clusterWidth)
                    .height(actionBtnSize),
            ) {
                // Voice / Keyboard button — anchored CenterStart
                if (showVoiceOrKeyboardBtn || voiceAlpha > 0.02f) {
                    Box(
                        modifier = Modifier
                            .align(Alignment.CenterStart)
                            .zIndex(if (showVoiceOrKeyboardBtn) 1f else 0f)
                            .requiredSize(actionBtnSize)
                            .graphicsLayer {
                                scaleX = voiceScale
                                scaleY = voiceScale
                                alpha = voiceAlpha
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        AnimatedContent(
                            targetState = isHoldBarMode,
                            transitionSpec = {
                                (scaleIn(initialScale = 0.72f, animationSpec = spring(dampingRatio = 0.76f, stiffness = 620f)) +
                                    fadeIn(tween(140))) togetherWith
                                    (scaleOut(targetScale = 0.72f, animationSpec = tween(100)) + fadeOut(tween(100)))
                            },
                            label = "voiceKeyboardMorph",
                        ) { holdBar ->
                            if (holdBar) {
                                Box(
                                    modifier = Modifier
                                        .requiredSize(actionBtnSize)
                                        .clip(CircleShape)
                                        .nuwaTactileClickable(enabled = showVoiceOrKeyboardBtn, pressedScale = 0.88f) {
                                            if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            onExitHoldBarMode()
                                        },
                                    contentAlignment = Alignment.Center,
                                ) {
                                    NuwaCircledKeyboardIcon(
                                        tint = palette.labelPrimary,
                                        modifier = Modifier.size(if (classicUi) 22.dp else 30.dp),
                                    )
                                }
                            } else {
                                Box(
                                    modifier = Modifier
                                        .requiredSize(actionBtnSize)
                                        .nuwaTactilePress(enabled = showVoiceOrKeyboardBtn && !isBusySpeech, pressedScale = 0.88f)
                                        .clip(CircleShape)
                                        .then(
                                            if (showVoiceOrKeyboardBtn) {
                                                Modifier.pointerInput(isGenerating, cancelThresholdPx, hapticEnabled) {
                                                    val touchSlop = viewConfiguration.touchSlop
                                                    awaitEachGesture {
                                                        val down = awaitFirstDown(requireUnconsumed = false)
                                                        val curSpeech = speechStateUpdated.value
                                                        if (curSpeech.isRecording || curSpeech.isTranscribing) return@awaitEachGesture

                                                        val downPos = down.position
                                                        var canceledByMove = false
                                                        val releasedEarly = withTimeoutOrNull(185L) {
                                                            while (true) {
                                                                val ev = awaitPointerEvent()
                                                                val ch = ev.changes.firstOrNull { it.id == down.id } ?: return@withTimeoutOrNull true
                                                                if (!ch.pressed) return@withTimeoutOrNull true
                                                                val dx = ch.position.x - downPos.x
                                                                val dy = ch.position.y - downPos.y
                                                                if (dx * dx + dy * dy > touchSlop * touchSlop * 4f) {
                                                                    canceledByMove = true
                                                                    return@withTimeoutOrNull true
                                                                }
                                                            }
                                                            @Suppress("UNREACHABLE_CODE")
                                                            false
                                                        }

                                                        if (releasedEarly == true) {
                                                            // Single-tap (< 185ms): collapse keyboard and switch to "按住说话" bar mode!
                                                            if (!canceledByMove) {
                                                                if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                                                focusManager.clearFocus(force = true)
                                                                keyboard?.hide()
                                                                if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
                                                                if (isInlineCameraOpen) {
                                                                    val captured = pendingCapturedPhoto
                                                                    if (captured != null) {
                                                                        onCommitCapturedPhoto(captured, false)
                                                                    } else {
                                                                        onToggleInlineCamera(false)
                                                                    }
                                                                }
                                                                onEnterHoldBarMode()
                                                            }
                                                            return@awaitEachGesture
                                                        }

                                                        if (isGenerating) return@awaitEachGesture

                                                        // Long-press (>= 185ms): enter Hold-to-Talk blue aurora, release immediately sends!
                                                        focusManager.clearFocus(force = true)
                                                        keyboard?.hide()
                                                        if (isAttachmentPanelOpen) onToggleAttachmentPanel(false)
                                                        if (isInlineCameraOpen) {
                                                            val captured = pendingCapturedPhoto
                                                            if (captured != null) {
                                                                onCommitCapturedPhoto(captured, false)
                                                            } else {
                                                                onToggleInlineCamera(false)
                                                            }
                                                        }
                                                        if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                        val started = onStartHoldVoiceState.value()
                                                        if (!started) return@awaitEachGesture

                                                        var lastCancel = false
                                                        var released = false
                                                        try {
                                                            while (true) {
                                                                val ev = awaitPointerEvent()
                                                                val ch = ev.changes.firstOrNull { it.id == down.id }
                                                                if (ch == null || !ch.pressed) {
                                                                    ch?.consume()
                                                                    released = true
                                                                    onReleaseHoldVoiceState.value()
                                                                    break
                                                                }
                                                                val dy = ch.position.y - downPos.y
                                                                val cancelNow = dy < -cancelThresholdPx
                                                                if (cancelNow != lastCancel) {
                                                                    lastCancel = cancelNow
                                                                    if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                                                    onHoldCancelChangeState.value(cancelNow)
                                                                }
                                                                ch.consume()
                                                            }
                                                        } finally {
                                                            if (!released) {
                                                                onReleaseHoldVoiceState.value()
                                                            }
                                                        }
                                                    }
                                                }
                                            } else {
                                                Modifier
                                            }
                                        ),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    if (classicUi) {
                                        Icon(
                                            imageVector = ClassicWebViewIcons.VoiceWaveCircle22,
                                            contentDescription = "语音输入",
                                            tint = if (isGenerating) palette.labelSecondary else palette.labelPrimary,
                                            modifier = Modifier.size(22.dp),
                                        )
                                    } else {
                                        NuwaCircledVoiceWaveIcon(
                                            tint = if (isGenerating) palette.labelSecondary else palette.labelPrimary,
                                            modifier = Modifier.size(30.dp),
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                // Send (↑) / Stop (■) button — anchored CenterEnd
                if (showSendOrStopBtn || sendAlpha > 0.02f) {
                    val sendEnabled = showSendOrStopBtn && (isGenerating || (effectiveCanSend && !isBusySpeech))
                    val sendBg by animateColorAsState(
                        targetValue = if (isGenerating || (effectiveCanSend && !isBusySpeech)) palette.brand else palette.brand.copy(alpha = 0.35f),
                        animationSpec = tween(180),
                        label = "sendBtnBg",
                    )
                    Box(
                        modifier = Modifier
                            .align(Alignment.CenterEnd)
                            .zIndex(if (showSendOrStopBtn) 1f else 0f)
                            .requiredSize(actionBtnSize)
                            .graphicsLayer {
                                scaleX = sendScale
                                scaleY = sendScale
                                alpha = sendAlpha
                                translationY = (1f - sendScale).coerceAtLeast(0f) * 3.dp.toPx()
                            }
                            .nuwaTactilePress(enabled = sendEnabled, pressedScale = 0.88f)
                            .clip(CircleShape)
                            .background(sendBg)
                            .then(
                                if (showSendOrStopBtn) {
                                    Modifier.clickable(enabled = sendEnabled) {
                                        if (isGenerating) {
                                            onStop()
                                        } else {
                                            focusManager.clearFocus(force = true)
                                            keyboard?.hide()
                                            onToggleAttachmentPanel(false)
                                            val captured = pendingCapturedPhoto
                                            if (captured != null) {
                                                onCommitCapturedPhoto(captured, true)
                                            } else {
                                                onToggleInlineCamera(false)
                                                onSend()
                                            }
                                        }
                                    }
                                } else {
                                    Modifier
                                }
                            ),
                        contentAlignment = Alignment.Center,
                    ) {
                        AnimatedContent(
                            targetState = isGenerating,
                            transitionSpec = {
                                (scaleIn(initialScale = 0.65f, animationSpec = spring(dampingRatio = 0.76f, stiffness = 620f)) +
                                    fadeIn(tween(130))) togetherWith
                                    (scaleOut(targetScale = 0.65f, animationSpec = tween(90)) + fadeOut(tween(90)))
                            },
                            label = "sendStopIconMorph",
                        ) { generating ->
                            if (generating) {
                                if (classicUi) {
                                    Icon(
                                        imageVector = ClassicWebViewIcons.StopFill16,
                                        contentDescription = "停止生成",
                                        tint = Color.White,
                                        modifier = Modifier.size(15.dp),
                                    )
                                } else {
                                    Box(
                                        modifier = Modifier
                                            .size(10.5.dp)
                                            .clip(RoundedCornerShape(2.5.dp))
                                            .background(Color.White),
                                    )
                                }
                            } else {
                                Icon(
                                    imageVector = if (classicUi) ClassicWebViewIcons.ArrowUpBold16 else Icons.Rounded.ArrowUpward,
                                    contentDescription = "发送",
                                    tint = Color.White,
                                    modifier = Modifier.size(if (classicUi) 16.dp else 16.5.dp),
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
private fun ChatComposerAttachmentDrawer(
    hasPhotoPermission: Boolean,
    loadingPhotos: Boolean,
    recentPhotos: List<RecentPhotoItem>,
    attachments: List<DraftAttachment>,
    attachmentStore: AttachmentStore,
    locale: AppLocale,
    classicUi: Boolean,
    onRequestPhotoPermission: () -> Unit,
    onPickRecentPhoto: (RecentPhotoItem) -> Unit,
    onOpenInlineCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .nuwaGlassSurface(palette, shape = RoundedCornerShape(24.dp), elevation = 8.dp)
            .padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        if (!hasPhotoPermission) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(14.dp))
                    .background(palette.controlFill)
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.PhotoLibrary,
                    contentDescription = null,
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(18.dp),
                )
                Text(
                    text = "开启相册权限，快速发送最近照片",
                    fontSize = 13.sp,
                    color = palette.labelSecondary,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                )
                Box(
                    modifier = Modifier
                        .nuwaPillSurface(palette, selected = true)
                        .clickable(onClick = onRequestPhotoPermission)
                        .padding(horizontal = 12.dp, vertical = 5.dp),
                ) {
                    Text("授权", fontSize = 12.5.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                }
                Box(
                    modifier = Modifier
                        .nuwaPillSurface(palette)
                        .clickable {
                            runCatching {
                                context.startActivity(
                                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                            }
                        }
                        .padding(horizontal = 10.dp, vertical = 5.dp),
                ) {
                    Text("设置", fontSize = 12.5.sp, color = palette.labelSecondary)
                }
            }
        } else if (loadingPhotos || recentPhotos.isNotEmpty()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (loadingPhotos && recentPhotos.isEmpty()) {
                    repeat(4) {
                        Box(
                            modifier = Modifier
                                .size(72.dp)
                                .clip(RoundedCornerShape(12.dp))
                                .background(palette.controlFill)
                        )
                    }
                } else {
                    val selectedPhotoIds = remember(attachments) {
                        attachments.mapNotNull { it.sourcePhotoId }.toSet()
                    }
                    for (photo in recentPhotos) {
                        RecentPhotoTile(
                            item = photo,
                            selected = photo.id in selectedPhotoIds,
                            attachmentStore = attachmentStore,
                            onClick = { onPickRecentPhoto(photo) },
                        )
                    }
                }
            }
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            AttachmentActionTile(
                label = L10n.t("uploadCamera", locale),
                icon = if (classicUi) ClassicWebViewIcons.CameraOutline22 else Icons.Rounded.CameraAlt,
                onClick = onOpenInlineCamera,
                modifier = Modifier.weight(1f),
            )
            AttachmentActionTile(
                label = L10n.t("uploadGallery", locale),
                icon = if (classicUi) ClassicWebViewIcons.ImageOutline22 else Icons.Rounded.PhotoLibrary,
                onClick = onPickGallery,
                modifier = Modifier.weight(1f),
            )
            AttachmentActionTile(
                label = L10n.t("uploadDocument", locale),
                icon = if (classicUi) ClassicWebViewIcons.PaperclipOutline22 else Icons.Rounded.AttachFile,
                onClick = onPickFiles,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

private enum class ComposerPillIconKind {
    DEEP_THINK,
    SMART_SEARCH,
}

/** 输入栏底部左侧功能开关胶囊（深度思考 / 联网搜索），自动适配现代毛玻璃与经典 v0.1 边框着色。 */
@Composable
private fun ComposerTogglePill(
    label: String,
    iconKind: ComposerPillIconKind,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val fillColor = if (selected) palette.toggleActiveFill else Color.Transparent
    val borderColor = when {
        selected -> palette.toggleActiveBorder
        classicUi -> if (palette.isDark) Color(0x1FFFFFFF) else Color(0x14000000)
        palette.isDark -> Color(0x26FFFFFF)
        else -> Color(0x1C0F172A)
    }
    val contentTint = if (selected) palette.brandText else palette.labelPrimary
    Row(
        modifier = Modifier
            .heightIn(min = if (classicUi) 34.dp else 31.dp)
            .clip(CircleShape)
            .background(fillColor, CircleShape)
            .then(
                if (borderColor != Color.Transparent) {
                    Modifier.border(if (classicUi) 1.dp else 0.9.dp, borderColor, CircleShape)
                } else {
                    Modifier
                }
            )
            .nuwaTactileClickable(pressedScale = 0.92f, onClick = onClick)
            .padding(horizontal = if (classicUi) 12.dp else 10.5.dp, vertical = 5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        if (classicUi) {
            Icon(
                imageVector = when (iconKind) {
                    ComposerPillIconKind.DEEP_THINK -> ClassicWebViewIcons.ThinkOutline14
                    ComposerPillIconKind.SMART_SEARCH -> ClassicWebViewIcons.GlobeLanguageOutline14
                },
                contentDescription = null,
                tint = contentTint,
                modifier = Modifier.size(14.dp),
            )
        } else {
            when (iconKind) {
                ComposerPillIconKind.DEEP_THINK -> NuwaDeepThinkAtomIcon(tint = contentTint, modifier = Modifier.size(15.dp))
                ComposerPillIconKind.SMART_SEARCH -> NuwaSmartSearchGlobeIcon(tint = contentTint, modifier = Modifier.size(15.dp))
            }
        }
        Text(
            text = label,
            fontSize = 13.sp,
            lineHeight = 16.sp,
            fontWeight = FontWeight.Medium,
            color = contentTint,
            maxLines = 1,
            softWrap = false,
        )
    }
}

@Composable
private fun NuwaDeepThinkAtomIcon(
    tint: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier) {
        val stroke = 1.25.dp.toPx()
        val rx = size.minDimension * 0.46f
        val ry = size.minDimension * 0.19f
        val c = center
        for (angle in floatArrayOf(30f, 90f, 150f)) {
            withTransform({ rotate(degrees = angle, pivot = c) }) {
                drawOval(
                    color = tint,
                    topLeft = Offset(c.x - rx, c.y - ry),
                    size = Size(rx * 2f, ry * 2f),
                    style = Stroke(width = stroke),
                )
            }
        }
        drawCircle(color = tint, radius = 1.25.dp.toPx(), center = c)
    }
}

@Composable
private fun NuwaSmartSearchGlobeIcon(
    tint: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier) {
        val stroke = 1.25.dp.toPx()
        val r = (size.minDimension - stroke) / 2f
        val c = center
        drawCircle(color = tint, radius = r, center = c, style = Stroke(width = stroke))
        val mRx = r * 0.48f
        drawOval(
            color = tint,
            topLeft = Offset(c.x - mRx, c.y - r),
            size = Size(mRx * 2f, r * 2f),
            style = Stroke(width = stroke),
        )
        drawLine(
            color = tint,
            start = Offset(c.x - r, c.y),
            end = Offset(c.x + r, c.y),
            strokeWidth = stroke,
        )
        val latOffset = r * 0.48f
        val latHalfChord = kotlin.math.sqrt((r * r - latOffset * latOffset).coerceAtLeast(0f))
        drawLine(
            color = tint,
            start = Offset(c.x - latHalfChord, c.y - latOffset),
            end = Offset(c.x + latHalfChord, c.y - latOffset),
            strokeWidth = stroke * 0.88f,
        )
        drawLine(
            color = tint,
            start = Offset(c.x - latHalfChord, c.y + latOffset),
            end = Offset(c.x + latHalfChord, c.y + latOffset),
            strokeWidth = stroke * 0.88f,
        )
    }
}

private fun requiredGalleryPermissions(): Array<String> = when {
    Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> arrayOf(
        Manifest.permission.READ_MEDIA_IMAGES,
        Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
    )
    Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> arrayOf(
        Manifest.permission.READ_MEDIA_IMAGES,
    )
    else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
}

private fun hasGalleryReadPermission(context: Context): Boolean = when {
    Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> {
        ContextCompat.checkSelfPermission(context, Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED
    }
    Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> {
        ContextCompat.checkSelfPermission(context, Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
    }
    else -> {
        ContextCompat.checkSelfPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
    }
}

/** 草稿附件横滑卡片：图片异步加载 160px 缩略图，文档展示文件名与体积，叠加上传进度环或红色失败重试遮罩。 */
@Composable
private fun DraftAttachmentChip(
    item: DraftAttachment,
    attachmentStore: AttachmentStore,
    onRetry: () -> Unit,
    onRemove: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    var thumb by remember(item.file.localFileName) { mutableStateOf<Bitmap?>(null) }
    LaunchedEffect(item.file.localFileName) {
        if (item.file.isImage) thumb = attachmentStore.loadThumbnail(item.file, 160)
    }

    Box(modifier = Modifier.padding(top = 4.dp, end = 4.dp)) {
        Box(
            modifier = Modifier
                .clip(RoundedCornerShape(12.dp))
                .background(palette.sheetBg),
        ) {
            if (thumb != null) {
                Image(
                    bitmap = thumb!!.asImageBitmap(),
                    contentDescription = item.file.name,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.size(56.dp),
                )
            } else {
                Row(
                    modifier = Modifier
                        .heightIn(min = 56.dp)
                        .widthIn(max = 168.dp)
                        .padding(horizontal = 10.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Icon(Icons.Rounded.Description, contentDescription = null, tint = palette.brandText, modifier = Modifier.size(18.dp))
                    Column {
                        Text(item.file.name, fontSize = 12.sp, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        val sub = when (item.status) {
                            DraftAttachmentStatus.UPLOADING -> "上传中..."
                            DraftAttachmentStatus.FAILED -> "失败，点击重试"
                            DraftAttachmentStatus.READY -> AttachmentStore.formatFileSize(item.file.size)
                        }
                        Text(
                            text = sub,
                            fontSize = 10.sp,
                            color = if (item.status == DraftAttachmentStatus.FAILED) palette.error else palette.labelTertiary,
                            maxLines = 1,
                        )
                    }
                }
            }

            if (item.status == DraftAttachmentStatus.UPLOADING) {
                Box(
                    modifier = Modifier
                        .matchParentSize()
                        .background(Color.Black.copy(alpha = 0.35f)),
                    contentAlignment = Alignment.Center,
                ) {
                    CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp, color = Color.White)
                }
            } else if (item.status == DraftAttachmentStatus.FAILED) {
                Box(
                    modifier = Modifier
                        .matchParentSize()
                        .background(Color.Red.copy(alpha = 0.30f))
                        .clickable(onClick = onRetry),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(Icons.Rounded.Refresh, contentDescription = "重试", tint = Color.White, modifier = Modifier.size(20.dp))
                }
            }
        }

        Box(
            modifier = Modifier
                .align(Alignment.TopEnd)
                .offset(x = 4.dp, y = (-4).dp)
                .size(18.dp)
                .clip(CircleShape)
                .background(Color.Black.copy(alpha = 0.65f))
                .clickable(onClick = onRemove),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                if (LocalNuwaClassicUi.current) ClassicWebViewIcons.CloseFill14 else Icons.Rounded.Close,
                contentDescription = "移除",
                tint = Color.White,
                modifier = Modifier.size(if (LocalNuwaClassicUi.current) 12.dp else 11.dp),
            )
        }
    }
}

/** 附件抽屉顶部最近相册 72dp 缩略图快选瓦片（带右上角勾选徽标与弹簧按压反馈）。 */
@Composable
private fun RecentPhotoTile(
    item: RecentPhotoItem,
    selected: Boolean,
    attachmentStore: AttachmentStore,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    var bmp by remember(item.id) { mutableStateOf<Bitmap?>(null) }

    LaunchedEffect(item.id) {
        bmp = attachmentStore.loadRecentPhotoThumbnail(item, 180)
    }

    Box(
        modifier = Modifier
            .size(72.dp)
            .nuwaTactilePress(pressedScale = 0.93f)
            .clip(RoundedCornerShape(12.dp))
            .background(palette.controlFill)
            .clickable(onClick = onClick),
    ) {
        bmp?.let {
            Image(
                bitmap = it.asImageBitmap(),
                contentDescription = item.displayName,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )
        }
        Box(
            modifier = Modifier
                .align(Alignment.TopEnd)
                .padding(5.dp)
                .size(20.dp)
                .clip(CircleShape)
                .background(if (selected) palette.brand else Color.Black.copy(alpha = 0.32f))
                .border(1.4.dp, Color.White, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            if (selected) {
                Icon(Icons.Rounded.Check, contentDescription = null, tint = Color.White, modifier = Modifier.size(12.dp))
            }
        }
    }
}

/** 附件抽屉底部“拍照 / 相册 / 文件”等宽操作磁贴。 */
@Composable
private fun AttachmentActionTile(
    label: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = modifier
            .heightIn(min = 76.dp)
            .clip(RoundedCornerShape(16.dp))
            .background(palette.controlFill)
            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
            .nuwaTactileClickable(pressedScale = 0.94f, onClick = onClick)
            .padding(horizontal = 6.dp, vertical = 10.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(7.dp, Alignment.CenterVertically),
    ) {
        Icon(icon, contentDescription = label, tint = palette.labelPrimary, modifier = Modifier.size(22.dp))
        Text(label, fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun NuwaCircledPlusIcon(
    tint: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier) {
        val stroke = 1.65.dp.toPx()
        val ringDiameter = minOf(size.minDimension, 23.5.dp.toPx())
        val r = (ringDiameter - stroke) / 2f
        val c = center
        drawCircle(color = tint, radius = r, center = c, style = Stroke(width = stroke))
        val arm = r * 0.43f
        drawLine(color = tint, start = Offset(c.x - arm, c.y), end = Offset(c.x + arm, c.y), strokeWidth = stroke, cap = StrokeCap.Round)
        drawLine(color = tint, start = Offset(c.x, c.y - arm), end = Offset(c.x, c.y + arm), strokeWidth = stroke, cap = StrokeCap.Round)
    }
}

@Composable
private fun NuwaCircledVoiceWaveIcon(
    tint: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier) {
        val stroke = 1.65.dp.toPx()
        val ringDiameter = minOf(size.minDimension, 23.5.dp.toPx())
        val r = (ringDiameter - stroke) / 2f
        val c = center
        drawCircle(color = tint, radius = r, center = c, style = Stroke(width = stroke))

        // Iconic "(·))" dot + 2 right-facing soundwave arcs inside 23.5.dp ring (centered in 30.dp button)
        val originX = c.x - r * 0.34f
        drawCircle(color = tint, radius = stroke * 0.60f, center = Offset(originX, c.y))

        val r1 = r * 0.36f
        drawArc(
            color = tint,
            startAngle = -42f,
            sweepAngle = 84f,
            useCenter = false,
            topLeft = Offset(originX - r1, c.y - r1),
            size = Size(r1 * 2f, r1 * 2f),
            style = Stroke(width = stroke * 0.90f, cap = StrokeCap.Round),
        )

        val r2 = r * 0.66f
        drawArc(
            color = tint,
            startAngle = -44f,
            sweepAngle = 88f,
            useCenter = false,
            topLeft = Offset(originX - r2, c.y - r2),
            size = Size(r2 * 2f, r2 * 2f),
            style = Stroke(width = stroke * 0.90f, cap = StrokeCap.Round),
        )
    }
}

@Composable
private fun NuwaCircledKeyboardIcon(
    tint: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier) {
        val stroke = 1.65.dp.toPx()
        val ringDiameter = minOf(size.minDimension, 23.5.dp.toPx())
        val r = (ringDiameter - stroke) / 2f
        val c = center
        drawCircle(color = tint, radius = r, center = c, style = Stroke(width = stroke))

        // Crisp keypad grid (2 rows x 4 dots) + bottom spacebar line inside 23.5.dp circle ring
        val keyRadius = 0.95.dp.toPx()
        val colStep = r * 0.28f
        val row1Y = c.y - r * 0.24f
        val row2Y = c.y + r * 0.02f
        for (col in 0 until 4) {
            val kx = c.x + (col - 1.5f) * colStep
            drawCircle(color = tint, radius = keyRadius, center = Offset(kx, row1Y))
            drawCircle(color = tint, radius = keyRadius, center = Offset(kx, row2Y))
        }
        val barHalfW = r * 0.34f
        val barY = c.y + r * 0.31f
        drawRoundRect(
            color = tint,
            topLeft = Offset(c.x - barHalfW, barY - stroke * 0.44f),
            size = Size(barHalfW * 2f, stroke * 0.88f),
            cornerRadius = CornerRadius(stroke * 0.44f, stroke * 0.44f),
        )
    }
}
