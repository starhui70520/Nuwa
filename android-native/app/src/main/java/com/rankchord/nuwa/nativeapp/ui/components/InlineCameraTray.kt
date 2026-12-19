package com.rankchord.nuwa.nativeapp.ui.components

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.provider.Settings
import android.view.MotionEvent
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageCapture
import androidx.camera.core.ImageCaptureException
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CameraAlt
import androidx.compose.material.icons.rounded.Cameraswitch
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.FlashAuto
import androidx.compose.material.icons.rounded.FlashOff
import androidx.compose.material.icons.rounded.FlashOn
import androidx.compose.material.icons.rounded.MoreHoriz
import androidx.compose.material.icons.rounded.PhotoCamera
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 模块职责：聊天输入栏下方内嵌停靠的 28dp 圆角实时 CameraX 取景器、点按测光对焦与冻结样张审阅托盘（Inline CameraX Viewfinder & Review Tray）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatComposer] 在用户点击附件面板中的“相机”磁贴时展开本组件，并托管 `capturedPhoto` 状态。
 * - 状态切换：实时预览态（CameraX `Preview` + `ImageCapture`、点按 AF/AE 测光对焦框、前后置切换、闪光灯三态循环、转全屏系统相机） <->
 *   冻结审阅态（展示 EXIF 摆正降采样后的样张，“重拍”回到实时预览，“使用照片”回传 JPEG 字节流加入草稿）。
 *
 * UI线程、硬件生命周期与手势阻尼约束：
 * - 采用 `PreviewView.ImplementationMode.COMPATIBLE`（`TextureView` 管线），确保 `RoundedCornerShape(28.dp)` 在所有 Android GPU 上均能无黑边裁切实时画面。
 * - `DisposableEffect` 仅在拥有相机权限且处于实时取景态（`capturedPhoto == null`）时绑定相机生命周期，进入样张审阅或关闭托盘时立即 `unbindAll()` 释放传感器功耗。
 * - 顶部半透明抓手支持 0.78 阻尼系数的垂直下拉手势，下拉超过 72dp 松手触发触觉反馈并收起相机托盘。
 * - 拍摄原图在 `Dispatchers.IO` 执行 `inJustDecodeBounds` 二幂次采样与 EXIF 旋转矩阵校正（上传边长上限 2048px / 86% JPEG 质量，预览位图上限 1280px），及时 `recycle()` 中间位图防 OOM。
 */

/** 内嵌相机单次拍摄并完成 EXIF 方向校正与降采样压缩后的内存照片载荷。 */
class InlineCapturedPhotoData(
    val id: String,
    val jpegBytes: ByteArray,
    val previewBitmap: Bitmap,
    val fileName: String,
)

/** 内嵌停靠式实时相机取景与照片确认托盘组件。 */
@Composable
fun InlineCameraTray(
    capturedPhoto: InlineCapturedPhotoData?,
    onCapturedPhotoChange: (InlineCapturedPhotoData?) -> Unit,
    locale: AppLocale,
    hapticEnabled: Boolean,
    onUsePhoto: (InlineCapturedPhotoData) -> Unit,
    onClose: () -> Unit,
    onOpenSystemCamera: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val configuration = LocalConfiguration.current
    val density = LocalDensity.current
    val haptics = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()

    val isEn = locale == AppLocale.EN_US
    val cardHeight = remember(configuration.screenHeightDp) {
        (configuration.screenHeightDp * 0.43f).coerceIn(284f, 376f).dp
    }
    val smokedFill = Color(0xA8211B18)

    var hasCameraPerm by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
        )
    }
    var requestedPermOnce by remember { mutableStateOf(false) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        hasCameraPerm = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
    }

    val permLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        hasCameraPerm = granted
    }

    LaunchedEffect(Unit) {
        if (!hasCameraPerm && !requestedPermOnce) {
            requestedPermOnce = true
            permLauncher.launch(Manifest.permission.CAMERA)
        }
    }

    BackHandler {
        onClose()
    }

    var lensFacing by remember { mutableIntStateOf(CameraSelector.LENS_FACING_BACK) }
    var flashMode by remember { mutableIntStateOf(ImageCapture.FLASH_MODE_OFF) }
    var hasFrontCamera by remember { mutableStateOf(true) }
    var hasBackCamera by remember { mutableStateOf(true) }
    var hasFlashUnit by remember { mutableStateOf(false) }
    var isCapturing by remember { mutableStateOf(false) }
    var shutterFlash by remember { mutableStateOf(false) }
    var showMoreMenu by remember { mutableStateOf(false) }
    var cameraError by remember { mutableStateOf<String?>(null) }

    var focusPointPx by remember { mutableStateOf<Offset?>(null) }
    var rawDragOffsetPx by remember { mutableFloatStateOf(0f) }
    val animatedDragOffsetPx by animateFloatAsState(
        targetValue = rawDragOffsetPx,
        animationSpec = spring(dampingRatio = 0.82f, stiffness = Spring.StiffnessMediumLow),
        label = "cameraTrayDrag",
    )

    // Use TextureView (COMPATIBLE) so RoundedCornerShape(28.dp) clips the live feed cleanly on all Android GPUs.
    val previewView = remember {
        PreviewView(context).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
    }
    var cameraProviderRef by remember { mutableStateOf<ProcessCameraProvider?>(null) }
    var imageCaptureRef by remember { mutableStateOf<ImageCapture?>(null) }
    var boundCameraRef by remember { mutableStateOf<Camera?>(null) }
    val activeCaptureTempFiles = remember { java.util.Collections.synchronizedSet(HashSet<String>()) }

    LaunchedEffect(context) {
        withContext(Dispatchers.IO) {
            cleanStaleInlineCameraFiles(context.cacheDir, activeCaptureTempFiles)
        }
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener(
            {
                runCatching {
                    val provider = future.get()
                    hasBackCamera = provider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)
                    hasFrontCamera = provider.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA)
                    if (!hasBackCamera && hasFrontCamera) {
                        lensFacing = CameraSelector.LENS_FACING_FRONT
                    }
                    cameraProviderRef = provider
                }.onFailure {
                    cameraError = if (isEn) "Camera is unavailable on this device" else "当前设备无法初始化相机"
                }
            },
            ContextCompat.getMainExecutor(context),
        )
    }

    DisposableEffect(context) {
        onDispose {
            val cacheRoot = context.cacheDir
            Thread {
                cleanStaleInlineCameraFiles(cacheRoot, activeCaptureTempFiles)
            }.start()
        }
    }

    // Bind CameraX only while permission is granted and we are in Live Preview mode (capturedPhoto == null).
    DisposableEffect(cameraProviderRef, lifecycleOwner, hasCameraPerm, lensFacing, capturedPhoto == null) {
        val provider = cameraProviderRef
        if (provider != null && hasCameraPerm && capturedPhoto == null) {
            runCatching {
                provider.unbindAll()
                val selector = CameraSelector.Builder().requireLensFacing(lensFacing).build()
                val preview = Preview.Builder().build().also {
                    it.surfaceProvider = previewView.surfaceProvider
                }
                val capture = ImageCapture.Builder()
                    .setCaptureMode(ImageCapture.CAPTURE_MODE_MINIMIZE_LATENCY)
                    .setFlashMode(flashMode)
                    .build()
                val camera = provider.bindToLifecycle(lifecycleOwner, selector, preview, capture)
                imageCaptureRef = capture
                boundCameraRef = camera
                hasFlashUnit = camera.cameraInfo.hasFlashUnit()
                if (!hasFlashUnit && flashMode != ImageCapture.FLASH_MODE_OFF) {
                    flashMode = ImageCapture.FLASH_MODE_OFF
                    capture.flashMode = ImageCapture.FLASH_MODE_OFF
                }
                cameraError = null
            }.onFailure {
                cameraError = if (isEn) "Unable to start camera preview" else "无法启动相机取景"
            }
        } else {
            runCatching { provider?.unbindAll() }
            imageCaptureRef = null
            boundCameraRef = null
        }

        onDispose {
            runCatching { provider?.unbindAll() }
        }
    }

    LaunchedEffect(flashMode) {
        imageCaptureRef?.flashMode = flashMode
    }

    LaunchedEffect(focusPointPx) {
        if (focusPointPx != null) {
            delay(850L)
            focusPointPx = null
        }
    }

    val dismissThresholdPx = with(density) { 72.dp.toPx() }

    Box(
        modifier = modifier
            .fillMaxWidth()
            .height(cardHeight)
            .offset { IntOffset(0, animatedDragOffsetPx.roundToInt().coerceAtLeast(0)) }
            .shadow(16.dp, RoundedCornerShape(28.dp))
            .clip(RoundedCornerShape(28.dp))
            .background(Color.Black)
            .border(0.75.dp, Color.White.copy(alpha = 0.14f), RoundedCornerShape(28.dp)),
    ) {
        if (capturedPhoto != null) {
            // State 2: Frozen Captured Photo Review
            Image(
                bitmap = capturedPhoto.previewBitmap.asImageBitmap(),
                contentDescription = capturedPhoto.fileName,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )

            Box(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    .height(96.dp)
                    .background(
                        Brush.verticalGradient(
                            colors = listOf(Color.Transparent, Color.Black.copy(alpha = 0.34f))
                        )
                    ),
            )

            Row(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    .padding(horizontal = 20.dp, vertical = 18.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // Bottom-left: Retake ("重拍")
                Box(
                    modifier = Modifier
                        .height(46.dp)
                        .clip(CircleShape)
                        .background(Color(0xB8291F1A))
                        .border(0.75.dp, Color.White.copy(alpha = 0.14f), CircleShape)
                        .nuwaTactileClickable(pressedScale = 0.93f) {
                            if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            onCapturedPhotoChange(null)
                        }
                        .padding(horizontal = 24.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = if (isEn) "Retake" else "重拍",
                        fontSize = 16.sp,
                        fontWeight = FontWeight.Medium,
                        color = Color.White,
                    )
                }

                // Bottom-right: Use Photo ("使用照片")
                Box(
                    modifier = Modifier
                        .height(46.dp)
                        .shadow(8.dp, CircleShape)
                        .clip(CircleShape)
                        .background(Color.White)
                        .nuwaTactileClickable(pressedScale = 0.93f) {
                            if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            onUsePhoto(capturedPhoto)
                        }
                        .padding(horizontal = 24.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = if (isEn) "Use Photo" else "使用照片",
                        fontSize = 16.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = Color(0xFF141413),
                    )
                }
            }
        } else if (!hasCameraPerm) {
            // Permission Prompt / Settings Fallback inside the 28dp card
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(horizontal = 28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.CenterVertically),
            ) {
                Icon(
                    imageVector = Icons.Rounded.CameraAlt,
                    contentDescription = null,
                    tint = Color.White.copy(alpha = 0.82f),
                    modifier = Modifier.size(30.dp),
                )
                Text(
                    text = if (isEn) "Allow camera access to take photos inline" else "需要相机权限以在此处实时取景拍照",
                    fontSize = 15.sp,
                    color = Color.White.copy(alpha = 0.88f),
                    textAlign = TextAlign.Center,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color.White)
                            .nuwaTactileClickable(pressedScale = 0.94f) {
                                permLauncher.launch(Manifest.permission.CAMERA)
                            }
                            .padding(horizontal = 18.dp, vertical = 10.dp),
                    ) {
                        Text(
                            text = if (isEn) "Grant" else "授权相机",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = Color.Black,
                        )
                    }
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(smokedFill)
                            .border(0.75.dp, Color.White.copy(alpha = 0.16f), CircleShape)
                            .nuwaTactileClickable(pressedScale = 0.94f) {
                                runCatching {
                                    context.startActivity(
                                        Intent(
                                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                            Uri.fromParts("package", context.packageName, null),
                                        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    )
                                }
                            }
                            .padding(horizontal = 16.dp, vertical = 10.dp),
                    ) {
                        Text(
                            text = if (isEn) "Settings" else "系统设置",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.Medium,
                            color = Color.White,
                        )
                    }
                }
            }
        } else if (cameraError != null) {
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(horizontal = 28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically),
            ) {
                Icon(Icons.Rounded.CameraAlt, contentDescription = null, tint = Color.White.copy(alpha = 0.78f), modifier = Modifier.size(28.dp))
                Text(cameraError.orEmpty(), fontSize = 15.sp, color = Color.White.copy(alpha = 0.86f), textAlign = TextAlign.Center)
                Box(
                    modifier = Modifier
                        .clip(CircleShape)
                        .background(Color.White)
                        .nuwaTactileClickable(pressedScale = 0.94f) { onOpenSystemCamera() }
                        .padding(horizontal = 20.dp, vertical = 10.dp),
                ) {
                    Text(
                        text = if (isEn) "Open System Camera" else "打开系统相机",
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = Color.Black,
                    )
                }
            }
        } else {
            // State 1: Edge-to-Edge Live CameraX Viewfinder + Tap-to-Focus + Iconic Shutter
            AndroidView(
                factory = {
                    previewView.setOnTouchListener { v, event ->
                        if (event.action == MotionEvent.ACTION_UP) {
                            v.performClick()
                            val cam = boundCameraRef
                            if (cam != null) {
                                val pt = previewView.meteringPointFactory.createPoint(event.x, event.y)
                                val action = FocusMeteringAction.Builder(pt, FocusMeteringAction.FLAG_AF or FocusMeteringAction.FLAG_AE)
                                    .setAutoCancelDuration(3, TimeUnit.SECONDS)
                                    .build()
                                runCatching { cam.cameraControl.startFocusAndMetering(action) }
                                focusPointPx = Offset(event.x, event.y)
                            }
                        }
                        true
                    }
                    previewView
                },
                modifier = Modifier.fillMaxSize(),
            )

            focusPointPx?.let { pt ->
                val halfPx = with(density) { 26.dp.toPx() }
                Box(
                    modifier = Modifier
                        .offset { IntOffset((pt.x - halfPx).roundToInt(), (pt.y - halfPx).roundToInt()) }
                        .size(52.dp)
                        .border(1.5.dp, Color.White.copy(alpha = 0.9f), RoundedCornerShape(8.dp)),
                )
            }

            if (cameraProviderRef == null) {
                CircularProgressIndicator(
                    modifier = Modifier
                        .align(Alignment.Center)
                        .size(26.dp),
                    strokeWidth = 2.5.dp,
                    color = Color.White,
                )
            }

            // Iconic Bottom-Center Shutter Button (74dp outer translucent ring + 58dp solid white inner circle)
            Box(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = 20.dp)
                    .size(74.dp)
                    .shadow(8.dp, CircleShape)
                    .clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.28f))
                    .border(1.5.dp, Color.White.copy(alpha = 0.52f), CircleShape)
                    .nuwaTactileClickable(enabled = !isCapturing && imageCaptureRef != null, pressedScale = 0.90f) {
                        val capture = imageCaptureRef ?: return@nuwaTactileClickable
                        if (isCapturing) return@nuwaTactileClickable
                        isCapturing = true
                        if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        scope.launch {
                            shutterFlash = true
                            delay(110L)
                            shutterFlash = false
                        }

                        val tempDir = File(context.cacheDir, "inline_camera").apply { mkdirs() }
                        val tempFile = File(tempDir, "raw_${System.currentTimeMillis()}_${java.util.UUID.randomUUID().toString().take(6)}.jpg")
                        activeCaptureTempFiles.add(tempFile.absolutePath)
                        val metadata = ImageCapture.Metadata().apply {
                            isReversedHorizontal = (lensFacing == CameraSelector.LENS_FACING_FRONT)
                        }
                        val outputOptions = ImageCapture.OutputFileOptions.Builder(tempFile)
                            .setMetadata(metadata)
                            .build()

                        try {
                            capture.takePicture(
                                outputOptions,
                                ContextCompat.getMainExecutor(context),
                                object : ImageCapture.OnImageSavedCallback {
                                    override fun onImageSaved(outputFileResults: ImageCapture.OutputFileResults) {
                                        if (!scope.isActive) {
                                            activeCaptureTempFiles.remove(tempFile.absolutePath)
                                            runCatching { tempFile.delete() }
                                            isCapturing = false
                                            return
                                        }
                                        try {
                                            val job = scope.launch {
                                                val processed = withContext(Dispatchers.IO) {
                                                    decodeAndDownsampleCapturedFile(tempFile)
                                                }
                                                isCapturing = false
                                                if (processed != null) {
                                                    onCapturedPhotoChange(processed)
                                                }
                                            }
                                            job.invokeOnCompletion {
                                                activeCaptureTempFiles.remove(tempFile.absolutePath)
                                                if (tempFile.exists()) {
                                                    runCatching { tempFile.delete() }
                                                }
                                            }
                                        } catch (_: Throwable) {
                                            activeCaptureTempFiles.remove(tempFile.absolutePath)
                                            runCatching { tempFile.delete() }
                                            isCapturing = false
                                        }
                                    }

                                    override fun onError(exception: ImageCaptureException) {
                                        activeCaptureTempFiles.remove(tempFile.absolutePath)
                                        runCatching { tempFile.delete() }
                                        isCapturing = false
                                    }
                                },
                            )
                        } catch (_: Throwable) {
                            activeCaptureTempFiles.remove(tempFile.absolutePath)
                            runCatching { tempFile.delete() }
                            isCapturing = false
                        }
                    },
                contentAlignment = Alignment.Center,
            ) {
                Box(
                    modifier = Modifier
                        .size(58.dp)
                        .shadow(2.dp, CircleShape)
                        .clip(CircleShape)
                        .background(Color.White),
                )
            }
        }

        // Shutter flash overlay
        AnimatedVisibility(
            visible = shutterFlash,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier.fillMaxSize(),
        ) {
            Box(modifier = Modifier.fillMaxSize().background(Color.White.copy(alpha = 0.55f)))
        }

        // Top-center translucent white grab bar (supports drag-down to close)
        Box(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .pointerInput(Unit) {
                    detectVerticalDragGestures(
                        onVerticalDrag = { change, dragAmount ->
                            change.consume()
                            rawDragOffsetPx = (rawDragOffsetPx + dragAmount * 0.78f).coerceAtLeast(0f)
                        },
                        onDragEnd = {
                            if (rawDragOffsetPx > dismissThresholdPx) {
                                if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                rawDragOffsetPx = 0f
                                onClose()
                            } else {
                                rawDragOffsetPx = 0f
                            }
                        },
                        onDragCancel = {
                            rawDragOffsetPx = 0f
                        },
                    )
                }
                .padding(horizontal = 44.dp)
                .padding(top = 10.dp, bottom = 22.dp),
            contentAlignment = Alignment.Center,
        ) {
            Box(
                modifier = Modifier
                    .width(38.dp)
                    .height(4.5.dp)
                    .clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.86f)),
            )
        }

        // Top-left 38dp smoked dark circular Close button (✕)
        Box(
            modifier = Modifier
                .align(Alignment.TopStart)
                .padding(top = 14.dp, start = 14.dp)
                .size(38.dp)
                .clip(CircleShape)
                .background(smokedFill)
                .border(0.5.dp, Color.White.copy(alpha = 0.12f), CircleShape)
                .nuwaTactileClickable(pressedScale = 0.90f) {
                    if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    onClose()
                },
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = Icons.Rounded.Close,
                contentDescription = if (isEn) "Close camera" else "关闭相机",
                tint = Color.White,
                modifier = Modifier.size(18.dp),
            )
        }

        // Top-right 38dp smoked dark circular Options button (⋯) — shown in Live Preview
        if (capturedPhoto == null && hasCameraPerm && cameraError == null) {
            Box(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(top = 14.dp, end = 14.dp),
            ) {
                Box(
                    modifier = Modifier
                        .size(38.dp)
                        .clip(CircleShape)
                        .background(smokedFill)
                        .border(0.5.dp, Color.White.copy(alpha = 0.12f), CircleShape)
                        .nuwaTactileClickable(pressedScale = 0.90f) {
                            if (hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            showMoreMenu = true
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = Icons.Rounded.MoreHoriz,
                        contentDescription = if (isEn) "Camera options" else "相机更多选项",
                        tint = Color.White,
                        modifier = Modifier.size(20.dp),
                    )
                }

                DropdownMenu(
                    expanded = showMoreMenu,
                    onDismissRequest = { showMoreMenu = false },
                ) {
                    if (hasFrontCamera && hasBackCamera) {
                        DropdownMenuItem(
                            text = {
                                Text(
                                    if (isEn) {
                                        if (lensFacing == CameraSelector.LENS_FACING_BACK) "Switch to Front Camera" else "Switch to Back Camera"
                                    } else {
                                        if (lensFacing == CameraSelector.LENS_FACING_BACK) "切换前置镜头" else "切换后置镜头"
                                    }
                                )
                            },
                            leadingIcon = { Icon(Icons.Rounded.Cameraswitch, contentDescription = null) },
                            onClick = {
                                showMoreMenu = false
                                lensFacing = if (lensFacing == CameraSelector.LENS_FACING_BACK) {
                                    CameraSelector.LENS_FACING_FRONT
                                } else {
                                    CameraSelector.LENS_FACING_BACK
                                }
                            },
                        )
                    }

                    if (hasFlashUnit) {
                        val flashLabel = when (flashMode) {
                            ImageCapture.FLASH_MODE_AUTO -> if (isEn) "Flash: Auto" else "闪光灯：自动"
                            ImageCapture.FLASH_MODE_ON -> if (isEn) "Flash: On" else "闪光灯：已开启"
                            else -> if (isEn) "Flash: Off" else "闪光灯：已关闭"
                        }
                        val flashIcon = when (flashMode) {
                            ImageCapture.FLASH_MODE_AUTO -> Icons.Rounded.FlashAuto
                            ImageCapture.FLASH_MODE_ON -> Icons.Rounded.FlashOn
                            else -> Icons.Rounded.FlashOff
                        }
                        DropdownMenuItem(
                            text = { Text(flashLabel) },
                            leadingIcon = { Icon(flashIcon, contentDescription = null) },
                            onClick = {
                                showMoreMenu = false
                                flashMode = when (flashMode) {
                                    ImageCapture.FLASH_MODE_OFF -> ImageCapture.FLASH_MODE_AUTO
                                    ImageCapture.FLASH_MODE_AUTO -> ImageCapture.FLASH_MODE_ON
                                    else -> ImageCapture.FLASH_MODE_OFF
                                }
                            },
                        )
                    }

                    DropdownMenuItem(
                        text = { Text(if (isEn) "Full-Screen System Camera" else "使用全屏系统相机") },
                        leadingIcon = { Icon(Icons.Rounded.PhotoCamera, contentDescription = null) },
                        onClick = {
                            showMoreMenu = false
                            onOpenSystemCamera()
                        },
                    )
                }
            }
        }
    }
}

/**
 * 在后台线程解码相机拍摄的临时 JPEG 文件：读取 EXIF 朝向并合成旋转/镜像与缩放矩阵，输出不超 2048px 的压缩 JPEG 字节流及不超 1280px 的预览位图，最后在 `finally` 中删除磁盘临时原片。
 */
private fun decodeAndDownsampleCapturedFile(tempFile: File): InlineCapturedPhotoData? {
    try {
        if (!tempFile.exists() || tempFile.length() <= 0L) return null

        val exif = ExifInterface(tempFile.absolutePath)
        val orientation = exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)

        val boundsOpts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(tempFile.absolutePath, boundsOpts)
        val rawW = boundsOpts.outWidth
        val rawH = boundsOpts.outHeight
        if (rawW <= 0 || rawH <= 0) return null

        val maxUploadSide = 2048
        var sampleSize = 1
        while (max(rawW / sampleSize, rawH / sampleSize) > maxUploadSide * 2) {
            sampleSize *= 2
        }

        val decodeOpts = BitmapFactory.Options().apply {
            inSampleSize = sampleSize
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val sampled = BitmapFactory.decodeFile(tempFile.absolutePath, decodeOpts) ?: return null

        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> {
                matrix.setRotate(180f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.setRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.setRotate(-90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(-90f)
        }

        val postRotW = if (orientation == ExifInterface.ORIENTATION_ROTATE_90 ||
            orientation == ExifInterface.ORIENTATION_ROTATE_270 ||
            orientation == ExifInterface.ORIENTATION_TRANSPOSE ||
            orientation == ExifInterface.ORIENTATION_TRANSVERSE
        ) sampled.height else sampled.width
        val postRotH = if (postRotW == sampled.height) sampled.width else sampled.height

        val scale = minOf(1f, maxUploadSide.toFloat() / max(postRotW, postRotH).toFloat())
        if (scale < 0.999f) {
            matrix.postScale(scale, scale)
        }

        val uploadBitmap = if (!matrix.isIdentity) {
            Bitmap.createBitmap(sampled, 0, 0, sampled.width, sampled.height, matrix, true).also {
                if (it !== sampled) sampled.recycle()
            }
        } else {
            sampled
        }

        val jpegOut = ByteArrayOutputStream()
        uploadBitmap.compress(Bitmap.CompressFormat.JPEG, 86, jpegOut)
        val jpegBytes = jpegOut.toByteArray()
        if (jpegBytes.isEmpty()) {
            uploadBitmap.recycle()
            return null
        }

        val maxPreviewSide = 1280
        val upMax = max(uploadBitmap.width, uploadBitmap.height)
        val previewBitmap = if (upMax > maxPreviewSide) {
            val ratio = maxPreviewSide.toFloat() / upMax.toFloat()
            val pw = (uploadBitmap.width * ratio).roundToInt().coerceAtLeast(1)
            val ph = (uploadBitmap.height * ratio).roundToInt().coerceAtLeast(1)
            Bitmap.createScaledBitmap(uploadBitmap, pw, ph, true).also {
                if (it !== uploadBitmap) uploadBitmap.recycle()
            }
        } else {
            uploadBitmap
        }

        val fileName = "camera_${System.currentTimeMillis()}.jpg"
        return InlineCapturedPhotoData(
            id = UUID.randomUUID().toString(),
            jpegBytes = jpegBytes,
            previewBitmap = previewBitmap,
            fileName = fileName,
        )
    } catch (_: Throwable) {
        return null
    } finally {
        runCatching { tempFile.delete() }
    }
}

/** 清理 `cacheDir/inline_camera` 下未处于活跃快门写入集合中的残留临时照片文件。 */
private fun cleanStaleInlineCameraFiles(cacheDir: File, activePaths: Set<String>) {
    runCatching {
        val dir = File(cacheDir, "inline_camera")
        if (!dir.isDirectory) return
        val children = dir.listFiles() ?: return
        for (f in children) {
            if (f.isFile && f.absolutePath !in activePaths) {
                runCatching { f.delete() }
            }
        }
    }
}
