import SwiftUI
import UniformTypeIdentifiers

/// 模块职责：承载应用首次启动/未登录态的多渠道引导页（`OnboardingScreenView`）以及官方 DeepSeek 历史迁移引导弹窗（`MigrationPromptModalView`）。
/// 调用链与依赖：上游由根视图在未完成认证或触发迁移提示时挂载；下游调用 `SettingsStore`、`ChatStore`、`RankChordAuthFormView`、`DeepSeekAuthSheet`、`AIClient.verifyApiKey` 与 `ProviderRouting`。
/// 核心约束：
/// 1. 草稿隔离：API 协议、Base URL、Model 与 `ProviderKeyDraft` 仅暂存于视图 `@State`，必须通过 `AIClient.verifyApiKey` 在线校验且 `providerGeneration` 未发生代际漂移后才调用 `settings.installAPIKey` 落盘。
/// 2. 弹窗互斥：当 `showDeepSeekAuth` 处于展示态时抑制 `chatStore.pendingIncomingFile` 外部文件导入弹窗，避免 SwiftUI 多重 Sheet 冲突。

/// 引导页子步骤状态机。
private enum OnboardingStep {
    case home
    case rankchordAccount
    case deepseekKey
    case thirdParty
}

/// 首次启动与未认证态引导主界面，支持已保存渠道快速恢复、RankChord 账号登录、DeepSeek OAuth 登录及自定义兼容 API Key 校验接入。
struct OnboardingScreenView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var chatStore: ChatStore
    @Environment(\.openURL) private var openURL
    @Environment(\.nuwaFontScale) private var fontScale

    @State private var step: OnboardingStep = .home
    @State private var protocolDraft: ApiProtocol = .anthropic
    @State private var baseUrlDraft: String = "https://api.deepseek.com"
    @State private var modelDraft: String = "deepseek-flash"
    @State private var providerKey: ProviderKeyDraft?
    @State private var keyVerification: Task<Void, Never>?

    private var keyDraft: String {
        providerKey?.text(api: protocolDraft, baseURL: baseUrlDraft, generation: settings.providerGeneration) ?? ""
    }

    private var keyField: Binding<String> {
        Binding(get: { keyDraft }, set: {
            providerKey = ProviderKeyDraft($0, api: protocolDraft, baseURL: baseUrlDraft,
                                           generation: settings.providerGeneration)
        })
    }

    @State private var verifying = false
    @State private var errorText: String?
    @State private var showDeepSeekAuth = false
    @State private var deepSeekAuthGeneration = UUID()

    private let docsURL = URL(string: "https://api-docs.deepseek.com/zh-cn/")!
    private let platformKeysURL = URL(string: "https://platform.deepseek.com/api_keys")!
    private let privacyPolicyURL = URL(string: "https://rankchord.com/nuwa/privacy")!

    var body: some View {
        ZStack {
            Color.nuwaBgBase.ignoresSafeArea()

            GeometryReader { geo in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        HStack {
                            if step == .home {
                                Spacer().frame(width: 60)
                            } else {
                                Button {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                        step = .home
                                        errorText = nil
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.left")
                                            .font(NuwaFont.sized(13, weight: .semibold, scale: fontScale))
                                        Text("返回")
                                            .font(NuwaFont.controlMedium(fontScale))
                                    }
                                    .foregroundStyle(Color.nuwaLabelSecondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .nuwaGlass(in: Capsule(), interactive: true)
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.93))
                            }

                            Spacer()

                            Button {
                                openURL(docsURL)
                            } label: {
                                Text("帮助")
                                    .font(NuwaFont.controlMedium(fontScale))
                                    .foregroundStyle(Color.nuwaLabelSecondary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .nuwaGlass(in: Capsule(), interactive: true)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.93))
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 10)

                        Spacer(minLength: 20)

                        VStack(spacing: geo.size.height < 500 ? 10 : 16) {
                            let logoSide: CGFloat = geo.size.height < 500 ? 52 : 72
                            Image("NuwaLogo")
                                .resizable()
                                .scaledToFill()
                                .frame(width: logoSide, height: logoSide)
                                .clipShape(RoundedRectangle(cornerRadius: geo.size.height < 500 ? 14 : 18, style: .continuous))
                                .shadow(color: Color.black.opacity(0.10), radius: 16, x: 0, y: 6)

                            Text("Nuwa")
                                .font(NuwaFont.sized(geo.size.height < 500 ? 22 : 28, weight: .bold, scale: fontScale))
                                .foregroundStyle(Color.nuwaLabelPrimary)
                        }

                        Spacer(minLength: 20)

                        VStack(spacing: 12) {
                            if settings.isUsingRankAIFree && !settings.hasPersonalRankAIKey {
                                Text(settings.locale == .enUS ? "Your personal key is unavailable. Retry or choose another provider." : "尚未取得个人密钥，可重试或选择其他渠道。")
                                    .font(NuwaFont.captionMedium(fontScale))
                                Button(settings.locale == .enUS ? "Retry" : "重新获取") {
                                    Task { await RankChordAccountService.exchangeManagedRankAIKey(settings: settings, force: true) }
                                }
                                Button(settings.locale == .enUS ? "Sign out" : "退出登录") {
                                    RankChordAccountService.logout(settings: settings)
                                    step = .home
                                }
                            }
                            if step == .home {
                                savedChannelButtons
                                Button {
                                    errorText = nil
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                        step = .rankchordAccount
                                    }
                                } label: {
                                    Text(L10n.t("onboardingLoginRankChordAccount", locale: settings.locale))
                                        .font(NuwaFont.sized(16, weight: .semibold, scale: fontScale))
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: max(50, 34 + 16 * fontScale))
                                        .background(Color.nuwaBrand, in: Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))

                                Button {
                                    deepSeekAuthGeneration = settings.providerGeneration
                                    showDeepSeekAuth = true
                                } label: {
                                    Text("DeepSeek API 账号登录")
                                        .font(NuwaFont.bodyMedium(fontScale))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: max(50, 34 + 16 * fontScale))
                                        .nuwaGlass(in: Capsule(), interactive: true)
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))

                                Button {
                                    // Stage drafts locally without writing UserDefaults until verified
                                    protocolDraft = .anthropic
                                    baseUrlDraft = "https://api.deepseek.com"
                                    modelDraft = "deepseek-flash"
                                    providerKey = ProviderKeyDraft(saved: settings)
                                    errorText = nil
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                        step = .deepseekKey
                                    }
                                } label: {
                                    Text("使用 DeepSeek API Key")
                                        .font(NuwaFont.bodyMedium(fontScale))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: max(50, 34 + 16 * fontScale))
                                        .nuwaGlass(in: Capsule(), interactive: true)
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))

                                Button {
                                    protocolDraft = settings.apiProtocol
                                    baseUrlDraft = settings.apiBaseUrl
                                    modelDraft = settings.apiModel
                                    providerKey = ProviderKeyDraft(saved: settings)
                                    errorText = nil
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                        step = .thirdParty
                                    }
                                } label: {
                                    Text("配置第三方兼容 API")
                                        .font(NuwaFont.bodyMedium(fontScale))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: max(50, 34 + 16 * fontScale))
                                        .nuwaGlass(in: Capsule(), interactive: true)
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
                            } else if step == .rankchordAccount {
                                RankChordAuthFormView(
                                    settings: settings,
                                    activate: true,
                                    onToast: { chatStore.showToast($0) }
                                )
                            } else {
                                VStack(alignment: .leading, spacing: 12) {
                                    if step == .thirdParty {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text("接口协议")
                                                .font(NuwaFont.pill(fontScale))
                                                .foregroundStyle(Color.nuwaLabelSecondary)
                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 6) {
                                                    ForEach(ApiProtocol.allCases) { p in
                                                        let selected = protocolDraft == p
                                                        Button {
                                                            protocolDraft = p
                                                            let base = baseUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                                            let model = modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                                            if p == .gemini {
                                                                if base.isEmpty || base.contains("api.deepseek.com") || base.contains("api.openai.com") || base.contains("api.anthropic.com") {
                                                                    baseUrlDraft = AIClient.defaultGeminiBaseUrl
                                                                }
                                                                if model.isEmpty || model.lowercased().hasPrefix("deepseek-") || model.lowercased().hasPrefix("gpt-") || model.lowercased().hasPrefix("claude-") {
                                                                    modelDraft = AIClient.defaultGeminiModel
                                                                }
                                                            } else if base.contains("generativelanguage.googleapis.com") {
                                                                baseUrlDraft = "https://api.deepseek.com"
                                                                if model.lowercased().hasPrefix("gemini-") {
                                                                    modelDraft = p == .anthropic ? "deepseek-flash" : "deepseek-chat"
                                                                }
                                                            }
                                                        } label: {
                                                            Text(p.displayName)
                                                                .font(NuwaFont.badge(fontScale))
                                                                .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                                                                .padding(.horizontal, 10)
                                                                .padding(.vertical, 6)
                                                                .nuwaPillSurface(selected: selected)
                                                        }
                                                        .buttonStyle(NuwaTactileButtonStyle())
                                                    }
                                                }
                                            }
                                        }

                                        inputField(
                                            label: "API 地址 (Base URL)",
                                            placeholder: protocolDraft == .gemini ? AIClient.defaultGeminiBaseUrl : "https://api.deepseek.com",
                                            text: $baseUrlDraft,
                                            secure: false
                                        )

                                        inputField(
                                            label: "模型名称",
                                            placeholder: protocolDraft == .gemini ? AIClient.defaultGeminiModel : "deepseek-chat",
                                            text: $modelDraft,
                                            secure: false
                                        )
                                    }

                                    inputField(
                                        label: "API Key",
                                        placeholder: "请输入 API Key",
                                        text: keyField,
                                        secure: true
                                    )

                                    if let errorText {
                                        Text(errorText)
                                            .font(NuwaFont.caption(fontScale))
                                            .foregroundStyle(.red)
                                    }

                                    Button {
                                        keyVerification?.cancel()
                                        keyVerification = Task { await verifyAndContinue() }
                                    } label: {
                                        HStack(spacing: 8) {
                                            if verifying {
                                                ProgressView().tint(.white).controlSize(.small)
                                            }
                                            Text(verifying ? "正在验证..." : "验证并继续")
                                                .font(NuwaFont.sized(16, weight: .semibold, scale: fontScale))
                                        }
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: max(50, 34 + 16 * fontScale))
                                        .background(
                                            (verifying || keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                                ? Color.nuwaBrand.opacity(0.4)
                                                : Color.nuwaBrand,
                                            in: Capsule()
                                        )
                                        .contentShape(Capsule())
                                    }
                                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
                                    .disabled(verifying || keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                    if step == .deepseekKey {
                                        Button {
                                            openURL(platformKeysURL)
                                        } label: {
                                            Text("前往开放平台获取 API Key")
                                                .font(NuwaFont.captionMedium(fontScale))
                                                .foregroundStyle(Color.nuwaBrandText)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 4)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(NuwaTactileButtonStyle())
                                    }
                                }
                            }

                            HStack(spacing: 6) {
                                Text("凭据与历史对话仅保存在本地设备")
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                Text("·")
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                Button {
                                    openURL(privacyPolicyURL)
                                } label: {
                                    Text(L10n.t("privacyPolicy", locale: settings.locale))
                                        .foregroundStyle(Color.nuwaBrandText)
                                }
                                .buttonStyle(NuwaTactileButtonStyle())
                            }
                            .font(NuwaFont.badge(fontScale))
                            .padding(.top, 6)
                        }
                        .frame(maxWidth: 420)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 22)
                    }
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
            }
        }
        .onDisappear { keyVerification?.cancel() }
        .nuwaOnChange(of: step) { _ in keyVerification?.cancel() }
        .sheet(isPresented: $showDeepSeekAuth) {
            DeepSeekAuthSheet { token, accountLabel, error in
                showDeepSeekAuth = false
                if let token, !token.isEmpty {
                    guard settings.providerGeneration == deepSeekAuthGeneration else { return }
                    if settings.signInDeepSeekAccount(token: token, label: accountLabel, expected: deepSeekAuthGeneration) {
                        chatStore.showToast("已登录 DeepSeek API 账号")
                    } else {
                        chatStore.showToast("无法保存登录凭据，请重试")
                    }
                } else if let error, !error.isEmpty {
                    errorText = error
                }
            }
            .ignoresSafeArea()
        }
        .alert(
            L10n.t("legacyFreeUpgradeTitle", locale: settings.locale),
            isPresented: Binding(
                get: { settings.legacyRankAIFreeNotice },
                set: { if !$0 { settings.dismissLegacyRankAIFreeNotice() } }
            )
        ) {
            Button(L10n.t("legacyFreeUpgradeLater", locale: settings.locale), role: .cancel) {
                settings.dismissLegacyRankAIFreeNotice()
            }
            Button(L10n.t("legacyFreeUpgradeLogin", locale: settings.locale)) {
                settings.dismissLegacyRankAIFreeNotice()
                errorText = nil
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    step = .rankchordAccount
                }
            }
        } message: {
            Text(L10n.t("legacyFreeUpgradeDesc", locale: settings.locale))
        }
        .sheet(item: Binding(
            get: { showDeepSeekAuth ? nil : chatStore.pendingIncomingFile },
            set: { if $0 == nil { chatStore.dismissPendingIncomingFile() } }
        )) { request in
            IncomingFileActionSheet(
                request: request,
                locale: settings.locale,
                onChat: {
                    chatStore.attachIncomingFileToChat(request, settings: settings)
                },
                onImport: {
                    chatStore.importPendingIncomingFile(request)
                },
                onCancel: {
                    chatStore.dismissPendingIncomingFile()
                }
            )
            .environment(\.nuwaFontScale, fontScale)
        }
        .overlay(alignment: .top) {
            if let toast = chatStore.toastMessage {
                Text(toast)
                    .font(NuwaFont.pill(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .nuwaGlass(in: Capsule())
                    .padding(.top, 12)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    /// 渲染本地 Keychain 中仍保留有效凭据的已保存渠道快捷切换按钮列表。
    @ViewBuilder
    private var savedChannelButtons: some View {
        ForEach(settings.savedChannels, id: \.rawValue) { mode in
            Button {
                errorText = nil
                _ = settings.selectSavedChannel(mode)
            } label: {
                Text(settings.savedChannelLabel(mode))
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaBrandText)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: max(44, 30 + 14 * fontScale))
                    .nuwaGlass(in: Capsule(), interactive: true)
                    .contentShape(Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
            .accessibilityIdentifier("nuwa.onboarding.saved.\(mode.rawValue)")
        }
    }

    /// 构建统一胶囊毛玻璃风格的明文或密文表单输入项。
    @ViewBuilder
    private func inputField(label: String, placeholder: String, text: Binding<String>, secure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(NuwaFont.control(fontScale))
            .padding(.horizontal, 16)
            .frame(minHeight: max(46, 30 + 16 * fontScale))
            .nuwaGlass(in: Capsule(), interactive: false)
        }
    }

    /// 在线验证当前草稿 API Key 并在代际与表单快照均未变更时写入 `SettingsStore` 完成认证。
    private func verifyAndContinue() async {
        guard !Task.isCancelled else { return }
        let trimmed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorText = "请输入 API Key"
            return
        }
        verifying = true
        errorText = nil
        defer { verifying = false }
        do {
            let selectedAPI = protocolDraft
            let base = ProviderRouting.baseURL(baseUrlDraft, api: selectedAPI)
            let model = modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = settings.providerGeneration
            try await AIClient.verifyApiKey(apiKey: trimmed, apiProtocol: selectedAPI, baseUrl: base)
            guard !Task.isCancelled, settings.providerGeneration == expected,
                  protocolDraft == selectedAPI, trimmed == keyDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                  ProviderRouting.baseURL(baseUrlDraft, api: selectedAPI) == base,
                  model == modelDraft.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            try settings.installAPIKey(trimmed, api: selectedAPI, baseURL: base, model: model)
            settings.completeAuthentication()
        } catch {
            errorText = "校验失败：\(error.localizedDescription)"
        }
    }
}

/// 官方 DeepSeek 历史对话增量迁移提示模态框，提供网页端一键迁移、上传导出 ZIP 包与稍后处理三种入口。
struct MigrationPromptModalView: View {
    @ObservedObject var settings: SettingsStore
    let onStartOneClickMigration: () -> Void
    let onStartZipImport: () -> Void

    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        ZStack {
            Color.black.opacity(0.36)
                .ignoresSafeArea()
                .onTapGesture {
                    settings.dismissMigrationPrompt()
                }

            VStack(spacing: 16) {
                HStack {
                    Text("是否从官方 DeepSeek 迁移历史对话？")
                        .font(NuwaFont.navTitle(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .multilineTextAlignment(.leading)
                    Spacer()
                    Button {
                        settings.dismissMigrationPrompt()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .frame(width: 30, height: 30)
                            .background(Color.nuwaControlFill, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                }

                HStack(spacing: 14) {
                    Image("DeepSeekLogo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
                        )
                        .shadow(color: Color.black.opacity(0.06), radius: 8, x: 0, y: 3)

                    Image(systemName: "arrow.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.nuwaLabelTertiary)

                    Image("NuwaLogo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .shadow(color: Color.black.opacity(0.08), radius: 10, x: 0, y: 4)
                }

                Text("将官方网页或 App 的历史会话增量合并到本机永久保存，不受 72 小时限制；也可稍后在设置中随时操作。")
                    .font(NuwaFont.sublabel(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)

                VStack(spacing: 10) {
                    Button {
                        settings.dismissMigrationPrompt()
                        onStartOneClickMigration()
                    } label: {
                        Text("一键迁移")
                            .font(NuwaFont.sized(15, weight: .semibold, scale: fontScale))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: max(46, 30 + 16 * fontScale))
                            .background(Color.nuwaBrand, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))

                    Button {
                        settings.dismissMigrationPrompt()
                        onStartZipImport()
                    } label: {
                        Text("上传 ZIP 导出包")
                            .font(NuwaFont.controlMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: max(46, 30 + 16 * fontScale))
                            .nuwaPillSurface()
                            .contentShape(Capsule())
                    }
                    .buttonStyle(NuwaTactileButtonStyle())

                    Button {
                        settings.dismissMigrationPrompt()
                    } label: {
                        Text("以后再说")
                            .font(NuwaFont.controlMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: max(44, 28 + 16 * fontScale))
                            .nuwaPillSurface()
                            .contentShape(Capsule())
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                }
                .padding(.top, 4)
            }
            .padding(22)
            .nuwaGlassCard(cornerRadius: 26, interactive: false)
            .frame(maxWidth: 400)
            .padding(.horizontal, 24)
        }
    }
}
