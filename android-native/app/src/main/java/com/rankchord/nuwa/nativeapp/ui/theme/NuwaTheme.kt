package com.rankchord.nuwa.nativeapp.ui.theme

import android.graphics.Typeface
import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ThemeMode

/**
 * Exact Nuwa visual design tokens matching `GlassModifier.swift` & `chat-demo/src/app/theme.css`.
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

/**
 * Wraps the active runtime `android.graphics.Typeface.DEFAULT` (which Flyme/HyperOS/ColorOS/OriginOS
 * theme engines patch with the user's chosen theme-store font) directly into native Compose FontFamilies.
 * Renders straight on Skia Canvas at 120fps with ZERO AndroidView/TextView overhead.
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

val LocalNuwaPalette = staticCompositionLocalOf { NuwaLightPalette }
val LocalNuwaFontScale = staticCompositionLocalOf { 1.0f }
val LocalUseClassicTextView = staticCompositionLocalOf { false }

fun contextPressureColor(pressure: Double): Color = when {
    pressure >= 0.90 -> Color(0xFFEF4444)
    pressure >= 0.75 -> Color(0xFFF97316)
    pressure >= 0.50 -> Color(0xFFEAB308)
    else -> Color(0xFF22C55E)
}

fun Modifier.nuwaGlassSurface(
    palette: NuwaPalette,
    shape: Shape = CircleShape,
    elevation: Dp = 8.dp,
): Modifier = this
    .shadow(
        elevation = elevation,
        shape = shape,
        ambientColor = palette.glassShadow,
        spotColor = palette.glassShadow,
    )
    .clip(shape)
    .background(palette.glassFill, shape)
    .border(0.75.dp, palette.glassBorder, shape)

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

@Composable
fun NuwaEdgeFade(
    topToBottom: Boolean,
    modifier: Modifier = Modifier,
) {
    val bg = LocalNuwaPalette.current.chatBackground
    val brush = remember(bg, topToBottom) {
        val stops = if (topToBottom) {
            arrayOf(
                0.0f to bg.copy(alpha = 0.88f),
                0.45f to bg.copy(alpha = 0.45f),
                0.78f to bg.copy(alpha = 0.10f),
                1.0f to Color.Transparent,
            )
        } else {
            arrayOf(
                0.0f to Color.Transparent,
                0.22f to bg.copy(alpha = 0.10f),
                0.55f to bg.copy(alpha = 0.45f),
                1.0f to bg.copy(alpha = 0.90f),
            )
        }
        Brush.verticalGradient(colorStops = stops)
    }
    Box(modifier = modifier.background(brush))
}

/**
 * Re-applies `LocalNuwaFontScale` to `LocalDensity` inside any `Dialog`, `ModalBottomSheet`,
 * or `DropdownMenu` window, because Android's `DialogLayout` / `PopupLayout` resets
 * `LocalDensity` back to the system default.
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

@Composable
fun NuwaNativeTheme(
    settings: AppSettings,
    content: @Composable () -> Unit,
) {
    val darkTheme = when (settings.themeMode) {
        ThemeMode.SYSTEM -> isSystemInDarkTheme()
        ThemeMode.LIGHT -> false
        ThemeMode.DARK -> true
    }
    val palette = if (darkTheme) NuwaDarkPalette else NuwaLightPalette
    val systemScale = LocalConfiguration.current.fontScale
    val effectiveScale = if (settings.followSystemFontScale) {
        systemScale.coerceIn(0.80f, 1.45f)
    } else {
        (settings.chatFontSize / 16f).coerceIn(0.75f, 1.50f)
    }

    val colorScheme = if (darkTheme) {
        darkColorScheme(
            primary = palette.brand,
            onPrimary = Color.White,
            background = palette.chatBackground,
            onBackground = palette.labelPrimary,
            surface = palette.cardBg,
            onSurface = palette.labelPrimary,
            surfaceVariant = palette.drawerCardFill,
            onSurfaceVariant = palette.labelSecondary,
            outline = palette.controlBorder,
            error = palette.error,
        )
    } else {
        lightColorScheme(
            primary = palette.brand,
            onPrimary = Color.White,
            background = palette.chatBackground,
            onBackground = palette.labelPrimary,
            surface = palette.cardBg,
            onSurface = palette.labelPrimary,
            surfaceVariant = palette.sheetBg,
            onSurfaceVariant = palette.labelSecondary,
            outline = palette.controlBorder,
            error = palette.error,
        )
    }

    val currentDensity = LocalDensity.current
    val controlledDensity = Density(
        density = currentDensity.density,
        fontScale = effectiveScale,
    )

    CompositionLocalProvider(
        LocalNuwaPalette provides palette,
        LocalNuwaFontScale provides effectiveScale,
        LocalUseClassicTextView provides settings.useClassicTextViewForThemeFont,
        LocalDensity provides controlledDensity,
    ) {
        MaterialTheme(
            colorScheme = colorScheme,
            typography = NuwaSystemThemeFonts.typography,
            content = content,
        )
    }
}
