package com.rankchord.nuwa.nativeapp.ui.components

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.input.pointer.util.addPointerInputChange
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaGesturePhysics
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * 模块职责：iOS 级静止屏幕坐标系跟手下拉关闭全高半屏抽屉容器（Stationary Screen-Space Pull-Down Bottom Sheet Dialog）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`SettingsSheet`、`CharacterCreationSheets`、`ContextMemorySheet`、`RankAIBalanceScreen` 等大型全高设置与工坊抽屉。
 * - 下游依赖：结合外部传入的列表像素滚动偏移 `scrollPositionPxProvider` 与 [NuwaGesturePhysics.shouldSheetDismiss] 裁决松手回弹或关闭动画。
 *
 * UI线程、手势阻尼与重组性能约束：
 * - 核心坐标防抖：外层手势监听 `Box` 位于 `graphicsLayer { translationY }` **外部**，始终在静止的屏幕绝对坐标系中采样 120Hz 触控位移与 `VelocityTracker`，
 *   彻底根除在随手指移动的子容器内采样导致的坐标正负震荡与离手速度丢失问题。
 * - 双区差异化接管：顶部抓手与标题栏（挂载 `headerDragModifier` 在 `PointerEventPass.Initial` 标记 `startedInHeader`）无视正文滚动位置随时 1:1 跟手下拉；
 *   可滚动正文区实施 16dp 二段吸顶闩锁（`detentLatchPx`），确保长表单从下方滑回顶部时稳稳停住不误关，而在顶部静止下拉时一滑即关。
 * - 拖拽期间通过 `CoroutineStart.UNDISPATCHED` 直接 `snapTo` 驱动 `graphicsLayer` 位移与遮罩透明度，仅触发绘制阶段而不引起内容子树重组。
 */
@Composable
fun NuwaPullDownSheetDialog(
    onDismiss: () -> Unit,
    topMarginDp: Dp = 18.dp,
    scrollPositionPxProvider: () -> Int,
    onBackOverride: (() -> Boolean)? = null,
    content: @Composable (dismiss: () -> Unit, headerDragModifier: Modifier) -> Unit,
) {
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        val dialogView = LocalView.current
        val palette = LocalNuwaPalette.current
        val classicUi = LocalNuwaClassicUi.current
        SideEffect {
            val w = (dialogView.parent as? DialogWindowProvider)?.window ?: return@SideEffect
            WindowCompat.setDecorFitsSystemWindows(w, false)
            w.statusBarColor = android.graphics.Color.TRANSPARENT
            w.navigationBarColor = android.graphics.Color.TRANSPARENT
            w.setDimAmount(0f)
            val ctrl = WindowCompat.getInsetsController(w, w.decorView)
            ctrl.isAppearanceLightStatusBars = !palette.isDark
            ctrl.isAppearanceLightNavigationBars = !palette.isDark
        }

        NuwaProvideFontScale {
            val density = LocalDensity.current
            val scope = rememberCoroutineScope()
            val sheetDismissProgress = remember { Animatable(1f) }
            var closing by remember { mutableStateOf(false) }
            var sheetAnimJob by remember { mutableStateOf<Job?>(null) }
            val latestScrollProvider by rememberUpdatedState(scrollPositionPxProvider)
            val latestOnBackOverride by rememberUpdatedState(onBackOverride)
            val latestOnDismiss by rememberUpdatedState(onDismiss)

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
                    latestOnDismiss()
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
                val handled = latestOnBackOverride?.invoke() == true
                if (!handled) {
                    dismissSmoothly()
                }
            }

            BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
                val fullHeightPx = with(density) { maxHeight.toPx().coerceAtLeast(1f) }
                val detentLatchPx = with(density) { 16.dp.toPx() }
                val sheetShape = remember(classicUi) {
                    RoundedCornerShape(
                        topStart = if (classicUi) 24.dp else 28.dp,
                        topEnd = if (classicUi) 24.dp else 28.dp,
                    )
                }

                val track = remember {
                    object {
                        val velocityTracker = VelocityTracker()
                        var startedInHeader = false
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
                                track.innerConsumedPx += kotlin.math.abs(consumed.y)
                                if (track.innerConsumedPx >= detentLatchPx) {
                                    track.innerScrolledThisGesture = true
                                }
                            }
                            if (available.y > 0f && source != NestedScrollSource.UserInput) {
                                return Offset(0f, available.y)
                            }
                            return Offset.Zero
                        }
                    }
                }

                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .pointerInput(fullHeightPx, detentLatchPx) {
                            val touchSlop = viewConfiguration.touchSlop
                            awaitEachGesture {
                                val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                                track.startedInHeader = false
                                track.velocityTracker.resetTracking()
                                track.velocityTracker.addPointerInputChange(down)
                                track.innerConsumedPx = 0f
                                track.innerScrolledThisGesture = false

                                val pointerId = down.id
                                val downPos = down.position
                                val scrollAtDownPx = latestScrollProvider()
                                var dragCaptured = false
                                var anchorY = downPos.y
                                var anchorProgress = sheetDismissProgress.value

                                // Entrance and snap-back use the same offset as dragging. A tap must
                            // not capture their in-flight progress or trigger dismissal on pointer up.
                            var lastChange: PointerInputChange? = null
                                while (true) {
                                    val ev = awaitPointerEvent(PointerEventPass.Initial)
                                    val ch = ev.changes.firstOrNull { it.id == pointerId }
                                    lastChange = ch
                                    if (ch == null || !ch.pressed) break

                                    track.velocityTracker.addPointerInputChange(ch)
                                    if (closing) continue

                                    if (dragCaptured) {
                                        val rawProgress = anchorProgress + (ch.position.y - anchorY) / fullHeightPx
                                        if (rawProgress <= 0f && !track.startedInHeader) {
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
                                        val headerEngage = track.startedInHeader &&
                                            totalDy > touchSlop * 0.65f &&
                                            absDy > absDx * 1.15f
                                        val bodyEngage = !track.startedInHeader &&
                                            scrollAtDownPx <= detentLatchPx &&
                                            !track.innerScrolledThisGesture &&
                                            latestScrollProvider() <= 2 &&
                                            totalDy > touchSlop * 0.80f &&
                                            absDy > absDx * 1.30f

                                        if (headerEngage || bodyEngage) {
                                            sheetAnimJob?.cancel()
                                            dragCaptured = true
                                            anchorProgress = sheetDismissProgress.value
                                            anchorY = if (track.startedInHeader || scrollAtDownPx <= 2) {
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
                                    val vy = track.velocityTracker.calculateVelocity().y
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
                    // Dimmed backdrop (tapping top strip smoothly dismisses)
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

                    // Slide-up Sheet Card
                    Box(
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxSize()
                            .statusBarsPadding()
                            .padding(top = topMarginDp)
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
                        val headerDragModifier = remember(track) {
                            Modifier.pointerInput(Unit) {
                                awaitEachGesture {
                                    awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                                    track.startedInHeader = true
                                }
                            }
                        }
                        Column(modifier = Modifier.fillMaxSize()) {
                            // Draggable iOS Top Grabber (always dismissible even when body is scrolled!)
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .then(headerDragModifier)
                                    .padding(top = 9.dp, bottom = 5.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Box(
                                    modifier = Modifier
                                        .width(38.dp)
                                        .height(4.dp)
                                        .clip(CircleShape)
                                        .background(palette.labelPrimary.copy(alpha = 0.22f)),
                                )
                            }

                            Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                                content({ dismissSmoothly() }, headerDragModifier)
                            }
                        }
                    }
                }
            }
        }
    }
}
