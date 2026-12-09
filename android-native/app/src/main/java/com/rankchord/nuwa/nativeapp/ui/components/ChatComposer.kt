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
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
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
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.ArrowUpward
import androidx.compose.material.icons.rounded.AttachFile
import androidx.compose.material.icons.rounded.CameraAlt
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.PhotoLibrary
import androidx.compose.material.icons.rounded.Psychology
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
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
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.DraftAttachment
import com.rankchord.nuwa.nativeapp.model.DraftAttachmentStatus
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.RecentPhotoItem
import com.rankchord.nuwa.nativeapp.service.SpeechUiState
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import kotlin.math.abs
import kotlin.math.sin

@Composable
fun ChatComposer(
    text: String,
    attachments: List<DraftAttachment>,
    thinkingEnabled: Boolean,
    searchEnabled: Boolean,
    isAttachmentPanelOpen: Boolean,
    locale: AppLocale,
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
    onStartVoice: () -> Unit,
    onFinishVoice: () -> Unit,
    onCancelVoice: () -> Unit,
    onPickCamera: () -> Unit,
    onPickGallery: () -> Unit,
    onPickFiles: () -> Unit,
    onPickRecentPhoto: (RecentPhotoItem) -> Unit,
    onRetryAttachment: (String) -> Unit,
    onRemoveAttachment: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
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

    // Clear composer text field focus automatically when user collapses the IME via system back / keyboard down arrow
    val imeVisible = WindowInsets.ime.getBottom(density) > 0
    var wasImeVisible by remember { mutableStateOf(false) }
    LaunchedEffect(imeVisible) {
        if (wasImeVisible && !imeVisible) {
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
            .windowInsetsPadding(WindowInsets.navigationBars.union(WindowInsets.ime)),
        contentAlignment = Alignment.BottomCenter,
    ) {
        Column(
            modifier = Modifier
                .widthIn(max = 680.dp)
                .fillMaxWidth()
                .padding(horizontal = 16.dp)
                .padding(top = 6.dp, bottom = 10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            // Main floating 28dp rounded glass composer card
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .nuwaGlassSurface(palette, shape = RoundedCornerShape(28.dp), elevation = 10.dp)
                    .padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                // Row 1: Draft attachments strip
                if (attachments.isNotEmpty()) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .horizontalScroll(rememberScrollState())
                            .padding(top = 2.dp),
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

                // Row 2: Recording spectrum OR multiline text input
                if (speechState.isRecording) {
                    VoiceSpectrumBar(
                        audioLevel = speechState.audioLevel,
                        seconds = speechState.recordingSeconds,
                        onCancel = onCancelVoice,
                    )
                } else {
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
                            lineHeight = 23.sp,
                        ),
                        cursorBrush = SolidColor(palette.brand),
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 38.dp)
                            .padding(horizontal = 6.dp, vertical = 2.dp),
                        decorationBox = { inner ->
                            Box(contentAlignment = Alignment.TopStart) {
                                if (text.isEmpty()) {
                                    Text(
                                        text = L10n.t("placeholder", locale),
                                        fontSize = 16.sp,
                                        color = palette.labelTertiary,
                                    )
                                }
                                inner()
                            }
                        },
                    )
                }

                // Row 3: Bottom control bar
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    // Left toggle pills: DeepThink & Smart Search (flex container so right circular buttons NEVER squish!)
                    Row(
                        modifier = Modifier
                            .weight(1f)
                            .horizontalScroll(rememberScrollState()),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        ComposerTogglePill(
                            label = L10n.t("thinking", locale),
                            icon = Icons.Rounded.Psychology,
                            selected = thinkingEnabled,
                            onClick = {
                                if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                onToggleThinking()
                            },
                        )
                        ComposerTogglePill(
                            label = L10n.t("search", locale),
                            icon = Icons.Rounded.Language,
                            selected = searchEnabled,
                            onClick = {
                                if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                onToggleSearch()
                            },
                        )
                    }

                    // Right action cluster: [+] + single morphing circular button (Voice <-> Send <-> Stop)
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        val showAttachmentBtn = !speechState.isRecording && !speechState.isTranscribing
                        if (showAttachmentBtn) {
                            Box(
                                modifier = Modifier
                                    .requiredSize(34.dp)
                                    .clip(CircleShape)
                                    .clickable { onToggleAttachmentPanel(!isAttachmentPanelOpen) },
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.Add,
                                    contentDescription = "附件",
                                    tint = if (isAttachmentPanelOpen) palette.brandText else palette.labelPrimary,
                                    modifier = Modifier
                                        .size(23.dp)
                                        .rotate(plusRotation),
                                )
                            }
                        }

                        val primaryAction = when {
                            isGenerating -> ComposerPrimaryAction.STOP
                            speechState.isRecording -> ComposerPrimaryAction.RECORDING_DONE
                            speechState.isTranscribing -> ComposerPrimaryAction.TRANSCRIBING
                            canSend -> ComposerPrimaryAction.SEND
                            else -> ComposerPrimaryAction.VOICE
                        }
                        val filledAction = primaryAction == ComposerPrimaryAction.SEND ||
                            primaryAction == ComposerPrimaryAction.STOP ||
                            primaryAction == ComposerPrimaryAction.RECORDING_DONE
                        val actionBg by animateColorAsState(
                            targetValue = if (filledAction) palette.brand else Color.Transparent,
                            animationSpec = tween(200),
                            label = "primaryActionBg",
                        )

                        Box(
                            modifier = Modifier
                                .requiredSize(34.dp)
                                .clip(CircleShape)
                                .background(actionBg)
                                .clickable(enabled = primaryAction != ComposerPrimaryAction.TRANSCRIBING) {
                                    when (primaryAction) {
                                        ComposerPrimaryAction.STOP -> onStop()
                                        ComposerPrimaryAction.RECORDING_DONE -> onFinishVoice()
                                        ComposerPrimaryAction.SEND -> onSend()
                                        ComposerPrimaryAction.VOICE -> onStartVoice()
                                        ComposerPrimaryAction.TRANSCRIBING -> Unit
                                    }
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            AnimatedContent(
                                targetState = primaryAction,
                                transitionSpec = {
                                    (scaleIn(
                                        initialScale = 0.6f,
                                        animationSpec = spring(dampingRatio = 0.72f, stiffness = Spring.StiffnessMedium),
                                    ) + fadeIn(tween(150))) togetherWith
                                        (scaleOut(targetScale = 0.6f, animationSpec = tween(120)) + fadeOut(tween(120)))
                                },
                                label = "voiceToSendMorph",
                            ) { action ->
                                when (action) {
                                    ComposerPrimaryAction.STOP -> {
                                        Icon(Icons.Rounded.Stop, contentDescription = "停止生成", tint = Color.White, modifier = Modifier.size(16.dp))
                                    }
                                    ComposerPrimaryAction.RECORDING_DONE -> {
                                        Icon(Icons.Rounded.Check, contentDescription = "完成语音", tint = Color.White, modifier = Modifier.size(18.dp))
                                    }
                                    ComposerPrimaryAction.TRANSCRIBING -> {
                                        CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp, color = palette.brand)
                                    }
                                    ComposerPrimaryAction.SEND -> {
                                        Icon(Icons.Rounded.ArrowUpward, contentDescription = "发送", tint = Color.White, modifier = Modifier.size(18.dp))
                                    }
                                    ComposerPrimaryAction.VOICE -> {
                                        Icon(Icons.Rounded.GraphicEq, contentDescription = "语音输入", tint = palette.labelPrimary, modifier = Modifier.size(21.dp))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Expandable 24dp Attachment Drawer Panel
            AnimatedVisibility(
                visible = isAttachmentPanelOpen,
                enter = expandVertically() + fadeIn(),
                exit = shrinkVertically() + fadeOut(),
            ) {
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
                                    .clickable {
                                        photoPermLauncher.launch(requiredGalleryPermissions())
                                    }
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
                                for (photo in recentPhotos) {
                                    RecentPhotoTile(
                                        item = photo,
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
                            icon = Icons.Rounded.CameraAlt,
                            onClick = onPickCamera,
                            modifier = Modifier.weight(1f),
                        )
                        AttachmentActionTile(
                            label = L10n.t("uploadGallery", locale),
                            icon = Icons.Rounded.PhotoLibrary,
                            onClick = onPickGallery,
                            modifier = Modifier.weight(1f),
                        )
                        AttachmentActionTile(
                            label = L10n.t("uploadDocument", locale),
                            icon = Icons.Rounded.AttachFile,
                            onClick = onPickFiles,
                            modifier = Modifier.weight(1f),
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun ComposerTogglePill(
    label: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .heightIn(min = 34.dp)
            .nuwaPillSurface(palette, selected = selected)
            .clickable(onClick = onClick)
            .padding(horizontal = 11.dp, vertical = 6.5.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = if (selected) palette.brandText else palette.labelPrimary,
            modifier = Modifier.size(15.dp),
        )
        Text(
            text = label,
            fontSize = 13.5.sp,
            fontWeight = FontWeight.Medium,
            color = if (selected) palette.brandText else palette.labelPrimary,
            maxLines = 1,
            softWrap = false,
        )
    }
}

private enum class ComposerPrimaryAction {
    VOICE,
    RECORDING_DONE,
    TRANSCRIBING,
    SEND,
    STOP,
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

@Composable
private fun VoiceSpectrumBar(
    audioLevel: Float,
    seconds: Int,
    onCancel: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 40.dp)
            .padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Box(
            modifier = Modifier
                .size(28.dp)
                .clip(CircleShape)
                .background(palette.controlFill)
                .clickable(onClick = onCancel),
            contentAlignment = Alignment.Center,
        ) {
            Icon(Icons.Rounded.Close, contentDescription = "取消录音", tint = palette.labelSecondary, modifier = Modifier.size(14.dp))
        }

        Row(
            modifier = Modifier.weight(1f),
            horizontalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterHorizontally),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            for (i in 0 until 18) {
                val factor = (0.55f + 0.45f * abs(sin(i * 0.65 + seconds * 1.4)).toFloat())
                val h = (6f + 22f * audioLevel.coerceIn(0.1f, 1f) * factor).dp
                Box(
                    modifier = Modifier
                        .width(3.dp)
                        .height(h)
                        .clip(CircleShape)
                        .background(palette.brand)
                )
            }
        }

        Text(
            text = "录音中 ${seconds}s",
            fontSize = 12.sp,
            color = palette.labelSecondary,
            style = TextStyle(fontFeatureSettings = "tnum"),
        )
    }
}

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
                        .height(56.dp)
                        .widthIn(max = 160.dp)
                        .padding(horizontal = 10.dp),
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
            Icon(Icons.Rounded.Close, contentDescription = "移除", tint = Color.White, modifier = Modifier.size(11.dp))
        }
    }
}

@Composable
private fun RecentPhotoTile(
    item: RecentPhotoItem,
    attachmentStore: AttachmentStore,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    var bmp by remember(item.id) { mutableStateOf<Bitmap?>(null) }
    var picked by remember(item.id) { mutableStateOf(false) }

    LaunchedEffect(item.id) {
        bmp = attachmentStore.loadRecentPhotoThumbnail(item, 180)
    }

    Box(
        modifier = Modifier
            .size(72.dp)
            .clip(RoundedCornerShape(12.dp))
            .background(palette.controlFill)
            .clickable {
                picked = true
                onClick()
            },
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
                .background(if (picked) palette.brand else Color.Black.copy(alpha = 0.32f))
                .border(1.4.dp, Color.White, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            if (picked) {
                Icon(Icons.Rounded.Check, contentDescription = null, tint = Color.White, modifier = Modifier.size(12.dp))
            }
        }
    }
}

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
            .height(76.dp)
            .clip(RoundedCornerShape(16.dp))
            .background(palette.controlFill)
            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
            .clickable(onClick = onClick),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(7.dp, Alignment.CenterVertically),
    ) {
        Icon(icon, contentDescription = label, tint = palette.labelPrimary, modifier = Modifier.size(22.dp))
        Text(label, fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelSecondary)
    }
}
