import Combine
import SwiftUI
import UIKit

/// 模块职责：封装 RankChord 账号体系的 UI 组件族，包含通用圆形头像（`RankChordAvatarImage`）、直连 API 登录/注册/MFA 二步验证表单（`RankChordAuthFormView`）、登录弹窗（`RankChordLoginSheetView`）及个人资料与头像上传弹窗（`RankChordProfileSheetView`）。
/// 调用链与依赖：被 `OnboardingScreenView`、`SessionDrawerView` 与 `SettingsView` 调用；下游委托 `RankChordAccountService` 完成邮箱验证码、密码登录、TOTP/邮件二步验证、登录后托管密钥引导（`postLoginBootstrap`）以及昵称/头像更新。
/// 核心约束：
/// 1. 认证代际取消：监听 `settings.providerGeneration` 与 `settings.rankChordGeneration` 变化，一旦外部切换渠道或登出立即调用 `invalidateLogin()` 取消在途登录任务并清空 MFA 挑战态。
/// 2. 倒计时生命周期：发送验证码冷却计时器绑定 `.task(id: hasActiveCooldown)`，随冷却归零或视图销毁自动退出，无后台残留 Timer。

/// 支持加载 RankChord 公开头像 URL、DeepSeek 账号默认图标或 NuwaLogo 回退图像的圆形头像组件。
struct RankChordAvatarImage: View {
    let urlString: String?
    let size: CGFloat
    var useDeepSeekDefault: Bool = false

    @ViewBuilder
    private var fallback: some View {
        if useDeepSeekDefault {
            NuwaProviderMark(mode: .deepseekAccount, size: size)
        } else {
            Image("NuwaLogo").resizable().scaledToFill()
        }
    }

    var body: some View {
        Group {
            if let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               let url = URL(string: raw) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            if useDeepSeekDefault {
                Circle().strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
            }
        }
    }
}

/// RankChord 登录方式切换标签（邮箱验证码免密登录/注册 vs 账号密码登录）。
private enum RankChordAuthTab {
    case email
    case password
}

/// 可复用的 RankChord 账号直连登录/注册/MFA 二步验证表单组件。
struct RankChordAuthFormView: View {
    @ObservedObject var settings: SettingsStore
    var activate: Bool = true
    var onToast: ((String) -> Void)? = nil
    var onSuccess: (() -> Void)? = nil

    @Environment(\.openURL) private var openURL
    @Environment(\.nuwaFontScale) private var fontScale

    @State private var tab: RankChordAuthTab = .email
    @State private var email = ""
    @State private var otpCode = ""
    @State private var identifier = ""
    @State private var password = ""
    @State private var cooldown = 0
    @State private var sendingCode = false
    @State private var submitting = false
    @State private var loginTask: Task<Void, Never>?
    @State private var errorText: String?

    @State private var mfaChallenge: RankChordMfaChallenge?
    @State private var mfaMethod = "totp"
    @State private var mfaCode = ""
    @State private var mfaCooldown = 0

    private let termsURL = URL(string: "\(SettingsStore.rankChordAccountOrigin)/terms")!
    private let privacyURL = URL(string: "\(SettingsStore.rankChordAccountOrigin)/privacy")!

    private var loc: AppLocale { settings.locale }
    private var hasActiveCooldown: Bool { cooldown > 0 || mfaCooldown > 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let challenge = mfaChallenge {
                mfaSection(challenge)
            } else {
                authTabs
                if tab == .email {
                    emailLoginSection
                } else {
                    passwordLoginSection
                }
                legalFooter
            }
        }
        .onDisappear { loginTask?.cancel() }
        .nuwaOnChange(of: tab) { _ in loginTask?.cancel() }
        .nuwaOnChange(of: settings.providerGeneration) { _ in invalidateLogin() }
        .nuwaOnChange(of: settings.rankChordGeneration) { _ in invalidateLogin() }
        .task(id: hasActiveCooldown) {
            guard hasActiveCooldown else { return }
            while !Task.isCancelled && (cooldown > 0 || mfaCooldown > 0) {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                if cooldown > 0 { cooldown -= 1 }
                if mfaCooldown > 0 { mfaCooldown -= 1 }
            }
        }
    }

    private var authTabs: some View {
        HStack(spacing: 4) {
            tabButton(title: L10n.t("rcAccountTabEmail", locale: loc), active: tab == .email) {
                tab = .email
                errorText = nil
            }
            tabButton(title: L10n.t("rcAccountTabPassword", locale: loc), active: tab == .password) {
                tab = .password
                errorText = nil
            }
        }
        .padding(3)
        .background(Color.nuwaControlFill, in: Capsule())
    }

    private func tabButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(active ? Color.nuwaLabelPrimary : Color.nuwaLabelSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(active ? Color.nuwaBgBase : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.96))
    }

    private var emailLoginSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(L10n.t("rcAccountEmailPlaceholder", locale: loc), text: $email)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(NuwaFont.control(fontScale))
                .padding(.horizontal, 16)
                .frame(minHeight: max(46, 30 + 16 * fontScale))
                .nuwaGlass(in: Capsule(), interactive: false)

            HStack(spacing: 8) {
                TextField(L10n.t("rcAccountCodePlaceholder", locale: loc), text: Binding(
                    get: { otpCode },
                    set: { next in
                        otpCode = String(next.filter(\.isNumber).prefix(6))
                        errorText = nil
                    }
                ))
                .keyboardType(.numberPad)
                .font(NuwaFont.control(fontScale))

                Button {
                    Task { await sendEmailOtp() }
                } label: {
                    let canSend = !sendingCode && cooldown == 0 && email.trimmingCharacters(in: .whitespacesAndNewlines).contains("@")
                    Text(cooldown > 0
                         ? L10n.t("rcAccountResendIn", locale: loc).replacingOccurrences(of: "{seconds}", with: String(cooldown))
                         : L10n.t("rcAccountSendCode", locale: loc))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(canSend ? Color.nuwaBrandText : Color.nuwaLabelTertiary)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
                .disabled(sendingCode || cooldown > 0 || !email.trimmingCharacters(in: .whitespacesAndNewlines).contains("@"))
            }
            .padding(.horizontal, 16)
            .frame(minHeight: max(46, 30 + 16 * fontScale))
            .nuwaGlass(in: Capsule(), interactive: false)

            if let errorText {
                Text(errorText)
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            let disabled = submitting || !email.trimmingCharacters(in: .whitespacesAndNewlines).contains("@") || otpCode.count < 6
            Button {
                loginTask?.cancel()
                loginTask = Task { await submitEmailLogin() }
            } label: {
                HStack(spacing: 8) {
                    if submitting { ProgressView().tint(.white).controlSize(.small) }
                    Text(submitting ? L10n.t("rcAccountLoggingIn", locale: loc) : L10n.t("rcAccountSubmitLogin", locale: loc))
                        .font(NuwaFont.sized(16, weight: .semibold, scale: fontScale))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: max(48, 32 + 16 * fontScale))
                .background(disabled ? Color.nuwaBrand.opacity(0.4) : Color.nuwaBrand, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
            .disabled(disabled)
        }
    }

    private var passwordLoginSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(L10n.t("rcAccountIdentifierPlaceholder", locale: loc), text: $identifier)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(NuwaFont.control(fontScale))
                .padding(.horizontal, 16)
                .frame(minHeight: max(46, 30 + 16 * fontScale))
                .nuwaGlass(in: Capsule(), interactive: false)

            SecureField(L10n.t("rcAccountPasswordPlaceholder", locale: loc), text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(NuwaFont.control(fontScale))
                .padding(.horizontal, 16)
                .frame(minHeight: max(46, 30 + 16 * fontScale))
                .nuwaGlass(in: Capsule(), interactive: false)

            if let errorText {
                Text(errorText)
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            let disabled = submitting || identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty
            Button {
                loginTask?.cancel()
                loginTask = Task { await submitPasswordLogin() }
            } label: {
                HStack(spacing: 8) {
                    if submitting { ProgressView().tint(.white).controlSize(.small) }
                    Text(submitting ? L10n.t("rcAccountLoggingIn", locale: loc) : L10n.t("rcAccountSubmitPasswordLogin", locale: loc))
                        .font(NuwaFont.sized(16, weight: .semibold, scale: fontScale))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: max(48, 32 + 16 * fontScale))
                .background(disabled ? Color.nuwaBrand.opacity(0.4) : Color.nuwaBrand, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
            .disabled(disabled)
        }
    }

    private func mfaSection(_ challenge: RankChordMfaChallenge) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("rcAccountMfaTitle", locale: loc))
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer()
                Button {
                    mfaChallenge = nil
                    errorText = nil
                } label: {
                    Text(loc == .enUS ? "Back" : "返回")
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle())
            }

            if challenge.methods.count > 1 {
                HStack(spacing: 4) {
                    tabButton(title: L10n.t("rcAccountMfaMethodTotp", locale: loc), active: mfaMethod == "totp") {
                        mfaMethod = "totp"
                        errorText = nil
                    }
                    tabButton(title: L10n.t("rcAccountMfaMethodEmail", locale: loc), active: mfaMethod == "email") {
                        mfaMethod = "email"
                        errorText = nil
                    }
                }
                .padding(3)
                .background(Color.nuwaControlFill, in: Capsule())
            }

            Text(mfaMethod == "totp"
                 ? L10n.t("rcAccountMfaTotpHint", locale: loc)
                 : L10n.t("rcAccountMfaEmailHint", locale: loc).replacingOccurrences(of: "{email}", with: challenge.maskedEmail.isEmpty ? identifier : challenge.maskedEmail))
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)

            HStack(spacing: 8) {
                TextField(L10n.t("rcAccountCodePlaceholder", locale: loc), text: Binding(
                    get: { mfaCode },
                    set: { next in
                        mfaCode = String(next.filter(\.isNumber).prefix(6))
                        errorText = nil
                    }
                ))
                .keyboardType(.numberPad)
                .font(NuwaFont.control(fontScale))

                if mfaMethod == "email" {
                    Button {
                        Task { await sendMfaEmailCode(token: challenge.mfaToken) }
                    } label: {
                        Text(mfaCooldown > 0
                             ? L10n.t("rcAccountResendIn", locale: loc).replacingOccurrences(of: "{seconds}", with: String(mfaCooldown))
                             : L10n.t("rcAccountSendCode", locale: loc))
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle((sendingCode || mfaCooldown > 0) ? Color.nuwaLabelTertiary : Color.nuwaBrandText)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
                    .disabled(sendingCode || mfaCooldown > 0)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: max(46, 30 + 16 * fontScale))
            .nuwaGlass(in: Capsule(), interactive: false)

            if let errorText {
                Text(errorText)
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            let disabled = submitting || mfaCode.count < 6
            Button {
                loginTask?.cancel()
                loginTask = Task { await submitMfa(token: challenge.mfaToken) }
            } label: {
                HStack(spacing: 8) {
                    if submitting { ProgressView().tint(.white).controlSize(.small) }
                    Text(submitting ? L10n.t("rcAccountLoggingIn", locale: loc) : L10n.t("rcAccountMfaVerifyButton", locale: loc))
                        .font(NuwaFont.sized(16, weight: .semibold, scale: fontScale))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: max(48, 32 + 16 * fontScale))
                .background(disabled ? Color.nuwaBrand.opacity(0.4) : Color.nuwaBrand, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
            .disabled(disabled)
        }
    }

    private var legalFooter: some View {
        HStack(spacing: 4) {
            Text(loc == .enUS ? "Agree to" : "登录即表示同意")
                .foregroundStyle(Color.nuwaLabelTertiary)
            Button(L10n.t("rcAccountTerms", locale: loc)) {
                openURL(termsURL)
            }
            .foregroundStyle(Color.nuwaBrandText)
            .buttonStyle(NuwaTactileButtonStyle())
            Text(loc == .enUS ? "&" : "与")
                .foregroundStyle(Color.nuwaLabelTertiary)
            Button(L10n.t("privacyPolicy", locale: loc)) {
                openURL(privacyURL)
            }
            .foregroundStyle(Color.nuwaBrandText)
            .buttonStyle(NuwaTactileButtonStyle())
        }
        .font(NuwaFont.badge(fontScale))
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 2)
    }

    /// 请求向目标邮箱发送一次性登录/注册验证码并启动服务端返回的冷却倒计时。
    private func sendEmailOtp() async {
        sendingCode = true
        errorText = nil
        defer { sendingCode = false }
        do {
            let res = try await RankChordAccountService.sendEmailOtp(email: email)
            cooldown = max(1, res.cooldownSeconds)
            onToast?(L10n.t("rcAccountCodeSentToast", locale: loc))
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// 取消当前进行中的登录请求并重置 MFA 挑战上下文。
    private func invalidateLogin() {
        loginTask?.cancel()
        mfaChallenge = nil
        mfaCode = ""
        mfaCooldown = 0
    }

    /// 校验 6 位邮箱验证码完成登录或自动注册，成功后异步拉起 `postLoginBootstrap` 换取个人托管密钥与签到赠金。
    private func submitEmailLogin() async {
        submitting = true
        errorText = nil
        defer { submitting = false }
        let toastHandler = onToast
        do {
            let outcome = try await RankChordAccountService.verifyEmailOtp(
                email: email,
                code: otpCode,
                settings: settings,
                activate: activate
            )
            toastHandler?(L10n.t(outcome.isNewUser ? "rcAccountRegisterSuccess" : "rcAccountLoginSuccess", locale: loc))
            onSuccess?()
            let expected = settings.rankChordGeneration
            Task {
                await RankChordAccountService.postLoginBootstrap(settings: settings, expected: expected) { giftToast in
                    toastHandler?(giftToast)
                }
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// 提交账号/邮箱与密码登录；若命中二步验证挑战则切入 `mfaChallenge` 视图，若账号未设密码则自动回填邮箱方便切换验证码登录。
    private func submitPasswordLogin() async {
        submitting = true
        errorText = nil
        defer { submitting = false }
        let toastHandler = onToast
        do {
            let res = try await RankChordAccountService.loginWithPassword(
                identifier: identifier,
                password: password,
                settings: settings,
                activate: activate
            )
            switch res {
            case .authenticated:
                toastHandler?(L10n.t("rcAccountLoginSuccess", locale: loc))
                onSuccess?()
                let expected = settings.rankChordGeneration
                Task {
                    await RankChordAccountService.postLoginBootstrap(settings: settings, expected: expected) { giftToast in
                        toastHandler?(giftToast)
                    }
                }
            case .mfaRequired(let challenge):
                mfaChallenge = challenge
                mfaMethod = challenge.methods.contains("totp") ? "totp" : "email"
                mfaCode = ""
                mfaCooldown = 0
            }
        } catch {
            if let apiErr = error as? RankChordApiError, apiErr.code == "password_not_set" {
                let clean = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.contains("@") { email = clean }
            }
            errorText = error.localizedDescription
        }
    }

    /// 在 MFA 邮件验证模式下请求发送二步验证邮件验证码。
    private func sendMfaEmailCode(token: String) async {
        sendingCode = true
        errorText = nil
        defer { sendingCode = false }
        do {
            let cd = try await RankChordAccountService.sendMfaEmailCode(mfaToken: token)
            mfaCooldown = max(1, cd)
            onToast?(L10n.t("rcAccountCodeSentToast", locale: loc))
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// 提交 6 位 TOTP 或邮件 MFA 验证码完成登录；若挑战令牌过期或失效则自动退回主登录表单。
    private func submitMfa(token: String) async {
        submitting = true
        errorText = nil
        defer { submitting = false }
        let toastHandler = onToast
        do {
            _ = try await RankChordAccountService.verifyMfa(
                mfaToken: token,
                method: mfaMethod,
                code: mfaCode,
                settings: settings,
                activate: activate
            )
            toastHandler?(L10n.t("rcAccountLoginSuccess", locale: loc))
            onSuccess?()
            let expected = settings.rankChordGeneration
            Task {
                await RankChordAccountService.postLoginBootstrap(settings: settings, expected: expected) { giftToast in
                    toastHandler?(giftToast)
                }
            }
        } catch {
            if let apiErr = error as? RankChordApiError,
               apiErr.code == "invalid_mfa_token" || apiErr.code == "mfa_expired" {
                mfaChallenge = nil
            }
            errorText = error.localizedDescription
        }
    }
}

/// 在 `SettingsView` 内以模态 Sheet 承载 `RankChordAuthFormView` 的登录容器视图，内置独立顶部胶囊 Toast 提示。
struct RankChordLoginSheetView: View {
    @ObservedObject var settings: SettingsStore
    var onToast: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nuwaFontScale) private var fontScale
    @State private var sheetToast: String?
    @State private var sheetToastTask: Task<Void, Never>?

    private func emitToast(_ text: String) {
        onToast?(text)
        sheetToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) { sheetToast = text }
        sheetToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.16)) { sheetToast = nil }
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 18) {
                    Image("NuwaLogo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(.top, 8)

                    RankChordAuthFormView(
                        settings: settings,
                        activate: true,
                        onToast: emitToast
                    ) {
                        dismiss()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .background(Color.nuwaBgBase.ignoresSafeArea())
            .navigationTitle(L10n.t("rcAccountLoginTitle", locale: settings.locale))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("close", locale: settings.locale)) { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .overlay(alignment: .top) {
            if let toast = sheetToast {
                Text(toast)
                    .font(NuwaFont.pill(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .nuwaGlass(in: Capsule())
                    .padding(.top, 12)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// RankChord 账号个人资料编辑 Sheet，支持修改昵称、裁剪上传新头像以及跳转网页安全中心。
struct RankChordProfileSheetView: View {
    @ObservedObject var settings: SettingsStore
    var onToast: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.nuwaFontScale) private var fontScale

    @State private var nickname = ""
    @State private var saving = false
    @State private var uploadingAvatar = false
    @State private var errorText: String?
    @State private var showPhotoPicker = false
    @State private var sheetToast: String?
    @State private var sheetToastTask: Task<Void, Never>?

    private let accountCenterURL = URL(string: SettingsStore.rankChordAccountOrigin)!
    private var loc: AppLocale { settings.locale }

    private func emitToast(_ text: String) {
        onToast?(text)
        sheetToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) { sheetToast = text }
        sheetToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.16)) { sheetToast = nil }
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 14) {
                        RankChordAvatarImage(urlString: settings.rcUser?.avatarUrl, size: 64)
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                showPhotoPicker = true
                            } label: {
                                Text(uploadingAvatar
                                     ? L10n.t("rcAccountAvatarUploading", locale: loc)
                                     : L10n.t("rcAccountAvatarUpload", locale: loc))
                                    .font(NuwaFont.captionMedium(fontScale))
                                    .foregroundStyle(Color.nuwaBrandText)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .nuwaPillSurface(selected: true)
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .disabled(uploadingAvatar)

                            if let user = settings.rcUser {
                                Text(user.username.isEmpty ? user.primaryEmail : "@\(user.username) · \(user.primaryEmail)")
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("rcAccountNicknameLabel", locale: loc))
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                        TextField(L10n.t("rcAccountNicknamePlaceholder", locale: loc), text: $nickname)
                            .font(NuwaFont.control(fontScale))
                            .padding(.horizontal, 14)
                            .frame(minHeight: max(44, 28 + 16 * fontScale))
                            .nuwaGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), interactive: false)
                    }

                    if let errorText {
                        Text(errorText)
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(.red)
                    }

                    Button {
                        openURL(accountCenterURL)
                    } label: {
                        Text("\(L10n.t("rcAccountManageSecurity", locale: loc)) →")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaBrandText)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                }
                .padding(20)
            }
            .background(Color.nuwaBgBase.ignoresSafeArea())
            .navigationTitle(L10n.t("rcAccountProfileTitle", locale: loc))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("cancel", locale: loc)) { dismiss() }
                        .disabled(saving || uploadingAvatar)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("compactMemorySave", locale: loc)) {
                        Task { await saveNickname() }
                    }
                    .disabled(saving || uploadingAvatar || nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                nickname = settings.rcUser?.nickname ?? ""
            }
            .sheet(isPresented: $showPhotoPicker) {
                RankChordPhotoPicker { image in
                    showPhotoPicker = false
                    if let image {
                        Task { await uploadSelectedAvatar(image) }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .overlay(alignment: .top) {
            if let toast = sheetToast {
                Text(toast)
                    .font(NuwaFont.pill(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .nuwaGlass(in: Capsule())
                    .padding(.top, 12)
                    .allowsHitTesting(false)
            }
        }
    }

    /// 提交新昵称至 `RankChordAccountService.updateProfile` 并在成功后关闭弹窗。
    private func saveNickname() async {
        saving = true
        errorText = nil
        defer { saving = false }
        do {
            _ = try await RankChordAccountService.updateProfile(settings: settings, nickname: nickname)
            onToast?(L10n.t("rcAccountProfileSaved", locale: loc))
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// 将选定头像交由 `RankChordAccountService.uploadAvatar` 压缩上传并弹出更新提示。
    private func uploadSelectedAvatar(_ image: UIImage) async {
        uploadingAvatar = true
        errorText = nil
        defer { uploadingAvatar = false }
        do {
            _ = try await RankChordAccountService.uploadAvatar(settings: settings, image: image)
            emitToast(L10n.t("rcAccountAvatarUpdated", locale: loc))
        } catch {
            errorText = error.localizedDescription
        }
    }
}

/// 封装开启正方形编辑裁剪框的系统相册图片选择器（`UIImagePickerController`），用于选取用户自定义头像。
private struct RankChordPhotoPicker: UIViewControllerRepresentable {
    let onPicked: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.allowsEditing = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onPicked: (UIImage?) -> Void

        init(onPicked: @escaping (UIImage?) -> Void) {
            self.onPicked = onPicked
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let image = (info[.editedImage] as? UIImage) ?? (info[.originalImage] as? UIImage)
            onPicked(image)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onPicked(nil)
        }
    }
}
