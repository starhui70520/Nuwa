package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.service.AvatarImageLoader
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.PasswordLoginOutcome
import com.rankchord.nuwa.nativeapp.network.RankChordAccountService
import com.rankchord.nuwa.nativeapp.network.RankChordApiException
import com.rankchord.nuwa.nativeapp.network.RankChordAuthResult
import com.rankchord.nuwa.nativeapp.network.RankChordMfaChallenge
import com.rankchord.nuwa.nativeapp.ui.theme.DeepSeekLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaBrandLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaSheetTopDetent
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * 模块职责：RankChord 账号体系头像加载器、多方式登录表单（邮箱验证码 / 密码 / 两步 MFA 验证）、登录半屏弹窗与个人资料编辑弹窗组件集。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`OnboardingScreen`、`SettingsSheet`、`SessionDrawer` 复用 [RankChordAvatarImage]、[RankChordAuthForm]、[RankChordLoginSheet] 与 [RankChordProfileSheet]。
 * - 下游依赖：通过 `RankChordAccountService` 执行验证码发送、登录、MFA 校验、头像裁剪上传与昵称更新；通过 `ChatViewModel.accounts.beginRankRequest()` 隔离账号会话世代。
 *
 * UI线程、内存缓存与并发约束：
 * - [RankChordAvatarImage] 订阅 `AvatarImageLoader.revision` 版本号，内存缓存命中时首帧直出，头像上传更新或切换账号触发 `evictAll` 后自动响应式重拉最新头像。
 * - [RankChordProfileSheet] 上传头像与修改昵称全程绑定 `AccountOperations.RankRequest` 句柄，若网络请求期间用户已登出或切换账号则安全丢弃写回，绝不污染新会话资料。
 */

/** 通知全局头像加载器在系统内存吃紧时收缩内存位图缓存。 */
fun trimAvatarMemoryCache() {
    AvatarImageLoader.trimMemory()
}

/**
 * A user's photo takes priority. Without a photo, show the corresponding
 * account mark, or Nuwa when the drawer represents a key or a signed-out session.
 */
@Composable
fun RankChordAvatarImage(
    urlString: String?,
    size: Dp,
    fallback: AuthMode? = AuthMode.RANKAI_FREE,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val palette = LocalNuwaPalette.current
    val resolvedUrl = remember(urlString) { AvatarImageLoader.resolveUrl(urlString) }
    val revision = AvatarImageLoader.revision
    var bitmap by remember(resolvedUrl, revision) {
        mutableStateOf(resolvedUrl?.let { AvatarImageLoader.peekMemory(it) })
    }

    LaunchedEffect(resolvedUrl, revision) {
        if (resolvedUrl != null && bitmap == null) {
            bitmap = AvatarImageLoader.load(context, resolvedUrl, revision)
        }
    }

    val bmp = bitmap
    if (bmp != null) {
        Image(
            bitmap = bmp.asImageBitmap(),
            contentDescription = null,
            contentScale = ContentScale.Crop,
            modifier = modifier
                .size(size)
                .clip(CircleShape),
        )
    } else if (fallback == AuthMode.RANKAI_FREE) {
        RankChordLogo(size, modifier)
    } else if (fallback == AuthMode.DEEPSEEK_ACCOUNT) {
        DeepSeekLogoImage(
            contentDescription = "DeepSeek",
            contentScale = ContentScale.Crop,
            modifier = modifier
                .size(size)
                .clip(CircleShape)
                .border(0.75.dp, palette.controlBorder, CircleShape),
        )
    } else {
        NuwaBrandLogoImage(
            contentDescription = null,
            contentScale = ContentScale.Crop,
            modifier = modifier
                .size(size)
                .clip(CircleShape),
        )
    }
}

/** RankChord 统一认证表单：支持邮箱免密验证码登录、账号密码登录以及 TOTP / 邮箱二阶段 MFA 动态口令挑战。 */
@Composable
fun RankChordAuthForm(
    accountService: RankChordAccountService,
    locale: AppLocale,
    onAuthenticated: (RankChordAuthResult) -> Unit,
    onToast: (String) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    var tab by remember { mutableStateOf("email") } // "email" | "password"
    var email by remember { mutableStateOf("") }
    var emailCode by remember { mutableStateOf("") }
    var identifier by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var cooldown by remember { mutableIntStateOf(0) }
    var busy by remember { mutableStateOf(false) }
    var sendingCode by remember { mutableStateOf(false) }
    var errorMsg by remember { mutableStateOf<String?>(null) }

    // 2FA MFA Challenge state
    var mfaChallenge by remember { mutableStateOf<RankChordMfaChallenge?>(null) }
    var mfaMethod by remember { mutableStateOf("totp") }
    var mfaCode by remember { mutableStateOf("") }
    var mfaCooldown by remember { mutableIntStateOf(0) }

    LaunchedEffect(cooldown) {
        if (cooldown > 0) {
            delay(1000)
            cooldown -= 1
        }
    }
    LaunchedEffect(mfaCooldown) {
        if (mfaCooldown > 0) {
            delay(1000)
            mfaCooldown -= 1
        }
    }

    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        val activeMfa = mfaChallenge
        if (activeMfa != null) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(L10n.t("rcAccountMfaTitle", locale), fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                Text(
                    text = "返回",
                    fontSize = 14.sp,
                    color = palette.brandText,
                    modifier = Modifier.clickable {
                        mfaChallenge = null
                        mfaCode = ""
                        errorMsg = null
                    },
                )
            }

            if (activeMfa.methods.size > 1) {
                SegmentedCapsuleTabs(
                    tabs = activeMfa.methods.map { m ->
                        m to L10n.t(if (m == "email") "rcAccountMfaMethodEmail" else "rcAccountMfaMethodTotp", locale)
                    },
                    selectedKey = mfaMethod,
                    onSelect = { mfaMethod = it; errorMsg = null },
                )
            }

            val hint = if (mfaMethod == "email") {
                L10n.t("rcAccountMfaEmailHint", locale).replace("{email}", activeMfa.maskedEmail.ifBlank { "你的邮箱" })
            } else {
                L10n.t("rcAccountMfaTotpHint", locale)
            }
            Text(hint, fontSize = 13.sp, color = palette.labelSecondary)

            AuthCapsuleInput(
                value = mfaCode,
                onValueChange = { if (it.length <= 6) mfaCode = it },
                placeholder = L10n.t("rcAccountCodePlaceholder", locale),
                keyboardType = KeyboardType.Number,
                trailing = if (mfaMethod == "email") {
                    {
                        val canSend = mfaCooldown <= 0 && !sendingCode
                        Text(
                            text = if (mfaCooldown > 0) L10n.t("rcAccountResendIn", locale).replace("{seconds}", mfaCooldown.toString()) else L10n.t("rcAccountSendCode", locale),
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Medium,
                            color = if (canSend) palette.brandText else palette.labelTertiary,
                            modifier = Modifier.clickable(enabled = canSend) {
                                sendingCode = true
                                errorMsg = null
                                scope.launch {
                                    try {
                                        val res = accountService.sendMfaEmailCode(activeMfa.mfaToken)
                                        mfaCooldown = res.cooldownSeconds
                                        onToast(L10n.t("rcAccountCodeSentToast", locale))
                                    } catch (e: kotlinx.coroutines.CancellationException) {
                                        throw e
                                    } catch (e: Exception) {
                                        errorMsg = e.message ?: "发送验证码失败"
                                    } finally {
                                        sendingCode = false
                                    }
                                }
                            },
                        )
                    }
                } else null,
            )

            errorMsg?.let { Text(it, fontSize = 13.sp, color = palette.error) }

            PrimaryCapsuleButton(
                label = if (busy) L10n.t("rcAccountLoggingIn", locale) else L10n.t("rcAccountMfaVerifyButton", locale),
                enabled = !busy && mfaCode.trim().length >= 6,
                loading = busy,
                onClick = {
                    busy = true
                    errorMsg = null
                    scope.launch {
                        try {
                            val res = accountService.verifyMfa(activeMfa.mfaToken, mfaMethod, mfaCode)
                            onAuthenticated(res)
                        } catch (e: RankChordApiException) {
                            if (e.code == "invalid_mfa_token" || e.code == "mfa_expired") mfaChallenge = null
                            errorMsg = e.message
                        } catch (e: kotlinx.coroutines.CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            errorMsg = e.message ?: "两步验证失败"
                        } finally {
                            busy = false
                        }
                    }
                },
            )
        } else {
            SegmentedCapsuleTabs(
                tabs = listOf(
                    "email" to L10n.t("rcAccountTabEmail", locale),
                    "password" to L10n.t("rcAccountTabPassword", locale),
                ),
                selectedKey = tab,
                onSelect = { tab = it; errorMsg = null },
            )

            if (tab == "email") {
                AuthCapsuleInput(
                    value = email,
                    onValueChange = { email = it },
                    placeholder = L10n.t("rcAccountEmailPlaceholder", locale),
                    keyboardType = KeyboardType.Email,
                )
                AuthCapsuleInput(
                    value = emailCode,
                    onValueChange = { if (it.length <= 6) emailCode = it },
                    placeholder = L10n.t("rcAccountCodePlaceholder", locale),
                    keyboardType = KeyboardType.Number,
                    trailing = {
                        val canSend = email.trim().contains("@") && cooldown <= 0 && !sendingCode
                        Text(
                            text = if (cooldown > 0) L10n.t("rcAccountResendIn", locale).replace("{seconds}", cooldown.toString()) else L10n.t("rcAccountSendCode", locale),
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Medium,
                            color = if (canSend) palette.brandText else palette.labelTertiary,
                            modifier = Modifier.clickable(enabled = canSend) {
                                sendingCode = true
                                errorMsg = null
                                scope.launch {
                                    try {
                                        val res = accountService.sendEmailCode(email)
                                        cooldown = res.cooldownSeconds
                                        onToast(L10n.t("rcAccountCodeSentToast", locale))
                                    } catch (e: kotlinx.coroutines.CancellationException) {
                                        throw e
                                    } catch (e: Exception) {
                                        errorMsg = e.message ?: "发送验证码失败"
                                    } finally {
                                        sendingCode = false
                                    }
                                }
                            },
                        )
                    },
                )

                errorMsg?.let { Text(it, fontSize = 13.sp, color = palette.error) }

                PrimaryCapsuleButton(
                    label = if (busy) L10n.t("rcAccountLoggingIn", locale) else L10n.t("rcAccountSubmitLogin", locale),
                    enabled = !busy && email.trim().contains("@") && emailCode.trim().length >= 6,
                    loading = busy,
                    onClick = {
                        busy = true
                        errorMsg = null
                        scope.launch {
                            try {
                                val res = accountService.verifyEmailCode(email, emailCode)
                                onAuthenticated(res)
                            } catch (e: kotlinx.coroutines.CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                errorMsg = e.message ?: "验证码登录失败"
                            } finally {
                                busy = false
                            }
                        }
                    },
                )
            } else {
                AuthCapsuleInput(
                    value = identifier,
                    onValueChange = { identifier = it },
                    placeholder = L10n.t("rcAccountIdentifierPlaceholder", locale),
                    keyboardType = KeyboardType.Email,
                )
                AuthCapsuleInput(
                    value = password,
                    onValueChange = { password = it },
                    placeholder = L10n.t("rcAccountPasswordPlaceholder", locale),
                    isPassword = true,
                )

                errorMsg?.let { Text(it, fontSize = 13.sp, color = palette.error) }

                PrimaryCapsuleButton(
                    label = if (busy) L10n.t("rcAccountLoggingIn", locale) else L10n.t("rcAccountSubmitPasswordLogin", locale),
                    enabled = !busy && identifier.trim().isNotEmpty() && password.isNotEmpty(),
                    loading = busy,
                    onClick = {
                        busy = true
                        errorMsg = null
                        scope.launch {
                            try {
                                when (val out = accountService.passwordLogin(identifier, password)) {
                                    is PasswordLoginOutcome.Authenticated -> onAuthenticated(out.auth)
                                    is PasswordLoginOutcome.MfaRequired -> {
                                        mfaChallenge = out.challenge
                                        mfaMethod = out.challenge.methods.firstOrNull() ?: "totp"
                                        mfaCode = ""
                                    }
                                }
                            } catch (e: kotlinx.coroutines.CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                errorMsg = e.message ?: "密码登录失败"
                            } finally {
                                busy = false
                            }
                        }
                    },
                )
            }
        }

        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(top = 4.dp),
            horizontalArrangement = Arrangement.Center,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("登录即表示同意 ", fontSize = 12.sp, color = palette.labelTertiary)
            Text(
                text = L10n.t("rcAccountTerms", locale),
                fontSize = 12.sp,
                color = palette.brandText,
                modifier = Modifier.clickable { onOpenUrl(NuwaDefaults.TERMS_URL) },
            )
            Text(" 与 ", fontSize = 12.sp, color = palette.labelTertiary)
            Text(
                text = L10n.t("privacyPolicy", locale),
                fontSize = 12.sp,
                color = palette.brandText,
                modifier = Modifier.clickable { onOpenUrl(NuwaDefaults.ACCOUNT_PRIVACY_URL) },
            )
        }
    }
}

/** 设置页内唤起的 RankChord 账号登录半屏抽屉（挂载 [nuwaSheetTopDetent] 二段下拉阻尼与 [NuwaProvideFontScale] 字号恢复）。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun RankChordLoginSheet(
    viewModel: ChatViewModel,
    locale: AppLocale,
    onDismiss: () -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.bgBase,
    ) {
        NuwaProvideFontScale {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .nuwaSheetTopDetent()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 24.dp)
                .padding(bottom = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(L10n.t("rcAccountLoginTitle", locale), fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                Box(
                    modifier = Modifier
                        .size(32.dp)
                        .nuwaPillSurface(palette)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelSecondary, modifier = Modifier.size(16.dp))
                }
            }

            RankChordLogo(56.dp, contentDescription = "RankChord")

            RankChordAuthForm(
                accountService = viewModel.accountService,
                locale = locale,
                onAuthenticated = { auth ->
                    viewModel.completeRankChordLogin(auth)
                    onDismiss()
                },
                onToast = viewModel::showToast,
                onOpenUrl = onOpenUrl,
            )
        }
        }
    }
}

/** 已登录 RankChord 用户的个人资料编辑半屏抽屉：支持系统照片选择器免权限挑选并上传新头像、修改昵称（1..32 字）及跳转网页安全中心。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun RankChordProfileSheet(
    viewModel: ChatViewModel,
    user: RankChordAccountUser,
    locale: AppLocale,
    onDismiss: () -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var nickname by remember(user.id, user.nickname) { mutableStateOf(user.nickname) }
    var saving by remember { mutableStateOf(false) }
    var uploadingAvatar by remember { mutableStateOf(false) }
    var errorMsg by remember { mutableStateOf<String?>(null) }

    val avatarPicker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri: Uri? ->
        if (uri == null) return@rememberLauncherForActivityResult
        uploadingAvatar = true
        errorMsg = null
        scope.launch {
            try {
                val request = viewModel.accounts.beginRankRequest()
                if (request.settings().rcUser?.id != user.id) return@launch
                val jpeg = withContext(Dispatchers.IO) { viewModel.attachmentStore.prepareAvatarJpeg(uri) }
                val updated = viewModel.accountService.uploadAvatar(
                    jpegBytes = jpeg,
                    settingsProvider = request::settings,
                    onRefreshed = request::refreshed,
                    onAuthInvalid = request::invalid,
                )
                if (!request.applyProfile(updated)) return@launch
                AvatarImageLoader.evictAll(context)
                viewModel.showToast(L10n.t("rcAccountAvatarUpdated", locale))
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                errorMsg = e.message ?: "上传头像失败"
            } finally {
                uploadingAvatar = false
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
    ) {
        NuwaProvideFontScale {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp)
                .padding(bottom = 32.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = L10n.t("cancel", locale),
                    fontSize = 15.sp,
                    color = palette.labelSecondary,
                    modifier = Modifier.clickable(onClick = onDismiss),
                )
                Text(L10n.t("rcAccountProfileTitle", locale), fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                val canSave = !saving && nickname.trim().length in 1..32
                Text(
                    text = if (saving) "保存中..." else L10n.t("compactMemorySave", locale),
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = if (canSave) palette.brandText else palette.labelTertiary,
                    modifier = Modifier.clickable(enabled = canSave) {
                        saving = true
                        errorMsg = null
                        scope.launch {
                            try {
                                val request = viewModel.accounts.beginRankRequest()
                                if (request.settings().rcUser?.id != user.id) return@launch
                                val updated = viewModel.accountService.updateProfile(
                                    nickname = nickname,
                                    settingsProvider = request::settings,
                                    onRefreshed = request::refreshed,
                                    onAuthInvalid = request::invalid,
                                )
                                if (!request.applyProfile(updated)) return@launch
                                AvatarImageLoader.evictAll(context)
                                viewModel.showToast(L10n.t("rcAccountProfileSaved", locale))
                                onDismiss()
                            } catch (e: kotlinx.coroutines.CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                errorMsg = e.message ?: "保存资料失败"
                            } finally {
                                saving = false
                            }
                        }
                    },
                )
            }

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(palette.cardBg)
                    .padding(16.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                RankChordAvatarImage(
                    urlString = user.avatarUrl,
                    size = 64.dp,
                )
                Box(
                    modifier = Modifier
                        .nuwaPillSurface(palette, selected = true)
                        .clickable(enabled = !uploadingAvatar) {
                            avatarPicker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                        }
                        .padding(horizontal = 14.dp, vertical = 6.dp),
                ) {
                    Text(
                        text = if (uploadingAvatar) L10n.t("rcAccountAvatarUploading", locale) else L10n.t("rcAccountAvatarUpload", locale),
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.brandText,
                    )
                }
                Text(
                    text = listOfNotNull(
                        user.username.takeIf { it.isNotBlank() }?.let { "@$it" },
                        user.primaryEmail.takeIf { it.isNotBlank() },
                    ).joinToString(" · "),
                    fontSize = 12.5.sp,
                    color = palette.labelTertiary,
                )
            }

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(palette.cardBg)
                    .padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(L10n.t("rcAccountNicknameLabel", locale), fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelSecondary)
                BasicTextField(
                    value = nickname,
                    onValueChange = { if (it.length <= 32) nickname = it },
                    singleLine = true,
                    textStyle = TextStyle(color = palette.labelPrimary, fontSize = 15.sp),
                    cursorBrush = SolidColor(palette.brand),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(palette.sheetBg)
                        .padding(horizontal = 14.dp, vertical = 12.dp),
                    decorationBox = { inner ->
                        if (nickname.isEmpty()) Text(L10n.t("rcAccountNicknamePlaceholder", locale), fontSize = 15.sp, color = palette.labelTertiary)
                        inner()
                    },
                )
                errorMsg?.let { Text(it, fontSize = 12.5.sp, color = palette.error) }
            }

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(16.dp))
                    .background(palette.cardBg)
                    .clickable { onOpenUrl(NuwaDefaults.ACCOUNT_CENTER_URL) }
                    .padding(16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(L10n.t("rcAccountManageSecurity", locale), fontSize = 14.5.sp, color = palette.brandText)
                Icon(Icons.AutoMirrored.Rounded.OpenInNew, contentDescription = null, tint = palette.brandText, modifier = Modifier.size(16.dp))
            }
        }
        }
    }
}

/** 通用等宽分段胶囊选项卡切换器（供认证方式、导出格式等场景复用）。 */
@Composable
internal fun SegmentedCapsuleTabs(
    tabs: List<Pair<String, String>>,
    selectedKey: String,
    onSelect: (String) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(CircleShape)
            .background(palette.controlFill)
            .padding(3.dp),
    ) {
        for ((key, label) in tabs) {
            val active = key == selectedKey
            Box(
                modifier = Modifier
                    .weight(1f)
                    .heightIn(min = 34.dp)
                    .clip(CircleShape)
                    .background(if (active) palette.bgBase else Color.Transparent)
                    .clickable { onSelect(key) }
                    .padding(horizontal = 8.dp, vertical = 6.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    fontSize = 13.5.sp,
                    fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                    color = if (active) palette.labelPrimary else palette.labelSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/** 认证与 API 配置通用的圆角胶囊单行输入框（支持密码掩码及尾部倒计时发送按钮插槽）。 */
@Composable
internal fun AuthCapsuleInput(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    keyboardType: KeyboardType = KeyboardType.Text,
    isPassword: Boolean = false,
    trailing: (@Composable () -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    val entryStyle = androidx.compose.material3.LocalTextStyle.current.copy(
        fontSize = 15.sp, lineHeight = 21.sp, color = palette.labelPrimary,
    )
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .clip(CircleShape)
            .background(palette.controlFill)
            .border(0.75.dp, palette.controlBorder, CircleShape)
            .padding(horizontal = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        BasicTextField(
            value = value,
            onValueChange = onValueChange,
            singleLine = true,
            keyboardOptions = KeyboardOptions(
                keyboardType = keyboardType,
                imeAction = if (keyboardType == KeyboardType.Email) ImeAction.Next else ImeAction.Done,
            ),
            visualTransformation = if (isPassword) PasswordVisualTransformation() else VisualTransformation.None,
            textStyle = entryStyle,
            cursorBrush = SolidColor(palette.brand),
            modifier = Modifier.weight(1f),
            decorationBox = { inner ->
                // The placeholder and the editable line share one baseline, including empty focus.
                Box(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(vertical = 8.dp),
                    contentAlignment = Alignment.CenterStart) {
                    if (value.isEmpty()) {
                        Text(placeholder, Modifier.padding(start = 2.dp), style = entryStyle, color = palette.labelTertiary,
                            maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                    }
                    inner()
                }
            },
        )
        trailing?.invoke()
    }
}

/** 品牌主色全宽圆角胶囊提交按钮（内置加载转圈指示器与禁用态半透明降级）。 */
@Composable
internal fun PrimaryCapsuleButton(
    label: String,
    enabled: Boolean,
    loading: Boolean = false,
    leading: (@Composable () -> Unit)? = null,
    trailing: (@Composable () -> Unit)? = null,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 50.dp)
            .clip(CircleShape)
            .background(if (enabled) palette.brand else palette.brand.copy(alpha = 0.42f))
            .clickable(enabled = enabled, onClick = onClick)
            .padding(horizontal = 20.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
    ) {
        if (loading) {
            CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.White)
        } else {
            leading?.invoke()
        }
        Text(label, fontSize = 15.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White,
            modifier = Modifier.weight(1f, fill = false))
        if (!loading) trailing?.invoke()
    }
}
