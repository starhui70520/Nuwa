package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.displayCutoutPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.ui.components.ApiVerification
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.ui.theme.DeepSeekLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaBrandLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.launch

/**
 * 模块职责：未配置活跃凭据时的首屏引导登录界面（[OnboardingScreen]）与首次认证成功后的历史数据迁移引导弹窗（[MigrationPromptModal]）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 在 `!settings.hasActiveCredential` 时展示 [OnboardingScreen]；首次登录且本地无会话时根据 `showMigrationPrompt` 弹出 [MigrationPromptModal]。
 * - 认证分支：支持复用本地已存的其他渠道凭据、RankChord 账号登录（邮箱验证码 / 密码 / MFA）、DeepSeek 开放平台 Web 登录、DeepSeek 官方 API Key 与第三方兼容协议（OpenAI / Anthropic / Gemini）。
 *
 * UI线程、横竖屏适配与安全约束：
 * - 无遮挡边缘布局：摒弃不透明顶栏，采用悬浮左上角“返回”与右上角“帮助”毛玻璃胶囊；横屏矮视口（`maxHeight < 520.dp`）自动切换左右双栏可滚动布局，杜绝小屏或软键盘顶起时遮挡登录按钮。
 * - 第三方表单在 [CustomApiSetup] 内独立管理，切换渠道时由 [CustomApiDraft] 检查是否可继续使用密钥。
 */

private enum class OnboardingStep { HOME, RANKCHORD_ACCOUNT, DEEPSEEK_KEY, THIRD_PARTY }

/** 首次启动或未选定活跃渠道时的多渠道引导登录全屏视图。 */
@Composable
internal fun OnboardingScreen(
    viewModel: ChatViewModel,
    onLaunchDeepSeekOAuth: () -> Unit,
    onOpenUrl: (String) -> Unit,
    launch: NuwaLaunch? = null,
) {
    val state by viewModel.uiState.collectAsState()
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val locale = state.settings.locale

    var step by remember { mutableStateOf(OnboardingStep.HOME) }
    var menu by rememberSaveable { mutableStateOf<LoginMenu?>(null) }
    var fromPicker by remember { mutableStateOf(false) }
    val saved = state.settings.savedLogins()
    val en = locale == AppLocale.EN_US
    var apiKey by remember { mutableStateOf("") }
    val verification = remember { ApiVerification() }
    val verifying = verification.busy
    fun returnHome() {
        step = OnboardingStep.HOME
        apiKey = ""
        verification.reset()
        if (fromPicker) menu = LoginMenu.NEW
        fromPicker = false
    }
    androidx.activity.compose.BackHandler(enabled = step != OnboardingStep.HOME, onBack = ::returnHome)

    if (step == OnboardingStep.THIRD_PARTY) {
        CustomApiSetup(
            en = en,
            onBack = ::returnHome,
            onHelp = { onOpenUrl(NuwaDefaults.API_DOCS_URL) },
            onPrivacy = { onOpenUrl(NuwaDefaults.PRIVACY_POLICY_URL) },
            onVerify = viewModel::saveAndVerifyApiKey,
        )
        return
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(palette.bgBase)
            .imePadding(),
    ) {
        val homeButtonsContent: @Composable () -> Unit = {
            LoginHomeActions(
                saved = saved,
                en = en,
                onRankChord = { step = OnboardingStep.RANKCHORD_ACCOUNT },
                onResume = { viewModel.switchAuthMode(it) },
                onOpenMenu = { menu = it },
            )
        }

        menu?.let { activeMenu ->
            LoginMethodPicker(activeMenu, saved, en, onDismiss = { menu = null }) { method ->
                if (activeMenu == LoginMenu.SAVED) {
                    menu = null
                    if (method in saved) viewModel.switchAuthMode(method.mode)
                    return@LoginMethodPicker
                }
                // Keep the chooser underneath web sign-in in case the user cancels it.
                if (method != LoginMethod.HARNESS) {
                    menu = null
                    fromPicker = true
                }
                when (method) {
                    LoginMethod.RANK -> step = OnboardingStep.RANKCHORD_ACCOUNT
                    LoginMethod.HARNESS -> onLaunchDeepSeekOAuth()
                    LoginMethod.DEEPSEEK_KEY -> step = OnboardingStep.DEEPSEEK_KEY
                    LoginMethod.CUSTOM -> step = OnboardingStep.THIRD_PARTY
                }
            }
        }

        val subStepFormContent: @Composable () -> Unit = {
            when (step) {
                OnboardingStep.RANKCHORD_ACCOUNT -> {
                    RankChordAuthForm(
                        accountService = viewModel.accountService,
                        locale = locale,
                        onAuthenticated = { auth -> viewModel.completeRankChordLogin(auth) },
                        onToast = viewModel::showToast,
                        onOpenUrl = onOpenUrl,
                    )
                }

                OnboardingStep.DEEPSEEK_KEY -> {
                    Column(verticalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
                        AuthCapsuleInput(
                            value = apiKey,
                            onValueChange = { apiKey = it; verification.reset() },
                            placeholder = "粘贴 API Key",
                            isPassword = true,
                        )
                        verification.error?.let { Text(it, fontSize = 13.sp, color = palette.error) }

                        PrimaryCapsuleButton(
                            label = if (verifying) "正在验证..." else "验证并继续",
                            enabled = !verifying && apiKey.trim().isNotEmpty(),
                            loading = verifying,
                            onClick = {
                                verification.start(scope) {
                                    viewModel.saveAndVerifyApiKey(
                                        ApiProtocol.ANTHROPIC, NuwaDefaults.DEEPSEEK_ORIGIN,
                                        NuwaDefaults.DEFAULT_ANTHROPIC_MODEL, apiKey,
                                    )
                                }
                            },
                        )

                        Text(
                            text = "前往开放平台获取 API Key →",
                            fontSize = 13.5.sp,
                            color = palette.brandText,
                            textAlign = TextAlign.Center,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { onOpenUrl(NuwaDefaults.DEEPSEEK_API_KEYS_URL) }
                                .padding(vertical = 6.dp),
                        )
                    }
                }

                OnboardingStep.HOME, OnboardingStep.THIRD_PARTY -> Unit
            }
        }

        val privacyFooter: @Composable () -> Unit = {
            Row(horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                Text(if (en) "Saved on this device · " else "凭据与历史对话仅保存在本地设备 · ", fontSize = 12.sp, color = palette.labelTertiary)
                Text(
                    text = L10n.t("privacyPolicy", locale),
                    fontSize = 12.sp,
                    color = palette.brandText,
                    modifier = Modifier.clickable { onOpenUrl(NuwaDefaults.PRIVACY_POLICY_URL) },
                )
            }
        }

        // Scrollable edge-to-edge body (NO opaque top bar blocking content in landscape!)
        BoxWithConstraints(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding()
                .navigationBarsPadding()
                .displayCutoutPadding(),
        ) {
            val isLandscapeCompact = maxHeight < 520.dp
            val showMenu = menu != null && step == OnboardingStep.HOME
            val homeHidden = showMenu && maxWidth > maxHeight && maxWidth >= 520.dp
            val menuProgress by animateFloatAsState(
                if (showMenu && maxWidth <= maxHeight) 1f else 0f,
                tween(durationMillis = 200),
                label = "Login method picker",
            )
            val menuRows = when (menu) {
                LoginMenu.SAVED -> saved.size
                else -> if (saved.isEmpty()) 3 else 4
            }
            val hideBrand = maxHeight < (268 + 82 * menuRows).dp
            val rise = minOf((menuRows * 21).dp, maxHeight * .104f)
            if (maxWidth > maxHeight && step == OnboardingStep.HOME) {
                // Landscape Home: clean 2-column scrollable layout with zero top-bar occlusion
                Row(
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(rememberScrollState())
                        .padding(horizontal = 32.dp, vertical = 20.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(32.dp, Alignment.CenterHorizontally),
                ) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(14.dp),
                        modifier = Modifier.weight(0.85f),
                    ) {
                        NuwaBrandLogoImage(
                            contentDescription = null,
                            modifier = Modifier
                                .then(launch?.logoAnchor ?: Modifier)
                                .size(64.dp)
                                .shadow(12.dp, RoundedCornerShape(16.dp), ambientColor = Color.Black.copy(alpha = 0.10f))
                                .clip(RoundedCornerShape(16.dp)),
                        )
                        LumenWordmark(width = 66.dp, modifier = launch?.titleAnchor ?: Modifier)
                    }
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                        modifier = Modifier
                            .weight(1.15f)
                            .graphicsLayer { alpha = if (homeHidden) 0f else 1f }
                            .widthIn(max = 380.dp),
                    ) {
                        homeButtonsContent()
                        Spacer(modifier = Modifier.height(4.dp))
                        privacyFooter()
                    }
                }
            } else {
                // Portrait (or Landscape form sub-steps): scrollable, bottom-anchored on tall screens, zero opaque top bar
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(rememberScrollState()),
                    contentAlignment = Alignment.Center,
                ) {
                    Column(
                        modifier = Modifier
                            .widthIn(max = 420.dp)
                            .fillMaxWidth()
                            .heightIn(min = this@BoxWithConstraints.maxHeight)
                            .padding(horizontal = 24.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.SpaceBetween,
                    ) {
                        // Top breathing room (transparent — scrolls cleanly behind corner pills)
                        Spacer(modifier = Modifier.height(if (isLandscapeCompact) 14.dp else 56.dp))

                        // Brand Hero
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(if (isLandscapeCompact) 12.dp else 15.dp),
                            modifier = Modifier.padding(vertical = if (isLandscapeCompact) 12.dp else 20.dp).graphicsLayer {
                                if (hideBrand) {
                                    alpha = 1f - menuProgress
                                } else {
                                    translationY = -rise.toPx() * menuProgress
                                    scaleX = 1f - .08f * menuProgress
                                    scaleY = scaleX
                                }
                            },
                        ) {
                            NuwaBrandLogoImage(
                                contentDescription = null,
                                modifier = Modifier
                                    .then(launch?.logoAnchor ?: Modifier)
                                    .size(if (isLandscapeCompact || step != OnboardingStep.HOME) 60.dp else 72.dp)
                                    .shadow(14.dp, RoundedCornerShape(18.dp), ambientColor = Color.Black.copy(alpha = 0.10f))
                                    .clip(RoundedCornerShape(18.dp)),
                            )
                            LumenWordmark(
                                width = if (isLandscapeCompact || step != OnboardingStep.HOME) 61.dp else 72.dp,
                                modifier = launch?.titleAnchor ?: Modifier,
                            )
                        }

                        // Bottom-anchored Login Options / Auth Form + Privacy Footer
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(12.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(bottom = 24.dp),
                        ) {
                            if (step == OnboardingStep.HOME) homeButtonsContent() else subStepFormContent()
                            Spacer(modifier = Modifier.height(4.dp))
                            privacyFooter()
                        }
                    }
                }
            }
        }

        // Transparent floating corner pills ONLY (no opaque full-width header bar!)
        if (step != OnboardingStep.HOME) {
            Box(
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .statusBarsPadding()
                    .displayCutoutPadding()
                    .padding(start = 20.dp, top = 12.dp)
                    .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                    .clickable(onClick = ::returnHome)
                    .padding(horizontal = 14.dp, vertical = 8.dp),
            ) {
                Text(if (en) "Back" else "返回", fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
            }
        }

        // The right column starts near the top of a short landscape display.
        val helpOnLeft = step == OnboardingStep.HOME &&
            LocalConfiguration.current.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
        Box(
            modifier = Modifier
                .align(if (helpOnLeft) Alignment.TopStart else Alignment.TopEnd)
                .statusBarsPadding()
                .displayCutoutPadding()
                .navigationBarsPadding()
                .padding(horizontal = 20.dp, vertical = 12.dp)
                .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                .clickable { onOpenUrl(NuwaDefaults.API_DOCS_URL) }
                .padding(horizontal = 14.dp, vertical = 8.dp),
        ) {
            Text(if (en) "Help" else "帮助", fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
        }

        // Floating Toast overlay during Onboarding (e.g., OTP sent confirmation)
        val onboardingToast by viewModel.toastState.collectAsState()
        onboardingToast?.message?.let { msg ->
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
    }
}

// MARK: - Post-Auth Migration Prompt Modal

/** 首次登录成功后引导用户通过“一键迁移”或“上传 ZIP 导出包”导入官方 DeepSeek 历史对话的模态弹窗。 */
@Composable
fun MigrationPromptModal(
    onOneClickMigrate: () -> Unit,
    onUploadZip: () -> Unit,
    onLater: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Dialog(
        onDismissRequest = onLater,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        NuwaProvideFontScale {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = 0.36f))
                .padding(24.dp),
            contentAlignment = Alignment.Center,
        ) {
            Column(
                modifier = Modifier
                    .widthIn(max = 400.dp)
                    .fillMaxWidth()
                    .nuwaGlassSurface(palette, RoundedCornerShape(26.dp), elevation = 16.dp)
                    .padding(22.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text("是否从官方 DeepSeek 迁移历史对话？", fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, modifier = Modifier.weight(1f))
                    Box(
                        modifier = Modifier
                            .size(30.dp)
                            .nuwaPillSurface(palette)
                            .clickable(onClick = onLater),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelSecondary, modifier = Modifier.size(16.dp))
                    }
                }

                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(14.dp),
                ) {
                    DeepSeekLogoImage(
                        contentDescription = "DeepSeek",
                        modifier = Modifier
                            .size(52.dp)
                            .clip(RoundedCornerShape(14.dp))
                            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(14.dp)),
                    )
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.ArrowForward,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(18.dp),
                    )
                    NuwaBrandLogoImage(
                        contentDescription = "Nuwa",
                        modifier = Modifier
                            .size(52.dp)
                            .clip(RoundedCornerShape(14.dp)),
                    )
                }

                Text(
                    text = "支持一键登录 DeepSeek 网页自动导出并合并所有历史对话，或手动上传官方 ZIP 备份包。",
                    fontSize = 13.5.sp,
                    color = palette.labelSecondary,
                    textAlign = TextAlign.Center,
                    lineHeight = 20.sp,
                )

                Column(verticalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                    PrimaryCapsuleButton(label = "一键迁移", enabled = true, onClick = onOneClickMigrate)
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 46.dp)
                            .nuwaPillSurface(palette)
                            .clickable(onClick = onUploadZip),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text("上传 ZIP 导出包", fontSize = 14.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                    }
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 44.dp)
                            .nuwaPillSurface(palette)
                            .clickable(onClick = onLater),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text("以后再说", fontSize = 14.5.sp, color = palette.labelSecondary)
                    }
                }
            }
        }
        }
    }
}
