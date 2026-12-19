package com.rankchord.nuwa.nativeapp.ui.theme

import android.animation.ValueAnimator
import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Typeface
import android.os.Build
import android.os.PowerManager
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Image
import androidx.compose.foundation.Indication
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.Alignment
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.R
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.NuwaVisualTier
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.VisualEffectMode
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * 模块职责：Nuwa 跨风格（现代毛玻璃 / v0.1 经典 WebView）视觉设计令牌、系统主题字体桥接、设备性能分级、弹性按压触感与抽屉/半屏手势物理模型。
 *
 * 状态流与事件调用链：
 * - 根部提供方：[NuwaNativeTheme] 读取 `AppSettings` 并监听系统省电广播，向整棵 Compose 树注入 [LocalNuwaPalette]、[LocalNuwaFontScale]、
 *   [LocalNuwaVisualTier]、[LocalNuwaClassicUi] 及自定义字号 `LocalDensity`。
 * - 下游消费方：全局屏幕、弹窗（需包裹 [NuwaProvideFontScale] 恢复字号缩放）、侧边栏与下拉关闭抽屉（消费 [NuwaGesturePhysics] 与 [nuwaSheetTopDetent]）。
 *
 * UI线程、手势阻尼与重组性能约束：
 * - [NuwaSystemThemeFonts] 直接包装运行时 `Typeface.DEFAULT`（兼容国产 ROM 主题商店替换字体），实现 120fps 纯 Skia 渲染而无需降级至 `AndroidView(TextView)`。
 * - [NuwaDevicePerf] 在低内存设备（< 5.2 GiB RAM）、系统省电模式或关闭系统动画时自动切换为 [NuwaVisualTier.SMOOTH]，停用多层渐变阴影与按压弹簧动画以保帧率。
 * - [NuwaBrandLogoCache] 与 `DeepSeekBrandLogoCache` 采用进程级降采样位图缓存，避免每次打开抽屉在主线程重复解码 4MB 原图并规避极端低内存下 `painterResource` 空指针崩溃。
 */

/**
 * Nuwa 全局调色板不可变设计令牌（对齐 iOS `GlassModifier.swift` 与 Web 端 `theme.css`）。
 */
@Immutable
data class NuwaPalette(
    val isDark: Boolean,
    val brand: Color,
    val brandText: Color,
    val bgBase: Color,
    val chatBackground: Color,
    val sidebarFill: Color,
    val sidebarActive: Color,
    val sidebarSearchFill: Color,
    val drawerCardFill: Color,
    val sheetBg: Color,
    val cardBg: Color,
    val bubbleFill: Color,
    val labelPrimary: Color,
    val labelSecondary: Color,
    val labelTertiary: Color,
    val labelCaption: Color = Color(0xFFADB2B8),
    val labelDimmed: Color = Color(0xFFE1E5EE),
    val sidebarActiveText: Color = brandText,
    val markdownPlaceholder: Color = Color(0xFFF5F6F7),
    val markdownTag: Color = Color(0xFFF1F3F5),
    val toggleActiveFill: Color,
    val toggleActiveBorder: Color,
    val controlFill: Color,
    val controlBorder: Color,
    val rowDivider: Color,
    val codeBlockFill: Color,
    val codeBannerFill: Color,
    val inlineCodeFill: Color,
    val syntaxComment: Color,
    val syntaxString: Color,
    val syntaxKeyword: Color,
    val syntaxNumber: Color,
    val error: Color,
    val amber: Color,
    val amberBg: Color,
    val glassFill: Color,
    val glassBorder: Color,
    val glassShadow: Color,
) {
    // Backward-compatible aliases
    val background: Color get() = chatBackground
    val surface: Color get() = cardBg
    val sidebarBg: Color get() = sidebarFill
    val sidebarActiveBg: Color get() = sidebarActive
    val userBubbleBg: Color get() = bubbleFill
    val codeBg: Color get() = codeBlockFill
    val codeHeaderBg: Color get() = codeBannerFill
    val thinkingBg: Color get() = codeBlockFill
    val border: Color get() = controlBorder
    val textPrimary: Color get() = labelPrimary
    val textSecondary: Color get() = labelSecondary
    val textTertiary: Color get() = labelTertiary
}

val NuwaLightPalette = NuwaPalette(
    isDark = false,
    brand = Color(0xFF3964FE),
    brandText = Color(0xFF3964FE),
    bgBase = Color(0xFFFFFFFF),
    chatBackground = Color(0xFFFFFFFF),
    sidebarFill = Color(0xFFF8F9FB),
    sidebarActive = Color(0xFFE4EDFD),
    sidebarSearchFill = Color(0xFFFFFFFF),
    drawerCardFill = Color(0xFFFFFFFF),
    sheetBg = Color(0xFFF5F6F8),
    cardBg = Color(0xFFFFFFFF),
    bubbleFill = Color(0xFFEDF3FE),
    labelPrimary = Color(0xFF0F1115),
    labelSecondary = Color(0xFF61666B),
    labelTertiary = Color(0xFF81858C),
    toggleActiveFill = Color(0xFFEDF3FE),
    toggleActiveBorder = Color(0xFFB7C8FE),
    controlFill = Color(0x0D0F172A),
    controlBorder = Color(0x170F172A),
    rowDivider = Color(0x0D000000),
    codeBlockFill = Color(0xFFF5F7FA),
    codeBannerFill = Color(0xFFEBF0F7),
    inlineCodeFill = Color(0xFFEAEFF6),
    syntaxComment = Color(0xFF6A737D),
    syntaxString = Color(0xFF0A7A3A),
    syntaxKeyword = Color(0xFF9333EA),
    syntaxNumber = Color(0xFFC2410C),
    error = Color(0xFFEC1313),
    amber = Color(0xFFD97706),
    amberBg = Color(0x24F59E0B),
    glassFill = Color(0xF2FFFFFF),
    glassBorder = Color(0x14000000),
    glassShadow = Color(0x14000000),
)

val NuwaDarkPalette = NuwaPalette(
    isDark = true,
    brand = Color(0xFF5686FE),
    brandText = Color(0xFF679EFE),
    bgBase = Color(0xFF151517),
    chatBackground = Color(0xFF17171A),
    sidebarFill = Color(0xFF0F0F11),
    sidebarActive = Color(0xFF283144),
    sidebarSearchFill = Color(0x14FFFFFF),
    drawerCardFill = Color(0xFF242528),
    sheetBg = Color(0xFF121316),
    cardBg = Color(0xFF2C2C2E),
    bubbleFill = Color(0xFF2C2C2E),
    labelPrimary = Color(0xFFF9FAFB),
    labelSecondary = Color(0xFFCFD3D6),
    labelTertiary = Color(0xFFADB2B8),
    labelCaption = Color(0xFF81858C),
    labelDimmed = Color(0xFF43454A),
    sidebarActiveText = Color(0xFF679EFE),
    markdownPlaceholder = Color(0xFF2C2C2E),
    markdownTag = Color(0xFF2C2C2E),
    toggleActiveFill = Color(0xFF283142),
    toggleActiveBorder = Color(0xFF4868B2),
    controlFill = Color(0x14FFFFFF),
    controlBorder = Color(0x1FFFFFFF),
    rowDivider = Color(0x12FFFFFF),
    codeBlockFill = Color(0xFF1C1D22),
    codeBannerFill = Color(0xFF25272E),
    inlineCodeFill = Color(0xFF2B2D35),
    syntaxComment = Color(0xFF808C9A),
    syntaxString = Color(0xFF98C379),
    syntaxKeyword = Color(0xFFC678DD),
    syntaxNumber = Color(0xFFD19A66),
    error = Color(0xFFF25A5A),
    amber = Color(0xFFFBBF24),
    amberBg = Color(0x38F59E0B),
    glassFill = Color(0xEB26272B),
    glassBorder = Color(0x24FFFFFF),
    glassShadow = Color(0x38000000),
)

// Exact Nuwa v0.1.39 WebView palette tokens (`chat-demo/src/app/theme.css`)
val NuwaClassicLightPalette = NuwaLightPalette.copy(
    brand = Color(0xFF3964FE),
    brandText = Color(0xFF3964FE),
    bgBase = Color(0xFFFFFFFF),
    chatBackground = Color(0xFFFFFFFF),
    sidebarFill = Color(0xFFF9FAFB),
    sidebarActive = Color(0xFFE4EDFD),
    sidebarActiveText = Color(0xFF3964FE),
    sidebarSearchFill = Color(0xFFFFFFFF),
    drawerCardFill = Color(0xFFFFFFFF),
    sheetBg = Color(0xFFF5F6F8),
    cardBg = Color(0xFFFFFFFF),
    bubbleFill = Color(0xFFEDF3FE),
    labelPrimary = Color(0xFF0F1115),
    labelSecondary = Color(0xFF61666B),
    labelTertiary = Color(0xFF81858C),
    labelCaption = Color(0xFFADB2B8),
    labelDimmed = Color(0xFFE1E5EE),
    markdownPlaceholder = Color(0xFFF5F6F7),
    markdownTag = Color(0xFFF1F3F5),
    toggleActiveFill = Color(0x1A3964FE),
    toggleActiveBorder = Color.Transparent,
    controlFill = Color(0x0A000000),
    controlBorder = Color(0x1A000000),
    rowDivider = Color(0x0A000000),
    codeBlockFill = Color(0xFFF9FAFB),
    codeBannerFill = Color(0xFFF9FAFB),
    inlineCodeFill = Color(0xFFEBEEF2),
    glassFill = Color(0xFFFFFFFF),
    glassBorder = Color(0x0F000000),
    glassShadow = Color(0x0F000000),
)

val NuwaClassicDarkPalette = NuwaDarkPalette.copy(
    brand = Color(0xFF5686FE),
    brandText = Color(0xFF679EFE),
    bgBase = Color(0xFF151517),
    chatBackground = Color(0xFF151517),
    sidebarFill = Color(0xFF1B1B1C),
    sidebarActive = Color(0xFF353638),
    sidebarActiveText = Color(0xFFFFFFFF),
    sidebarSearchFill = Color(0xFF2C2C2E),
    drawerCardFill = Color(0xFF2C2C2E),
    sheetBg = Color(0xFF121316),
    cardBg = Color(0xFF2C2C2E),
    bubbleFill = Color(0xFF2C2C2E),
    labelPrimary = Color(0xFFF9FAFB),
    labelSecondary = Color(0xFFCFD3D6),
    labelTertiary = Color(0xFFADB2B8),
    labelCaption = Color(0xFF81858C),
    labelDimmed = Color(0xFF43454A),
    markdownPlaceholder = Color(0xFF2C2C2E),
    markdownTag = Color(0xFF2C2C2E),
    toggleActiveFill = Color(0x2E679EFE),
    toggleActiveBorder = Color.Transparent,
    controlFill = Color(0x14FFFFFF),
    controlBorder = Color(0x1FFFFFFF),
    rowDivider = Color(0x0FFFFFFF),
    codeBlockFill = Color(0xFF1B1B1C),
    codeBannerFill = Color(0xFF2C2C2E),
    inlineCodeFill = Color(0xFF2C2C2E),
    glassFill = Color(0xFF2C2C2E),
    glassBorder = Color(0x1AFFFFFF),
    glassShadow = Color(0x38000000),
)

/** 根据当前深浅色布尔值与新版/经典版 UI 风格解析对应的全局 [NuwaPalette]。 */
internal fun resolveNuwaPalette(darkTheme: Boolean, uiStyle: UiStyle): NuwaPalette = when (uiStyle) {
    UiStyle.MODERN -> if (darkTheme) NuwaDarkPalette else NuwaLightPalette
    UiStyle.CLASSIC -> if (darkTheme) NuwaClassicDarkPalette else NuwaClassicLightPalette
}

/**
 * 系统运行时默认字体族封装（兼容 Flyme / HyperOS / ColorOS / OriginOS 等系统级主题字体注入），
 * 按字重懒加载原生 Compose [FontFamily]，直接在 Skia Canvas 绘制，零 `TextView` 桥接开销。
 */
object NuwaSystemThemeFonts {
    val regular: FontFamily by lazy { FontFamily(Typeface.DEFAULT) }
    val medium: FontFamily by lazy {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            FontFamily(Typeface.create(Typeface.DEFAULT, 500, false))
        } else {
            FontFamily(Typeface.DEFAULT)
        }
    }
    val semiBold: FontFamily by lazy {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            FontFamily(Typeface.create(Typeface.DEFAULT, 600, false))
        } else {
            FontFamily(Typeface.DEFAULT_BOLD)
        }
    }
    val bold: FontFamily by lazy {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            FontFamily(Typeface.create(Typeface.DEFAULT, 700, false))
        } else {
            FontFamily(Typeface.DEFAULT_BOLD)
        }
    }
    val italic: FontFamily by lazy {
        FontFamily(Typeface.create(Typeface.DEFAULT, Typeface.ITALIC))
    }
    val boldItalic: FontFamily by lazy {
        FontFamily(Typeface.create(Typeface.DEFAULT, Typeface.BOLD_ITALIC))
    }

    fun forWeight(weight: FontWeight?): FontFamily = when {
        weight == null -> regular
        weight >= FontWeight.Bold -> bold
        weight >= FontWeight.SemiBold -> semiBold
        weight >= FontWeight.Medium -> medium
        else -> regular
    }

    val typography: Typography by lazy {
        val base = Typography()
        Typography(
            displayLarge = base.displayLarge.copy(fontFamily = bold),
            displayMedium = base.displayMedium.copy(fontFamily = bold),
            displaySmall = base.displaySmall.copy(fontFamily = bold),
            headlineLarge = base.headlineLarge.copy(fontFamily = bold),
            headlineMedium = base.headlineMedium.copy(fontFamily = semiBold),
            headlineSmall = base.headlineSmall.copy(fontFamily = semiBold),
            titleLarge = base.titleLarge.copy(fontFamily = semiBold),
            titleMedium = base.titleMedium.copy(fontFamily = medium),
            titleSmall = base.titleSmall.copy(fontFamily = medium),
            bodyLarge = base.bodyLarge.copy(fontFamily = regular),
            bodyMedium = base.bodyMedium.copy(fontFamily = regular),
            bodySmall = base.bodySmall.copy(fontFamily = regular),
            labelLarge = base.labelLarge.copy(fontFamily = medium),
            labelMedium = base.labelMedium.copy(fontFamily = medium),
            labelSmall = base.labelSmall.copy(fontFamily = regular),
        )
    }
}

val LocalNuwaPalette = compositionLocalOf { NuwaLightPalette }
val LocalNuwaFontScale = staticCompositionLocalOf { 1.0f }
val LocalUseClassicTextView = staticCompositionLocalOf { false }
val LocalNuwaVisualTier = compositionLocalOf { NuwaVisualTier.VISUAL }
val LocalNuwaClassicUi = compositionLocalOf { false }

/**
 * 设备硬件档位与动画/省电环境探测器，用于自动决定流畅档（`SMOOTH`）或视觉特效档（`VISUAL`）。
 */
object NuwaDevicePerf {
    @Volatile
    private var cachedConstrainedHardware: Boolean? = null

    /** 检测设备是否为低内存机型（`isLowRamDevice` 或物理总内存小于约 5.2 GiB），结果在进程内缓存。 */
    fun isConstrainedHardware(context: Context): Boolean {
        cachedConstrainedHardware?.let { return it }
        val result = runCatching {
            val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            if (am == null) {
                false
            } else if (am.isLowRamDevice) {
                true
            } else {
                val memInfo = ActivityManager.MemoryInfo()
                am.getMemoryInfo(memInfo)
                // <= 4GB–5GB physical RAM devices (totalMem < 5.2 GiB) default to Smooth tier in Auto mode
                memInfo.totalMem in 1 until (5_580_000_000L)
            }
        }.getOrDefault(false)
        cachedConstrainedHardware = result
        return result
    }

    fun isPowerSaveEnabled(context: Context): Boolean = runCatching {
        val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        pm?.isPowerSaveMode == true
    }.getOrDefault(false)

    fun isAnimationsDisabled(): Boolean = runCatching {
        !ValueAnimator.areAnimatorsEnabled()
    }.getOrDefault(false)

    /** 综合用户显式特效偏好、硬件内存受限状态、系统省电模式及系统动画总开关计算当前生效的视觉层级。 */
    fun resolveVisualTier(
        mode: VisualEffectMode,
        isConstrainedHardware: Boolean,
        isPowerSave: Boolean,
    ): NuwaVisualTier = when (mode) {
        VisualEffectMode.SMOOTH -> NuwaVisualTier.SMOOTH
        VisualEffectMode.VISUAL -> NuwaVisualTier.VISUAL
        VisualEffectMode.AUTO -> {
            if (isConstrainedHardware || isPowerSave || isAnimationsDisabled()) {
                NuwaVisualTier.SMOOTH
            } else {
                NuwaVisualTier.VISUAL
            }
        }
    }
}

/** 根据上下文窗口占用率（0.0 ~ 1.0+）映射四档语义警示色（绿 -> 黄 -> 橙 -> 红）。 */
fun contextPressureColor(pressure: Double): Color = when {
    pressure >= 0.90 -> Color(0xFFEF4444)
    pressure >= 0.75 -> Color(0xFFF97316)
    pressure >= 0.50 -> Color(0xFFEAB308)
    else -> Color(0xFF22C55E)
}

/**
 * Nuwa 毛玻璃拟态表面修饰符：在视觉档渲染高光垂直渐变与柔和投影；在流畅档降级为纯色半透明填充零阴影以降低 GPU 过度绘制。
 */
fun Modifier.nuwaGlassSurface(
    palette: NuwaPalette,
    shape: Shape = CircleShape,
    elevation: Dp = 8.dp,
): Modifier = composed {
    val classicUi = LocalNuwaClassicUi.current
    if (classicUi) {
        this
            .shadow(
                elevation = if (elevation > 3.dp) 3.dp else elevation,
                shape = shape,
                ambientColor = palette.glassShadow,
                spotColor = palette.glassShadow,
            )
            .clip(shape)
            .background(palette.glassFill, shape)
            .border(1.dp, palette.glassBorder, shape)
    } else {
        val tier = LocalNuwaVisualTier.current
        if (tier == NuwaVisualTier.SMOOTH) {
            val smoothFill = if (palette.isDark) Color(0xF524252A) else Color(0xF7FAFBFD)
            this
                .clip(shape)
                .background(smoothFill, shape)
                .border(0.75.dp, palette.glassBorder, shape)
        } else {
            val highlightBrush = remember(palette.isDark, palette.glassFill) {
                val topTint = if (palette.isDark) {
                    Color(0xF02E3036)
                } else {
                    Color(0xFAFFFFFF)
                }
                Brush.verticalGradient(listOf(topTint, palette.glassFill))
            }
            this
                .shadow(
                    elevation = elevation,
                    shape = shape,
                    ambientColor = palette.glassShadow,
                    spotColor = palette.glassShadow,
                )
                .clip(shape)
                .background(highlightBrush, shape)
                .border(0.75.dp, palette.glassBorder, shape)
        }
    }
}

/**
 * 弹性弹簧按压与回弹触感修饰符（对齐 iOS `NuwaTactileButtonStyle`）：
 * 在 `PointerEventPass.Initial` 监听按下与抬起，对极短促轻点保证至少 45ms（最少补足 16ms）的可见下压保持时间后再触发高刚度弹簧回弹；
 * 在 `SMOOTH` 流畅档或系统关闭动画时自动退化为零开销空修饰符。
 */
fun Modifier.nuwaTactilePress(
    enabled: Boolean = true,
    pressedScale: Float = 0.91f,
    pressedAlpha: Float = 0.84f,
): Modifier = composed {
    if (!enabled || LocalNuwaVisualTier.current == NuwaVisualTier.SMOOTH || NuwaDevicePerf.isAnimationsDisabled()) {
        return@composed this
    }
    val scope = rememberCoroutineScope()
    var visualPressed by remember { mutableStateOf(false) }
    var pressStartMs by remember { mutableLongStateOf(0L) }
    var releaseJob by remember { mutableStateOf<Job?>(null) }
    val isRow = pressedScale >= 0.975f

    val scale by animateFloatAsState(
        targetValue = if (visualPressed) pressedScale else 1f,
        animationSpec = if (visualPressed) {
            spring(dampingRatio = 0.85f, stiffness = Spring.StiffnessHigh)
        } else {
            spring(
                dampingRatio = if (isRow) 0.82f else 0.78f,
                stiffness = Spring.StiffnessHigh,
            )
        },
        label = "nuwaTactileScale",
    )
    val alpha by animateFloatAsState(
        targetValue = if (visualPressed) pressedAlpha else 1f,
        animationSpec = spring(dampingRatio = Spring.DampingRatioNoBouncy, stiffness = Spring.StiffnessHigh),
        label = "nuwaTactileAlpha",
    )

    this
        .graphicsLayer {
            scaleX = scale
            scaleY = scale
            this.alpha = alpha
        }
        .pointerInput(enabled) {
            awaitEachGesture {
                awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                releaseJob?.cancel()
                pressStartMs = android.os.SystemClock.uptimeMillis()
                var handedOffToReleaseJob = false
                visualPressed = true
                try {
                    val up = waitForUpOrCancellation(pass = PointerEventPass.Initial)
                    if (up != null) {
                        val elapsed = (android.os.SystemClock.uptimeMillis() - pressStartMs).coerceAtLeast(0L)
                        val remaining = (45L - elapsed).coerceAtLeast(16L)
                        releaseJob = scope.launch {
                            try {
                                delay(remaining)
                            } finally {
                                visualPressed = false
                            }
                        }
                        handedOffToReleaseJob = true
                    }
                } finally {
                    if (!handedOffToReleaseJob) {
                        visualPressed = false
                    }
                }
            }
        }
}

/** 组合 [nuwaTactilePress] 弹簧缩放反馈与无默认涟漪 `clickable` 的通用触感点击修饰符。 */
fun Modifier.nuwaTactileClickable(
    enabled: Boolean = true,
    pressedScale: Float = 0.91f,
    indication: Indication? = null,
    role: Role? = null,
    onClick: () -> Unit,
): Modifier = composed {
    val interactionSource = remember { MutableInteractionSource() }
    this
        .nuwaTactilePress(enabled = enabled, pressedScale = pressedScale)
        .clickable(
            interactionSource = interactionSource,
            indication = indication,
            enabled = enabled,
            role = role,
            onClick = onClick,
        )
}

/** 胶囊按钮/标签通用表面修饰符（支持默认态、高亮选中态与危险警示态的填充及描边切换）。 */
fun Modifier.nuwaPillSurface(
    palette: NuwaPalette,
    selected: Boolean = false,
    destructive: Boolean = false,
    shape: Shape = CircleShape,
): Modifier {
    val fill = when {
        destructive -> palette.error.copy(alpha = 0.09f)
        selected -> palette.toggleActiveFill
        else -> palette.controlFill
    }
    val borderColor = when {
        destructive -> palette.error.copy(alpha = 0.28f)
        selected -> palette.toggleActiveBorder
        else -> palette.controlBorder
    }
    val borderWidth = if (selected) 1.dp else 0.75.dp
    return this
        .clip(shape)
        .background(fill, shape)
        .border(borderWidth, borderColor, shape)
}

/** 聊天列表顶部与底部边缘羽化遮罩，使滚动消息自然隐入背景色。 */
@Composable
fun NuwaEdgeFade(
    topToBottom: Boolean,
    modifier: Modifier = Modifier,
    solidFraction: Float = 0.62f,
) {
    val bg = LocalNuwaPalette.current.chatBackground
    val tier = LocalNuwaVisualTier.current
    val classicUi = LocalNuwaClassicUi.current
    val clampedSolid = solidFraction.coerceIn(0f, 0.92f)
    val brush = remember(bg, topToBottom, tier, classicUi, clampedSolid) {
        val stops = if (classicUi) {
            if (topToBottom) {
                arrayOf(0.0f to bg, 0.45f to bg.copy(alpha = 0.65f), 1.0f to Color.Transparent)
            } else {
                arrayOf(0.0f to Color.Transparent, 0.55f to bg.copy(alpha = 0.65f), 1.0f to bg)
            }
        } else if (topToBottom) {
            val s = clampedSolid
            val rem = (1f - s).coerceAtLeast(0.05f)
            arrayOf(
                0.0f to bg,
                s to bg.copy(alpha = if (tier == NuwaVisualTier.SMOOTH) 0.98f else 0.96f),
                (s + rem * 0.36f) to bg.copy(alpha = 0.68f),
                (s + rem * 0.72f) to bg.copy(alpha = 0.22f),
                1.0f to Color.Transparent,
            )
        } else {
            val s = clampedSolid
            val rem = (1f - s).coerceAtLeast(0.05f)
            arrayOf(
                0.0f to Color.Transparent,
                (rem * 0.28f) to bg.copy(alpha = 0.22f),
                (rem * 0.64f) to bg.copy(alpha = 0.68f),
                rem to bg.copy(alpha = if (tier == NuwaVisualTier.SMOOTH) 0.98f else 0.96f),
                1.0f to bg,
            )
        }
        Brush.verticalGradient(colorStops = stops)
    }
    Box(modifier = modifier.background(brush))
}

/**
 * 在 `Dialog`、`ModalBottomSheet` 或 `DropdownMenu` 独立窗口内重新将 [LocalNuwaFontScale] 注入 `LocalDensity`，
 * 修复 Android 原生 `DialogLayout` / `PopupLayout` 将子窗口 `fontScale` 重置回系统默认值的问题。
 */
@Composable
fun NuwaProvideFontScale(content: @Composable () -> Unit) {
    val scale = LocalNuwaFontScale.current
    val current = LocalDensity.current
    val controlled = remember(current.density, scale) {
        Density(density = current.density, fontScale = scale)
    }
    CompositionLocalProvider(LocalDensity provides controlled, content = content)
}

/**
 * 侧边栏抽屉与下拉半屏弹窗共享的确定性手势吸附物理判定器（纯函数设计，便于单元测试与真机手感调校）。
 */
object NuwaGesturePhysics {
    /**
     * 判定水平侧边抽屉松手后应吸附为打开（`true`）还是关闭（`false`）。
     * 支持双向快速惯性轻拂（含拖拽中途反向折返）以及非对称慢拖阈值（从打开态关闭仅需拉动 22%，从关闭态拉开需 28%）。
     */
    fun shouldDrawerSettleOpen(
        startedOpen: Boolean,
        currentProgress: Float,
        totalDxPx: Float,
        velocityXPxPerSec: Float,
        density: Float,
    ): Boolean {
        val openFlingPxPerSec = 240f * density
        val closeFlingPxPerSec = 200f * density
        val minOpenTravelPx = 10f * density
        val minCloseTravelPx = 8f * density
        return when {
            // Brisk rightward flick -> open (or cancel an in-progress close)
            velocityXPxPerSec > openFlingPxPerSec && (startedOpen || totalDxPx > minOpenTravelPx) -> true
            // Brisk leftward flick -> close (or cancel an in-progress open)
            velocityXPxPerSec < -closeFlingPxPerSec && (!startedOpen || totalDxPx < -minCloseTravelPx) -> false
            // Asymmetric slow-drag settle: closing from open only needs 22% pull, opening needs 28%
            startedOpen -> currentProgress > 0.78f
            else -> currentProgress > 0.28f
        }
    }

    /**
     * 判定可下拉关闭的底部弹窗松手后应关闭（`true`）还是回弹吸顶（`false`）。
     * 向上主动轻拂（`< -320 dp/s`）始终取消关闭；向下轻拂（`> 260 dp/s`）立即关闭；慢速拖拽下拉超过 16% 高度即顺滑关闭。
     */
    fun shouldSheetDismiss(
        currentProgress: Float,
        velocityYPxPerSec: Float,
        density: Float,
    ): Boolean {
        val dismissFlingPxPerSec = 260f * density
        val cancelUpFlingPxPerSec = -320f * density
        return when {
            // Deliberate upward flick always cancels dismiss
            velocityYPxPerSec < cancelUpFlingPxPerSec -> false
            // Brisk downward flick dismisses immediately even on a short swipe
            velocityYPxPerSec > dismissFlingPxPerSec && currentProgress > 0.01f -> true
            // Comfortable slow drag: pulling 16% down (~130dp) cleanly dismisses on a single slow swipe
            else -> currentProgress > 0.16f
        }
    }
}

/**
 * 底部弹窗内可滚动列表的二段式吸顶阻尼修饰符（iOS 风格 Top Detent）：
 * - 当用户在单次手势中已发生超过 16dp 的内容内部滚动时，向上滑回顶部会在顶点稳稳刹停，吃掉剩余向下越界滚动与惯性 Fling，防止误关弹窗；
 * - 当列表已处于顶部静止状态并重新发起下拉手势时，不消费向下偏移量，顺畅交由父级 Sheet 执行跟手下拉关闭。
 */
fun Modifier.nuwaSheetTopDetent(): Modifier = composed {
    val latchPx = with(LocalDensity.current) { 16.dp.toPx() }
    val state = remember {
        object {
            var innerConsumedPx = 0f
            var innerScrolledThisGesture = false
        }
    }
    val connection = remember(latchPx) {
        object : NestedScrollConnection {
            override fun onPostScroll(
                consumed: Offset,
                available: Offset,
                source: NestedScrollSource,
            ): Offset {
                if (kotlin.math.abs(consumed.y) > 0.5f) {
                    state.innerConsumedPx += kotlin.math.abs(consumed.y)
                    if (state.innerConsumedPx >= latchPx) {
                        state.innerScrolledThisGesture = true
                    }
                }
                if (available.y > 0f && (source != NestedScrollSource.UserInput || state.innerScrolledThisGesture)) {
                    return Offset(0f, available.y)
                }
                return Offset.Zero
            }

            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                if (available.y > 0f && state.innerScrolledThisGesture) {
                    return Velocity(0f, available.y)
                }
                return Velocity.Zero
            }
        }
    }
    this
        .pointerInput(Unit) {
            awaitEachGesture {
                awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                state.innerConsumedPx = 0f
                state.innerScrolledThisGesture = false
            }
        }
        .nestedScroll(connection)
}

/** 应用根主题容器：动态监听省电模式广播、应用深浅色与现代/经典调色板、管控自定义字体缩放密度并注入 Material3 主题。 */
@Composable
fun NuwaNativeTheme(
    settings: AppSettings,
    content: @Composable () -> Unit,
) {
    val context = LocalContext.current
    val isConstrainedHw = remember(context) { NuwaDevicePerf.isConstrainedHardware(context) }
    var isPowerSave by remember(context) { mutableStateOf(NuwaDevicePerf.isPowerSaveEnabled(context)) }
    DisposableEffect(context) {
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                isPowerSave = NuwaDevicePerf.isPowerSaveEnabled(context)
            }
        }
        runCatching {
            context.registerReceiver(receiver, IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED))
        }
        onDispose {
            runCatching { context.unregisterReceiver(receiver) }
        }
    }
    val effectiveVisualTier = remember(settings.visualEffectMode, isConstrainedHw, isPowerSave) {
        NuwaDevicePerf.resolveVisualTier(
            mode = settings.visualEffectMode,
            isConstrainedHardware = isConstrainedHw,
            isPowerSave = isPowerSave,
        )
    }

    val darkTheme = when (settings.themeMode) {
        ThemeMode.SYSTEM -> isSystemInDarkTheme()
        ThemeMode.LIGHT -> false
        ThemeMode.DARK -> true
    }
    val palette = resolveNuwaPalette(darkTheme = darkTheme, uiStyle = settings.uiStyle)
    val systemScale = LocalConfiguration.current.fontScale
    val effectiveScale = if (settings.followSystemFontScale) {
        systemScale.coerceIn(0.80f, 1.45f)
    } else {
        (settings.chatFontSize / 16f).coerceIn(0.75f, 1.50f)
    }

    val colorScheme = remember(darkTheme, settings.uiStyle) {
        if (darkTheme) {
            darkColorScheme(
                primary = palette.brand,
                onPrimary = Color.White,
                primaryContainer = palette.toggleActiveFill,
                onPrimaryContainer = palette.brandText,
                secondary = palette.brandText,
                onSecondary = Color.White,
                secondaryContainer = palette.toggleActiveFill,
                onSecondaryContainer = palette.brandText,
                background = palette.chatBackground,
                onBackground = palette.labelPrimary,
                surface = palette.cardBg,
                onSurface = palette.labelPrimary,
                surfaceVariant = palette.drawerCardFill,
                onSurfaceVariant = palette.labelSecondary,
                surfaceContainer = palette.sheetBg,
                surfaceContainerHigh = palette.cardBg,
                outline = palette.controlBorder,
                outlineVariant = palette.rowDivider,
                error = palette.error,
            )
        } else {
            lightColorScheme(
                primary = palette.brand,
                onPrimary = Color.White,
                primaryContainer = palette.toggleActiveFill,
                onPrimaryContainer = palette.brandText,
                secondary = palette.brandText,
                onSecondary = Color.White,
                secondaryContainer = palette.toggleActiveFill,
                onSecondaryContainer = palette.brandText,
                background = palette.chatBackground,
                onBackground = palette.labelPrimary,
                surface = palette.cardBg,
                onSurface = palette.labelPrimary,
                surfaceVariant = palette.sheetBg,
                onSurfaceVariant = palette.labelSecondary,
                surfaceContainer = palette.sheetBg,
                surfaceContainerHigh = palette.cardBg,
                outline = palette.controlBorder,
                outlineVariant = palette.rowDivider,
                error = palette.error,
            )
        }
    }

    val currentDensity = LocalDensity.current
    val controlledDensity = remember(currentDensity.density, effectiveScale) {
        Density(
            density = currentDensity.density,
            fontScale = effectiveScale,
        )
    }

    CompositionLocalProvider(
        LocalNuwaPalette provides palette,
        LocalNuwaFontScale provides effectiveScale,
        LocalUseClassicTextView provides settings.useClassicTextViewForThemeFont,
        LocalNuwaVisualTier provides effectiveVisualTier,
        LocalNuwaClassicUi provides settings.isClassicUi,
        LocalDensity provides controlledDensity,
    ) {
        MaterialTheme(
            colorScheme = colorScheme,
            typography = NuwaSystemThemeFonts.typography,
            content = content,
        )
    }
}

/**
 * Process-wide downsampled Nuwa logo cache (256x256 = 256KB instead of 1024x1024 = 4MB raw decode).
 * Eliminates:
 * 1. Main-thread 4MB PNG re-decodes every time the drawer or welcome screen opens.
 * 2. Fatal `ResourceResolutionException` / `NullPointerException` thrown by Compose's `painterResource`
 *    when `Resources.getDrawable()` returns null under aggressive `TRIM_MEMORY_RUNNING_CRITICAL`.
 */
private object NuwaBrandLogoCache {
    @Volatile
    private var cached: ImageBitmap? = null
    private val lock = Any()

    fun getOrLoad(context: Context): ImageBitmap? {
        cached?.let { return it }
        synchronized(lock) {
            cached?.let { return it }
            val loaded = runCatching {
                val opts = BitmapFactory.Options().apply {
                    inSampleSize = 4
                    inPreferredConfig = Bitmap.Config.ARGB_8888
                }
                BitmapFactory.decodeResource(context.applicationContext.resources, R.drawable.nuwa_logo, opts)
                    ?.asImageBitmap()
            }.getOrNull()
            if (loaded != null) {
                cached = loaded
            }
            return loaded
        }
    }
}

/** Nuwa 品牌 Logo 组件（优先展示进程级降采样缓存位图，解码异常或极端低内存时优雅降级为品牌色首字母徽标）。 */
@Composable
fun NuwaBrandLogoImage(
    contentDescription: String?,
    modifier: Modifier = Modifier,
    contentScale: ContentScale = ContentScale.Crop,
) {
    val context = LocalContext.current
    val palette = LocalNuwaPalette.current
    val logo = remember { NuwaBrandLogoCache.getOrLoad(context) }
    if (logo != null) {
        Image(
            bitmap = logo,
            contentDescription = contentDescription,
            contentScale = contentScale,
            modifier = modifier,
        )
    } else {
        Box(
            modifier = modifier.background(palette.brand),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = "N",
                color = Color.White,
                fontWeight = FontWeight.Bold,
                fontSize = 18.sp,
            )
        }
    }
}

private object DeepSeekBrandLogoCache {
    @Volatile
    private var cached: ImageBitmap? = null
    private val lock = Any()

    fun getOrLoad(context: Context): ImageBitmap? {
        cached?.let { return it }
        synchronized(lock) {
            cached?.let { return it }
            val loaded = runCatching {
                val opts = BitmapFactory.Options().apply {
                    inSampleSize = 2
                    inPreferredConfig = Bitmap.Config.ARGB_8888
                }
                BitmapFactory.decodeResource(context.applicationContext.resources, R.drawable.deepseek_logo, opts)
                    ?.asImageBitmap()
            }.getOrNull()
            if (loaded != null) {
                cached = loaded
            }
            return loaded
        }
    }
}

/** DeepSeek 品牌 Logo 组件（带进程级降采样位图缓存与首字母降级兜底）。 */
@Composable
fun DeepSeekLogoImage(
    contentDescription: String?,
    modifier: Modifier = Modifier,
    contentScale: ContentScale = ContentScale.Crop,
) {
    val context = LocalContext.current
    val logo = remember { DeepSeekBrandLogoCache.getOrLoad(context) }
    if (logo != null) {
        Image(
            bitmap = logo,
            contentDescription = contentDescription,
            contentScale = contentScale,
            modifier = modifier,
        )
    } else {
        Box(
            modifier = modifier.background(Color(0xFF4D6BFE)),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = "D",
                color = Color.White,
                fontWeight = FontWeight.Bold,
                fontSize = 14.sp,
            )
        }
    }
}
