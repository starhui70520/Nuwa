package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.viewmodel.MemoryAccess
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
import androidx.compose.foundation.Image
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
import androidx.compose.foundation.layout.fillMaxHeight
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
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.rounded.Logout
import androidx.compose.material.icons.automirrored.rounded.MenuBook
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.AddComment
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.CreditCard
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Feedback
import androidx.compose.material.icons.rounded.FormatSize
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Info
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.LightMode
import androidx.compose.material.icons.rounded.LocationOn
import androidx.compose.material.icons.rounded.Person
import androidx.compose.material.icons.rounded.PrivacyTip
import androidx.compose.material.icons.rounded.Psychology
import androidx.compose.material.icons.rounded.Storage
import androidx.compose.material.icons.rounded.SystemUpdate
import androidx.compose.material.icons.rounded.UnfoldMore
import androidx.compose.material.icons.rounded.Vibration
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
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
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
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
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import com.rankchord.nuwa.nativeapp.BuildConfig
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ProviderDraft
import com.rankchord.nuwa.nativeapp.ui.components.ApiVerification
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.NuwaVisualTier
import com.rankchord.nuwa.nativeapp.model.ProviderPreset
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.TtsVoice
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.UserLocation
import com.rankchord.nuwa.nativeapp.model.VisualEffectMode
import com.rankchord.nuwa.nativeapp.network.ReleaseHistoryItem
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.components.copyToClipboard
import com.rankchord.nuwa.nativeapp.ui.theme.DeepSeekLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaGesturePhysics
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * 模块职责：全功能 iOS 风格底部抽屉式设置中心，统一承载根设置页与六大水平推入子页面（账号与自定义 API 渠道、
 * RankAI 额度账单、数据迁移与备份导入导出、位置上下文选择、版本更新日志、脱敏运行日志上报与问题反馈），并内置自适应毛玻璃悬浮下拉菜单系统。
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
 *   `SettingsVisualEffectRow` 在窄屏（`< 340.dp`）或放大字号（`fontScale > 1.15f`）下自动降级为双行堆叠以防截断。
 */

/**
 * 设置抽屉内部导航页面枚举，驱动 `AnimatedContent` 水平推入/弹出转场与返回键栈回退。
 */
enum class SettingsPage {
    ROOT,
    ACCOUNT,
    BALANCE,
    DATA,
    LOCATION,
    CHANGELOG,
    FEEDBACK,
}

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

    var page by remember(initialPage) { mutableStateOf(initialPage) }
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

    val pageTitle = when (page) {
        SettingsPage.ROOT -> L10n.t("settings", locale)
        SettingsPage.ACCOUNT -> L10n.t("accountManage", locale)
        SettingsPage.BALANCE -> L10n.t("balanceManage", locale)
        SettingsPage.DATA -> L10n.t("dataManage", locale)
        SettingsPage.LOCATION -> L10n.t("location", locale)
        SettingsPage.CHANGELOG -> L10n.t("releaseNotes", locale)
        SettingsPage.FEEDBACK -> L10n.t("feedbackReport", locale)
    }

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
            page != SettingsPage.ROOT -> page = SettingsPage.ROOT
            else -> dismissSmoothly()
        }
    }

    BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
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
                .padding(top = 14.dp)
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
                            .padding(top = 9.dp, bottom = 2.dp)
                            .width(38.dp)
                            .height(4.dp)
                            .clip(CircleShape)
                            .background(palette.labelPrimary.copy(alpha = 0.22f)),
                    )

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp)
                            .padding(top = 6.dp, bottom = 10.dp),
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
                                        page = SettingsPage.ROOT
                                    },
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(
                                    if (classicUi) ClassicWebViewIcons.ChevronLeftOutline18 else Icons.AutoMirrored.Rounded.ArrowBack,
                                    contentDescription = "返回",
                                    tint = palette.labelPrimary,
                                    modifier = Modifier.size(18.dp),
                                )
                            }
                        } else {
                            Spacer(modifier = Modifier.size(36.dp))
                        }

                        Text(
                            text = pageTitle,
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
                                contentDescription = "关闭",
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
                        if (targetState != SettingsPage.ROOT) {
                            (slideInHorizontally { it / 3 } + fadeIn()) togetherWith (slideOutHorizontally { -it / 4 } + fadeOut())
                        } else {
                            (slideInHorizontally { -it / 4 } + fadeIn()) togetherWith (slideOutHorizontally { it / 3 } + fadeOut())
                        }
                    },
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                    label = "settingsPageTransition",
                ) { activePage ->
                    val pageScrollState = rememberScrollState()
                    SideEffect {
                        if (activePage == page) {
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
                    Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .verticalScroll(pageScrollState)
                            .navigationBarsPadding()
                            .padding(horizontal = 16.dp)
                            .padding(bottom = 36.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        when (activePage) {
                    SettingsPage.ROOT -> {
                        val s = state.settings
                        // Group 1: Account
                        SettingsGroupTitle(L10n.t("groupAccount", locale))
                        SettingsGroupCard {
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.UserOutline18 else Icons.Rounded.Person,
                                title = L10n.t("accountManage", locale),
                                trailingValue = s.profileDisplayName,
                                onClick = { page = SettingsPage.ACCOUNT },
                            )
                            SettingsRowDivider()
                            val balDisplay = when {
                                s.isUsingRankAIFree && !s.shouldShowRankAIGiftUi -> L10n.t("apiBalanceFree", locale)
                                s.visibleBalanceText != null -> s.visibleBalanceText!!
                                else -> L10n.t("topUp", locale)
                            }
                            val balColor = when {
                                s.isUsingRankAIFree && !s.shouldShowRankAIGiftUi -> palette.brandText
                                s.cachedBalance?.isLow == true -> palette.error
                                s.visibleBalanceText != null -> palette.brandText
                                else -> palette.labelSecondary
                            }
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.WalletOutline18 else Icons.Rounded.CreditCard,
                                title = L10n.t("apiBalance", locale),
                                trailingValue = balDisplay,
                                trailingColor = balColor,
                                onClick = {
                                    if (s.isUsingRankAIFree) page = SettingsPage.BALANCE
                                    else onOpenUrl(NuwaDefaults.DEEPSEEK_TOP_UP_URL)
                                },
                            )
                            SettingsRowDivider()
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.DataOutline16 else Icons.Rounded.Storage,
                                title = L10n.t("dataManage", locale),
                                trailingValue = "${state.sessionCount} 条对话",
                                onClick = { page = SettingsPage.DATA },
                            )
                        }

                        // Group 2: App
                        SettingsGroupTitle(L10n.t("groupApp", locale))
                        SettingsGroupCard {
                            SettingsDropdownRow(
                                icon = if (classicUi) ClassicWebViewIcons.GlobeOutline18 else Icons.Rounded.Language,
                                title = L10n.t("language", locale),
                                selectedValue = s.locale,
                                selectedLabel = s.locale.label,
                                options = AppLocale.entries.map { it to it.label },
                                onSelect = { loc -> viewModel.updateSettings { it.copy(locale = loc) } },
                            )
                            SettingsRowDivider()
                            SettingsDropdownRow(
                                icon = if (classicUi) ClassicWebViewIcons.SunOutline18 else Icons.Rounded.LightMode,
                                title = L10n.t("appearance", locale),
                                selectedValue = s.themeMode,
                                selectedLabel = s.themeMode.label(locale),
                                options = ThemeMode.entries.map { it to it.label(locale) },
                                onSelect = { m -> viewModel.updateSettings { it.copy(themeMode = m) } },
                            )
                            SettingsRowDivider()
                            SettingsDropdownRow(
                                icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.History,
                                title = if (locale == AppLocale.EN_US) "App version" else "版本切换",
                                selectedValue = state.switchingUiStyleTarget ?: s.uiStyle,
                                selectedLabel = if (state.switchingUiStyleTarget != null) {
                                    if (locale == AppLocale.EN_US) "Switching…" else "切换中…"
                                } else {
                                    s.uiStyle.label(locale)
                                },
                                options = UiStyle.entries.map { it to it.label(locale) },
                                onSelect = { style -> viewModel.switchUiStyle(style) },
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
                            SettingsDropdownRow(
                                icon = if (classicUi) ClassicWebViewIcons.FontSizeOutline18 else Icons.Rounded.FormatSize,
                                title = L10n.t("fontSize", locale),
                                selectedValue = if (s.followSystemFontScale) -1f else s.chatFontSize,
                                selectedLabel = if (s.followSystemFontScale) {
                                    "跟随系统"
                                } else {
                                    val px = s.chatFontSize.toInt()
                                    if (px == 16) "16px（默认）" else "${px}px"
                                },
                                options = listOf(-1f to "跟随系统字体大小") + NuwaDefaults.FONT_SIZE_OPTIONS.map { sz ->
                                    val px = sz.toInt()
                                    sz to (if (px == 16) "16px（默认）" else "${px}px")
                                },
                                onSelect = { chosen ->
                                    if (chosen < 0f) {
                                        viewModel.updateSettings { it.copy(followSystemFontScale = true) }
                                    } else {
                                        viewModel.updateSettings { it.copy(followSystemFontScale = false, chatFontSize = chosen) }
                                    }
                                },
                            )
                            SettingsRowDivider()
                            SettingsSwitchRow(
                                icon = if (classicUi) ClassicWebViewIcons.FontSizeOutline18 else Icons.Rounded.FormatSize,
                                title = "传统 TextView 字体兼容",
                                subtitle = "仅系统主题字体未生效时开启",
                                checked = s.useClassicTextViewForThemeFont,
                                onCheckedChange = { next -> viewModel.updateSettings { it.copy(useClassicTextViewForThemeFont = next) } },
                            )
                            SettingsRowDivider()
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.LocationOn,
                                title = L10n.t("location", locale),
                                trailingValue = LocationCatalog.displayName(s.location, locale),
                                onClick = { page = SettingsPage.LOCATION },
                            )
                            SettingsRowDivider()
                            SettingsSwitchRow(
                                icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.History,
                                title = if (locale == AppLocale.EN_US) "Include date & context" else "附带日期与环境上下文",
                                subtitle = if (locale == AppLocale.EN_US)
                                    "Send current date, weekday, and location to the model (turn off for fictional timelines)"
                                else "向模型发送当前日期、星期与地区信息（创作或角色扮演可关闭，避免干扰架空时间线）",
                                checked = s.includeTimeContext,
                                onCheckedChange = { next -> viewModel.updateSettings { it.copy(includeTimeContext = next) } },
                            )
                            SettingsRowDivider()
                            MaxOutputTokensRow(
                                value = s.maxOutputTokens,
                                locale = locale,
                                onSave = { next -> viewModel.updateSettings { it.copy(maxOutputTokens = next) } },
                            )
                            SettingsRowDivider()
                            SettingsSwitchRow(
                                icon = if (classicUi) ClassicWebViewIcons.ThinkOutline16 else Icons.Rounded.Psychology,
                                title = if (locale == AppLocale.EN_US) "Always expand thinking" else "思考过程全程展开",
                                checked = s.alwaysExpandThinking,
                                onCheckedChange = { next -> viewModel.updateSettings { it.copy(alwaysExpandThinking = next) } },
                            )
                            SettingsRowDivider()
                            SettingsSwitchRow(
                                icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.AutoAwesome,
                                title = if (locale == AppLocale.EN_US) "Auto-generate chat title" else "自动生成对话标题",
                                subtitle = if (locale == AppLocale.EN_US)
                                    "Concurrently summarize a concise title from your first message when sent (on by default; custom API channels send one tiny extra request)"
                                else "发送首条消息时并行根据输入需求提炼简短标题（默认开启，非 DeepSeek 账号渠道会额外发起一次轻量请求，可随时关闭）",
                                checked = s.effectiveAutoGenerateTitle,
                                onCheckedChange = { next -> viewModel.updateSettings { it.copy(autoGenerateTitle = next) } },
                            )
                            SettingsRowDivider()
                            SettingsSwitchRow(
                                icon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.Vibration,
                                title = if (locale == AppLocale.EN_US) "Haptic feedback" else "触感反馈",
                                checked = s.hapticFeedbackEnabled,
                                onCheckedChange = { next -> viewModel.updateSettings { it.copy(hapticFeedbackEnabled = next) } },
                            )
                            SettingsRowDivider()
                            SettingsSwitchRow(
                                icon = if (classicUi) ClassicWebViewIcons.NewChatBubble20 else Icons.Rounded.AddComment,
                                title = if (locale == AppLocale.EN_US) "Pull up for new chat" else "上滑创建新会话",
                                checked = s.pullUpNewChatEnabled,
                                onCheckedChange = { next -> viewModel.updateSettings { it.copy(pullUpNewChatEnabled = next) } },
                            )
                            SettingsRowDivider()
                            SettingsSwitchRow(
                                icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.Description,
                                title = if (locale == AppLocale.EN_US) "Auto Context Compaction" else "自动上下文压缩",
                                checked = s.autoCompactEnabled,
                                onCheckedChange = { next ->
                                    if (next) showAutoCompactCaution = true
                                    else viewModel.setGlobalAutoCompact(false)
                                },
                            )
                            if (s.hasActiveCredential && !s.isUsingRankAIFree) {
                                SettingsRowDivider()
                                SettingsSwitchRow(
                                    icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.Description,
                                    title = if (locale == AppLocale.EN_US) "Allow automatic summaries via RankAI" else "允许使用 RankAI 自动压缩",
                                    subtitle = if (locale == AppLocale.EN_US)
                                        "Share dialogue, previous summaries and document excerpts from this channel, including character chats. Nuwa pays for summaries."
                                    else "允许将当前渠道的对话、前序摘要和文档摘录发给 RankAI，包含角色会话。压缩由平台付费。关闭后仍可单次确认。",
                                    checked = MemoryAccess.allowsSummary(s),
                                    onCheckedChange = { enabled -> viewModel.updateSettings { MemoryAccess.setSummary(it, enabled) } },
                                )
                            }
                            if (s.hasActiveCredential) {
                                SettingsRowDivider()
                                SettingsSwitchRow(
                                    icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.Description,
                                    title = if (locale == AppLocale.EN_US) "Extract character memories automatically" else "自动提炼角色记忆",
                                    subtitle = if (locale == AppLocale.EN_US)
                                        "Send profile, memories and dialogue to this model. May consume personal balance or quota."
                                    else "将角色信息、已有记忆和对话片段发送到当前模型，可能消耗个人余额或额度。",
                                    checked = MemoryAccess.allowsExtraction(s),
                                    onCheckedChange = { enabled -> viewModel.updateSettings { MemoryAccess.setExtraction(it, enabled) } },
                                )
                            }
                        }

                        // Group 3: Voice
                        SettingsGroupTitle(L10n.t("groupVoice", locale))
                        SettingsGroupCard {
                            SettingsDropdownRow(
                                icon = if (classicUi) ClassicWebViewIcons.VolumeOutline18 else Icons.AutoMirrored.Rounded.VolumeUp,
                                title = L10n.t("ttsVoice", locale),
                                selectedValue = s.ttsVoice,
                                selectedLabel = s.ttsVoice.label(locale),
                                options = TtsVoice.entries.map { it to it.label(locale) },
                                onSelect = { v -> viewModel.updateSettings { it.copy(ttsVoice = v) } },
                            )
                            SettingsRowDivider()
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
                                icon = if (classicUi) ClassicWebViewIcons.VolumeOutline18 else Icons.AutoMirrored.Rounded.VolumeUp,
                                title = "系统语音引擎",
                                trailingValue = remember { viewModel.speechService.detectSystemSpeechEngineLabel() },
                                onClick = {
                                    runCatching {
                                        context.startActivity(Intent("com.android.settings.TTS_SETTINGS").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                    }
                                },
                            )
                        }
                        Text(
                            text = "自动模式在配置 API Key 时优先云端朗读，否则无缝使用系统原生语音服务",
                            fontSize = 12.sp,
                            color = palette.labelTertiary,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                        )

                        // Group 4: About
                        SettingsGroupTitle(L10n.t("groupAbout", locale))
                        SettingsGroupCard {
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.InfoCircleOutline18 else Icons.Rounded.Info,
                                title = L10n.t("version", locale),
                                trailingValue = "v${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
                                showChevron = false,
                                onClick = null,
                            )
                            SettingsRowDivider()
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.DownloadOutline16 else Icons.Rounded.SystemUpdate,
                                title = if (state.checkingUpdate) L10n.t("checkingUpdate", locale) else L10n.t("checkUpdate", locale),
                                onClick = { viewModel.checkForUpdates(silent = false) },
                            )
                            SettingsRowDivider()
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.Description,
                                title = L10n.t("releaseNotes", locale),
                                onClick = { page = SettingsPage.CHANGELOG },
                            )
                            SettingsRowDivider()
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.Feedback,
                                title = L10n.t("feedbackReport", locale),
                                onClick = { page = SettingsPage.FEEDBACK },
                            )
                            SettingsRowDivider()
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.AutoMirrored.Rounded.MenuBook,
                                title = L10n.t("docs", locale),
                                onClick = { onOpenUrl(NuwaDefaults.API_DOCS_URL) },
                            )
                            SettingsRowDivider()
                            SettingsNavRow(
                                icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.PrivacyTip,
                                title = L10n.t("privacyPolicy", locale),
                                onClick = { onOpenUrl(NuwaDefaults.PRIVACY_POLICY_URL) },
                            )
                        }

                        // Sign out standalone card
                        Spacer(modifier = Modifier.height(14.dp))
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = if (classicUi) 50.dp else 52.dp)
                                .clip(RoundedCornerShape(16.dp))
                                .background(palette.cardBg)
                                .clickable { showSignOutConfirm = true }
                                .padding(horizontal = 16.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            Icon(
                                if (classicUi) ClassicWebViewIcons.LogoutOutline18 else Icons.AutoMirrored.Rounded.Logout,
                                contentDescription = null,
                                tint = palette.error,
                                modifier = Modifier.size(if (classicUi) 18.dp else 22.dp),
                            )
                            Text(L10n.t("signOut", locale), fontSize = if (classicUi) 15.sp else 16.sp, fontWeight = FontWeight.Medium, color = palette.error)
                        }

                        // Compliance ICP Footer
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(top = 18.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Text(
                                text = NuwaDefaults.ICP_NUMBER,
                                fontSize = 12.sp,
                                color = palette.labelTertiary,
                                modifier = Modifier.clickable { onOpenUrl(NuwaDefaults.ICP_URL) },
                            )
                            Text("内容由 AI 生成，请仔细甄别，并合法使用", fontSize = 12.sp, color = palette.labelTertiary)
                        }
                    }

                    SettingsPage.ACCOUNT -> {
                        AccountSettingsSubpage(
                            viewModel = viewModel,
                            onOpenRankChordLogin = onOpenRankChordLogin,
                            onOpenRankChordProfile = onOpenRankChordProfile,
                            onLaunchDeepSeekOAuth = onLaunchDeepSeekOAuth,
                        )
                    }

                    SettingsPage.BALANCE -> {
                        RankAIBalanceSection(
                            viewModel = viewModel,
                            onOpenUrl = onOpenUrl,
                            onSharePdf = onSharePdf,
                            onSavePdf = onSavePdf,
                        )
                    }

                    SettingsPage.DATA -> {
                        DataManagementSubpage(
                            viewModel = viewModel,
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
                        FeedbackReportSubpage(viewModel = viewModel, onOpenUrl = onOpenUrl)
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
            text = { Text("将清除本地保存的 RankChord 账号、DeepSeek 账号与 API Key 凭据，历史对话仍保留在设备上。") },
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

// MARK: - Subpage: Account Management

/**
 * 账号与自定义 API 渠道管理子页面。
 *
 * 并列管理 RankChord 平台账号、DeepSeek 开放平台账号与自定义 API（OpenAI / Anthropic / Gemini 协议），
 * 编辑草稿在点击验证通过前不会污染当前生效路由，跨站点切换 Base URL 时自动清空草稿密钥。
 */
@Composable
private fun AccountSettingsSubpage(
    viewModel: ChatViewModel,
    onOpenRankChordLogin: () -> Unit,
    onOpenRankChordProfile: () -> Unit,
    onLaunchDeepSeekOAuth: () -> Unit,
) {
    val state by viewModel.uiState.collectAsState()
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val s = state.settings
    val locale = s.locale

    var protocol by remember(s.apiProtocol) { mutableStateOf(s.apiProtocol) }
    var baseUrl by remember(s.apiBaseUrl) { mutableStateOf(s.apiBaseUrl) }
    var model by remember(s.apiModel) { mutableStateOf(s.apiModel) }
    var apiKey by remember(s.apiKey) { mutableStateOf(s.apiKey) }
    var showKey by remember { mutableStateOf(false) }
    val verification = remember { ApiVerification() }
    val verifying = verification.busy
    fun editEndpoint(value: String) {
        if (!ProviderDraft(baseUrl, model).canCarryKeyTo(value)) apiKey = ""
        baseUrl = value
        verification.reset()
    }
    val dropdownHost = LocalSettingsDropdownHost.current
    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    var presetAnchorCoords by remember { mutableStateOf<LayoutCoordinates?>(null) }
    var protoAnchorCoords by remember { mutableStateOf<LayoutCoordinates?>(null) }

    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        // Card 1: Platform Accounts (1:1 iOS compact horizontal HStack layout — text ellipsizes on left, buttons pinned on right)
        SettingsGroupCard {
            // RankChord Account Row
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        if (s.isRankChordSignedIn) {
                            RankChordAvatarImage(urlString = s.rcUser?.avatarUrl, size = 22.dp)
                        }
                        Text(
                            text = if (s.isRankChordSignedIn) s.rcUser?.displayName ?: L10n.t("rcAccountLabel", locale) else L10n.t("rcAccountLabel", locale),
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.labelPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        if (s.isRankChordSignedIn && !s.shouldShowRankAIGiftUi) {
                            Box(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(palette.amberBg)
                                    .padding(horizontal = 7.dp, vertical = 2.dp),
                            ) {
                                Text(
                                    text = if (locale == AppLocale.EN_US) "Free" else "限时免费",
                                    fontSize = 10.5.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.amber,
                                    maxLines = 1,
                                    softWrap = false,
                                )
                            }
                        }
                    }

                    if (!s.isRankChordSignedIn) {
                        Text(
                            text = L10n.t("rcAccountSignedOutDesc", locale),
                            fontSize = 12.sp,
                            color = palette.labelTertiary,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    } else {
                        val activeTarget = s.rcUser?.primaryEmail?.trim()?.ifEmpty { null }
                            ?: s.rcUser?.displayName
                            ?: L10n.t("rcAccountLabel", locale)
                        val sub = if (s.isUsingRankAIFree) {
                            L10n.t("rcAccountActive", locale).replace("{name}", activeTarget)
                        } else {
                            L10n.t("rcAccountInactive", locale)
                        }
                        Text(
                            text = sub,
                            fontSize = 12.sp,
                            color = palette.labelTertiary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )

                        if (s.shouldShowRankAIGiftUi && s.isUsingRankAIFree && s.cachedBalance != null) {
                            val b = s.cachedBalance
                            val breakdown = L10n.t("rankaiBalanceBreakdown", locale)
                                .replace("{granted}", b.grantedBalance ?: "0")
                                .replace("{toppedUp}", b.toppedUpBalance ?: "0")
                            Text(
                                text = breakdown,
                                fontSize = 12.sp,
                                color = palette.labelTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            val expiringLot = b.grantedLots.firstOrNull {
                                !it.expiresAt.isNullOrBlank() && (it.remainingBalance.toDoubleOrNull() ?: 0.0) > 0.0
                            }
                            if (expiringLot != null) {
                                val expLabel = expiringLot.expiresAt!!.take(16).replace('T', ' ')
                                Text(
                                    text = L10n.t("rankaiBalanceExpiringSoon", locale)
                                        .replace("{amount}", expiringLot.remainingBalance)
                                        .replace("{time}", expLabel),
                                    fontSize = 11.5.sp,
                                    color = palette.amber,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }
                }

                if (!s.isRankChordSignedIn) {
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(palette.brand)
                            .clickable(onClick = onOpenRankChordLogin)
                            .padding(horizontal = 14.dp, vertical = 8.dp),
                    ) {
                        Text(
                            text = L10n.t("rcAccountSignInButton", locale),
                            fontSize = 13.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = Color.White,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                } else {
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (s.isUsingRankAIFree) {
                            Box(
                                modifier = Modifier
                                    .nuwaPillSurface(palette)
                                    .clickable(onClick = onOpenRankChordProfile)
                                    .padding(horizontal = 12.dp, vertical = 7.dp),
                            ) {
                                Text(
                                    text = L10n.t("rcAccountEditProfileButton", locale),
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    softWrap = false,
                                )
                            }
                        } else {
                            Box(
                                modifier = Modifier
                                    .nuwaPillSurface(palette, selected = true)
                                    .clickable { viewModel.switchAuthMode(AuthMode.RANKAI_FREE) }
                                    .padding(horizontal = 12.dp, vertical = 7.dp),
                            ) {
                                Text(
                                    text = "切换使用",
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.brandText,
                                    maxLines = 1,
                                    softWrap = false,
                                )
                            }
                        }
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette, destructive = true)
                                .clickable { viewModel.logoutRankChordAccount() }
                                .padding(horizontal = 12.dp, vertical = 7.dp),
                        ) {
                            Text(
                                text = if (locale == AppLocale.EN_US) "Out" else "退出",
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.error,
                                maxLines = 1,
                                softWrap = false,
                            )
                        }
                    }
                }
            }

            SettingsRowDivider(startPadding = 16)

            // DeepSeek API Account Row (1:1 iOS compact horizontal HStack layout)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        if (s.dshToken.isNotBlank()) {
                            DeepSeekLogoImage(
                                contentDescription = "DeepSeek",
                                modifier = Modifier
                                    .size(22.dp)
                                    .clip(CircleShape)
                                    .border(0.75.dp, palette.controlBorder, CircleShape),
                            )
                        }
                        Text(
                            text = "DeepSeek API 账号",
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.labelPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    val dshSub = if (s.dshToken.isBlank()) {
                        "通过 DeepSeek 开放平台授权登录，免手动复制 API Key"
                    } else if (s.isUsingDeepSeekAccount) {
                        "当前生效：${s.dshAccountLabel.ifBlank { "DeepSeek API 账号" }}"
                    } else if (s.isUsingRankAIFree) {
                        "已登录（当前使用 RankChord 账号）"
                    } else {
                        "已登录（当前使用自定义 API Key）"
                    }
                    Text(
                        text = dshSub,
                        fontSize = 12.sp,
                        color = palette.labelTertiary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }

                if (s.dshToken.isBlank()) {
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(palette.brand)
                            .clickable(onClick = onLaunchDeepSeekOAuth)
                            .padding(horizontal = 14.dp, vertical = 8.dp),
                    ) {
                        Text(
                            text = "账号登录",
                            fontSize = 13.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = Color.White,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                } else {
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (!s.isUsingDeepSeekAccount) {
                            Box(
                                modifier = Modifier
                                    .nuwaPillSurface(palette, selected = true)
                                    .clickable { viewModel.switchAuthMode(AuthMode.DEEPSEEK_ACCOUNT) }
                                    .padding(horizontal = 12.dp, vertical = 7.dp),
                            ) {
                                Text(
                                    text = "切换使用",
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.brandText,
                                    maxLines = 1,
                                    softWrap = false,
                                )
                            }
                        }
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette, destructive = true)
                                .clickable { viewModel.logoutDeepSeekAccount() }
                                .padding(horizontal = 12.dp, vertical = 7.dp),
                        ) {
                            Text(
                                text = "退出",
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.error,
                                maxLines = 1,
                                softWrap = false,
                            )
                        }
                    }
                }
            }
        }

        // Section Header + Provider Preset Dropdown (1:1 iOS unified glass menu)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp)
                .padding(top = 6.dp, bottom = 0.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text("自定义 API 配置", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelTertiary)
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(3.dp),
                modifier = Modifier
                    .onGloballyPositioned { presetAnchorCoords = it }
                    .clip(RoundedCornerShape(8.dp))
                    .nuwaTactileClickable(pressedScale = 0.96f) {
                        focusManager.clearFocus(force = true)
                        keyboard?.hide()
                        dropdownHost?.open(
                            triggerCoords = presetAnchorCoords,
                            options = ProviderPreset.presets.map { preset ->
                                SettingsDropdownOption(
                                    id = preset.id,
                                    label = preset.label,
                                    isSelected = baseUrl.trim().equals(preset.baseUrl, ignoreCase = true) && protocol == preset.protocol,
                                    onSelect = {
                                        protocol = preset.protocol
                                        editEndpoint(preset.baseUrl)
                                        model = preset.model
                                    },
                                )
                            },
                        )
                    }
                    .padding(vertical = 4.dp, horizontal = 4.dp),
            ) {
                Text("填充模板", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                Icon(Icons.Rounded.UnfoldMore, contentDescription = null, tint = palette.brandText, modifier = Modifier.size(14.dp))
            }
        }

        // Card 2: Custom API Form (1:1 iOS flat protocol row + fields + verify/switch buttons)
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(16.dp))
                .background(palette.cardBg)
                .padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            // Flat iOS-style Protocol Picker Row (1:1 unified glass dropdown)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .onGloballyPositioned { protoAnchorCoords = it }
                    .clip(RoundedCornerShape(10.dp))
                    .nuwaTactileClickable(pressedScale = 0.985f) {
                        focusManager.clearFocus(force = true)
                        keyboard?.hide()
                        dropdownHost?.open(
                            triggerCoords = protoAnchorCoords,
                            options = ApiProtocol.entries.map { p ->
                                SettingsDropdownOption(
                                    id = p.key,
                                    label = p.label(locale),
                                    isSelected = protocol == p,
                                    onSelect = {
                                        if (protocol != p) {
                                            val current = ProviderDraft(baseUrl, model)
                                            val next = current.forProtocol(p)
                                            if (!current.canCarryKeyTo(next.baseUrl)) apiKey = ""
                                            protocol = p
                                            baseUrl = next.baseUrl
                                            model = next.model
                                            verification.reset()
                                        }
                                    },
                                )
                            },
                        )
                    }
                    .padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text("接口协议", fontSize = 14.5.sp, color = palette.labelPrimary)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(protocol.label(locale), fontSize = 14.5.sp, color = palette.labelSecondary)
                    Icon(Icons.Rounded.UnfoldMore, contentDescription = null, tint = palette.labelTertiary, modifier = Modifier.size(16.dp))
                }
            }

            SettingsFormField("API 地址 (Base URL)", baseUrl, ::editEndpoint, "https://api.deepseek.com")
            SettingsFormField("模型名称", model, { model = it; verification.reset() }, "deepseek-flash / gpt-4o / gemini-flash-latest")
            SettingsFormField(
                label = "API Key",
                value = apiKey,
                onValueChange = { apiKey = it; verification.reset() },
                placeholder = "sk-...",
                isSecret = !showKey,
                trailing = {
                    Icon(
                        imageVector = if (showKey) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility,
                        contentDescription = "切换显示",
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(18.dp).clickable { showKey = !showKey },
                    )
                },
            )

            verification.error?.let { Text(it, fontSize = 12.5.sp, color = palette.error) }

            PrimaryCapsuleButton(
                label = if (verifying) "正在验证..." else "验证并保存 API Key",
                enabled = !verifying && apiKey.trim().isNotEmpty(),
                loading = verifying,
                onClick = {
                    verification.start(scope) {
                        viewModel.saveAndVerifyApiKey(protocol, baseUrl, model, apiKey)
                    }
                },
            )

            if (s.apiKey.trim().isNotEmpty() && s.authMode != AuthMode.API_KEY) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 38.dp)
                        .nuwaPillSurface(palette, selected = true)
                        .clickable {
                            viewModel.switchAuthMode(AuthMode.API_KEY)
                            viewModel.showToast("已切换为自定义 API Key")
                        }
                        .padding(horizontal = 14.dp, vertical = 8.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = "切换为已保存的 API Key",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.brandText,
                    )
                }
            }
        }

        Text(
            text = "仅在点击「验证并保存 API Key」并通过校验后才会切换为自定义 API，查看或编辑草稿不会影响当前登录状态。",
            fontSize = 12.sp,
            color = palette.labelTertiary,
            modifier = Modifier.padding(horizontal = 12.dp),
        )
        Text(
            text = if (locale == AppLocale.EN_US) {
                "Chat history is stored locally on this device. To move chats to another device, use Export / Import in Data Management."
            } else {
                "聊天记录仅保存在当前设备本地，换机或跨设备请前往「数据管理」导出并导入备份包。"
            },
            fontSize = 12.sp,
            color = palette.labelTertiary,
            modifier = Modifier.padding(horizontal = 12.dp),
        )
    }
}

// MARK: - Subpage: Data Management

/**
 * 数据管理子页面：汇总 DeepSeek 网页一键迁移、分享链接导入、本地备份包导入导出、
 * 角色卡与世界书全量导出、自动上下文压缩全局开关/一键还原原文以及危险区全量清空入口。
 */
@Composable
private fun DataManagementSubpage(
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

    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        SettingsGroupCard {
            DataActionRow(
                title = L10n.t("oneClickMigrate", locale),
                subtitle = "登录 DeepSeek 网页自动拉取全部历史对话",
                buttonLabel = "一键导入",
                isPrimary = true,
                titleLeading = {
                    DeepSeekLogoImage(
                        contentDescription = "DeepSeek",
                        modifier = Modifier
                            .size(22.dp)
                            .clip(RoundedCornerShape(6.dp))
                            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(6.dp)),
                    )
                },
                onClick = onTriggerMigration,
            )
            SettingsRowDivider(startPadding = 16)
            DataActionRow(
                title = L10n.t("shareLinkImport", locale),
                subtitle = "支持 DeepSeek 分享链接或导出包直链",
                buttonLabel = "链接导入",
                onClick = onOpenShareLinkImport,
            )
            SettingsRowDivider(startPadding = 16)
            DataActionRow(
                title = L10n.t("importHistory", locale),
                subtitle = if (state.importingHistory) "正在导入中..." else "支持 .zip / .json / .nuwa 备份文件",
                buttonLabel = if (state.importingHistory) "导入中…" else "导入",
                enabled = !state.importingHistory,
                onClick = onPickImportFile,
            )
            SettingsRowDivider(startPadding = 16)
            DataActionRow(
                title = L10n.t("exportHistory", locale),
                subtitle = "生成标准 DeepSeek/Nuwa v3 ZIP 备份包",
                buttonLabel = "导出",
                enabled = state.sessionCount > 0,
                onClick = onRequestExportAll,
            )
            SettingsRowDivider(startPadding = 16)
            DataActionRow(
                title = if (locale == AppLocale.EN_US) "Export characters & worldbooks" else "导出全部角色卡与世界书",
                subtitle = if (studioItemCount > 0) {
                    "包含 ${studioState.characters.size} 位角色、${studioState.creationGroups.size} 个项目及全部记忆与词条"
                } else {
                    "暂无角色卡或世界书数据"
                },
                buttonLabel = "导出",
                enabled = studioItemCount > 0,
                onClick = onRequestExportStudioAll,
            )
        }

        // Card 2: Context Compaction Global Controls
        SettingsGroupCard {
            Row(
                modifier = Modifier.fillMaxWidth().padding(16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Text("自动上下文压缩", fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                    Text(
                        text = if (state.settings.autoCompactEnabled) "已允许按会话自动压缩（仅开启开关的对话会触发）" else "已关闭普通会话自动压缩，角色会话遵循所属渠道的授权",
                        fontSize = 12.5.sp,
                        color = palette.labelTertiary,
                    )
                }
                Switch(
                    checked = state.settings.autoCompactEnabled,
                    onCheckedChange = { next ->
                        if (next) onRequestEnableAutoCompact() else viewModel.setGlobalAutoCompact(false)
                    },
                    colors = SwitchDefaults.colors(checkedThumbColor = Color.White, checkedTrackColor = palette.brand),
                )
            }
            SettingsRowDivider(startPadding = 16)
            DataActionRow(
                title = "停用全部压缩记忆（还原原文）",
                subtitle = "关闭自动压缩并停用所有会话的压缩卡片",
                buttonLabel = "一键还原",
                onClick = onRequestDisableAllCompactions,
            )
        }

        // Card 3: Danger Zone
        SettingsGroupCard {
            DataActionRow(
                title = L10n.t("deleteAll", locale),
                subtitle = "清空本地全部历史记录与附件",
                buttonLabel = "删除",
                isDestructive = true,
                onClick = onRequestClearAll,
            )
        }
    }
}

/**
 * 数据管理卡片内的标准操作行组件，支持前置图标插槽、主操作胶囊态与危险红色警示态。
 */
@Composable
private fun DataActionRow(
    title: String,
    subtitle: String,
    buttonLabel: String,
    isPrimary: Boolean = false,
    isDestructive: Boolean = false,
    enabled: Boolean = true,
    titleLeading: (@Composable () -> Unit)? = null,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier.fillMaxWidth().padding(16.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            if (titleLeading != null) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(7.dp),
                ) {
                    titleLeading()
                    Text(title, fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = if (isDestructive) palette.error else palette.labelPrimary)
                }
            } else {
                Text(title, fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = if (isDestructive) palette.error else palette.labelPrimary)
            }
            Text(subtitle, fontSize = 12.sp, color = palette.labelTertiary)
        }
        val mod = when {
            isPrimary -> Modifier.clip(CircleShape).background(if (enabled) palette.brand else palette.brand.copy(alpha = 0.4f))
            isDestructive -> Modifier.nuwaPillSurface(palette, destructive = true)
            else -> Modifier.nuwaPillSurface(palette)
        }
        Box(
            modifier = mod
                .clickable(enabled = enabled, onClick = onClick)
                .padding(horizontal = 14.dp, vertical = 7.dp),
        ) {
            Text(
                text = buttonLabel,
                fontSize = 13.sp,
                fontWeight = if (isPrimary) FontWeight.SemiBold else FontWeight.Medium,
                maxLines = 1,
                softWrap = false,
                color = when {
                    isPrimary -> Color.White
                    isDestructive -> palette.error
                    else -> palette.labelPrimary
                },
            )
        }
    }
}

// MARK: - Subpage: Location Picker

/**
 * 位置上下文配置子页面：支持国家/地区及中国省市级联选择，仅在联网搜索或本地上下文提醒时随请求附带。
 */
@Composable
private fun LocationSubpage(viewModel: ChatViewModel) {
    val state by viewModel.uiState.collectAsState()
    val palette = LocalNuwaPalette.current
    val locale = state.settings.locale
    val loc = state.settings.location

    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        SettingsGroupCard {
            SettingsDropdownRow(
                icon = Icons.Rounded.Language,
                title = "国家 / 地区",
                selectedValue = loc?.region,
                selectedLabel = loc?.let { l -> LocationCatalog.regions.firstOrNull { it.code == l.region }?.label(locale) ?: l.region } ?: "不设置",
                options = listOf<Pair<String?, String>>(null to "不设置") + LocationCatalog.regions.map { it.code to it.label(locale) },
                onSelect = { code ->
                    val next = code?.let { UserLocation(region = it) }
                    viewModel.updateSettings { it.copy(location = next) }
                },
            )
            if (loc?.region == "CN") {
                SettingsRowDivider()
                val curProv = LocationCatalog.chinaProvinces.firstOrNull { it.name == loc.province }
                SettingsDropdownRow(
                    icon = Icons.Rounded.AutoAwesome,
                    title = "省份 / 直辖市",
                    selectedValue = loc.province,
                    selectedLabel = loc.province ?: "不设置",
                    options = listOf<Pair<String?, String>>(null to "不设置") + LocationCatalog.chinaProvinces.map { it.name to it.name },
                    onSelect = { provName ->
                        val p = LocationCatalog.chinaProvinces.firstOrNull { it.name == provName }
                        val singleCity = if (p != null && p.cities.size == 1) p.cities.first() else null
                        viewModel.updateSettings { it.copy(location = UserLocation("CN", provName, singleCity)) }
                    },
                )
                if (curProv != null && curProv.cities.size > 1) {
                    SettingsRowDivider()
                    SettingsDropdownRow(
                        icon = Icons.Rounded.AutoAwesome,
                        title = "城市",
                        selectedValue = loc.city,
                        selectedLabel = loc.city ?: "不设置",
                        options = listOf<Pair<String?, String>>(null to "不设置") + curProv.cities.map { it to it },
                        onSelect = { city ->
                            viewModel.updateSettings { it.copy(location = UserLocation("CN", curProv.name, city)) }
                        },
                    )
                }
            }
        }
        Text(
            text = "位置信息仅在联网搜索与本地上下文提醒时随本轮请求发送，用于提供更准确的本地天气与资讯。",
            fontSize = 12.sp,
            color = palette.labelTertiary,
            modifier = Modifier.padding(horizontal = 12.dp),
        )
    }
}

// MARK: - Subpage: Release Notes / Changelog

/**
 * 版本发布记录（Changelog）子页面：异步拉取 `updateService.fetchReleaseHistory()` 并提供失败重试与空态兜底。
 */
@Composable
private fun ChangelogSubpage(viewModel: ChatViewModel) {
    val palette = LocalNuwaPalette.current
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
                error = e.message ?: "加载更新日志失败"
            } finally {
                loading = false
            }
        }
    }

    LaunchedEffect(Unit) { load() }

    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        when {
            loading -> Box(modifier = Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.brand)
            }
            error != null -> Column(
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(palette.cardBg).padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(error!!, fontSize = 13.5.sp, color = palette.error)
                Text("点击重试", fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = palette.brandText, modifier = Modifier.clickable { load() })
            }
            items.isEmpty() -> Text("暂无发布记录", fontSize = 14.sp, color = palette.labelTertiary, modifier = Modifier.padding(16.dp))
            else -> for (item in items) {
                Column(
                    modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(palette.cardBg).padding(16.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                        Text("v${item.version}", fontSize = 15.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                        Text(item.createdAt.take(10), fontSize = 12.sp, color = palette.labelTertiary)
                    }
                    Text(item.changelog.ifBlank { "常规性能与稳定性优化" }, fontSize = 13.5.sp, lineHeight = 20.sp, color = palette.labelSecondary)
                }
            }
        }
    }
}

// MARK: - Subpage: Feedback & Error Logs

/**
 * 问题反馈与运行日志上报子页面：支持问题分类选择、脱敏日志预览开关、生成可供开发者检索的记录码以及官方 QQ 群深链跳转/复制兜底。
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun FeedbackReportSubpage(
    viewModel: ChatViewModel,
    onOpenUrl: (String) -> Unit,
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

    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        val qqCard: @Composable () -> Unit = {
            Column(
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(palette.cardBg).padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text("官方反馈交流 QQ 群", fontSize = 15.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                Text("群号：${NuwaDefaults.QQ_GROUP_NUMBER} · 欢迎进群反馈问题或交流使用", fontSize = 13.sp, color = palette.labelSecondary)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(palette.brand)
                            .clickable {
                                val opened = runCatching {
                                    context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(NuwaDefaults.QQ_GROUP_DEEP_LINK)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                    true
                                }.getOrDefault(false)
                                if (!opened) {
                                    copyToClipboard(context, NuwaDefaults.QQ_GROUP_NUMBER)
                                    viewModel.showToast("未检测到 QQ，已复制群号 ${NuwaDefaults.QQ_GROUP_NUMBER}")
                                }
                            }
                            .padding(horizontal = 14.dp, vertical = 7.dp),
                    ) { Text("打开 QQ 加群", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White) }

                    Box(
                        modifier = Modifier
                            .nuwaPillSurface(palette)
                            .clickable {
                                copyToClipboard(context, NuwaDefaults.QQ_GROUP_NUMBER)
                                viewModel.showToast("已复制群号 ${NuwaDefaults.QQ_GROUP_NUMBER}")
                            }
                            .padding(horizontal = 14.dp, vertical = 7.dp),
                    ) { Text("复制群号", fontSize = 13.sp, color = palette.labelPrimary) }
                }
            }
        }

        if (reportCode != null) {
            Column(
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(palette.cardBg).padding(20.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text("日志上报成功", fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                Text("请将下方记录码发给开发者，我们会根据记录码快速定位并修复您遇到的问题。", fontSize = 13.sp, color = palette.labelSecondary, textAlign = TextAlign.Center)
                Box(
                    modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(palette.sheetBg).padding(14.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(reportCode!!, fontSize = 22.sp, fontWeight = FontWeight.Bold, fontFamily = FontFamily.Monospace, color = palette.labelPrimary)
                }
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Box(
                        modifier = Modifier.clip(CircleShape).background(palette.brand).clickable {
                            copyToClipboard(context, reportCode!!)
                            copiedCode = true
                            scope.launch { delay(2000); copiedCode = false }
                        }.padding(horizontal = 18.dp, vertical = 9.dp),
                    ) { Text(if (copiedCode) "已复制记录码" else "复制记录码", fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White) }
                    Box(
                        modifier = Modifier.nuwaPillSurface(palette).clickable {
                            reportCode = null; description = ""; submitError = null
                        }.padding(horizontal = 16.dp, vertical = 9.dp),
                    ) { Text("继续提交", fontSize = 13.5.sp, color = palette.labelPrimary) }
                }
            }
            qqCard()
        } else {
            qqCard()
            Column(
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(palette.cardBg).padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text("遇到的问题", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelSecondary)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (opt in AppLogStore.issueTypeOptions) {
                        val sel = issueType == opt
                        Box(
                            modifier = Modifier
                                .nuwaPillSurface(palette, selected = sel)
                                .clickable { issueType = opt }
                                .padding(horizontal = 11.dp, vertical = 7.dp),
                        ) {
                            Text(opt, fontSize = 12.sp, fontWeight = if (sel) FontWeight.SemiBold else FontWeight.Normal, color = if (sel) palette.brandText else palette.labelPrimary)
                        }
                    }
                }

                SettingsFormField("详细描述", description, { description = it }, "请描述复现步骤或异常现象...", minLines = 3)
                SettingsFormField("联系方式（可选）", contact, { contact = it }, "邮箱 / 微信 / GitHub ID")

                Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("附带设备信息与最近运行日志（${logs.size} 条）", fontSize = 13.5.sp, color = palette.labelPrimary)
                        Text("已自动脱敏 API Key 与令牌", fontSize = 11.5.sp, color = palette.labelTertiary)
                    }
                    Switch(
                        checked = includeLogs,
                        onCheckedChange = { includeLogs = it },
                        colors = SwitchDefaults.colors(checkedThumbColor = Color.White, checkedTrackColor = palette.brand),
                    )
                }

                if (includeLogs && logs.isNotEmpty()) {
                    Text(
                        text = if (showLogPreview) "收起日志预览 ▴" else "查看即将上传的日志 ▾",
                        fontSize = 12.sp,
                        color = palette.brandText,
                        modifier = Modifier.clickable { showLogPreview = !showLogPreview },
                    )
                    AnimatedVisibility(visible = showLogPreview) {
                        Column(
                            modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(palette.sheetBg).padding(10.dp),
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

                submitError?.let { Text(it, fontSize = 12.5.sp, color = palette.error) }

                PrimaryCapsuleButton(
                    label = if (submitting) "正在上报..." else "提交反馈并生成记录码",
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
                                submitError = e.message ?: "提交失败"
                            } finally {
                                submitting = false
                            }
                        }
                    },
                )
            }
        }
    }
}

// MARK: - Reusable Settings Chrome Helpers

/**
 * 设置分组标题文本组件。
 */
@Composable
private fun SettingsGroupTitle(text: String) {
    Text(
        text = text,
        fontSize = 13.sp,
        fontWeight = FontWeight.Medium,
        color = LocalNuwaPalette.current.labelTertiary,
        modifier = Modifier.padding(start = 12.dp, top = 14.dp, bottom = 6.dp),
    )
}

/**
 * 圆角卡片式设置分组容器。
 */
@Composable
private fun SettingsGroupCard(content: @Composable () -> Unit) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(16.dp))
            .background(LocalNuwaPalette.current.cardBg),
    ) {
        content()
    }
}

/**
 * 设置卡片行间细分割线，自动适配现代缩进样式与 Classic UI 通栏样式。
 */
@Composable
private fun SettingsRowDivider(startPadding: Int = 50) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    HorizontalDivider(
        modifier = Modifier.padding(start = if (classicUi) 0.dp else startPadding.dp),
        thickness = if (classicUi) 0.75.dp else 0.75.dp,
        color = if (classicUi) {
            if (palette.isDark) Color(0x0FFFFFFF) else Color(0x0D000000)
        } else {
            palette.rowDivider
        },
    )
}

/**
 * 带图标、右侧摘要值与可选右箭头的标准设置导航行。
 */
@Composable
private fun SettingsNavRow(
    icon: ImageVector,
    title: String,
    trailingValue: String? = null,
    trailingColor: Color = LocalNuwaPalette.current.labelSecondary,
    showChevron: Boolean = true,
    onClick: (() -> Unit)?,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (classicUi) 50.dp else 52.dp)
            .then(if (onClick != null) Modifier.nuwaTactileClickable(pressedScale = 0.985f, onClick = onClick) else Modifier)
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(
            icon,
            contentDescription = null,
            tint = if (classicUi) palette.labelPrimary else palette.labelSecondary,
            modifier = Modifier.size(if (classicUi) 18.dp else 21.dp),
        )
        Text(
            text = title,
            fontSize = if (classicUi) 15.sp else 15.5.sp,
            color = palette.labelPrimary,
            maxLines = 1,
            softWrap = false,
            overflow = TextOverflow.Ellipsis,
        )
        if (trailingValue != null) {
            Text(
                text = trailingValue,
                fontSize = if (classicUi) 14.sp else 14.5.sp,
                color = if (classicUi && trailingColor == palette.labelSecondary) palette.labelTertiary else trailingColor,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                textAlign = TextAlign.End,
                modifier = Modifier.weight(1f),
            )
        } else {
            Spacer(modifier = Modifier.weight(1f))
        }
        if (showChevron && onClick != null) {
            Icon(
                if (classicUi) ClassicWebViewIcons.ChevronRightOutline14 else Icons.AutoMirrored.Rounded.KeyboardArrowRight,
                contentDescription = null,
                tint = if (classicUi) palette.labelCaption else palette.labelTertiary,
                modifier = Modifier.size(if (classicUi) 14.dp else 18.dp),
            )
        }
    }
}

/**
 * 悬浮下拉菜单单条选项模型。
 */
private data class SettingsDropdownOption(
    val id: String,
    val label: String,
    val isSelected: Boolean,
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
 * 下拉菜单几何布局计算结果（单位 `dp`），包含菜单左上角偏移、宽高、单行高度及向下/向上展开方向。
 */
internal data class SettingsDropdownPlacement(
    val leftDp: Float,
    val topDp: Float,
    val widthDp: Float,
    val heightDp: Float,
    val rowHeightDp: Float,
    val openBelow: Boolean,
)

/**
 * 1:1 复刻 iOS `SettingsView.settingsDropdownOverlay` 的悬浮下拉菜单几何定位算法：
 * 与触发行右边缘对齐，当下方剩余空间不足且上方空间更充裕时自动向上翻转展开，并严格钳制在抽屉安全边距与字号缩放上限内。
 */
internal fun computeSettingsDropdownPlacement(
    anchorTopDp: Float,
    anchorBottomDp: Float,
    anchorRightDp: Float,
    containerWidthDp: Float,
    containerHeightDp: Float,
    optionCount: Int,
    fontScale: Float,
): SettingsDropdownPlacement {
    val horizontalMargin = 16f
    val verticalMargin = 16f
    val gap = 6f
    val clampedFont = fontScale.coerceIn(0.85f, 1.4f)
    val widthScale = clampedFont.coerceIn(1.0f, 1.25f)

    val maxAvailWidth = (containerWidthDp - horizontalMargin * 2f).coerceAtLeast(160f)
    val menuWidth = (236f * widthScale).coerceAtLeast(212f).coerceAtMost(maxAvailWidth)

    val rowHeight = (28f + 16f * clampedFont).coerceAtLeast(44f)
    val safeCount = optionCount.coerceAtLeast(1)
    val dividersHeight = (safeCount - 1) * 0.5f
    val contentHeight = safeCount * rowHeight + dividersHeight + 12f
    val maxHeight = (containerHeightDp - 96f).coerceAtLeast(160f).coerceAtMost(310f)
    val menuHeight = contentHeight.coerceAtMost(maxHeight)

    val spaceBelow = containerHeightDp - anchorBottomDp - verticalMargin
    val spaceAbove = anchorTopDp - verticalMargin
    val openBelow = spaceBelow >= minOf(menuHeight, 160f) || spaceBelow >= spaceAbove

    val rawTop = if (openBelow) anchorBottomDp + gap else anchorTopDp - gap - menuHeight
    val maxTop = (containerHeightDp - menuHeight - verticalMargin).coerceAtLeast(verticalMargin)
    val menuTop = rawTop.coerceIn(verticalMargin, maxTop)

    val rawLeft = anchorRightDp - menuWidth
    val maxLeft = (containerWidthDp - menuWidth - horizontalMargin).coerceAtLeast(horizontalMargin)
    val menuLeft = rawLeft.coerceIn(horizontalMargin, maxLeft)

    return SettingsDropdownPlacement(
        leftDp = menuLeft,
        topDp = menuTop,
        widthDp = menuWidth,
        heightDp = menuHeight,
        rowHeightDp = rowHeight,
        openBelow = openBelow,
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

    val placement = computeSettingsDropdownPlacement(
        anchorTopDp = with(density) { shown.anchorRect.top.toDp().value },
        anchorBottomDp = with(density) { shown.anchorRect.bottom.toDp().value },
        anchorRightDp = with(density) { shown.anchorRect.right.toDp().value },
        containerWidthDp = containerWidth.value,
        containerHeightDp = containerHeight.value,
        optionCount = shown.options.size,
        fontScale = density.fontScale,
    )
    val pivot = TransformOrigin(1f, if (placement.openBelow) 0f else 1f)
    val menuShape = RoundedCornerShape(18.dp)

    AnimatedVisibility(
        visible = dropdown != null,
        enter = fadeIn(tween(140)),
        exit = fadeOut(tween(115)),
        modifier = Modifier.fillMaxSize(),
    ) {
        Box(modifier = Modifier.fillMaxSize()) {
            // Transparent backdrop: tapping or dragging outside immediately dismisses without falling through
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .pointerInput(shown.id) {
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            down.consume()
                            onDismiss()
                        }
                    },
            )

            val listState = rememberLazyListState()
            LaunchedEffect(shown.id) {
                val selIdx = shown.options.indexOfFirst { it.isSelected }
                if (selIdx > 1) {
                    listState.scrollToItem((selIdx - 1).coerceAtLeast(0))
                }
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
                    .nuwaGlassSurface(palette, menuShape, elevation = 16.dp)
                    .clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = {},
                    ),
            ) {
                LazyColumn(
                    state = listState,
                    contentPadding = PaddingValues(vertical = 6.dp),
                    modifier = Modifier.fillMaxSize(),
                ) {
                    itemsIndexed(shown.options, key = { idx, opt -> "${idx}_${opt.id}" }) { idx, opt ->
                        if (idx > 0) {
                            HorizontalDivider(
                                thickness = 0.5.dp,
                                color = palette.labelPrimary.copy(alpha = if (palette.isDark) 0.08f else 0.06f),
                                modifier = Modifier.padding(horizontal = 12.dp),
                            )
                        }
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = placement.rowHeightDp.dp)
                                .padding(horizontal = 4.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .nuwaTactileClickable(pressedScale = 0.985f) {
                                    onDismiss()
                                    opt.onSelect()
                                }
                                .padding(horizontal = 10.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Text(
                                text = opt.label,
                                fontSize = 14.5.sp,
                                fontWeight = if (opt.isSelected) FontWeight.SemiBold else FontWeight.Normal,
                                color = if (opt.isSelected) palette.brandText else palette.labelPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f),
                            )
                            if (opt.isSelected) {
                                Icon(
                                    imageVector = if (LocalNuwaClassicUi.current) ClassicWebViewIcons.CheckOutline16 else Icons.Rounded.Check,
                                    contentDescription = null,
                                    tint = palette.brandText,
                                    modifier = Modifier.size(if (LocalNuwaClassicUi.current) 15.dp else 16.dp),
                                )
                            }
                        }
                    }
                }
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
    onSelect: (T) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val dropdownHost = LocalSettingsDropdownHost.current
    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    var anchorCoords by remember { mutableStateOf<LayoutCoordinates?>(null) }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (classicUi) 50.dp else 52.dp)
            .onGloballyPositioned { anchorCoords = it }
            .nuwaTactileClickable(pressedScale = 0.985f) {
                focusManager.clearFocus(force = true)
                keyboard?.hide()
                dropdownHost?.open(
                    triggerCoords = anchorCoords,
                    options = options.mapIndexed { idx, (value, label) ->
                        SettingsDropdownOption(
                            id = "${idx}_$label",
                            label = label,
                            isSelected = value == selectedValue,
                            onSelect = { onSelect(value) },
                        )
                    },
                )
            }
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(
            icon,
            contentDescription = null,
            tint = if (classicUi) palette.labelPrimary else palette.labelSecondary,
            modifier = Modifier.size(if (classicUi) 18.dp else 21.dp),
        )
        Text(
            text = title,
            fontSize = if (classicUi) 15.sp else 15.5.sp,
            color = palette.labelPrimary,
            maxLines = 1,
            softWrap = false,
            overflow = TextOverflow.Ellipsis,
        )
        Text(
            text = selectedLabel,
            fontSize = if (classicUi) 14.sp else 14.5.sp,
            color = if (classicUi) palette.labelTertiary else palette.labelSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            textAlign = TextAlign.End,
            modifier = Modifier.weight(1f),
        )
        Icon(
            if (classicUi) ClassicWebViewIcons.SelectorUpDown14 else Icons.Rounded.UnfoldMore,
            contentDescription = null,
            tint = if (classicUi) palette.labelCaption else palette.labelTertiary,
            modifier = Modifier.size(if (classicUi) 14.dp else 16.dp),
        )
    }
}

/**
 * 动效与视效档位（自动 / 流畅 / 视效）分段选择行，窄屏或系统大字体模式下自动折叠为上下双行布局防止标题与状态徽标截断。
 */
@Composable
private fun SettingsVisualEffectRow(
    mode: VisualEffectMode,
    locale: AppLocale,
    onSelect: (VisualEffectMode) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val effectiveTier = LocalNuwaVisualTier.current
    val classicUi = LocalNuwaClassicUi.current
    val fontScale = LocalDensity.current.fontScale
    val tierLabel = L10n.t(
        if (effectiveTier == NuwaVisualTier.SMOOTH) "visualModeSmooth" else "visualModeVisual",
        locale,
    )
    val activeBadge = when (mode) {
        VisualEffectMode.AUTO -> if (locale == AppLocale.EN_US) "Auto · $tierLabel" else "当前：$tierLabel"
        VisualEffectMode.SMOOTH -> if (locale == AppLocale.EN_US) "Smooth active" else "已开启流畅"
        VisualEffectMode.VISUAL -> if (locale == AppLocale.EN_US) "Visual active" else "已开启视效"
    }

    val segmentedPill: @Composable (Boolean) -> Unit = { fullWidth ->
        Row(
            modifier = Modifier
                .then(if (fullWidth) Modifier.fillMaxWidth() else Modifier)
                .clip(CircleShape)
                .background(palette.controlFill)
                .border(0.75.dp, palette.controlBorder, CircleShape)
                .padding(3.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            for (item in VisualEffectMode.entries) {
                androidx.compose.runtime.key(item) {
                    val selected = mode == item
                    Box(
                        modifier = Modifier
                            .then(if (fullWidth) Modifier.weight(1f) else Modifier)
                            .heightIn(min = 32.dp)
                            .nuwaTactileClickable(pressedScale = 0.92f) { onSelect(item) }
                            .clip(CircleShape)
                            .background(if (selected) palette.brand else Color.Transparent)
                            .padding(horizontal = 10.dp, vertical = 5.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = L10n.t(item.displayNameKey(), locale),
                            fontSize = 12.5.sp,
                            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                            color = if (selected) Color.White else palette.labelSecondary,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }
            }
        }
    }

    BoxWithConstraints(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 52.dp)
            .padding(horizontal = 16.dp, vertical = 10.dp),
    ) {
        // Stack segmented control cleanly onto a second row on compact screens or large font scales
        // so the title & active badge NEVER truncate into "动效与..." / "当前：流..."!
        val stackVertically = maxWidth < 340.dp || fontScale > 1.15f
        if (stackVertically) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Icon(
                        imageVector = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.AutoAwesome,
                        contentDescription = null,
                        tint = palette.labelSecondary,
                        modifier = Modifier.size(if (classicUi) 18.dp else 21.dp),
                    )
                    Text(
                        text = L10n.t("visualEffectMode", locale),
                        fontSize = 15.5.sp,
                        color = palette.labelPrimary,
                        modifier = Modifier.weight(1f),
                    )
                    Text(
                        text = activeBadge,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.brandText,
                        maxLines = 1,
                    )
                }
                segmentedPill(true)
            }
        } else {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    imageVector = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.AutoAwesome,
                    contentDescription = null,
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(if (classicUi) 18.dp else 21.dp),
                )
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = L10n.t("visualEffectMode", locale),
                        fontSize = 15.5.sp,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        softWrap = false,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = activeBadge,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.brandText,
                        maxLines = 1,
                        softWrap = false,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                segmentedPill(false)
            }
        }
    }
}

/**
 * 带图标、标题、可选副标题说明与品牌色 `Switch` 的通用开关设置行。
 */
@Composable
private fun SettingsSwitchRow(
    icon: ImageVector,
    title: String,
    subtitle: String? = null,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (classicUi) 50.dp else 52.dp)
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(icon, contentDescription = null, tint = palette.labelSecondary, modifier = Modifier.size(if (classicUi) 18.dp else 21.dp))
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, fontSize = if (classicUi) 15.sp else 15.5.sp, color = palette.labelPrimary)
            if (subtitle != null) Text(subtitle, fontSize = 12.sp, color = palette.labelTertiary)
        }
        Switch(
            checked = checked,
            onCheckedChange = onCheckedChange,
            colors = SwitchDefaults.colors(checkedThumbColor = Color.White, checkedTrackColor = palette.brand),
        )
    }
}

/**
 * 设置表单输入字段组件，支持密码掩码、多行文本域高度扩展及尾部动作图标插槽。
 */
@Composable
private fun SettingsFormField(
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
        Text(label, fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelSecondary)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = if (minLines > 1) 84.dp else 44.dp)
                .clip(RoundedCornerShape(12.dp))
                .background(palette.sheetBg)
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = if (minLines > 1) Alignment.Top else Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                singleLine = minLines == 1,
                visualTransformation = if (isSecret) PasswordVisualTransformation() else VisualTransformation.None,
                textStyle = TextStyle(color = palette.labelPrimary, fontSize = 14.5.sp, lineHeight = 20.sp),
                cursorBrush = SolidColor(palette.brand),
                modifier = Modifier.weight(1f),
                decorationBox = { inner ->
                    if (value.isEmpty()) Text(placeholder, fontSize = 14.sp, color = palette.labelTertiary)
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
        icon = if (classicUi) ClassicWebViewIcons.DocOutline18 else Icons.Rounded.UnfoldMore,
        title = if (isEn) "Max output tokens" else "最大输出 Token",
        trailingValue = value?.toString() ?: if (isEn) "Default" else "跟随默认",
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
