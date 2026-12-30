package com.rankchord.nuwa.nativeapp.ui.screens

import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ShortText
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.outlined.Api
import androidx.compose.material.icons.outlined.AutoAwesome
import androidx.compose.material.icons.outlined.Bookmarks
import androidx.compose.material.icons.outlined.CheckCircleOutline
import androidx.compose.material.icons.outlined.CloudDownload
import androidx.compose.material.icons.outlined.CloudQueue
import androidx.compose.material.icons.outlined.CollectionsBookmark
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.DateRange
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.ExpandLess
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material.icons.outlined.Feedback
import androidx.compose.material.icons.outlined.FileOpen
import androidx.compose.material.icons.outlined.FolderZip
import androidx.compose.material.icons.outlined.Groups
import androidx.compose.material.icons.outlined.History
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.LocationCity
import androidx.compose.material.icons.outlined.LocationOn
import androidx.compose.material.icons.outlined.Map
import androidx.compose.material.icons.outlined.Palette
import androidx.compose.material.icons.outlined.Psychology
import androidx.compose.material.icons.outlined.Restore
import androidx.compose.material.icons.outlined.SettingsVoice
import androidx.compose.material.icons.outlined.Tune
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.Vibration
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.BiasAlignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.input.pointer.util.addPointerInputChange
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.BuildConfig
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.NuwaVisualTier
import com.rankchord.nuwa.nativeapp.model.ProviderDraft
import com.rankchord.nuwa.nativeapp.model.ProviderPreset
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.TtsVoice
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.UserLocation
import com.rankchord.nuwa.nativeapp.model.VisualEffectMode
import com.rankchord.nuwa.nativeapp.network.ReleaseHistoryItem
import com.rankchord.nuwa.nativeapp.ui.components.ApiVerification
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.components.copyToClipboard
import com.rankchord.nuwa.nativeapp.ui.theme.DeepSeekLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaGesturePhysics
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable
import com.rankchord.nuwa.nativeapp.viewmodel.ChatUiState
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import com.rankchord.nuwa.nativeapp.viewmodel.MemoryAccess
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * 设置中心包含账号、数据、显示、交互、对话、语音和支持。宽屏按内容分栏，文章和选择器限制阅读宽度。
 *
 * 状态流与事件调用链：
 * - 上游状态：订阅 `ChatViewModel.uiState`、`creationStudioState`、`toastState` 以及 `AppLogStore.logs`。
 * - 下游事件：偏好修改经 `viewModel.updateSettings`、`switchUiStyle`、`setGlobalAutoCompact` 与 `MemoryAccess` 路由指纹授权落盘；
 *   凭据管理经 `ApiVerification` 单飞门控调用 `saveAndVerifyApiKey`、`switchAuthMode`、`logoutRankChordAccount` / `logoutDeepSeekAccount`；
 *   OAuth 授权、一键迁移 WebView、SAF 文件导入导出与 PDF 账单分享通过回调委托宿主层执行。
 *
 * UI线程/手势阻尼/重组性能约束：
 * - 屏幕坐标静止手势层：下拉关闭手势挂载在 `graphicsLayer { translationY }` 之外的静止 `Box`（`PointerEventPass.Initial`），
 *   结合顶部导航区被动标记 `startedInHeader` 与 `16dp` 内部滚动棘轮（`detentLatchPx` + `NestedScrollConnection` 拦截触顶非用户惯性），
 *   消除移动容器逆变换导致的位移减半与 `VelocityTracker` 速度坍缩。
 * - 凭据防泄漏不变量：`AccountSettingsSubpage` 修改 Base URL 或切换协议时通过 `ProviderDraft.canCarryKeyTo` 校验主机归属，跨提供商自动清空草稿 `apiKey`。
 * - 自适应排版与弹层定位：`SettingsDropdownHost` 基于 `localBoundingBoxOf` 与 `computeSettingsDropdownPlacement` 实现右对齐及上下空间翻转；
 *   模板、协议、动效和反馈分类共用同一菜单，长文本由 SettingsLabels 换行显示。
 */

/**
 * 设置中心全屏抽屉式宿主视图。
 *
 * 自带弹簧入场/退场动画、屏幕空间 `1:1` 下拉跟手阻尼、页面间水平滑动导航、抽屉内悬浮 Toast、
 * 一键迁移方式选择器、全局悬浮下拉菜单层以及退出登录/清空数据/分享链接导入等确认弹窗。
 */
@Composable
fun SettingsScreenDialog(
    viewModel: ChatViewModel,
    initialPage: SettingsPage,
    onDismiss: () -> Unit,
    onOpenRankChordLogin: () -> Unit,
    onOpenRankChordProfile: () -> Unit,
    onLaunchDeepSeekOAuth: () -> Unit,
    onLaunchOneClickMigration: (clearSession: Boolean, forceReExport: Boolean) -> Unit,
    onPickImportFile: () -> Unit,
    onRequestExportAll: () -> Unit,
    onRequestExportStudioAll: () -> Unit = {},
    onSharePdf: (String, ByteArray) -> Unit,
    onSavePdf: (String, ByteArray) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val state by viewModel.uiState.collectAsState()
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val context = LocalContext.current
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    val locale = state.settings.locale

    var page by rememberSaveable(initialPage) { mutableStateOf(initialPage) }
    val english = locale == AppLocale.EN_US
    val homeScroll = rememberScrollState()
    val chatScroll = rememberScrollState()
    val aboutScroll = rememberScrollState()
    var requestedStyle by rememberSaveable { mutableStateOf<UiStyle?>(null) }
    var showAutoCompactCaution by remember { mutableStateOf(false) }
    var showSignOutConfirm by remember { mutableStateOf(false) }
    var showClearAllConfirm by remember { mutableStateOf(false) }
    var showDisableAllCompactionsConfirm by remember { mutableStateOf(false) }
    var showMigrationChooser by remember { mutableStateOf(false) }
    var showShareLinkDialog by remember { mutableStateOf(false) }

    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    val dropdownHost = remember { SettingsDropdownHost() }

    LaunchedEffect(page) {
        dropdownHost.close()
    }

    val pageTitle = page.title(locale)

    // Authentic iOS-style bottom sheet drawer progress (0f = fully open, 1f = dismissed off-bottom)
    val sheetDismissProgress = remember { Animatable(1f) }
    var closing by remember { mutableStateOf(false) }
    var sheetAnimJob by remember { mutableStateOf<Job?>(null) }

    LaunchedEffect(Unit) {
        sheetDismissProgress.animateTo(
            targetValue = 0f,
            animationSpec = spring(
                dampingRatio = Spring.DampingRatioNoBouncy,
                stiffness = 460f,
            ),
        )
    }

    fun dismissSmoothly(initialVelocity: Float = 0f) {
        if (closing) return
        dropdownHost.close()
        closing = true
        sheetAnimJob?.cancel()
        sheetAnimJob = scope.launch {
            sheetDismissProgress.animateTo(
                targetValue = 1f,
                animationSpec = spring(
                    dampingRatio = Spring.DampingRatioNoBouncy,
                    stiffness = 460f,
                ),
                initialVelocity = initialVelocity,
            )
            onDismiss()
        }
    }

    fun snapBackSmoothly(initialVelocity: Float = 0f) {
        if (closing) return
        sheetAnimJob?.cancel()
        sheetAnimJob = scope.launch {
            sheetDismissProgress.animateTo(
                targetValue = 0f,
                animationSpec = spring(
                    dampingRatio = Spring.DampingRatioNoBouncy,
                    stiffness = 460f,
                ),
                initialVelocity = initialVelocity,
            )
        }
    }

    BackHandler(enabled = !closing) {
        when {
            dropdownHost.active != null -> dropdownHost.close()
            page != SettingsPage.ROOT -> page = page.parent ?: SettingsPage.ROOT
            else -> dismissSmoothly()
        }
    }

    BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
        val compactHeader = maxHeight < 500.dp && maxWidth > maxHeight
        val about = remember(maxWidth, maxHeight, density.fontScale) {
            aboutLayout(maxWidth.value, maxHeight.value, density.fontScale)
        }
        val fullHeightPx = with(density) { maxHeight.toPx().coerceAtLeast(1f) }
        val detentLatchPx = with(density) { 16.dp.toPx() }
        val sheetShape = remember(classicUi) { RoundedCornerShape(topStart = if (classicUi) 24.dp else 28.dp, topEnd = if (classicUi) 24.dp else 28.dp) }

        // Stationary screen-space gesture controller (OUTSIDE `graphicsLayer { translationY }`!):
        // Eliminates Compose's inverse-transform oscillation where translating a scrollable container
        // halves drag travel and collapses nested-scroll VelocityTracker velocity.
        val screenTrack = remember {
            object {
                val velocityTracker = VelocityTracker()
                var startedInHeader = false
                var activeScrollPxProvider: () -> Int = { 0 }
            }
        }

        // Top detent state: genuine inner scrolling (>16dp) catches cleanly at scroll top without
        // accidentally closing; pulling down from at/near top transfers seamlessly to stationary 1:1 drag!
        val detentState = remember {
            object {
                var innerConsumedPx = 0f
                var innerScrolledThisGesture = false
            }
        }
        val sheetNestedScroll = remember(detentLatchPx) {
            object : NestedScrollConnection {
                override fun onPostScroll(
                    consumed: Offset,
                    available: Offset,
                    source: NestedScrollSource,
                ): Offset {
                    if (kotlin.math.abs(consumed.y) > 0.5f) {
                        detentState.innerConsumedPx += kotlin.math.abs(consumed.y)
                        if (detentState.innerConsumedPx >= detentLatchPx) {
                            detentState.innerScrolledThisGesture = true
                        }
                    }
                    // Swallow fling inertia at top so fast upward scrolls stop crisply at scroll = 0
                    if (available.y > 0f && source != NestedScrollSource.UserInput) {
                        return Offset(0f, available.y)
                    }
                    return Offset.Zero
                }
            }
        }

        // Outer stationary gesture wrapper: owns pull-to-dismiss in pure screen coordinates with 120Hz velocity!
        Box(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(fullHeightPx, detentLatchPx) {
                    val touchSlop = viewConfiguration.touchSlop
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                        screenTrack.startedInHeader = false
                        screenTrack.velocityTracker.resetTracking()
                        screenTrack.velocityTracker.addPointerInputChange(down)
                        detentState.innerConsumedPx = 0f
                        detentState.innerScrolledThisGesture = false

                        val pointerId = down.id
                        val downPos = down.position
                        val scrollAtDownPx = screenTrack.activeScrollPxProvider()
                        var dragCaptured = false
                        var anchorY = downPos.y
                        var anchorProgress = sheetDismissProgress.value

                        // Entrance and snap-back use the same offset as dragging. A tap must
                        // not capture their in-flight progress or trigger dismissal on pointer up.
                        var lastChange: androidx.compose.ui.input.pointer.PointerInputChange? = null
                        while (true) {
                            val ev = awaitPointerEvent(PointerEventPass.Initial)
                            val ch = ev.changes.firstOrNull { it.id == pointerId }
                            lastChange = ch
                            if (ch == null || !ch.pressed) break

                            screenTrack.velocityTracker.addPointerInputChange(ch)
                            val canDrag = !closing && !showMigrationChooser && dropdownHost.active == null
                            if (!canDrag) continue

                            if (dragCaptured) {
                                val rawProgress = anchorProgress + (ch.position.y - anchorY) / fullHeightPx
                                if (rawProgress <= 0f && !screenTrack.startedInHeader) {
                                    // Pushed back all the way up: hand back cleanly to inner verticalScroll
                                    dragCaptured = false
                                    scope.launch(start = CoroutineStart.UNDISPATCHED) {
                                        sheetDismissProgress.snapTo(0f)
                                    }
                                } else {
                                    val clamped = rawProgress.coerceIn(0f, 1f)
                                    scope.launch(start = CoroutineStart.UNDISPATCHED) {
                                        sheetDismissProgress.snapTo(clamped)
                                    }
                                    ch.consume()
                                }
                            } else {
                                val totalDx = ch.position.x - downPos.x
                                val totalDy = ch.position.y - downPos.y
                                val absDx = kotlin.math.abs(totalDx)
                                val absDy = kotlin.math.abs(totalDy)
                                val headerEngage = screenTrack.startedInHeader &&
                                    totalDy > touchSlop * 0.65f &&
                                    absDy > absDx * 1.15f
                                val bodyEngage = !screenTrack.startedInHeader &&
                                    scrollAtDownPx <= detentLatchPx &&
                                    !detentState.innerScrolledThisGesture &&
                                    screenTrack.activeScrollPxProvider() <= 2 &&
                                    totalDy > touchSlop * 0.70f &&
                                    absDy > absDx * 1.25f

                                if (headerEngage || bodyEngage) {
                                    sheetAnimJob?.cancel()
                                    dragCaptured = true
                                    anchorProgress = sheetDismissProgress.value
                                    // When already at top (or in header), anchor at downPos.y so frame-1 moves 1:1
                                    // with zero lost travel (ensures even single-frame fast flicks dismiss cleanly!)
                                    anchorY = if (screenTrack.startedInHeader || scrollAtDownPx <= 2) {
                                        downPos.y
                                    } else {
                                        ch.position.y
                                    }
                                    val initialProgress = (anchorProgress + (ch.position.y - anchorY) / fullHeightPx)
                                        .coerceIn(0f, 1f)
                                    scope.launch(start = CoroutineStart.UNDISPATCHED) {
                                        sheetDismissProgress.snapTo(initialProgress)
                                    }
                                    ch.consume()
                                }
                            }
                        }

                        val cur = sheetDismissProgress.value
                        if (dragCaptured && !closing) {
                            lastChange?.consume()
                            val vy = screenTrack.velocityTracker.calculateVelocity().y
                            val vNorm = (vy / fullHeightPx).coerceIn(-16f, 16f)
                            if (NuwaGesturePhysics.shouldSheetDismiss(cur, vy, this.density)) {
                                dismissSmoothly(vNorm)
                            } else {
                                snapBackSmoothly(vNorm)
                            }
                        }
                    }
                },
        ) {

        // Dimmed backdrop (tapping top strip smoothly dismisses the sheet drawer, matching iOS .sheet)
        Box(
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer { alpha = (1f - sheetDismissProgress.value).coerceIn(0f, 1f) }
                .background(Color.Black.copy(alpha = if (palette.isDark) 0.52f else 0.34f))
                .clickable(
                    interactionSource = remember { MutableInteractionSource() },
                    indication = null,
                    onClick = { dismissSmoothly() },
                ),
        )

        // Slide-up iOS Sheet Drawer Card
        Box(
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxSize()
                .statusBarsPadding()
                .padding(top = if (compactHeader) 6.dp else 14.dp)
                .graphicsLayer {
                    translationY = fullHeightPx * sheetDismissProgress.value
                }
                .shadow(
                    elevation = 24.dp,
                    shape = sheetShape,
                    ambientColor = Color.Black.copy(alpha = 0.25f),
                    spotColor = Color.Black.copy(alpha = 0.25f),
                )
                .clip(sheetShape)
                .background(palette.sheetBg)
                .border(0.75.dp, palette.glassBorder, sheetShape)
                .nestedScroll(sheetNestedScroll)
                .clickable(
                    interactionSource = remember { MutableInteractionSource() },
                    indication = null,
                    onClick = {},
                )
                .navigationBarsPadding()
                .imePadding(),
        ) {
            BoxWithConstraints(
                modifier = Modifier
                    .fillMaxSize()
                    .onGloballyPositioned { dropdownHost.rootCoords = it },
            ) {
                val sheetContainerWidth = maxWidth
                val sheetContainerHeight = maxHeight
                val twoColumns = useTwoSettingsColumns(maxWidth.value, density.fontScale)
                LaunchedEffect(sheetContainerWidth) { dropdownHost.close() }
                CompositionLocalProvider(LocalSettingsDropdownHost provides dropdownHost) {
            Column(modifier = Modifier.fillMaxSize()) {
                // Draggable Top Handle + Sheet Navigation Header (passive tag tells stationary outer Box this touch started in header)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .pointerInput(Unit) {
                            awaitEachGesture {
                                awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                                screenTrack.startedInHeader = true
                            }
                        },
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    // iOS Sheet Grabber Capsule
                    Box(
                        modifier = Modifier
                            .padding(top = if (compactHeader) 5.dp else 9.dp, bottom = if (compactHeader) 0.dp else 2.dp)
                            .width(38.dp)
                            .height(4.dp)
                            .clip(CircleShape)
                            .background(palette.labelPrimary.copy(alpha = 0.22f)),
                    )

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp)
                            .padding(top = if (compactHeader) 0.dp else 6.dp, bottom = if (compactHeader) 5.dp else 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        if (page != SettingsPage.ROOT) {
                            Box(
                                modifier = Modifier
                                    .size(36.dp)
                                    .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                                    .clickable {
                                        dropdownHost.close()
                                        page = page.parent ?: SettingsPage.ROOT
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    if (classicUi) ClassicWebViewIcons.ChevronLeftOutline18 else Icons.AutoMirrored.Rounded.ArrowBack,
                                    contentDescription = if (english) "Back" else "返回",
                                    tint = palette.labelPrimary,
                                    modifier = Modifier.size(18.dp),
                                )
                            }
                        } else {
                            Spacer(modifier = Modifier.size(36.dp))
                        }

                        Text(
                            text = pageTitle,
                            modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                            textAlign = TextAlign.Center,
                            fontSize = 17.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )

                        Box(
                            modifier = Modifier
                                .size(36.dp)
                                .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                                .clickable { dismissSmoothly() },
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                if (classicUi) ClassicWebViewIcons.CloseOutline16 else Icons.Rounded.Close,
                                contentDescription = L10n.t("close", locale),
                                tint = palette.labelPrimary,
                                modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
                            )
                        }
                    }
                }

                // Scrollable Page Body with smooth iOS Push/Pop horizontal slide transition
                AnimatedContent(
                    targetState = page,
                    transitionSpec = {
                        if (initialState.parent != targetState) {
                            (slideInHorizontally { it / 3 } + fadeIn()) togetherWith (slideOutHorizontally { -it / 4 } + fadeOut())
                        } else {
                            (slideInHorizontally { -it / 4 } + fadeIn()) togetherWith (slideOutHorizontally { it / 3 } + fadeOut())
                        }
                    },
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                    label = "settingsPageTransition",
                ) { activePage ->
                    val pageScrollState = when (activePage) {
                        SettingsPage.ROOT -> homeScroll
                        SettingsPage.CHAT -> chatScroll
                        SettingsPage.ABOUT -> aboutScroll
                        else -> rememberScrollState()
                    }
                    val isBalance = activePage == SettingsPage.BALANCE
                    SideEffect {
                        if (activePage == page && !isBalance) {
                            screenTrack.activeScrollPxProvider = { pageScrollState.value }
                        }
                    }
                    val sheetBottomFade = remember(palette.sheetBg) {
                        Brush.verticalGradient(
                            0.0f to Color.Transparent,
                            0.55f to palette.sheetBg.copy(alpha = 0.78f),
                            1.0f to palette.sheetBg,
                        )
                    }
                    Column(modifier = Modifier.fillMaxSize()) {
                    if (pageScrollState.value > 4) {
                        HorizontalDivider(thickness = 0.6.dp, color = palette.rowDivider)
                    }
                    Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                    val split = twoColumns && activePage.canSplit()
                    val isAbout = activePage == SettingsPage.ABOUT
                    val maxBodyWidth = when {
                        split -> 1040.dp
                        isAbout && about.split -> 864.dp
                        else -> 640.dp
                    }
                    Column(
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .widthIn(max = maxBodyWidth)
                            .fillMaxSize()
                            .then(if (isBalance) Modifier else Modifier.verticalScroll(pageScrollState))
                            .padding(horizontal = if (split || (isAbout && about.split)) 20.dp else 16.dp)
                            .padding(
                                top = when {
                                    isAbout -> 0.dp
                                    compactHeader -> 5.dp
                                    else -> 8.dp
                                },
                                bottom = when {
                                    isBalance -> 0.dp
                                    isAbout -> 18.dp
                                    else -> 32.dp
                                },
                            ),
                        verticalArrangement = when {
                            !isAbout -> Arrangement.spacedBy(SettingsGroupGap)
                            about.split -> Arrangement.Center
                            else -> Arrangement.spacedBy(0.dp, BiasAlignment.Vertical(-.22f))
                        },
                    ) {
                        when (activePage) {
                    SettingsPage.ROOT -> {
                        SettingsHome(
                            state = state,
                            viewModel = viewModel,
                            twoColumns = split,
                            onNavigate = { page = it },
                            onOpenUrl = onOpenUrl,
                            onSignOut = { showSignOutConfirm = true },
                        )
                    }

                    SettingsPage.SEARCH_TOOLS -> SearchToolsSettings(
                        store = viewModel.webSearchStore, locale = locale, split = split,
                    )

                    SettingsPage.CHAT -> {
                        val s = state.settings
                        SettingsPanes(
                            split = split,
                            first = {
                                SettingsSection(if (english) "Replies" else "回复设置") {
                                    MaxOutputTokensRow(
                                        value = s.maxOutputTokens,
                                        locale = locale,
                                        onSave = { next -> viewModel.updateSettings { it.copy(maxOutputTokens = next) } },
                                    )
                                    SettingsRowDivider()
                                    SettingsSwitchRow(
                                        icon = if (classicUi) ClassicWebViewIcons.ThinkOutline16 else Icons.Outlined.Psychology,
                                        title = if (english) "Always show reasoning" else "始终展开思考过程",
                                        checked = s.alwaysExpandThinking,
                                        onCheckedChange = { next -> viewModel.updateSettings { it.copy(alwaysExpandThinking = next) } },
                                    )
                                    SettingsRowDivider()
                                    SettingsSwitchRow(
                                        icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Outlined.AutoAwesome,
                                        title = if (english) "Auto-generate chat titles" else "自动生成对话标题",
                                        subtitle = if (locale == AppLocale.EN_US)
                                            "Uses the first message. All channels except DeepSeek accounts make one extra request."
                                        else "根据首条消息生成标题。除 DeepSeek 账号外，其他渠道会额外发起一次请求。",
                                        checked = s.effectiveAutoGenerateTitle,
                                        onCheckedChange = { next -> viewModel.updateSettings { it.copy(autoGenerateTitle = next) } },
                                    )
                                }
                            },
                            second = {
                                SettingsSection(if (english) "Context & memory" else "上下文与记忆") {
                                    SettingsNavRow(
                                        icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Outlined.LocationOn,
                                        title = L10n.t("location", locale),
                                        trailingValue = LocationCatalog.displayName(s.location, locale),
                                        onClick = { page = SettingsPage.LOCATION },
                                    )
                                    SettingsRowDivider()
                                    SettingsSwitchRow(
                                        icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Outlined.DateRange,
                                        title = if (english) "Include date & location" else "附带日期与位置",
                                        subtitle = if (locale == AppLocale.EN_US)
                                            "Send current date, weekday, and location to the model (turn off for fictional timelines)"
                                        else "向模型发送日期、星期和地区。使用虚构时间线时可关闭。",
                                        checked = s.includeTimeContext,
                                        onCheckedChange = { next -> viewModel.updateSettings { it.copy(includeTimeContext = next) } },
                                    )
                                    SettingsRowDivider()
                                    SettingsSwitchRow(
                                        icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Outlined.Description,
                                        title = if (english) "Compress context automatically" else "自动压缩上下文",
                                        checked = s.autoCompactEnabled,
                                        onCheckedChange = { next ->
                                            if (next) showAutoCompactCaution = true
                                            else viewModel.setGlobalAutoCompact(false)
                                        },
                                    )
                                }
                                if (s.hasActiveCredential) {
                                    SettingsSection(if (english) "Memory permissions" else "记忆授权") {
                                        if (!s.isUsingRankAIFree) {
                                            SettingsSwitchRow(
                                                icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Outlined.CloudQueue,
                                                title = if (english) "Allow summaries via RankAI" else "允许 RankAI 自动压缩",
                                                subtitle = if (locale == AppLocale.EN_US)
                                                    "Share dialogue, previous summaries and document excerpts from this channel, including character chats. Nuwa pays for summaries."
                                                else "允许将当前渠道的对话、前序摘要和文档摘录发给 RankAI，包含角色会话。压缩由平台付费。关闭后仍可单次确认。",
                                                toggleFromRow = false,
                                                checked = MemoryAccess.allowsSummary(s),
                                                onCheckedChange = { enabled -> viewModel.updateSettings { MemoryAccess.setSummary(it, enabled) } },
                                            )
                                            SettingsRowDivider()
                                        }
                                        SettingsSwitchRow(
                                            icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Outlined.Bookmarks,
                                            title = if (english) "Extract character memories automatically" else "自动提炼角色记忆",
                                            subtitle = if (locale == AppLocale.EN_US)
                                                "Send profile, memories and dialogue to this model. May consume personal balance or quota."
                                            else "将角色信息、已有记忆和对话片段发送到当前模型，可能消耗个人余额或额度。",
                                            toggleFromRow = false,
                                            checked = MemoryAccess.allowsExtraction(s),
                                            onCheckedChange = { enabled -> viewModel.updateSettings { MemoryAccess.setExtraction(it, enabled) } },
                                        )
                                    }
                                }
                            },
                        )
                    }

                    SettingsPage.INTERFACE -> {
                        val s = state.settings
                        val switchingStyle = state.savingUiStyle || state.pendingUiStyle != null
                        SettingsPanes(
                            split = split,
                            first = {
                                SettingsSection(if (english) "Interface" else "界面显示") {
                                    SettingsDropdownRow(
                                        icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Outlined.Palette,
                                        title = if (locale == AppLocale.EN_US) "Interface style" else "界面风格",
                                        selectedValue = s.uiStyle,
                                        selectedLabel = if (switchingStyle) {
                                            if (english) "Switching…" else "切换中…"
                                        } else s.uiStyle.label(locale),
                                        options = UiStyle.entries.map { it to it.label(locale) },
                                        onSelect = { style ->
                                            if (!switchingStyle && style != s.uiStyle) requestedStyle = style
                                        },
                                    )
                                    SettingsRowDivider()
                                    SettingsVisualEffectRow(
                                        mode = s.visualEffectMode,
                                        locale = locale,
                                        onSelect = { nextMode ->
                                            if (nextMode != s.visualEffectMode) {
                                                viewModel.updateSettings { it.copy(visualEffectMode = nextMode) }
                                                val label = L10n.t(nextMode.displayNameKey(), locale)
                                                viewModel.showToast(
                                                    if (locale == AppLocale.EN_US) "Motion & Visuals: $label"
                                                    else "动效与视效已切换为：$label"
                                                )
                                            }
                                        },
                                    )
                                    SettingsRowDivider()
                                    SettingsSwitchRow(
                                        icon = ClassicWebViewIcons.FontSizeOutline18,
                                        title = if (english) "Font compatibility" else "字体兼容模式",
                                        subtitle = if (english) "Use only if the system theme font is missing." else "系统主题字体未生效时开启",
                                        checked = s.useClassicTextViewForThemeFont,
                                        onCheckedChange = { next -> viewModel.updateSettings { it.copy(useClassicTextViewForThemeFont = next) } },
                                    )
                                }
                            },
                            second = {
                                SettingsSection(if (english) "Gestures & haptics" else "手势与触感") {
                                    SettingsSwitchRow(
                                        icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.Vibration,
                                        title = if (english) "Haptic feedback" else "触感反馈",
                                        checked = s.hapticFeedbackEnabled,
                                        onCheckedChange = { next -> viewModel.updateSettings { it.copy(hapticFeedbackEnabled = next) } },
                                    )
                                    SettingsRowDivider()
                                    SettingsSwitchRow(
                                        icon = ClassicWebViewIcons.NewChatBubble20,
                                        title = if (english) "Swipe up for a new chat" else "上滑新建对话",
                                        checked = s.pullUpNewChatEnabled,
                                        onCheckedChange = { next -> viewModel.updateSettings { it.copy(pullUpNewChatEnabled = next) } },
                                    )
                                }
                            },
                        )
                    }

                    SettingsPage.VOICE -> {
                        val s = state.settings
                        SettingsPanes(
                            split = split,
                            first = {
                                SettingsSection(if (english) "Read aloud" else "朗读偏好") {
                                    SettingsDropdownRow(
                                        icon = if (classicUi) ClassicWebViewIcons.VolumeOutline18 else Icons.AutoMirrored.Rounded.VolumeUp,
                                        title = L10n.t("ttsVoice", locale),
                                        selectedValue = s.ttsVoice,
                                        selectedLabel = s.ttsVoice.label(locale),
                                        options = TtsVoice.entries.map { it to it.label(locale) },
                                        onSelect = { v -> viewModel.updateSettings { it.copy(ttsVoice = v) } },
                                    )
                                }
                            },
                            second = {
                                SettingsSection(
                                    title = if (english) "Speech service" else "语音服务",
                                    note = if (english) "Auto uses cloud speech when an API key is set. Otherwise it uses the system voice."
                                        else "自动模式优先使用云端朗读。未配置 API Key 时使用系统语音。",
                                ) {
                                    SettingsDropdownRow(
                                        icon = if (classicUi) ClassicWebViewIcons.VoiceWaveCircle22 else Icons.Rounded.GraphicEq,
                                        title = L10n.t("speechEngine", locale),
                                        selectedValue = s.speechEngine,
                                        selectedLabel = s.speechEngine.label(locale),
                                        options = SpeechEngine.entries.map { it to it.label(locale) },
                                        onSelect = { eng -> viewModel.updateSettings { it.copy(speechEngine = eng) } },
                                    )
                                    SettingsRowDivider()
                                    SettingsNavRow(
                                        icon = if (classicUi) ClassicWebViewIcons.VolumeOutline18 else Icons.Outlined.SettingsVoice,
                                        external = true,
                                        title = if (english) "System speech engine" else "系统语音引擎",
                                        trailingValue = remember { viewModel.speechService.detectSystemSpeechEngineLabel() },
                                        onClick = {
                                            runCatching {
                                                context.startActivity(Intent("com.android.settings.TTS_SETTINGS").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                            }
                                        },
                                    )
                                }
                            },
                        )
                    }

                    SettingsPage.ABOUT -> {
                        NuwaAboutPage(
                            layout = about,
                            locale = locale,
                            checking = state.checkingUpdate,
                            onCheckUpdate = { viewModel.checkForUpdates(silent = false) },
                            onChangelog = { page = SettingsPage.CHANGELOG },
                            onOpenUrl = onOpenUrl,
                        )
                    }

                    SettingsPage.ACCOUNT -> {
                        AccountSettingsSubpage(
                            settings = state.settings,
                            split = split,
                            onOpenRankChordLogin = onOpenRankChordLogin,
                            onOpenRankChordProfile = onOpenRankChordProfile,
                            onLaunchDeepSeekOAuth = onLaunchDeepSeekOAuth,
                            onOpenApiEditor = { page = SettingsPage.API_EDITOR },
                            onSwitch = viewModel::switchAuthMode,
                            onAutoQuotaChange = viewModel::setAutoUseOtherQuotas,
                            onSignOut = { mode ->
                                when (mode) {
                                    AuthMode.RANKAI_FREE -> viewModel.logoutRankChordAccount()
                                    AuthMode.DEEPSEEK_ACCOUNT -> viewModel.logoutDeepSeekAccount()
                                    else -> Unit
                                }
                            },
                        )
                    }

                    SettingsPage.API_EDITOR -> {
                        ApiSettingsEditor(
                            viewModel = viewModel,
                            split = split,
                            active = page == SettingsPage.API_EDITOR && !closing,
                            onSaved = { if (page == SettingsPage.API_EDITOR && !closing) page = SettingsPage.ACCOUNT },
                        )
                    }

                    SettingsPage.BALANCE -> {
                        RankAIBalanceSection(
                            viewModel = viewModel,
                            onActiveScroll = { provider ->
                                if (page == SettingsPage.BALANCE) screenTrack.activeScrollPxProvider = provider
                            },
                            split = split,
                            onOpenUrl = onOpenUrl,
                            onSharePdf = onSharePdf,
                            onSavePdf = onSavePdf,
                        )
                    }

                    SettingsPage.DATA -> {
                        DataManagementSubpage(
                            viewModel = viewModel,
                            split = split,
                            onTriggerMigration = {
                                if (state.sessionCount > 0 || state.settings.oneClickMigrationUsed) {
                                    showMigrationChooser = true
                                } else {
                                    onLaunchOneClickMigration(false, false)
                                }
                            },
                            onOpenShareLinkImport = { showShareLinkDialog = true },
                            onPickImportFile = onPickImportFile,
                            onRequestExportAll = onRequestExportAll,
                            onRequestExportStudioAll = onRequestExportStudioAll,
                            onRequestEnableAutoCompact = { showAutoCompactCaution = true },
                            onRequestDisableAllCompactions = { showDisableAllCompactionsConfirm = true },
                            onRequestClearAll = { showClearAllConfirm = true },
                        )
                    }

                    SettingsPage.LOCATION -> {
                        LocationSubpage(viewModel = viewModel)
                    }

                    SettingsPage.CHANGELOG -> {
                        ChangelogSubpage(viewModel = viewModel)
                    }

                    SettingsPage.FEEDBACK -> {
                        FeedbackReportSubpage(viewModel = viewModel, split = split)
                    }
                }
                    }
                    // Soft bottom melt lip so scrolled Settings cards never hard-slice at the gesture bar
                    Column(
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth(),
                    ) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(18.dp)
                                .background(sheetBottomFade),
                        )
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .background(palette.sheetBg)
                                .navigationBarsPadding(),
                        )
                    }
                    }
                    }
                }
            }

            // Floating Toast overlay inside Settings Sheet Drawer
            val settingsToast by viewModel.toastState.collectAsState()
            settingsToast?.message?.let { msg ->
                Box(
                    modifier = Modifier
                        .align(Alignment.TopCenter)
                        .padding(top = 64.dp, start = 24.dp, end = 24.dp)
                        .nuwaGlassSurface(palette, CircleShape, elevation = 10.dp)
                        .padding(horizontal = 18.dp, vertical = 10.dp),
                ) {
                    Text(msg, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                }
            }

            // One-click Migration Chooser Overlay (1:1 parity with iOS SettingsView.migrationChooser)
            if (showMigrationChooser) {
                BackHandler { showMigrationChooser = false }
                val isEn = locale == AppLocale.EN_US
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color.Black.copy(alpha = 0.36f))
                        .clickable(
                            interactionSource = remember { MutableInteractionSource() },
                            indication = null,
                            onClick = { showMigrationChooser = false },
                        )
                        .padding(20.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Column(
                        modifier = Modifier
                            .widthIn(max = 380.dp)
                            .fillMaxWidth()
                            .shadow(
                                elevation = 18.dp,
                                shape = RoundedCornerShape(24.dp),
                                ambientColor = palette.glassShadow,
                                spotColor = palette.glassShadow,
                            )
                            .clip(RoundedCornerShape(24.dp))
                            .background(palette.cardBg)
                            .border(0.75.dp, palette.glassBorder, RoundedCornerShape(24.dp))
                            .clickable(
                                interactionSource = remember { MutableInteractionSource() },
                                indication = null,
                                onClick = {},
                            )
                            .padding(20.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Row(
                                modifier = Modifier.weight(1f),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                DeepSeekLogoImage(
                                    contentDescription = "DeepSeek",
                                    modifier = Modifier
                                        .size(24.dp)
                                        .clip(RoundedCornerShape(6.dp))
                                        .border(0.75.dp, palette.controlBorder, RoundedCornerShape(6.dp)),
                                )
                                Text(
                                    text = if (isEn) "Choose Migration Method" else "选择迁移方式",
                                    fontSize = 17.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.labelPrimary,
                                )
                            }
                            Box(
                                modifier = Modifier
                                    .size(32.dp)
                                    .clip(CircleShape)
                                    .background(palette.controlFill)
                                    .border(0.75.dp, palette.controlBorder, CircleShape)
                                    .nuwaTactileClickable(pressedScale = 0.88f) {
                                        showMigrationChooser = false
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.Close,
                                    contentDescription = L10n.t("cancel", locale),
                                    tint = palette.labelSecondary,
                                    modifier = Modifier.size(16.dp),
                                )
                            }
                        }

                        Text(
                            text = if (isEn) {
                                "You already have local conversations. Continue with the current account or switch accounts."
                            } else {
                                "检测到本地已有会话记录，请选择继续当前账号导出或切换账号（已导入内容将增量合并）。"
                            },
                            fontSize = 13.5.sp,
                            color = palette.labelSecondary,
                            lineHeight = 19.sp,
                            modifier = Modifier.padding(bottom = 2.dp),
                        )

                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = 46.dp)
                                .clip(RoundedCornerShape(14.dp))
                                .background(palette.brand)
                                .nuwaTactileClickable(pressedScale = 0.97f) {
                                    showMigrationChooser = false
                                    onLaunchOneClickMigration(false, true)
                                }
                                .padding(horizontal = 14.dp, vertical = 12.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = if (isEn) "Re-export & Update (Recommended)" else "重新导出并更新（推荐）",
                                fontSize = 15.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = Color.White,
                                textAlign = TextAlign.Center,
                            )
                        }

                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = 46.dp)
                                .clip(RoundedCornerShape(14.dp))
                                .background(Color.Transparent)
                                .border(0.85.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                                .nuwaTactileClickable(pressedScale = 0.97f) {
                                    showMigrationChooser = false
                                    onLaunchOneClickMigration(false, false)
                                }
                                .padding(horizontal = 14.dp, vertical = 12.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = if (isEn) "Download Previous Export" else "直接下载上次导出（当前账号）",
                                fontSize = 15.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelPrimary,
                                textAlign = TextAlign.Center,
                            )
                        }

                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = 46.dp)
                                .clip(RoundedCornerShape(14.dp))
                                .background(Color.Transparent)
                                .border(0.85.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                                .nuwaTactileClickable(pressedScale = 0.97f) {
                                    showMigrationChooser = false
                                    onLaunchOneClickMigration(true, false)
                                }
                                .padding(horizontal = 14.dp, vertical = 12.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = if (isEn) "Switch Account" else "切换其他账号",
                                fontSize = 15.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelPrimary,
                                textAlign = TextAlign.Center,
                            )
                        }
                    }
                }
            }

            // Unified 1:1 iOS-style Floating Dropdown Overlay (right-aligned, smart above/below flip, 18dp glass card)
            SettingsDropdownOverlay(
                dropdown = dropdownHost.active,
                containerWidth = sheetContainerWidth,
                containerHeight = sheetContainerHeight,
                onDismiss = { dropdownHost.close() },
            )
                }
            }
        }
        }
    }

    requestedStyle?.let { target ->
        AlertDialog(
            onDismissRequest = { requestedStyle = null },
            containerColor = palette.cardBg,
            shape = RoundedCornerShape(22.dp),
            title = {
                val title = when {
                    english -> "Switch to ${target.label(locale)}?"
                    target == UiStyle.CLASSIC -> "切换到经典旧版？"
                    else -> "切换到最新版？"
                }
                Text(title, fontSize = 18.sp, lineHeight = 25.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
            },
            text = {
                val message = if (english) {
                    "Nuwa will restart automatically to apply this style. Your account and chats will stay intact."
                } else {
                    "确认后将自动重启 Nuwa。\n账号和聊天记录会保留。"
                }
                Text(message, fontSize = 15.sp, lineHeight = 22.sp, color = palette.labelSecondary)
            },
            confirmButton = {
                TextButton(onClick = {
                    requestedStyle = null
                    viewModel.switchUiStyle(target)
                }) {
                    Text(if (english) "Confirm" else "确认切换", color = palette.brandText)
                }
            },
            dismissButton = {
                TextButton(onClick = { requestedStyle = null }) {
                    Text(L10n.t("cancel", locale), color = palette.labelSecondary)
                }
            },
        )
    }

    if (showAutoCompactCaution) {
        AlertDialog(
            onDismissRequest = { showAutoCompactCaution = false },
            title = { Text(L10n.t("autoCompactCautionTitle", locale)) },
            text = { Text(L10n.t("autoCompactCautionDesc", locale)) },
            confirmButton = {
                TextButton(onClick = {
                    showAutoCompactCaution = false
                    viewModel.setGlobalAutoCompact(true)
                }) { Text(L10n.t("autoCompactCautionConfirmBtn", locale)) }
            },
            dismissButton = {
                TextButton(onClick = { showAutoCompactCaution = false }) { Text(L10n.t("cancel", locale)) }
            },
        )
    }

    if (showSignOutConfirm) {
        AlertDialog(
            onDismissRequest = { showSignOutConfirm = false },
            title = { Text("确认退出登录？") },
            text = { Text(if (english) "Remove all saved accounts, API keys and search settings from this device? Chat history will stay here."
                else "将清除本地保存的 RankChord 和 DeepSeek 账号、API Key 与搜索配置。历史对话仍保留在设备上。") },
            confirmButton = {
                TextButton(onClick = {
                    showSignOutConfirm = false
                    viewModel.signOutAllAccounts()
                    onDismiss()
                }) { Text("退出登录", color = palette.error) }
            },
            dismissButton = {
                TextButton(onClick = { showSignOutConfirm = false }) { Text("取消") }
            },
        )
    }

    if (showClearAllConfirm) {
        AlertDialog(
            onDismissRequest = { showClearAllConfirm = false },
            title = { Text("删除后，所有对话都将被清空且无法找回") },
            text = { Text("本地保存的附件及未发送的草稿也将被删除，不会清除您的 API Key。") },
            confirmButton = {
                TextButton(onClick = {
                    showClearAllConfirm = false
                    viewModel.clearAllSessions()
                }) { Text("全部删除", color = palette.error) }
            },
            dismissButton = {
                TextButton(onClick = { showClearAllConfirm = false }) { Text("取消") }
            },
        )
    }

    if (showDisableAllCompactionsConfirm) {
        AlertDialog(
            onDismissRequest = { showDisableAllCompactionsConfirm = false },
            title = { Text("停用全部压缩记忆并还原原文？") },
            text = { Text("将全局关闭自动压缩并停用所有对话中的压缩记忆，原始对话重新参与上下文，不会删除历史记录。") },
            confirmButton = {
                TextButton(onClick = {
                    showDisableAllCompactionsConfirm = false
                    viewModel.disableAllCompactionsGlobally()
                }) { Text("确认还原") }
            },
            dismissButton = {
                TextButton(onClick = { showDisableAllCompactionsConfirm = false }) { Text("取消") }
            },
        )
    }

    if (showShareLinkDialog) {
        var linkText by remember { mutableStateOf("") }
        var linkError by remember { mutableStateOf<String?>(null) }
        AlertDialog(
            onDismissRequest = { if (!state.importingHistory) showShareLinkDialog = false },
            title = { Text(L10n.t("shareLinkImport", locale)) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("粘贴 DeepSeek 对话分享链接或官方导出 ZIP 下载链接：", fontSize = 13.sp, color = palette.labelSecondary)
                    OutlinedTextField(
                        value = linkText,
                        onValueChange = { linkText = it; linkError = null },
                        placeholder = { Text("https://chat.deepseek.com/share/...") },
                        singleLine = false,
                        maxLines = 4,
                    )
                    state.shareImportStage?.let { Text(it, fontSize = 12.5.sp, color = palette.brandText) }
                    linkError?.let { Text(it, fontSize = 12.5.sp, color = palette.error) }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = !state.importingHistory && linkText.trim().isNotEmpty(),
                    onClick = {
                        viewModel.importFromShareLink(linkText) { ok, err ->
                            if (ok) showShareLinkDialog = false else linkError = err
                        }
                    },
                ) { Text(if (state.importingHistory) "导入中..." else "开始导入") }
            },
            dismissButton = {
                TextButton(enabled = !state.importingHistory, onClick = { showShareLinkDialog = false }) { Text("取消") }
            },
        )
    }
}

@Composable
private fun SettingsHome(
    state: ChatUiState,
    viewModel: ChatViewModel,
    twoColumns: Boolean,
    onNavigate: (SettingsPage) -> Unit,
    onOpenUrl: (String) -> Unit,
    onSignOut: () -> Unit,
) {
    val s = state.settings
    val locale = s.locale
    val english = locale == AppLocale.EN_US
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val billing = settingsBilling(s)
    val searchProvider by viewModel.webSearchStore.selected.collectAsState()
    val fontLabel: (Float) -> String = { size ->
        when {
            size < 0f -> if (english) "System" else "跟随系统"
            size == 16f -> if (english) "16 px (default)" else "16 px（默认）"
            else -> "${size.toInt()} px"
        }
    }

    val primary: @Composable () -> Unit = {
        SettingsGroupCard {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .nuwaTactileClickable(pressedScale = .985f) { onNavigate(SettingsPage.ACCOUNT) }
                    .padding(horizontal = 16.dp, vertical = if (twoColumns) 9.dp else 14.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                val header = settingsAccountHeader(s)
                val avatarSize = if (twoColumns) 42.dp else 46.dp
                when (header.avatar) {
                    SettingsAvatar.RANKCHORD -> RankChordAvatarImage(header.avatarUrl, avatarSize)
                    SettingsAvatar.DEEPSEEK -> LoginMark(LoginMethod.HARNESS, size = avatarSize)
                    SettingsAvatar.WELCOME -> Canvas(Modifier.size(avatarSize).clip(CircleShape).background(Color(0x1657AEFF))) {
                        drawWelcomeProfile(center, size.minDimension * .92f)
                    }
                }
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Text(
                        header.title, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary,
                    )
                    Text(
                        text = header.subtitle, fontSize = 13.sp, lineHeight = 18.sp,
                        color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                }
                Icon(ClassicWebViewIcons.ChevronRightOutline14, null, tint = palette.labelTertiary, modifier = Modifier.size(14.dp))
            }
            val balance = s.visibleBalanceText
            if (billing != SettingsBilling.EXTERNAL || balance != null) {
                SettingsRowDivider()
                val free = s.isUsingRankAIFree && !s.shouldShowRankAIGiftUi
                SettingsNavRow(
                    icon = ClassicWebViewIcons.WalletOutline18,
                    title = SettingsPage.BALANCE.title(locale),
                    trailingValue = when {
                        free -> L10n.t("apiBalanceFree", locale)
                        balance != null -> balance
                        billing == SettingsBilling.DEEPSEEK -> if (english) "Top up at DeepSeek" else "前往 DeepSeek 充值"
                        else -> L10n.t("topUp", locale)
                    },
                    trailingColor = when {
                        !free && s.cachedBalance?.isLow == true -> palette.error
                        free || balance != null -> palette.brandText
                        else -> palette.labelSecondary
                    },
                    external = billing == SettingsBilling.DEEPSEEK,
                    onClick = when (billing) {
                        SettingsBilling.RANK_AI -> ({ onNavigate(SettingsPage.BALANCE) })
                        SettingsBilling.DEEPSEEK -> ({ onOpenUrl(NuwaDefaults.DEEPSEEK_TOP_UP_URL) })
                        SettingsBilling.EXTERNAL -> null
                    },
                )
            }
            SettingsRowDivider()
            SettingsNavRow(
                icon = ClassicWebViewIcons.DataOutline16,
                title = SettingsPage.DATA.title(locale),
                trailingValue = when {
                    !english -> "${state.sessionCount} 条对话"
                    state.sessionCount == 1 -> "1 chat"
                    else -> "${state.sessionCount} chats"
                },
                onClick = { onNavigate(SettingsPage.DATA) },
            )
        }
        val display: @Composable () -> Unit = {
            SettingsDropdownRow(
                icon = ClassicWebViewIcons.SunOutline18,
                title = L10n.t("appearance", locale),
                selectedValue = s.themeMode,
                selectedLabel = s.themeMode.label(locale),
                options = ThemeMode.entries.map { it to it.label(locale) },
                onSelect = { m -> viewModel.updateSettings { it.copy(themeMode = m) } },
            )
            SettingsRowDivider()
            SettingsDropdownRow(
                icon = ClassicWebViewIcons.FontSizeOutline18,
                title = L10n.t("fontSize", locale),
                selectedValue = if (s.followSystemFontScale) -1f else s.chatFontSize,
                selectedLabel = fontLabel(if (s.followSystemFontScale) -1f else s.chatFontSize),
                options = listOf(-1f to fontLabel(-1f)) + NuwaDefaults.FONT_SIZE_OPTIONS.map { it to fontLabel(it) },
                previewSize = { it.takeIf { size -> size > 0f } },
                onSelect = { chosen ->
                    if (chosen < 0f) {
                        viewModel.updateSettings { it.copy(followSystemFontScale = true) }
                    } else {
                        viewModel.updateSettings { it.copy(followSystemFontScale = false, chatFontSize = chosen) }
                    }
                },
            )
            SettingsRowDivider()
            SettingsDropdownRow(
                icon = ClassicWebViewIcons.GlobeOutline18,
                title = L10n.t("language", locale),
                selectedValue = s.locale,
                selectedLabel = s.locale.label,
                options = AppLocale.entries.map { it to it.label },
                onSelect = { loc -> viewModel.updateSettings { it.copy(locale = loc) } },
            )
        }
        if (twoColumns) SettingsGroupCard(display)
        else SettingsSection(if (english) "Display & language" else "显示与语言", content = display)
    }

    val secondary: @Composable () -> Unit = {
        val preferences: @Composable () -> Unit = {
            SettingsNavRow(
                icon = ClassicWebViewIcons.NewChatBubble20,
                title = SettingsPage.CHAT.title(locale),
                trailingValue = if (english) "Replies, context" else "回复、位置与上下文",
                onClick = { onNavigate(SettingsPage.CHAT) },
            )
            SettingsRowDivider()
            SettingsNavRow(
                icon = ClassicWebViewIcons.GlobeLanguageOutline14,
                title = SettingsPage.SEARCH_TOOLS.title(locale),
                trailingValue = searchProvider.title(locale),
                onClick = { onNavigate(SettingsPage.SEARCH_TOOLS) },
            )
            SettingsRowDivider()
            SettingsNavRow(
                icon = ClassicWebViewIcons.SparkleOutline18,
                title = SettingsPage.INTERFACE.title(locale),
                trailingValue = if (english) "Motion, haptics" else "动效、触感与手势",
                onClick = { onNavigate(SettingsPage.INTERFACE) },
            )
            SettingsRowDivider()
            SettingsNavRow(
                icon = ClassicWebViewIcons.VoiceWaveCircle22,
                title = SettingsPage.VOICE.title(locale),
                trailingValue = s.ttsVoice.label(locale),
                onClick = { onNavigate(SettingsPage.VOICE) },
            )
        }
        if (twoColumns) SettingsGroupCard(preferences)
        else SettingsSection(if (english) "Preferences" else "偏好设置", content = preferences)
        val support: @Composable () -> Unit = {
            SettingsNavRow(
                icon = Icons.Outlined.Feedback,
                title = SettingsPage.FEEDBACK.title(locale),
                onClick = { onNavigate(SettingsPage.FEEDBACK) },
            )
            SettingsRowDivider()
            SettingsNavRow(
                icon = ClassicWebViewIcons.InfoCircleOutline18,
                title = SettingsPage.ABOUT.title(locale),
                trailingValue = "v${BuildConfig.VERSION_NAME}",
                onClick = { onNavigate(SettingsPage.ABOUT) },
            )
        }
        if (twoColumns) SettingsGroupCard(support)
        else SettingsSection(if (english) "Support" else "帮助与关于", content = support)
        Box(
            Modifier.fillMaxWidth().heightIn(min = SettingsRowHeight)
                .clip(SettingsCardShape).background(palette.cardBg)
                .clickable(onClick = onSignOut).padding(12.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(L10n.t("signOut", locale), fontSize = if (classicUi) 15.sp else 15.5.sp, color = palette.error)
        }
    }

    SettingsPanes(twoColumns, primary, secondary)

    // Compliance ICP Footer
    Column(
        modifier = Modifier.fillMaxWidth().padding(top = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            text = NuwaDefaults.ICP_NUMBER,
            fontSize = 12.sp,
            color = palette.labelTertiary,
            modifier = Modifier.clickable { onOpenUrl(NuwaDefaults.ICP_URL) },
        )
        Text(
            if (english) "Check AI-generated content carefully and use it lawfully." else "内容由 AI 生成，请仔细甄别，并合法使用",
            fontSize = 12.sp, textAlign = TextAlign.Center, color = palette.labelTertiary,
        )
    }
}

// The draft lives only for this visit. Editing or leaving the form cancels a pending check.
@Composable
private fun ApiSettingsEditor(
    viewModel: ChatViewModel,
    split: Boolean,
    active: Boolean,
    onSaved: () -> Unit,
) {
    val state by viewModel.uiState.collectAsState()
    val s = state.settings
    val locale = s.locale
    val english = locale == AppLocale.EN_US
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val focus = LocalFocusManager.current
    var protocol by remember(s.apiProtocol) { mutableStateOf(s.apiProtocol) }
    var baseUrl by remember(s.apiBaseUrl) { mutableStateOf(s.apiBaseUrl) }
    var model by remember(s.apiModel) { mutableStateOf(s.apiModel) }
    var apiKey by remember(s.apiKey) { mutableStateOf(s.apiKey) }
    var showKey by remember { mutableStateOf(false) }
    var keyCleared by remember { mutableStateOf(false) }
    val verification = remember { ApiVerification() }
    val verifying = verification.busy
    LaunchedEffect(active) {
        if (!active) {
            verification.reset()
            showKey = false
            focus.clearFocus()
        }
    }

    fun editEndpoint(value: String) {
        if (apiKey.isNotEmpty() && !ProviderDraft(baseUrl, model).canCarryKeyTo(value)) {
            apiKey = ""
            showKey = false
            keyCleared = true
        }
        baseUrl = value
        verification.reset()
    }
    val savedPreset = ProviderPreset.presets.firstOrNull {
        baseUrl.trim().equals(it.baseUrl, ignoreCase = true) && protocol == it.protocol
    }
    SettingsPanes(
        split = split,
        first = {
            SettingsGroupCard {
                SettingsDropdownRow(
                    icon = Icons.Outlined.Tune,
                    title = if (english) "Provider preset" else "服务商模板",
                    selectedValue = savedPreset,
                    selectedLabel = savedPreset?.label ?: if (english) "Custom" else "自定义",
                    options = ProviderPreset.presets.map { it to it.label },
                    onSelect = { preset ->
                        if (preset != null) {
                            protocol = preset.protocol
                            editEndpoint(preset.baseUrl)
                            model = preset.model
                        }
                    },
                )
                SettingsRowDivider()
                SettingsDropdownRow(
                    icon = Icons.Outlined.Api,
                    title = if (english) "Protocol" else "接口协议",
                    selectedValue = protocol,
                    selectedLabel = protocol.label(locale),
                    options = ApiProtocol.entries.map { it to it.label(locale) },
                    onSelect = { p ->
                        if (protocol != p) {
                            val current = ProviderDraft(baseUrl, model)
                            val next = current.forProtocol(p)
                            protocol = p
                            editEndpoint(next.baseUrl)
                            model = next.model
                        }
                    },
                )
                SettingsRowDivider(startPadding = 16)
                Column(Modifier.fillMaxWidth().padding(16.dp)) {
                    SettingsFormField(if (english) "Base URL" else "API 地址", baseUrl, ::editEndpoint, "https://api.deepseek.com")
                }
            }
        },
        second = {
            SettingsGroupCard {
                Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    SettingsFormField(
                        if (english) "Model" else "模型名称", model,
                        { model = it; verification.reset() }, "deepseek-flash / gpt-4o / gemini-flash-latest",
                    )
                    SettingsFormField(
                        label = "API Key",
                        value = apiKey,
                        onValueChange = { apiKey = it; keyCleared = false; verification.reset() },
                        placeholder = "sk-...",
                        isSecret = !showKey,
                        trailing = {
                            Box(
                                Modifier.size(48.dp).nuwaTactileClickable(role = Role.Button) { showKey = !showKey },
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    imageVector = if (showKey) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility,
                                    contentDescription = if (english) "Toggle key visibility" else "切换密钥可见性",
                                    tint = palette.labelSecondary, modifier = Modifier.size(19.dp),
                                )
                            }
                        },
                    )
                    if (keyCleared) {
                        Text(
                            if (english) "The server changed. Enter a key for this address."
                            else "服务地址已更换，请填写对应的密钥。",
                            fontSize = 13.sp, color = palette.labelSecondary,
                        )
                    }
                    verification.error?.let { Text(it, fontSize = 13.sp, color = palette.error) }
                    SettingsSubmitButton(
                        label = if (verifying) { if (english) "Verifying…" else "正在验证…" }
                            else if (english) "Verify and save" else "验证并保存",
                        enabled = active && !verifying && apiKey.isNotBlank(),
                        loading = verifying,
                        onClick = {
                            focus.clearFocus()
                            verification.start(scope) {
                                viewModel.saveAndVerifyApiKey(protocol, baseUrl, model, apiKey)
                                onSaved()
                            }
                        },
                    )
                }
            }
            SettingsNote(
                    if (s.autoUseOtherQuotas) {
                        if (english) "Once verified, this API is used when no signed-in account is available."
                        else "验证后，优先使用已登录的账号，其次使用此 API。"
                    } else if (english) "Nuwa switches to this API only after verification succeeds."
                    else "验证成功后才会切换到此 API。",
            )
        },
    )
}

// MARK: - Subpage: Data Management

/**
 * 数据管理子页面：汇总 DeepSeek 网页一键迁移、分享链接导入、本地备份包导入导出、
 * 角色卡与世界书全量导出、自动上下文压缩全局开关/一键还原原文以及危险区全量清空入口。
 */
@Composable
private fun DataManagementSubpage(
    split: Boolean,
    viewModel: ChatViewModel,
    onTriggerMigration: () -> Unit,
    onOpenShareLinkImport: () -> Unit,
    onPickImportFile: () -> Unit,
    onRequestExportAll: () -> Unit,
    onRequestExportStudioAll: () -> Unit,
    onRequestEnableAutoCompact: () -> Unit,
    onRequestDisableAllCompactions: () -> Unit,
    onRequestClearAll: () -> Unit,
) {
    val state by viewModel.uiState.collectAsState()
    val studioState by viewModel.creationStudioState.collectAsState()
    val palette = LocalNuwaPalette.current
    val locale = state.settings.locale
    val studioItemCount = studioState.characters.size + studioState.creationGroups.size +
        studioState.worldbookByGroupId.values.sumOf { it.size }

    val english = locale == AppLocale.EN_US
    SettingsPanes(
        split = split,
        first = {
            SettingsSection(if (english) "Import" else "导入") {
                SettingsNavRow(
                    icon = Icons.Outlined.CloudDownload,
                    title = if (english) "Migrate from DeepSeek" else "迁移 DeepSeek 对话",
                    subtitle = if (english) "Sign in on the web to import your full chat history." else "登录 DeepSeek 网页，一键导入全部历史对话。",
                    onClick = onTriggerMigration,
                )
                SettingsRowDivider()
                SettingsNavRow(
                    icon = Icons.Outlined.Link, title = L10n.t("shareLinkImport", locale),
                    subtitle = if (english) "DeepSeek share links or direct backup links" else "支持 DeepSeek 分享链接或备份包直链",
                    onClick = onOpenShareLinkImport,
                )
                SettingsRowDivider()
                SettingsNavRow(
                    icon = Icons.Outlined.FileOpen, title = L10n.t("importHistory", locale),
                    subtitle = if (state.importingHistory) {
                        if (english) "Importing…" else "正在导入…"
                    } else if (english) "Choose a .zip, .json or .nuwa file" else "选择 .zip、.json 或 .nuwa 备份文件",
                    enabled = !state.importingHistory, onClick = onPickImportFile,
                )
            }
            SettingsSection(if (english) "Export" else "导出") {
                SettingsNavRow(
                    icon = Icons.Outlined.FolderZip, title = L10n.t("exportHistory", locale),
                    subtitle = when {
                        state.sessionCount == 0 -> if (english) "No chats to export" else "暂无可导出的对话"
                        english -> "DeepSeek / Nuwa v3 ZIP backup"
                        else -> "生成 DeepSeek / Nuwa v3 ZIP 备份包"
                    },
                    enabled = state.sessionCount > 0, onClick = onRequestExportAll,
                )
                SettingsRowDivider()
                SettingsNavRow(
                    icon = Icons.Outlined.CollectionsBookmark,
                    title = if (english) "Export characters & worldbooks" else "导出全部角色卡与世界书",
                    subtitle = when {
                        studioItemCount == 0 -> if (english) "No characters or worldbooks to export" else "暂无角色卡或世界书数据"
                        english -> "${studioState.characters.size} characters, ${studioState.creationGroups.size} projects, all memories and entries"
                        else -> "包含 ${studioState.characters.size} 位角色、${studioState.creationGroups.size} 个项目及全部记忆与词条"
                    },
                    enabled = studioItemCount > 0, onClick = onRequestExportStudioAll,
                )
            }
        },
        second = {
            SettingsSection(if (english) "Context & memory" else "上下文与记忆") {
                SettingsSwitchRow(
                    icon = Icons.Outlined.Description,
                    title = if (english) "Compress context automatically" else "自动压缩上下文",
                    subtitle = if (state.settings.autoCompactEnabled) {
                        if (english) "Only enabled chats are compressed." else "仅在已开启自动压缩的对话中生效。"
                    } else {
                        if (english) "Off for regular chats. Character chats use their channel permissions."
                        else "普通对话已关闭，角色对话按渠道授权。"
                    },
                    checked = state.settings.autoCompactEnabled,
                    toggleFromRow = false,
                    onCheckedChange = { next ->
                        if (next) onRequestEnableAutoCompact() else viewModel.setGlobalAutoCompact(false)
                    },
                )
                SettingsRowDivider()
                SettingsNavRow(
                    icon = Icons.Outlined.Restore,
                    title = if (english) "Restore original messages" else "还原全部对话原文",
                    subtitle = if (english) "Turn off automatic compression and disable all compressed memories."
                        else "关闭自动压缩，停用所有对话的压缩记忆。",
                    onClick = onRequestDisableAllCompactions,
                )
            }
            SettingsSection(if (english) "Local data" else "本地数据") {
                SettingsLine(
                    icon = Icons.Outlined.DeleteOutline, iconColor = palette.error,
                    title = L10n.t("deleteAll", locale),
                    subtitle = if (english) "Remove all local chats and attachments." else "清空本地全部历史记录与附件。",
                ) {
                    SettingsTextAction(if (english) "Delete" else "删除", destructive = true, onClick = onRequestClearAll)
                }
            }
        },
    )
}

// MARK: - Subpage: Location Picker

/**
 * 位置上下文配置子页面：支持国家/地区及中国省市级联选择，仅在联网搜索或本地上下文提醒时随请求附带。
 */
@Composable
private fun LocationSubpage(viewModel: ChatViewModel) {
    val state by viewModel.uiState.collectAsState()
    val locale = state.settings.locale
    val loc = state.settings.location
    val english = locale == AppLocale.EN_US
    val unset = if (english) "Not set" else "不设置"

    SettingsSection(
        title = if (english) "Region" else "所在地区",
        note = if (english) "Your region is sent with web searches and local context to improve local weather and news."
            else "位置信息仅在联网搜索与本地上下文提醒时随本轮请求发送，用于提供更准确的本地天气与资讯。",
    ) {
        SettingsDropdownRow(
            icon = Icons.Rounded.Language,
            title = if (english) "Country or region" else "国家 / 地区",
            selectedValue = loc?.region,
            selectedLabel = loc?.let { l -> LocationCatalog.regions.firstOrNull { it.code == l.region }?.label(locale) ?: l.region } ?: unset,
            options = listOf<Pair<String?, String>>(null to unset) + LocationCatalog.regions.map { it.code to it.label(locale) },
            onSelect = { code ->
                val next = code?.let { UserLocation(region = it) }
                viewModel.updateSettings { it.copy(location = next) }
            },
        )
        if (loc?.region == "CN") {
            SettingsRowDivider()
            val curProv = LocationCatalog.chinaProvinces.firstOrNull { it.name == loc.province }
            SettingsDropdownRow(
                icon = Icons.Outlined.Map,
                title = if (english) "Province or municipality" else "省份 / 直辖市",
                selectedValue = loc.province,
                selectedLabel = loc.province ?: unset,
                options = listOf<Pair<String?, String>>(null to unset) + LocationCatalog.chinaProvinces.map { it.name to it.name },
                onSelect = { provName ->
                    val p = LocationCatalog.chinaProvinces.firstOrNull { it.name == provName }
                    val singleCity = if (p != null && p.cities.size == 1) p.cities.first() else null
                    viewModel.updateSettings { it.copy(location = UserLocation("CN", provName, singleCity)) }
                },
            )
            if (curProv != null && curProv.cities.size > 1) {
                SettingsRowDivider()
                SettingsDropdownRow(
                    icon = Icons.Outlined.LocationCity,
                    title = if (english) "City" else "城市",
                    selectedValue = loc.city,
                    selectedLabel = loc.city ?: unset,
                    options = listOf<Pair<String?, String>>(null to unset) + curProv.cities.map { it to it },
                    onSelect = { city ->
                        viewModel.updateSettings { it.copy(location = UserLocation("CN", curProv.name, city)) }
                    },
                )
            }
        }
    }
}

// MARK: - Subpage: Release Notes / Changelog

/**
 * 版本发布记录（Changelog）子页面：异步拉取 `updateService.fetchReleaseHistory()` 并提供失败重试与空态兜底。
 */
@Composable
private fun ChangelogSubpage(viewModel: ChatViewModel) {
    val palette = LocalNuwaPalette.current
    val state by viewModel.uiState.collectAsState()
    val english = state.settings.locale == AppLocale.EN_US
    val scope = rememberCoroutineScope()
    var items by remember { mutableStateOf<List<ReleaseHistoryItem>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }

    fun load() {
        loading = true; error = null
        scope.launch {
            try {
                items = viewModel.updateService.fetchReleaseHistory()
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                error = e.message ?: if (english) "Could not load release notes" else "加载更新日志失败"
            } finally {
                loading = false
            }
        }
    }

    LaunchedEffect(Unit) { load() }

    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(7.dp)) {
        SettingsGroupTitle(if (english) "Version history" else "版本记录")
        when {
            loading -> SettingsGroupCard {
                Box(Modifier.fillMaxWidth().padding(28.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = SettingsIconInk)
                }
            }
            error != null -> SettingsGroupCard {
                SettingsLine(
                    icon = Icons.Outlined.History,
                    title = if (english) "Couldn't load release notes" else "更新日志加载失败",
                    subtitle = error,
                ) {
                    SettingsTextAction(if (english) "Retry" else "重试", onClick = ::load)
                }
            }
            items.isEmpty() -> SettingsGroupCard {
                SettingsLine(Icons.Outlined.History, if (english) "No releases yet" else "暂无发布记录")
            }
            else -> Column(verticalArrangement = Arrangement.spacedBy(SettingsGroupGap)) {
                for (item in items) {
                    SettingsGroupCard {
                        SettingsLine(
                            icon = Icons.Outlined.History, title = "v${item.version}",
                            value = item.createdAt.take(10),
                        )
                        SettingsRowDivider()
                        Text(
                            item.changelog.ifBlank { if (english) "Performance and stability improvements" else "常规性能与稳定性优化" },
                            modifier = Modifier.padding(start = 48.dp, end = 16.dp, top = 10.dp, bottom = 14.dp),
                            fontSize = 14.sp, lineHeight = 21.sp, color = palette.labelSecondary,
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Subpage: Feedback & Error Logs

/**
 * 问题反馈与运行日志上报子页面：支持问题分类选择、脱敏日志预览开关、生成可供开发者检索的记录码以及官方 QQ 群深链跳转/复制兜底。
 */
@Composable
private fun FeedbackReportSubpage(
    viewModel: ChatViewModel,
    split: Boolean,
) {
    val state by viewModel.uiState.collectAsState()
    val logs by viewModel.logStore.logs.collectAsState()
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    var issueType by remember { mutableStateOf(AppLogStore.issueTypeOptions.first()) }
    var description by remember { mutableStateOf("") }
    var contact by remember { mutableStateOf("") }
    var includeLogs by remember { mutableStateOf(true) }
    var showLogPreview by remember { mutableStateOf(false) }
    var submitting by remember { mutableStateOf(false) }
    var submitError by remember { mutableStateOf<String?>(null) }
    var reportCode by remember { mutableStateOf<String?>(null) }
    var copiedCode by remember { mutableStateOf(false) }

    val english = state.settings.locale == AppLocale.EN_US
    // Keep the original issue key in the report even when its display label is translated.
    fun issueLabel(key: String): String = if (!english) key else when (key) {
        "页面白屏或闪退" -> "Blank screen or crash"
        "对话报错 / 无法回复" -> "Chat error or missing reply"
        "语音或朗读异常" -> "Speech or read-aloud issue"
        "一键导入记录失败" -> "Failed chat migration"
        "文件 / 图片上传失败" -> "Failed file or image upload"
        "界面显示或排版异常" -> "Display or layout issue"
        "其他问题" -> "Other"
        else -> key
    }
    val community: @Composable () -> Unit = {
        SettingsSection(if (english) "Community" else "交流与帮助") {
            SettingsNavRow(
                icon = Icons.Outlined.Groups,
                title = if (english) "Official QQ group" else "官方反馈 QQ 群",
                trailingValue = NuwaDefaults.QQ_GROUP_NUMBER,
                external = true,
                onClick = {
                    val opened = runCatching {
                        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(NuwaDefaults.QQ_GROUP_DEEP_LINK)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        true
                    }.getOrDefault(false)
                    if (!opened) {
                        copyToClipboard(context, NuwaDefaults.QQ_GROUP_NUMBER)
                        viewModel.showToast(if (english) "QQ unavailable. Group number copied." else "未检测到 QQ，已复制群号 ${NuwaDefaults.QQ_GROUP_NUMBER}")
                    }
                },
            )
            SettingsRowDivider()
            SettingsNavRow(
                icon = Icons.Outlined.ContentCopy, title = if (english) "Copy group number" else "复制群号",
                onClick = {
                    copyToClipboard(context, NuwaDefaults.QQ_GROUP_NUMBER)
                    viewModel.showToast(if (english) "Group number copied" else "已复制群号 ${NuwaDefaults.QQ_GROUP_NUMBER}")
                },
            )
        }
    }
    val code = reportCode
    if (code != null) {
        SettingsPanes(
            split = split,
            first = {
                SettingsSection(if (english) "Feedback sent" else "提交成功") {
                    SettingsLine(
                        icon = Icons.Outlined.CheckCircleOutline, title = if (english) "Report code" else "反馈记录码",
                        value = code,
                        subtitle = if (english) "Share this code with the developer to help identify the issue." else "请将记录码发给开发者，方便定位问题。",
                    )
                    SettingsRowDivider()
                    SettingsNavRow(
                        icon = Icons.Outlined.ContentCopy,
                        title = if (english) { if (copiedCode) "Copied" else "Copy report code" }
                            else if (copiedCode) "已复制记录码" else "复制记录码",
                        onClick = {
                            copyToClipboard(context, code)
                            copiedCode = true
                            scope.launch { delay(2000); copiedCode = false }
                        },
                    )
                    SettingsRowDivider()
                    SettingsNavRow(
                        icon = Icons.Outlined.Feedback, title = if (english) "Submit another report" else "继续提交",
                        onClick = {
                            reportCode = null
                            description = ""
                            submitError = null
                            copiedCode = false
                        },
                    )
                }
            },
            second = community,
        )
        return
    }
    SettingsPanes(
        split = split,
        first = {
            SettingsSection(if (english) "Issue details" else "反馈内容") {
                SettingsDropdownRow(
                    icon = Icons.Outlined.Feedback,
                    title = if (english) "Issue type" else "问题类型",
                    selectedValue = issueType,
                    selectedLabel = issueLabel(issueType),
                    options = AppLogStore.issueTypeOptions.map { it to issueLabel(it) },
                    onSelect = { issueType = it },
                )
                SettingsRowDivider(startPadding = 16)
                Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    SettingsFormField(
                        if (english) "Description" else "详细描述", description, { description = it },
                        if (english) "What happened? How can we reproduce it?" else "请描述复现步骤或异常现象…", minLines = 3,
                    )
                    SettingsFormField(
                        if (english) "Contact (optional)" else "联系方式（可选）", contact, { contact = it },
                        if (english) "Email / WeChat / GitHub ID" else "邮箱 / 微信 / GitHub ID",
                    )
                }
            }
        },
        second = {
            SettingsSection(if (english) "Diagnostics" else "诊断信息") {
                SettingsSwitchRow(
                    icon = Icons.Outlined.Description,
                    title = if (english) "Include device info and logs" else "附带设备信息与日志",
                    subtitle = if (english) "${logs.size} entries. API keys and tokens are redacted."
                        else "最近 ${logs.size} 条日志，已隐藏 API Key 与令牌。",
                    checked = includeLogs,
                    toggleFromRow = false,
                    onCheckedChange = { includeLogs = it },
                )
                if (includeLogs && logs.isNotEmpty()) {
                    SettingsRowDivider()
                    SettingsNavRow(
                        icon = Icons.Outlined.Visibility,
                        title = if (english) { if (showLogPreview) "Hide log preview" else "Preview logs" }
                            else if (showLogPreview) "收起日志预览" else "查看即将上传的日志",
                        endIcon = if (showLogPreview) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore,
                        onClick = { showLogPreview = !showLogPreview },
                    )
                    AnimatedVisibility(visible = showLogPreview) {
                        Column(
                            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).clip(RoundedCornerShape(10.dp)).background(palette.sheetBg).padding(10.dp),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            for (entry in logs.takeLast(15)) {
                                Text(
                                    text = "[${entry.level.key.uppercase()}] ${entry.source}: ${entry.message}",
                                    fontSize = 11.sp,
                                    fontFamily = FontFamily.Monospace,
                                    color = palette.labelSecondary,
                                    maxLines = 2,
                                )
                            }
                        }
                    }
                }
                Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    submitError?.let { Text(it, fontSize = 12.5.sp, color = palette.error) }
                    SettingsSubmitButton(
                        label = if (english) { if (submitting) "Sending…" else "Send feedback and get code" }
                            else if (submitting) "正在上报…" else "提交反馈并生成记录码",
                        enabled = !submitting && (description.trim().isNotEmpty() || includeLogs),
                        loading = submitting,
                        onClick = {
                            submitting = true
                            submitError = null
                            scope.launch {
                                try {
                                    val res = viewModel.logStore.submitReport(issueType, description, contact, includeLogs, state.settings)
                                    reportCode = res.code
                                } catch (e: kotlinx.coroutines.CancellationException) {
                                    throw e
                                } catch (e: Exception) {
                                    submitError = e.message ?: if (english) "Submission failed" else "提交失败"
                                } finally {
                                    submitting = false
                                }
                            }
                        },
                    )
                }
            }
            community()
        },
    )
}

// MARK: - Reusable Settings Chrome Helpers

/**
 * 悬浮下拉菜单单条选项模型。
 */
private data class SettingsDropdownOption(
    val id: String,
    val label: String,
    val isSelected: Boolean,
    val previewSize: Float?,
    val onSelect: () -> Unit,
)

/**
 * 当前激活的下拉菜单实例快照，携带唯一 `id`（驱动列表滚动定位与手势重置）及相对于设置容器的锚点矩形。
 */
private data class ActiveSettingsDropdown(
    val id: String = java.util.UUID.randomUUID().toString(),
    val anchorRect: Rect,
    val options: List<SettingsDropdownOption>,
)

/**
 * 设置抽屉级下拉菜单状态宿主，负责将触发行的 `LayoutCoordinates` 转换为抽屉根容器局部坐标并管理菜单开关。
 */
@Stable
private class SettingsDropdownHost {
    var rootCoords: LayoutCoordinates? = null
    var active by mutableStateOf<ActiveSettingsDropdown?>(null)

    fun open(triggerCoords: LayoutCoordinates?, options: List<SettingsDropdownOption>) {
        val root = rootCoords
        val rect = if (triggerCoords != null && triggerCoords.isAttached && root != null && root.isAttached) {
            root.localBoundingBoxOf(triggerCoords, clipBounds = false)
        } else {
            Rect(16f, 120f, 360f, 172f)
        }
        active = ActiveSettingsDropdown(anchorRect = rect, options = options)
    }

    fun close() {
        active = null
    }
}

private val LocalSettingsDropdownHost = staticCompositionLocalOf<SettingsDropdownHost?> { null }

/**
 * 下拉菜单相对于抽屉的布局（单位 `dp`）。上下空间不足时可在触发行侧面展开。
 */
internal data class SettingsDropdownPlacement(
    val leftDp: Float,
    val topDp: Float,
    val widthDp: Float,
    val heightDp: Float,
    val rowHeightDp: Float,
    val openBelow: Boolean,
    val beside: Boolean,
)

/** Anchor to the selected row, preferring the side that fits the whole menu. */
internal fun computeSettingsDropdownPlacement(
    anchorTopDp: Float,
    anchorBottomDp: Float,
    anchorRightDp: Float,
    containerWidthDp: Float,
    containerHeightDp: Float,
    optionCount: Int,
    fontScale: Float,
    labelWidthDp: Float = 0f,
    fontGrid: Boolean = false,
    anchorLeftDp: Float = 0f,
): SettingsDropdownPlacement {
    val horizontalMargin = 16f
    val verticalMargin = 16f
    val gap = 6f
    val scale = fontScale.coerceIn(1f, 1.6f)
    val maxAvailWidth = (containerWidthDp - horizontalMargin * 2f).coerceAtLeast(1f)
    val desiredWidth = if (fontGrid) 242f * scale.coerceAtMost(1.25f)
        else (labelWidthDp + 66f).coerceIn(168f, 310f)
    val menuWidth = desiredWidth.coerceAtMost(maxAvailWidth)
    val rowHeight = 48f + 24f * (scale - 1f)
    val count = optionCount.coerceAtLeast(1)
    val rowCount = if (fontGrid) 1 + (count - 1 + 2) / 3 else count
    val contentHeight = rowCount * rowHeight + (rowCount - 1) * (if (fontGrid) 6f else 2f) + 16f
    val safeHeight = (containerHeightDp - verticalMargin * 2f).coerceIn(1f, 310f)
    val spaceBelow = containerHeightDp - anchorBottomDp - verticalMargin - gap
    val spaceAbove = anchorTopDp - verticalMargin - gap
    val targetHeight = minOf(contentHeight, safeHeight)
    val openBelow = spaceBelow >= targetHeight || spaceBelow >= spaceAbove
    val available = if (openBelow) spaceBelow else spaceAbove
    // In a landscape split sheet a popover can use the other pane without covering its trigger.
    val besideLeft = when {
        available >= targetHeight -> null
        anchorRightDp + gap + menuWidth <= containerWidthDp - horizontalMargin -> anchorRightDp + gap
        anchorLeftDp - gap - menuWidth >= horizontalMargin -> anchorLeftDp - gap - menuWidth
        else -> null
    }
    val keepGrid = fontGrid && containerWidthDp > containerHeightDp
    val menuHeight = if (besideLeft != null || keepGrid) targetHeight
        else minOf(targetHeight, available.coerceAtLeast(rowHeight + 16f))

    val rawTop = when {
        besideLeft != null -> (anchorTopDp + anchorBottomDp - menuHeight) / 2f
        openBelow -> anchorBottomDp + gap
        else -> anchorTopDp - gap - menuHeight
    }
    val maxTop = (containerHeightDp - menuHeight - verticalMargin).coerceAtLeast(verticalMargin)
    val menuTop = rawTop.coerceIn(verticalMargin, maxTop)

    val rawLeft = besideLeft ?: (anchorRightDp - menuWidth)
    val maxLeft = (containerWidthDp - menuWidth - horizontalMargin).coerceAtLeast(horizontalMargin)
    val menuLeft = rawLeft.coerceIn(horizontalMargin, maxLeft)

    return SettingsDropdownPlacement(
        leftDp = menuLeft,
        topDp = menuTop,
        widthDp = menuWidth,
        heightDp = menuHeight,
        rowHeightDp = rowHeight,
        openBelow = openBelow,
        beside = besideLeft != null,
    )
}

/**
 * 统一悬浮毛玻璃下拉菜单渲染层：拦截外部点击立即收起，自动将长列表预滚至当前选中项附近，并以锚点角落为缩放轴执行入场/退场动画。
 */
@Composable
private fun SettingsDropdownOverlay(
    dropdown: ActiveSettingsDropdown?,
    containerWidth: androidx.compose.ui.unit.Dp,
    containerHeight: androidx.compose.ui.unit.Dp,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val density = LocalDensity.current

    var lastRendered by remember { mutableStateOf<ActiveSettingsDropdown?>(null) }
    if (dropdown != null) {
        lastRendered = dropdown
    }
    val shown = dropdown ?: lastRendered ?: return

    val rows = remember(shown.id) {
        val (sizes, other) = shown.options.partition { it.previewSize != null }
        other.map { listOf(it) } + sizes.chunked(3)
    }
    val fontGrid = rows.size != shown.options.size
    val measurer = rememberTextMeasurer()
    val labelWidth = remember(shown.id, measurer, density) {
        val style = TextStyle(fontSize = 15.sp, fontWeight = FontWeight.Medium)
        val widest = shown.options.maxOfOrNull { measurer.measure(it.label, style).size.width } ?: 0
        with(density) { widest.toDp().value }
    }
    val placement = computeSettingsDropdownPlacement(
        anchorTopDp = with(density) { shown.anchorRect.top.toDp().value },
        anchorBottomDp = with(density) { shown.anchorRect.bottom.toDp().value },
        anchorRightDp = with(density) { shown.anchorRect.right.toDp().value },
        anchorLeftDp = with(density) { shown.anchorRect.left.toDp().value },
        containerWidthDp = containerWidth.value,
        containerHeightDp = containerHeight.value,
        optionCount = shown.options.size,
        fontScale = density.fontScale,
        labelWidthDp = labelWidth,
        fontGrid = fontGrid,
    )
    val pivot = if (placement.beside) {
        val onRight = with(density) { placement.leftDp.dp.toPx() >= shown.anchorRect.right }
        TransformOrigin(if (onRight) 0f else 1f, .5f)
    } else TransformOrigin(1f, if (placement.openBelow) 0f else 1f)
    val menuShape = SettingsCardShape

    AnimatedVisibility(
        visible = dropdown != null,
        enter = fadeIn(tween(140)),
        exit = fadeOut(tween(115)),
        modifier = Modifier.fillMaxSize(),
    ) {
        Box(modifier = Modifier.fillMaxSize()) {
            // Keep the trigger legible behind the popup and consume outside taps.
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black.copy(alpha = if (palette.isDark) .19f else .055f))
                    .pointerInput(shown.id) {
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            down.consume()
                            onDismiss()
                        }
                    },
            )

            val listState = rememberLazyListState()
            LaunchedEffect(shown.id, placement.heightDp) {
                val selectedRow = rows.indexOfFirst { row -> row.any { it.isSelected } }
                val visible = ((placement.heightDp - 16f) / (placement.rowHeightDp + 2f)).toInt()
                listState.scrollToItem((selectedRow - visible / 2).coerceAtLeast(0))
            }

            val leftPx = with(density) { placement.leftDp.dp.roundToPx() }
            val topPx = with(density) { placement.topDp.dp.roundToPx() }

            Box(
                modifier = Modifier
                    .offset { IntOffset(leftPx, topPx) }
                    .animateEnterExit(
                        enter = scaleIn(
                            animationSpec = tween(170, easing = FastOutSlowInEasing),
                            initialScale = 0.94f,
                            transformOrigin = pivot,
                        ),
                        exit = scaleOut(
                            animationSpec = tween(115, easing = FastOutSlowInEasing),
                            targetScale = 0.95f,
                            transformOrigin = pivot,
                        ),
                    )
                    .width(placement.widthDp.dp)
                    .height(placement.heightDp.dp)
                    .shadow(12.dp, menuShape, ambientColor = palette.glassShadow, spotColor = palette.glassShadow)
                    .clip(menuShape)
                    .background(palette.cardBg)
                    .border(.75.dp, palette.controlBorder, menuShape)
                    .clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = {},
                    ),
            ) {
                LazyColumn(
                    state = listState,
                    contentPadding = PaddingValues(8.dp),
                    verticalArrangement = Arrangement.spacedBy(if (fontGrid) 6.dp else 2.dp),
                    modifier = Modifier.fillMaxSize(),
                ) {
                    itemsIndexed(rows, key = { _, row -> row.first().id }) { _, row ->
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            row.forEach { option ->
                                SettingsMenuOption(
                                    option, Modifier.weight(1f).heightIn(min = placement.rowHeightDp.dp),
                                ) {
                                    onDismiss()
                                    option.onSelect()
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsMenuOption(option: SettingsDropdownOption, modifier: Modifier, onClick: () -> Unit) {
    val palette = LocalNuwaPalette.current
    val shape = RoundedCornerShape(12.dp)
    val size = option.previewSize
    val foreground = if (option.isSelected) palette.brandText else palette.labelPrimary
    val background = when {
        option.isSelected -> palette.brandText.copy(alpha = if (palette.isDark) .18f else .10f)
        size != null -> palette.labelPrimary.copy(alpha = if (palette.isDark) .07f else .045f)
        else -> Color.Transparent
    }
    Row(
        modifier.clip(shape).background(background)
            .then(if (size != null && option.isSelected) Modifier.border(1.dp, palette.brandText.copy(alpha = .55f), shape) else Modifier)
            .semantics {
                selected = option.isSelected
                if (size != null) contentDescription = option.label
            }
            .nuwaTactileClickable(pressedScale = .975f, role = Role.RadioButton, onClick = onClick)
            .padding(horizontal = if (size != null) 3.dp else 12.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.Center,
    ) {
        if (size != null) {
            Text(
                size.toInt().toString(), fontSize = size.sp, lineHeight = (size + 5f).sp, maxLines = 1,
                color = foreground, fontWeight = if (option.isSelected) FontWeight.SemiBold else FontWeight.Medium,
            )
            Text("px", Modifier.padding(start = 3.dp), fontSize = 11.sp, color = foreground.copy(alpha = .68f))
        } else {
            Text(
                option.label, fontSize = 15.sp, lineHeight = 21.sp,
                fontWeight = if (option.isSelected) FontWeight.Medium else FontWeight.Normal,
                color = foreground, modifier = Modifier.weight(1f),
            )
            if (option.isSelected) {
                Icon(
                    if (LocalNuwaClassicUi.current) ClassicWebViewIcons.CheckOutline16 else Icons.Rounded.Check,
                    null, tint = palette.brandText, modifier = Modifier.size(18.dp),
                )
            }
        }
    }
}

/**
 * 接入 `LocalSettingsDropdownHost` 的通用键值下拉选择行，点击前自动收起软键盘并清除输入框焦点。
 */
@Composable
private fun <T> SettingsDropdownRow(
    icon: ImageVector,
    title: String,
    selectedValue: T,
    selectedLabel: String,
    options: List<Pair<T, String>>,
    previewSize: ((T) -> Float?)? = null,
    onSelect: (T) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val dropdownHost = LocalSettingsDropdownHost.current
    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    var anchorCoords by remember { mutableStateOf<LayoutCoordinates?>(null) }

    SettingsLine(
        icon, title, value = selectedLabel,
        modifier = Modifier
            .onGloballyPositioned { anchorCoords = it }
            .nuwaTactileClickable(pressedScale = .985f, role = Role.Button) {
                focusManager.clearFocus(force = true)
                keyboard?.hide()
                dropdownHost?.open(
                    triggerCoords = anchorCoords,
                    options = options.mapIndexed { idx, (value, label) ->
                        SettingsDropdownOption(
                            id = "${idx}_$label",
                            label = label,
                            isSelected = value == selectedValue,
                            previewSize = previewSize?.invoke(value),
                            onSelect = { onSelect(value) },
                        )
                    },
                )
            },
    ) {
        Icon(
            ClassicWebViewIcons.SelectorUpDown14,
            contentDescription = null,
            tint = palette.labelTertiary,
            modifier = Modifier.size(14.dp),
        )
    }
}

@Composable
private fun SettingsVisualEffectRow(
    mode: VisualEffectMode,
    locale: AppLocale,
    onSelect: (VisualEffectMode) -> Unit,
) {
    val effectiveTier = LocalNuwaVisualTier.current
    val activeTier = L10n.t(
        if (effectiveTier == NuwaVisualTier.SMOOTH) "visualModeSmooth" else "visualModeVisual",
        locale,
    )
    val selection = L10n.t(mode.displayNameKey(), locale)
    SettingsDropdownRow(
        icon = if (LocalNuwaClassicUi.current) ClassicWebViewIcons.SparkleOutline18 else Icons.Outlined.AutoAwesome,
        title = L10n.t("visualEffectMode", locale),
        selectedValue = mode,
        selectedLabel = if (mode == VisualEffectMode.AUTO) "$selection · $activeTier" else selection,
        options = VisualEffectMode.entries.map { it to L10n.t(it.displayNameKey(), locale) },
        onSelect = onSelect,
    )
}

/**
 * 设置表单输入字段组件，支持密码掩码、多行文本域高度扩展及尾部动作图标插槽。
 */
@Composable
internal fun SettingsFormField(
    label: String,
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    isSecret: Boolean = false,
    minLines: Int = 1,
    trailing: (@Composable () -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(label, fontSize = 13.sp, lineHeight = 18.sp, fontWeight = FontWeight.Medium, color = palette.labelSecondary)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = if (minLines > 1) 92.dp else 48.dp)
                .clip(RoundedCornerShape(12.dp))
                .background(palette.sheetBg)
                .then(if (trailing == null) Modifier.padding(horizontal = 12.dp, vertical = 10.dp) else Modifier.padding(start = 12.dp)),
            verticalAlignment = if (minLines > 1) Alignment.Top else Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                singleLine = minLines == 1,
                minLines = minLines,
                keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
                    keyboardType = if (isSecret) androidx.compose.ui.text.input.KeyboardType.Password else androidx.compose.ui.text.input.KeyboardType.Text,
                ),
                visualTransformation = if (isSecret) PasswordVisualTransformation() else VisualTransformation.None,
                textStyle = TextStyle(color = palette.labelPrimary, fontSize = 15.sp, lineHeight = 21.sp),
                cursorBrush = SolidColor(palette.brand),
                modifier = Modifier.weight(1f),
                decorationBox = { inner ->
                    if (value.isEmpty()) Text(placeholder, fontSize = 14.sp, lineHeight = 20.sp, color = palette.labelTertiary, maxLines = minLines, overflow = TextOverflow.Ellipsis)
                    inner()
                },
            )
            trailing?.invoke()
        }
    }
}

/**
 * 单次对话最大输出 Token 设置行与独立配置弹窗：抽离为小组件以控制 SettingsSheet 主函数 DEX 寄存器数量。
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun MaxOutputTokensRow(
    value: Int?,
    locale: AppLocale,
    onSave: (Int?) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val isEn = locale == AppLocale.EN_US
    var showDialog by remember { mutableStateOf(false) }

    SettingsNavRow(
        icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.AutoMirrored.Outlined.ShortText,
        title = if (isEn) "Reply limit (tokens)" else "回复长度上限",
        trailingValue = value?.let { if (isEn) "$it" else "$it Token" } ?: if (isEn) "Default" else "模型默认",
        onClick = { showDialog = true },
    )

    if (showDialog) {
        var text by remember(value) { mutableStateOf(value?.toString().orEmpty()) }
        val parsed = text.trim().toIntOrNull()
        val isBlank = text.isBlank()
        val isValid = isBlank || (parsed != null && parsed in 256..131_072)
        val presets = remember { listOf<Int?>(null, 4096, 8192, 16384, 32768, 65536) }

        AlertDialog(
            onDismissRequest = { showDialog = false },
            title = {
                Text(
                    text = if (isEn) "Max output tokens" else "最大输出 Token",
                    fontWeight = FontWeight.SemiBold,
                )
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text(
                        text = if (isEn)
                            "Set an explicit max output limit per reply (256–131072). Leave empty to follow the model default. Does not affect compaction or auto-title."
                        else
                            "限制模型单次回复的最大输出长度（256–131072）。留空则跟随模型默认上限；不影响记忆压缩与标题总结。",
                        fontSize = 13.sp,
                        color = palette.labelSecondary,
                    )
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        for (preset in presets) {
                            val selected = if (preset == null) isBlank else parsed == preset
                            Box(
                                modifier = Modifier
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(if (selected) palette.brand.copy(alpha = 0.14f) else palette.sheetBg)
                                    .border(
                                        width = 1.dp,
                                        color = if (selected) palette.brand else palette.controlBorder,
                                        shape = RoundedCornerShape(10.dp),
                                    )
                                    .clickable { text = preset?.toString().orEmpty() }
                                    .padding(horizontal = 10.dp, vertical = 6.dp),
                            ) {
                                Text(
                                    text = preset?.toString() ?: if (isEn) "Default" else "默认",
                                    fontSize = 13.sp,
                                    fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                                    color = if (selected) palette.brandText else palette.labelPrimary,
                                )
                            }
                        }
                    }
                    OutlinedTextField(
                        value = text,
                        onValueChange = { raw ->
                            text = raw.filter { it.isDigit() }.take(6)
                        },
                        singleLine = true,
                        isError = !isValid,
                        label = { Text(if (isEn) "Custom (256–131072, empty = default)" else "自定义（256–131072，留空为默认）") },
                        supportingText = if (!isValid) {
                            { Text(if (isEn) "Enter a number between 256 and 131072" else "请输入 256 到 131072 之间的整数") }
                        } else null,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            },
            confirmButton = {
                TextButton(
                    enabled = isValid,
                    onClick = {
                        showDialog = false
                        onSave(if (isBlank) null else parsed!!.coerceIn(256, 131_072))
                    },
                ) {
                    Text(if (isEn) "Save" else "保存", fontWeight = FontWeight.SemiBold)
                }
            },
            dismissButton = {
                TextButton(onClick = { showDialog = false }) {
                    Text(if (isEn) "Cancel" else "取消")
                }
            },
        )
    }
}
