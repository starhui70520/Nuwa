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

    private enum MethodMenu: String, Identifiable {
        case saved, new
        var id: String { rawValue }
    }
    @State private var methodMenu: MethodMenu?
    @State private var pendingDeepSeek = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var en: Bool { settings.locale == .enUS }

    var body: some View {
        ZStack {
            Color.nuwaBgBase.ignoresSafeArea()
            GeometryReader { geo in
                let split = geo.size.width >= 540 && geo.size.width > geo.size.height && fontScale < 1.35
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        navigation
                        if split {
                            HStack(spacing: 30) {
                                brand(compact: true).frame(maxWidth: .infinity)
                                actions.frame(maxWidth: min(420, geo.size.width * 0.53))
                            }
                            .padding(.horizontal, 30).padding(.vertical, 16)
                            .frame(maxWidth: 940, minHeight: max(0, geo.size.height - 64))
                        } else {
                            Spacer(minLength: 20)
                            brand(compact: step != .home || geo.size.height < 580)
                            Spacer(minLength: step == .home ? 40 : 22)
                            actions.frame(maxWidth: 420).padding(.horizontal, 24).padding(.bottom, 22)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
            }
        }
        .sheet(item: $methodMenu, onDismiss: {
            if pendingDeepSeek {
                pendingDeepSeek = false
                deepSeekAuthGeneration = settings.providerGeneration
                showDeepSeekAuth = true
            }
        }) { menu in methodPicker(menu) }
        .onDisappear { keyVerification?.cancel() }
        .nuwaOnChange(of: step) { _ in keyVerification?.cancel() }
        .sheet(isPresented: $showDeepSeekAuth) {
            DeepSeekAuthSheet { token, accountLabel, email, error in
                showDeepSeekAuth = false
                if let token, !token.isEmpty {
                    guard settings.providerGeneration == deepSeekAuthGeneration else { return }
                    if settings.signInDeepSeekAccount(token: token, label: accountLabel, email: email, expected: deepSeekAuthGeneration) {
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

    private var navigation: some View {
        HStack {
            if step != .home {
                Button {
                    keyVerification?.cancel()
                    providerKey = nil
                    errorText = nil
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { step = .home }
                } label: {
                    Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                        .nuwaGlass(in: Circle(), interactive: true)
                }
                .accessibilityLabel(en ? "Back" : "返回")
            }
            Spacer()
            Button { openURL(docsURL) } label: {
                Text(en ? "Help" : "帮助").font(NuwaFont.controlMedium(fontScale))
                    .padding(.horizontal, 15).frame(minHeight: 40)
                    .nuwaGlass(in: Capsule(), interactive: true)
            }
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.95))
        .foregroundStyle(Color.nuwaLabelSecondary)
        .padding(.horizontal, 18).padding(.top, 10)
    }

    private func brand(compact: Bool) -> some View {
        let side: CGFloat = compact ? 70 : 100
        return VStack(spacing: compact ? 13 : 21) {
            Image("NuwaLogo").resizable().scaledToFill().frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: side * 0.24, style: .continuous))
                .shadow(color: Color.nuwaBrand.opacity(0.13), radius: 18, y: 8)
                .nuwaBrandDestination()
                .accessibilityHidden(true)
            NuwaLumen(width: compact ? 80 : 110)
        }
    }

    private var actions: some View {
        VStack(spacing: 14) {
            if step == .home {
                if settings.isUsingRankAIFree && !settings.hasPersonalRankAIKey {
                    Text(en ? "Personal authorization is unavailable." : "尚未取得个人密钥，可重试或选择其他渠道。")
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack(spacing: 20) {
                        Button(en ? "Retry" : "重新获取") {
                            Task { await RankChordAccountService.exchangeManagedRankAIKey(settings: settings, force: true) }
                        }
                        Button(en ? "Sign out" : "退出登录") { RankChordAccountService.logout(settings: settings) }
                    }
                }
                homeActions
                if let errorText { Text(errorText).font(.footnote).foregroundStyle(.red) }
            } else if step == .rankchordAccount {
                RankChordAuthFormView(settings: settings, activate: true, onToast: { chatStore.showToast($0) })
            } else {
                Text(step == .thirdParty ? (en ? "Custom API" : "自定义 API") : "DeepSeek API Key")
                    .font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                apiForm
            }
            Button { openURL(privacyPolicyURL) } label: {
                Text(step == .rankchordAccount
                     ? (en ? "Nuwa Privacy Policy" : "Nuwa 隐私政策")
                     : L10n.t("privacyPolicy", locale: settings.locale))
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: step)
    }

    private var homeActions: some View {
        let saved = settings.savedChannels
        let title: String = {
            if saved.isEmpty { return en ? "Sign in with RankChord" : "使用 RankChord 登录" }
            if saved.count == 1 {
                let name = settings.quotaLabel(saved[0])
                return en ? "Continue with \(name)" : "继续使用 \(name)"
            }
            return en ? "Continue with a saved account" : "使用已保存的登录方式"
        }()
        return VStack(spacing: 13) {
            Button {
                if saved.isEmpty { choose(.rankchordAccount) }
                else if saved.count == 1 { _ = settings.selectSavedChannel(saved[0]) }
                else { methodMenu = .saved }
            } label: {
                HStack(spacing: 8) {
                    if saved.isEmpty { Image("RankChordMark").resizable().frame(width: 21, height: 21) }
                    Text(title).font(NuwaFont.sized(16, weight: .semibold, scale: fontScale)).multilineTextAlignment(.center)
                    if saved.isEmpty { RankChordRecommendation(english: en, onBlue: true) }
                }
                .foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(Color.nuwaBrand, in: Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
            .accessibilityIdentifier(saved.count == 1 ? "nuwa.onboarding.saved.\(saved[0].rawValue)" : "nuwa.onboarding.primary")
            Button { methodMenu = .new } label: {
                Text(saved.isEmpty ? (en ? "Other sign-in options" : "其他登录方式") : (en ? "Add a login method" : "添加登录方式"))
                    .font(NuwaFont.bodyMedium(fontScale)).foregroundStyle(Color.nuwaLabelPrimary)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .nuwaGlass(in: Capsule(), interactive: true).contentShape(Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
            .accessibilityIdentifier("nuwa.onboarding.more")
        }
    }

    private func choose(_ target: OnboardingStep) {
        errorText = nil
        providerKey = nil
        if target == .thirdParty {
            protocolDraft = settings.apiProtocol
            baseUrlDraft = settings.apiBaseUrl
            modelDraft = settings.apiModel
        } else if target == .deepseekKey {
            protocolDraft = .anthropic
            baseUrlDraft = AIClient.deepSeekOrigin
            modelDraft = "deepseek-flash"
        }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { step = target }
    }

    private func methodPicker(_ menu: MethodMenu) -> some View {
        NavigationView {
            List {
                if menu == .saved {
                    ForEach(settings.savedChannels, id: \.rawValue) { mode in
                        Button {
                            methodMenu = nil
                            _ = settings.selectSavedChannel(mode)
                        } label: {
                            HStack {
                                NuwaProviderMark(mode: mode, size: 32,
                                                 officialAPI: ProviderRouting.isDeepSeek(settings.apiBaseUrl))
                                Text(settings.savedChannelLabel(mode))
                            }
                        }
                        .accessibilityIdentifier("nuwa.onboarding.saved.\(mode.rawValue)")
                    }
                } else {
                    Button { methodMenu = nil; choose(.rankchordAccount) } label: {
                        HStack {
                            NuwaProviderMark(mode: .rankaiFree, size: 32)
                            Text("RankChord")
                            RankChordRecommendation(english: en)
                        }
                    }
                    Button { pendingDeepSeek = true; methodMenu = nil } label: {
                        HStack {
                            NuwaProviderMark(mode: .deepseekAccount, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("DeepSeek Harness")
                                Text(en ? "Sign in with your DeepSeek account" : "使用 DeepSeek 账号登录")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button { methodMenu = nil; choose(.deepseekKey) } label: {
                        HStack {
                            NuwaProviderMark(mode: .apiKey, size: 32, officialAPI: true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("DeepSeek API")
                                Text(en ? "Paste your API key" : "粘贴 API Key")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button { methodMenu = nil; choose(.thirdParty) } label: {
                        HStack {
                            NuwaProviderMark(mode: .apiKey, size: 32)
                            Text(en ? "Custom API" : "自定义 API")
                        }
                    }
                    .accessibilityIdentifier("nuwa.onboarding.customApi")
                }
            }
            .foregroundStyle(Color.nuwaLabelPrimary)
            .environment(\.defaultMinListRowHeight, 54)
            .navigationTitle(menu == .saved ? (en ? "Saved sign-ins" : "已保存的登录方式") : (en ? "Sign-in options" : "选择登录方式"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(en ? "Cancel" : "取消") { methodMenu = nil } } }
        }
        .navigationViewStyle(.stack)
    }

    private var apiForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            if step == .thirdParty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(en ? "Protocol" : "接口协议")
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
                                    Text(p.displayName(locale: settings.locale, compact: true))
                                        .font(NuwaFont.badge(fontScale))
                                        .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .nuwaPillSurface(selected: selected)
                                }
                                .buttonStyle(NuwaTactileButtonStyle())
                                .accessibilityLabel(Text(p.displayName(locale: settings.locale)))
                            }
                        }
                    }
                }

                inputField(
                    label: en ? "Base URL" : "API 地址 (Base URL)",
                    placeholder: protocolDraft == .gemini ? AIClient.defaultGeminiBaseUrl : "https://api.deepseek.com",
                    text: $baseUrlDraft,
                    secure: false
                )

                inputField(
                    label: en ? "Model" : "模型名称",
                    placeholder: protocolDraft == .gemini ? AIClient.defaultGeminiModel : "deepseek-chat",
                    text: $modelDraft,
                    secure: false
                )
            }

            inputField(
                label: "API Key",
                placeholder: en ? "Paste your API key" : "请输入 API Key",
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
                    Text(verifying ? (en ? "Verifying…" : "正在验证…") : (en ? "Verify and continue" : "验证并继续"))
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
                    Text(en ? "Get a DeepSeek API key" : "前往开放平台获取 API Key")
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
