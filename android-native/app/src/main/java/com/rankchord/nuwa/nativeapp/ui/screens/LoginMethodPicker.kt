package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Star
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.imageResource
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.network.ProviderEndpoints
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale

internal enum class LoginMenu { NEW, SAVED }

internal enum class LoginMethod(val mode: AuthMode, val label: String, val english: String = label) {
    RANK(AuthMode.RANKAI_FREE, "RankChord"),
    HARNESS(AuthMode.DEEPSEEK_ACCOUNT, "DeepSeek Harness"),
    DEEPSEEK_KEY(AuthMode.API_KEY, "DeepSeek API"),
    CUSTOM(AuthMode.API_KEY, "自定义 API", "Custom API");

    fun name(en: Boolean) = if (en) english else label

    fun caption(en: Boolean, saved: Boolean) = when {
        saved && mode == AuthMode.API_KEY -> if (en) "Use the saved API key" else "使用已保存的密钥"
        saved -> if (en) "Use the signed-in account" else "使用已登录的账号"
        this == RANK -> if (en) "Email code or password" else "邮箱验证码或密码登录"
        this == HARNESS -> if (en) "Sign in with your DeepSeek account" else "使用 DeepSeek 账号登录"
        this == DEEPSEEK_KEY -> if (en) "Paste your API key" else "粘贴 API Key"
        else -> if (en) "Set the endpoint, model and key" else "填写服务地址、模型和密钥"
    }
}

// A provider name is a display hint only. Never infer a preferred login or switch accounts here.
internal fun AppSettings.savedLogins(): List<LoginMethod> = buildList {
    if (isRankChordSignedIn) add(LoginMethod.RANK)
    if (dshToken.isNotBlank()) add(LoginMethod.HARNESS)
    if (apiKey.isNotBlank()) {
        add(if (ProviderEndpoints.isDeepSeekHost(apiBaseUrl)) LoginMethod.DEEPSEEK_KEY else LoginMethod.CUSTOM)
    }
}

@Composable
internal fun RankChordRecommendation(english: Boolean, onBlue: Boolean = false) {
    val palette = LocalNuwaPalette.current
    val fill = if (onBlue) Color.White.copy(alpha = .20f)
        else palette.brandText.copy(alpha = if (palette.isDark) .17f else .095f)
    val label = if (english) "Recommended" else "推荐"
    val tint = if (onBlue) Color.White else palette.brandText
    val badge = Modifier.background(fill, RoundedCornerShape(6.dp))
    BoxWithConstraints {
        // The leading mark is already measured. Leave room for the full sign-in label at this text scale.
        val required = if (onBlue) { if (english) 276 else 201 } else if (english) 190 else 130
        if (maxWidth < required.dp * LocalDensity.current.fontScale) {
            Icon(Icons.Rounded.Star, label, badge.padding(3.dp).size(14.dp), tint = tint)
        } else {
            Text(
                label, modifier = badge.padding(horizontal = 6.dp, vertical = 2.dp),
                color = tint, fontSize = 11.sp, lineHeight = 15.sp,
                fontWeight = FontWeight.Medium, maxLines = 1,
            )
        }
    }
}

@Composable
internal fun LoginHomeActions(
    saved: List<LoginMethod>,
    en: Boolean,
    onRankChord: () -> Unit,
    onResume: (AuthMode) -> Unit,
    onOpenMenu: (LoginMenu) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val only = saved.singleOrNull()
    val title = when {
        saved.isEmpty() -> if (en) "Sign in with RankChord" else "使用 RankChord 登录"
        only != null -> if (en) "Continue with ${only.name(true)}" else "继续使用 ${only.name(false)}"
        else -> if (en) "Choose a saved login" else "选择已保存的登录方式"
    }
    PrimaryCapsuleButton(
        label = title,
        enabled = true,
        leading = {
            if (saved.isEmpty() || only == LoginMethod.RANK) {
                Icon(painterResource(R.drawable.rankchord_mark), null, Modifier.size(21.dp), tint = Color.White)
            }
        },
        trailing = { if (saved.isEmpty()) RankChordRecommendation(en, onBlue = true) },
    ) {
        when {
            only != null -> onResume(only.mode)
            saved.isNotEmpty() -> onOpenMenu(LoginMenu.SAVED)
            else -> onRankChord()
        }
    }
    val other = if (saved.isEmpty()) {
        if (en) "DeepSeek or a custom API" else "DeepSeek 或自定义 API"
    } else {
        if (en) "Other sign-in options" else "其他登录方式"
    }
    Row(
        Modifier.clip(CircleShape).clickable(role = Role.Button) { onOpenMenu(LoginMenu.NEW) }
            .heightIn(min = 48.dp).padding(horizontal = 14.dp),
        horizontalArrangement = Arrangement.spacedBy(2.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(other, fontSize = 14.sp, color = palette.labelSecondary, modifier = Modifier.weight(1f, false))
        Icon(Icons.Rounded.ChevronRight, null, Modifier.size(17.dp), tint = palette.labelTertiary)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun LoginMethodPicker(
    menu: LoginMenu,
    saved: List<LoginMethod>,
    en: Boolean,
    onDismiss: () -> Unit,
    onChoose: (LoginMethod) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val config = LocalConfiguration.current
    val wide = config.screenWidthDp > config.screenHeightDp && config.screenWidthDp >= 520
    val dim = if (palette.isDark) .50f else .24f
    val resume = menu == LoginMenu.SAVED && saved.isNotEmpty()
    val methods = when {
        resume -> saved
        saved.isEmpty() -> listOf(LoginMethod.HARNESS, LoginMethod.DEEPSEEK_KEY, LoginMethod.CUSTOM)
        else -> LoginMethod.entries
    }
    val title = when {
        resume -> if (en) "Saved logins" else "已保存的登录方式"
        else -> if (en) "Sign-in options" else "选择登录方式"
    }
    val content: @Composable () -> Unit = {
        NuwaProvideFontScale {
            Column(Modifier.fillMaxWidth().semantics { paneTitle = title }) {
                if (!wide) Box(
                    Modifier.align(Alignment.CenterHorizontally).padding(top = 10.dp, bottom = 5.dp)
                        .size(34.dp, 4.dp).background(palette.labelPrimary.copy(alpha = .19f), CircleShape),
                )
                Row(
                    Modifier.fillMaxWidth().padding(start = 25.dp, end = 10.dp, top = if (wide) 8.dp else 3.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(title, Modifier.weight(1f).semantics { heading() }, fontSize = 19.sp, lineHeight = 25.sp,
                        fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    Box(
                        Modifier.size(48.dp).clip(CircleShape).clickable(role = Role.Button, onClick = onDismiss),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Rounded.Close, if (en) "Close" else "关闭",
                            Modifier.size(29.dp).background(palette.controlFill, CircleShape).padding(6.dp),
                            tint = palette.labelSecondary)
                    }
                }
                Column(
                    Modifier.fillMaxWidth().weight(1f, fill = false).verticalScroll(rememberScrollState())
                        .padding(top = if (wide) 1.dp else 3.dp, bottom = if (wide) 10.dp else 20.dp),
                ) {
                    methods.forEachIndexed { index, method ->
                        if (index > 0) Box(
                            Modifier.fillMaxWidth().padding(start = 80.dp, end = 22.dp).height(.75.dp)
                                .background(palette.labelPrimary.copy(alpha = if (palette.isDark) .10f else .075f)),
                        )
                        Row(
                            Modifier.fillMaxWidth().clickable(role = Role.Button) { onChoose(method) }
                                .heightIn(min = if (wide) 71.dp else 82.dp)
                                .padding(horizontal = 21.dp, vertical = if (wide) 10.dp else 14.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            LoginMark(method)
                            Column(Modifier.padding(start = 15.dp, end = 6.dp).weight(1f),
                                verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                Row(verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                                    Text(method.name(en), Modifier.weight(1f, fill = false),
                                        color = palette.labelPrimary, fontSize = 16.sp,
                                        fontWeight = FontWeight.SemiBold, lineHeight = 21.sp)
                                    if (method == LoginMethod.RANK) RankChordRecommendation(en)
                                }
                                Text(method.caption(en, resume), color = palette.labelSecondary,
                                    fontSize = 13.sp, lineHeight = 18.sp)
                            }
                            val external = !resume && method == LoginMethod.HARNESS
                            Icon(if (external) Icons.AutoMirrored.Rounded.ArrowForward else Icons.Rounded.ChevronRight,
                                null, if (external) Modifier.size(18.dp).rotate(-45f) else Modifier.size(18.dp),
                                tint = palette.labelTertiary)
                        }
                    }
                }
            }
        }
    }
    if (wide) {
        Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
            val view = LocalView.current
            SideEffect {
                val window = (view.parent as? DialogWindowProvider)?.window ?: return@SideEffect
                window.setDimAmount(dim)
                WindowCompat.getInsetsController(window, window.decorView).apply {
                    isAppearanceLightStatusBars = !palette.isDark
                    isAppearanceLightNavigationBars = !palette.isDark
                }
            }
            BoxWithConstraints(
                Modifier.fillMaxSize(),
                contentAlignment = Alignment.CenterEnd,
            ) {
                Box(Modifier.fillMaxSize().clickable(remember { MutableInteractionSource() }, null,
                    onClickLabel = if (en) "Dismiss" else "收起", onClick = onDismiss))
                Surface(
                    modifier = Modifier.displayCutoutPadding().navigationBarsPadding()
                        .padding(horizontal = 18.dp, vertical = 10.dp)
                        .width(((maxWidth - 36.dp) * .60f).coerceIn(310.dp, 440.dp)),
                    shape = RoundedCornerShape(26.dp),
                    color = palette.bgBase,
                ) {
                    content()
                }
            }
        }
    } else {
        ModalBottomSheet(
            onDismissRequest = onDismiss,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
            sheetMaxWidth = 480.dp,
            containerColor = palette.bgBase,
            scrimColor = Color.Black.copy(alpha = dim),
            dragHandle = null,
        ) { content() }
    }
}

// The original blue whale is printed on white. Map its red channel (77..255) to black..white
// to preserve the original antialiasing and eye, without altering the shared brand bitmap.
private val HarnessInk by lazy {
    val gain = 255f / (255f - 77f)
    val offset = -77f * gain
    ColorFilter.colorMatrix(ColorMatrix(floatArrayOf(
        gain, 0f, 0f, 0f, offset,
        gain, 0f, 0f, 0f, offset,
        gain, 0f, 0f, 0f, offset,
        0f, 0f, 0f, 1f, 0f,
    )))
}

// The official square icon uses a 40-unit symbol in a 64-unit tile and reverses
// its foreground and background in dark mode. See rankchord.com/rankchord-favicon.svg.
@Composable
internal fun RankChordLogo(size: Dp, modifier: Modifier = Modifier, contentDescription: String? = null) {
    val dark = LocalNuwaPalette.current.isDark
    val ink = Color(0xFF0A0A0B)
    Icon(
        painter = painterResource(R.drawable.rankchord_mark),
        contentDescription = contentDescription,
        tint = if (dark) ink else Color.White,
        modifier = modifier.size(size)
            .background(if (dark) Color.White else ink, RoundedCornerShape(size * (14f / 64f)))
            .padding(size * (12f / 64f)),
    )
}

@Composable
internal fun LoginMark(method: LoginMethod, size: Dp = 44.dp) {
    if (method == LoginMethod.RANK) {
        RankChordLogo(size)
        return
    }
    val palette = LocalNuwaPalette.current
    val plate = if (palette.isDark) RoundedCornerShape(13.dp) else CircleShape
    Box(Modifier.size(size).clip(plate).background(Color.White), contentAlignment = Alignment.Center) {
        if (method == LoginMethod.CUSTOM) {
            Image(painterResource(R.drawable.nuwa_api_link), null, Modifier.size(38.dp))
        } else {
            Image(
                ImageBitmap.imageResource(R.drawable.deepseek_logo), contentDescription = null,
                modifier = Modifier.size(size), filterQuality = FilterQuality.Medium,
                colorFilter = if (method == LoginMethod.HARNESS) HarnessInk else null,
            )
        }
    }
}
