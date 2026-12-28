import SwiftUI

struct NuwaAccountIdentity: Equatable {
    let title: String
    let subtitle: String
    let avatar: AuthMode
    let avatarURL: String?

    @MainActor init(_ settings: SettingsStore, mode: AuthMode? = nil) {
        let en = settings.locale == .enUS
        let selected = mode ?? settings.authMode
        let showDeepSeek = !settings.dshToken.isEmpty && (selected == .deepseekAccount ||
            (mode == nil && !settings.isRankChordSignedIn))
        if showDeepSeek {
            let name = settings.dshAccountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = settings.dshAccountEmail.isEmpty && name.contains("@") ? name : settings.dshAccountEmail
            title = name.isEmpty || name.caseInsensitiveCompare(email) == .orderedSame ? "DeepSeek" : name
            subtitle = email.isEmpty ? (en ? "DeepSeek account" : "DeepSeek 账号") : email
            avatar = .deepseekAccount
            avatarURL = nil
        } else if let user = settings.rcUser, settings.isRankChordSignedIn, mode == nil || mode == .rankaiFree {
            let nickname = user.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            let handle = user.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = user.primaryEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            let contact = email.isEmpty && handle.contains("@") ? handle : email
            let name = nickname.isEmpty ? handle : nickname
            let display = name.isEmpty || name.caseInsensitiveCompare(contact) == .orderedSame ? "RankChord" : name
            title = display
            subtitle = !contact.isEmpty ? contact : (!handle.isEmpty && handle != display ? "@" + handle : "RankChord")
            avatar = .rankaiFree
            avatarURL = user.avatarUrl
        } else {
            title = mode == nil ? (en ? "Account & API" : "账号与 API") : settings.quotaLabel(selected)
            if selected == .apiKey, !settings.apiKey.isEmpty {
                subtitle = URLComponents(string: settings.apiBaseUrl)?.host ?? settings.apiModel
            } else { subtitle = en ? "Not signed in" : "未登录" }
            avatar = selected
            avatarURL = nil
        }
    }
}

struct NuwaAccountHeader: View {
    @ObservedObject var settings: SettingsStore
    let open: () -> Void

    var body: some View {
        let identity = NuwaAccountIdentity(settings)
        Button(action: open) {
            HStack(spacing: 14) {
                if identity.avatar == .apiKey, !settings.apiKey.isEmpty, ProviderRouting.isDeepSeek(settings.apiBaseUrl) {
                    NuwaProviderMark(mode: .apiKey, size: 50, officialAPI: true)
                } else if identity.avatar == .apiKey || identity.avatar == .unselected {
                    NuwaWelcomeProfile(size: 51)
                } else {
                    RankChordAvatarImage(urlString: identity.avatarURL, size: 50,
                                         useDeepSeekDefault: identity.avatar == .deepseekAccount)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(identity.title).font(.headline).lineLimit(1).foregroundStyle(Color.nuwaLabelPrimary)
                    Text(identity.subtitle).font(.subheadline).foregroundStyle(Color.nuwaLabelSecondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(16).contentShape(Rectangle())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.99, showHighlightFill: true))
        .accessibilityIdentifier("nuwa.settings.row.account")
    }
}

struct NuwaBalanceCarousel: View {
    @ObservedObject var settings: SettingsStore
    var open: (AuthMode) -> Void
    @State private var selection = AuthMode.unselected
    @State private var loaded: [AuthMode: AccountBalance] = [:]
    @State private var loading = false
    private var en: Bool { settings.locale == .enUS }

    var body: some View {
        let channels = settings.configuredChannels
        if !channels.isEmpty {
            VStack(spacing: 1) {
                TabView(selection: $selection) {
                    ForEach(channels, id: \.rawValue) { mode in card(mode).tag(mode) }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: max(79, 72 * settings.effectiveFontScale))
                .accessibilityIdentifier("nuwa.settings.balanceCards")
                if channels.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(channels, id: \.rawValue) { mode in
                            Capsule().fill(mode == selection ? Color.nuwaBrand : Color.secondary.opacity(0.24))
                                .frame(width: mode == selection ? 15 : 6, height: 6)
                        }
                    }
                    .padding(.bottom, 11).accessibilityHidden(true)
                }
            }
            .onAppear { selection = channels.contains(settings.authMode) ? settings.authMode : channels[0] }
            .task(id: selection) {
                guard channels.contains(selection) else { return }
                let mode = selection
                loading = true
                let result = await settings.balanceForCard(mode)
                guard !Task.isCancelled, mode == selection else { return }
                loaded[mode] = result
                loading = false
            }
        }
    }

    private func card(_ mode: AuthMode) -> some View {
        let balance = settings.authMode == mode ? settings.accountBalance : loaded[mode]
        let free = mode == .rankaiFree && settings.hasPersonalRankAIKey && !settings.shouldShowRankAIGiftUi
        let label = free ? L10n.t("apiBalanceFree", locale: settings.locale) : balance?.formatted
        return Button { open(mode) } label: {
            HStack(spacing: 12) {
                NuwaProviderMark(mode: mode, size: 39, officialAPI: ProviderRouting.isDeepSeek(settings.apiBaseUrl))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(settings.quotaLabel(mode)).lineLimit(1)
                        if settings.authMode == mode {
                            Text(en ? "Active" : "当前").font(.caption2.weight(.medium))
                                .foregroundStyle(Color.nuwaBrandText)
                        }
                    }
                    .font(.subheadline).foregroundStyle(Color.nuwaLabelSecondary)
                    if let label { Text(label).font(.headline).lineLimit(1).minimumScaleFactor(0.78) }
                    else if loading { ProgressView().controlSize(.small) }
                    else { Text(en ? "View details" : "查看详情").font(.body.weight(.medium)) }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).frame(maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("nuwa.settings.balance.\(mode.rawValue)")
    }
}

struct NuwaQuotaSettings: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var store: ChatStore
    let card: Color
    let openRank: () -> Void
    let editRank: () -> Void
    let openDeepSeek: () -> Void
    let editAPI: () -> Void
    @State private var removal: AuthMode?
    private var en: Bool { settings.locale == .enUS }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 11) {
                Toggle(isOn: Binding(get: { settings.autoUseOtherQuotas }, set: { enabled in
                    settings.setAutoUseOtherQuotas(enabled)
                    Task { await settings.refreshBalance(force: true) }
                })) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(en ? "Auto-switch quotas" : "允许自动使用其他配额").font(.body.weight(.medium))
                        Text(settings.quotaOrderLabel).font(.caption).foregroundStyle(Color.nuwaLabelSecondary)
                    }
                }
                .tint(Color.nuwaBrand).accessibilityIdentifier("nuwa.settings.autoQuotas")
                Text(en ? "Only when the current request was rejected or could not be sent. Switching can send this chat and attachments to a different saved provider and use its paid quota."
                        : "仅在明确未发出或请求被拒绝时切换。会话内容和附件可能发给其他已保存的渠道，并使用其付费额度。")
                    .font(.footnote).foregroundStyle(Color.nuwaLabelSecondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).background(card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            ForEach([AuthMode.rankaiFree, .deepseekAccount, .apiKey], id: \.rawValue) { mode in
                accountCard(mode)
            }
            Text(en ? "Selecting a channel manually turns off automatic switching. Other saved methods stay signed in."
                    : "手动选择渠道后将关闭自动切换，其他已登录账号和 API 配置会保留。")
                .font(.footnote).foregroundStyle(Color.nuwaLabelSecondary).padding(.horizontal, 8)
        }
        .padding(.top, 8)
        .disabled(store.isGenerating || store.draftStore.preparingSend)
        .alert(en ? "Remove this sign-in?" : "移除当前登录方式？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { mode in
            Button(en ? "Remove" : "移除", role: .destructive) {
                switch mode {
                case .rankaiFree: RankChordAccountService.logout(settings: settings)
                case .deepseekAccount: settings.signOutDeepSeekAccount()
                case .apiKey: settings.removeAPIKey()
                case .unselected: break
                }
                removal = nil
            }
            Button(en ? "Cancel" : "取消", role: .cancel) { removal = nil }
        } message: { mode in
            Text(en ? "Only \(settings.quotaLabel(mode)) will be removed. Your local chats will remain."
                    : "仅移除 \(settings.quotaLabel(mode))，本地对话和其他登录方式将保留。")
        }
    }

    private func accountCard(_ mode: AuthMode) -> some View {
        let saved = settings.configuredChannels.contains(mode)
        let selected = settings.authMode == mode
        let identity = NuwaAccountIdentity(settings, mode: mode)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Group {
                    if mode == .rankaiFree && saved {
                        RankChordAvatarImage(urlString: identity.avatarURL, size: 42)
                    } else {
                        NuwaProviderMark(mode: mode, size: 42,
                                         officialAPI: saved && ProviderRouting.isDeepSeek(settings.apiBaseUrl))
                    }
                }
                .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(settings.quotaLabel(mode)).font(.body.weight(.semibold)).lineLimit(1)
                        if mode == .rankaiFree { RankChordRecommendation(english: en) }
                    }
                    if saved {
                        Text(mode == .apiKey ? identity.subtitle : identity.title).font(.subheadline).lineLimit(1)
                        if mode != .apiKey, identity.title != identity.subtitle {
                            Text(identity.subtitle).font(.footnote).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(methodHint(mode)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if selected && saved {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.nuwaBrand)
                        .accessibilityLabel(en ? "Current channel" : "当前渠道")
                }
            }
            HStack(spacing: 14) {
                if saved {
                    if !selected || settings.autoUseOtherQuotas {
                        Button(en ? "Use only" : "仅使用此渠道") { select(mode) }
                            .accessibilityIdentifier("nuwa.settings.select.\(mode.rawValue)")
                    }
                    if mode == .rankaiFree {
                        Button(en ? "Profile" : "个人资料", action: editRank)
                    } else if mode == .apiKey {
                        Button(en ? "Edit" : "编辑", action: editAPI)
                    }
                    Spacer(minLength: 0)
                    Button(mode == .apiKey ? (en ? "Remove" : "移除") : (en ? "Sign out" : "退出"), role: .destructive) { removal = mode }
                } else {
                    Button(mode == .apiKey ? (en ? "Configure API" : "配置 API") : (en ? "Sign in" : "登录")) {
                        if mode == .rankaiFree { openRank() }
                        else if mode == .deepseekAccount { openDeepSeek() }
                        else { editAPI() }
                    }
                    .accessibilityIdentifier("nuwa.settings.connect.\(mode.rawValue)")
                }
            }
            .font(.subheadline.weight(.medium)).frame(minHeight: 32)
        }
        .padding(16).background(card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(selected && saved ? Color.nuwaBrand.opacity(0.30) : Color.clear, lineWidth: 1))
    }

    private func methodHint(_ mode: AuthMode) -> String {
        switch mode {
        case .rankaiFree: return en ? "Email code or password" : "邮箱验证码或密码登录"
        case .deepseekAccount: return en ? "Sign in with your DeepSeek account" : "使用 DeepSeek 账号登录"
        case .apiKey: return "OpenAI · Anthropic · Gemini"
        case .unselected: return ""
        }
    }

    private func select(_ mode: AuthMode) {
        let generation = settings.rankChordGeneration
        Task {
            if mode == .rankaiFree && !settings.hasPersonalRankAIKey {
                _ = await RankChordAccountService.exchangeManagedRankAIKey(settings: settings, force: true)
            }
            guard generation == settings.rankChordGeneration else { return }
            if mode == .rankaiFree && !settings.hasPersonalRankAIKey {
                store.showToast(en ? "Personal authorization unavailable" : "暂未取得个人密钥，请重试")
                return
            }
            _ = settings.selectSavedChannel(mode)
        }
    }
}
