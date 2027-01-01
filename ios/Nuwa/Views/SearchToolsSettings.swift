import SwiftUI

struct SearchToolsSettings: View {
    @ObservedObject var settings: SettingsStore
    let initialProvider: WebSearchProvider?
    let card: Color
    let field: Color
    @State private var provider: WebSearchProvider = .native
    @State private var endpoint = ""
    @State private var savedEndpoint = ""
    @State private var key = ""
    @State private var savedKey = false
    @State private var hasProfile = false
    @State private var confirmDelete = false
    @State private var notice = ""
    @State private var failed = false
    private var en: Bool { settings.locale == .enUS }
    private var canReuseKey: Bool { savedKey && endpoint == savedEndpoint }
    private var cleanKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(en ? "Search provider" : "搜索来源").font(.footnote).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(WebSearchProvider.allCases) { option in
                    if option != .native { Divider().padding(.leading, 16) }
                    Button { load(option) } label: {
                        HStack(spacing: 8) {
                            Text(option.label(english: en)).foregroundStyle(Color.nuwaLabelPrimary)
                            Spacer()
                            if option == provider {
                                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Color.nuwaBrandText)
                            }
                        }
                        .padding(.horizontal, 16).frame(minHeight: 48).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(option == provider ? .isSelected : [])
                    .accessibilityIdentifier("nuwa.search.provider.\(option.rawValue)")
                }
            }
            .background(card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if provider == .native {
                Text(en ? "Uses the current model channel’s built-in search, when available."
                    : "使用当前模型渠道自带的搜索能力。是否发起检索取决于渠道和模型。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                credentials
                Text(en ? "When Search is on, only the text you send this turn goes to this service. Attachments, chat history, role cards and memories are excluded. Separate fees may apply."
                    : "开启智能搜索后，只向该服务发送本轮输入的文字，不附带文件、历史、角色卡或记忆。搜索服务可能单独计费。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !notice.isEmpty {
                Text(notice).font(.footnote).foregroundStyle(failed ? Color.red : Color.nuwaBrandText)
            }
            Button(action: save) {
                Text(en ? "Save and use" : "保存并使用")
                    .font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(.white)
                    .background(Color.nuwaBrand, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(NuwaTactileButtonStyle())
            .accessibilityIdentifier("nuwa.search.save")
            if hasProfile && provider != .native {
                Button(en ? "Remove saved configuration" : "清除此服务的配置", role: .destructive) { confirmDelete = true }
                    .font(.subheadline).frame(maxWidth: .infinity, minHeight: 40)
            }
        }
        .padding(.top, 14)
        .onAppear { load(initialProvider ?? settings.searchProvider) }
        .alert(en ? "Remove saved configuration?" : "清除此服务的配置？", isPresented: $confirmDelete) {
            Button(en ? "Remove" : "清除", role: .destructive) {
                do {
                    try settings.removeSearchProfile(provider)
                    load(settings.searchProvider)
                    notice = en ? "Configuration removed." : "已清除配置。"
                } catch { showError(error) }
            }
            Button(en ? "Cancel" : "取消", role: .cancel) {}
        }
    }

    private var credentials: some View {
        VStack(alignment: .leading, spacing: 10) {
            if provider == .custom {
                Text(en ? "HTTPS endpoint" : "HTTPS 搜索地址").font(.subheadline.weight(.medium))
                TextField("https://example.com/search", text: Binding(get: { endpoint }, set: { value in
                    if endpoint != value { key = "" }
                    endpoint = value
                    notice = ""
                }))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .padding(12).background(field, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("nuwa.search.endpoint")
                Text(en ? "POST JSON with query and max_results. Return results with title, url and snippet. Changing the address clears the key."
                    : "POST 提交 query 和 max_results，读取 results 中的 title、url、snippet。更换地址需重新填写密钥。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(provider == .custom ? (en ? "API key (optional)" : "API Key（可选）") : "API Key")
                .font(.subheadline.weight(.medium))
            SecureField(canReuseKey ? (en ? "Saved · enter to replace" : "已保存，输入可替换") : "API Key", text: $key)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .padding(12).background(field, in: RoundedRectangle(cornerRadius: 10))
                .onChange(of: key) { _ in if !key.isEmpty { notice = "" } }
                .accessibilityIdentifier("nuwa.search.key")
            Text(en ? "Use this service’s own key. It stays in the device Keychain and is excluded from chat backups."
                : "请使用该服务自己的密钥。仅存于本机钥匙串，不随聊天记录备份。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .background(card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func load(_ selected: WebSearchProvider) {
        let saved = settings.savedSearchProfile(selected)
        provider = selected
        hasProfile = saved != nil
        savedKey = saved?.key.isEmpty == false
        savedEndpoint = saved?.endpoint ?? ""
        endpoint = savedEndpoint
        key = ""
        notice = ""
        failed = false
    }

    private func save() {
        do {
            if provider == .native {
                settings.selectSearchProvider(.native)
            } else {
                var secret = cleanKey
                if secret.isEmpty && canReuseKey {
                    guard let saved = settings.savedSearchProfile(provider), saved.endpoint == endpoint else {
                        throw WebSearchError.configuration
                    }
                    secret = saved.key
                }
                try settings.saveSearchProfile(WebSearchProfile(provider: provider, endpoint: endpoint, key: secret))
            }
            load(provider)
            notice = en ? "Saved. Tap Search in the chat to enable it." : "已保存，回到会话轻点「智能搜索」即可开启。"
        } catch { showError(error) }
    }

    private func showError(_ error: Error) {
        failed = true
        notice = (error as? WebSearchError)?.message(english: en)
            ?? (en ? "Could not update Keychain. Unlock the device and retry." : "无法更新钥匙串，请解锁设备后重试。")
    }
}
