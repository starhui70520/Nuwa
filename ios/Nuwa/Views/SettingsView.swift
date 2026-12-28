import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 模块职责：实现全功能设置中心（`SettingsView`）及其七大子页面（根设置页、多渠道账号与自定义 API 管理、RankAI 额度中心、数据迁移/备份/iCloud 自动同步/上下文压缩治理、省市位置设置、在线更新日志、问题反馈与日志上报）。
/// 调用链与依赖：由 `SessionDrawerView` 或顶栏入口以模态 Sheet 弹出；协调 `SettingsStore`、`ChatStore`、`RankAIBalanceView`、`RankChordLoginSheetView`、`RankChordProfileSheetView`、`DeepSeekAuthSheet`、`DeepSeekMigrationSheet`、`ExportActionSheetView`、`ExportPresenter`、`AppUpdateService` 与 `FeedbackReportView`。
/// 核心约束：
/// 1. 凭据安全与代际一致性：自定义 API 草稿通过 `ProviderKeyDraft` 与 `SettingsStore.providerGeneration` 绑定，仅在 `verifyAndSaveApiKey()` 在线验证通过且期间未发生渠道代际变化或表单篡改时才落盘切换，查看或编辑草稿绝不破坏当前生效登录态。
/// 2. 导出面板时序与线程安全：所有从子 Sheet 触发的系统文件保存/分享面板必须走 `ExportPresenter.presentAfterSheetDismissal` 顺序弹出；静态 `ISO8601DateFormatter` / `DateFormatter` 实例统一受 `lotFormatterLock`（`NSLock`）保护。

/// 自定义浮动下拉菜单的单个候选项模型。
private struct SettingsDropdownOption: Identifiable {
    let id: String
    let label: String
    let isSelected: Bool
    let onSelect: () -> Void
}

/// 当前处于展开态的设置页浮动下拉菜单锚点与候选项快照。
private struct ActiveSettingsDropdown {
    let id = UUID()
    let anchorFrame: CGRect
    let options: [SettingsDropdownOption]
}

/// 弱引用持有底层 `UIView` 以在 UIKit 坐标空间中精确换算触发器锚点矩形的容器盒。
private final class CoordinateAnchorBox {
    weak var view: UIView?
}

/// 透明零交互的 `UIViewRepresentable` 探针，用于捕获 SwiftUI 视图在根容器中的真实屏幕坐标。
private struct CoordinateAnchorProbe: UIViewRepresentable {
    let box: CoordinateAnchorBox

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        box.view = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        box.view = uiView
    }
}

/// 带锚点坐标自动换算能力的下拉选择器触发按钮组件。
private struct SettingsSelectTrigger<Label: View>: View {
    let rootAnchorBox: CoordinateAnchorBox
    let onOpen: (CGRect) -> Void
    @ViewBuilder let label: () -> Label

    @State private var anchorBox = CoordinateAnchorBox()

    var body: some View {
        Button {
            let rect: CGRect
            if let src = anchorBox.view, let root = rootAnchorBox.view {
                rect = src.convert(src.bounds, to: root)
            } else {
                rect = CGRect(x: 16, y: 120, width: 220, height: 48)
            }
            onOpen(rect)
        } label: {
            label()
                .background(CoordinateAnchorProbe(box: anchorBox))
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.985, showHighlightFill: true, highlightCornerRadius: 12))
    }
}

/// 设置中心内部导航子页面路由枚举。
enum SettingsSubpage {
    case root
    case account
    case balance
    case data
    case location
    case changelog
    case feedback
}

/// 远程版本发布历史与更新说明条目模型。
private struct ReleaseHistoryEntry: Identifiable {
    let id: String
    let version: String
    let changelog: String
    let createdAt: String
}

/// 应用全局设置中心主视图（复刻 `SettingsDialog.tsx` 的完整信息架构与原生玻璃交互）。
struct SettingsView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var chatStore: ChatStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    @State private var page: SettingsSubpage

    init(settings: SettingsStore, chatStore: ChatStore, initialPage: SettingsSubpage = .root) {
        self.settings = settings
        self.chatStore = chatStore
        _page = State(initialValue: initialPage)
    }
    @State private var showApiKey = false
    @State private var apiProtocolDraft: ApiProtocol = .anthropic
    @State private var apiBaseUrlDraft = ""
    @State private var apiModelDraft = ""
    @State private var providerKey: ProviderKeyDraft?
    @State private var keyVerification: Task<Void, Never>?
    private var apiKeyDraft: String {
        providerKey?.text(api: apiProtocolDraft, baseURL: apiBaseUrlDraft, generation: settings.providerGeneration) ?? ""
    }
    private var apiKeyField: Binding<String> {
        Binding(get: { apiKeyDraft }, set: {
            providerKey = ProviderKeyDraft($0, api: apiProtocolDraft, baseURL: apiBaseUrlDraft,
                                           generation: settings.providerGeneration)
        })
    }
    @State private var verifyingKey = false
    @State private var keyVerifyError: String?

    @State private var showDeepSeekAuth = false
    @State private var deepSeekAuthGeneration = UUID()
    @State private var showRankChordAuth = false
    @State private var showRankChordProfile = false
    @State private var migrationOptions: MigrationLaunchOptions?
    @State private var showMigrationChooser = false
    @State private var showShareLinkAlert = false
    @State private var shareLinkDraft = ""
    @State private var importingShareLink = false
    @State private var shareImportStage = ""

    @State private var showExportSheet = false
    @State private var checkingCloudBackup = false
    @State private var exportBusyMode: ExportDestination?
    @State private var showStudioExportSheet = false
    @State private var studioExportBusyMode: ExportDestination?
    @State private var isImporting = false
    @State private var showDeleteAllConfirm = false
    @State private var showClearCompactionsConfirm = false
    @State private var showEnableAutoCompactConfirm = false
    @State private var showSignOutConfirm = false
    @State private var showMaxOutputTokensSheet = false

    @State private var isCheckingUpdate = false
    @State private var updateResult: AppUpdateResult?
    @State private var updateAlertPresented = false
    @State private var updateErrorText: String?

    @State private var changelogItems: [ReleaseHistoryEntry] = []
    @State private var changelogLoading = false
    @State private var changelogFailed = false
    @State private var activeDropdown: ActiveSettingsDropdown?
    @State private var rootAnchorBox = CoordinateAnchorBox()

    private let docsURL = URL(string: "https://api-docs.deepseek.com/zh-cn/")!
    private let topUpURL = URL(string: "https://platform.deepseek.com/top_up")!
    private let privacyPolicyURL = URL(string: "https://rankchord.com/nuwa/privacy")!

    private var fontScale: CGFloat {
        settings.effectiveFontScale
    }

    private var isDarkAppearance: Bool {
        switch settings.themePreference {
        case .dark: return true
        case .light: return false
        case .system: return colorScheme == .dark
        }
    }

    private var sheetBg: Color {
        isDarkAppearance
            ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255)
            : Color(red: 245 / 255, green: 246 / 255, blue: 248 / 255)
    }

    private var cardBg: Color {
        isDarkAppearance
            ? Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255)
            : Color.white
    }

    private var pageTitle: String {
        let loc = settings.locale
        switch page {
        case .root: return L10n.t("settings", locale: loc)
        case .account: return L10n.t("accountManage", locale: loc)
        case .balance: return L10n.t("balanceManage", locale: loc)
        case .data: return L10n.t("dataManage", locale: loc)
        case .location: return L10n.t("location", locale: loc)
        case .changelog: return L10n.t("releaseNotes", locale: loc)
        case .feedback: return L10n.t("feedbackReport", locale: loc)
        }
    }

    var body: some View {
        ZStack {
            sheetBg.ignoresSafeArea()

            GeometryReader { rootGeo in
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        // Header matching SettingsDialog.tsx
                        HStack {
                            if page == .root {
                                Color.clear.frame(width: 36, height: 36)
                            } else {
                                Button {
                                    activeDropdown = nil
                                    withAnimation(.easeInOut(duration: 0.2)) { page = .root }
                                } label: {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .frame(width: 36, height: 36)
                                        .nuwaGlass(in: Circle(), interactive: true)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                                .accessibilityIdentifier("nuwa.settings.backButton")
                            }

                            Text(pageTitle)
                                .font(NuwaFont.navTitle(fontScale))
                                .foregroundStyle(Color.nuwaLabelPrimary)
                                .frame(maxWidth: .infinity)

                            Button {
                                dismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                                    .frame(width: 36, height: 36)
                                    .nuwaGlass(in: Circle(), interactive: true)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                            .accessibilityIdentifier("nuwa.settings.closeButton")
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 16)
                        .padding(.bottom, 10)

                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                switch page {
                                case .root: rootPage
                                case .account: accountPage
                                case .balance: RankAIBalanceView(settings: settings, accountGeneration: settings.rankChordGeneration,
                                                                cardBg: cardBg, onToast: { chatStore.showToast($0) })
                                    .id(settings.rankChordGeneration)
                                case .data: dataPage
                                case .location: locationPage
                                case .changelog: changelogPage
                                case .feedback: FeedbackReportView(settings: settings, cardBg: cardBg, fieldBg: sheetBg)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                            .padding(.bottom, 32)
                        }
                        .clipped()
                        .nuwaNoScrollEdgeEffect()
                    }
                    .frame(width: rootGeo.size.width, height: rootGeo.size.height)
                    .accessibilityHidden(showMigrationChooser || activeDropdown != nil)

                    if let dropdown = activeDropdown {
                        settingsDropdownOverlay(dropdown, containerSize: rootGeo.size)
                            .zIndex(40)
                    }

                    if showMigrationChooser {
                        migrationChooser
                            .frame(width: rootGeo.size.width, height: rootGeo.size.height)
                            .zIndex(50)
                    }
                }
                .frame(width: rootGeo.size.width, height: rootGeo.size.height, alignment: .topLeading)
                .background(CoordinateAnchorProbe(box: rootAnchorBox))
            }
        }
        .environment(\.nuwaFontScale, fontScale)
        .environment(\.nuwaVisualTier, settings.effectiveVisualTier)
        .background(
            NuwaWindowStyleApplier(preference: settings.themePreference)
                .frame(width: 0, height: 0)
        )
        .onDisappear { keyVerification?.cancel() }
        .nuwaOnChange(of: page) { _ in
            keyVerification?.cancel()
            activeDropdown = nil
        }
        .task {
            syncAccountDrafts()
            await settings.refreshBalance()
        }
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
                    chatStore.showToast(error)
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showRankChordAuth) {
            RankChordLoginSheetView(settings: settings, onToast: { chatStore.showToast($0) })
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, settings.effectiveVisualTier)
        }
        .sheet(isPresented: $showRankChordProfile) {
            RankChordProfileSheetView(settings: settings, onToast: { chatStore.showToast($0) })
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, settings.effectiveVisualTier)
        }
        .sheet(isPresented: $showMaxOutputTokensSheet) {
            MaxOutputTokensSheetView(
                initialValue: settings.maxOutputTokens,
                locale: settings.locale
            ) { updated in
                settings.maxOutputTokens = updated
            }
            .environment(\.nuwaFontScale, fontScale)
        }
        .sheet(item: $migrationOptions) { opts in
            DeepSeekMigrationSheet(clearSession: opts.clearSession, forceReExport: opts.forceReExport) { filePath, _ in
                migrationOptions = nil
                if let filePath {
                    settings.hasUsedOneClickMigration = true
                    chatStore.importFromFilePath(filePath)
                    dismiss()
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showExportSheet) {
            ExportActionSheetView(
                title: L10n.t("exportHistory", locale: settings.locale),
                subtitle: settings.locale == .enUS
                    ? "Standard ZIP (\(chatStore.sessions.count) chats). Only complete backups include original documents and summaries."
                    : "共 \(chatStore.sessions.count) 条对话。仅完整备份包含文档原件和摘要。",
                locale: settings.locale,
                busyMode: exportBusyMode,
                onSelect: { destination in exportHistory(destination, includePrivateData: false) },
                onCancel: { if exportBusyMode == nil { showExportSheet = false } },
                onSavePrivateBackup: { exportHistory(.save, includePrivateData: true) },
                supportsMarkdown: true,
                markdownSubtitle: settings.locale == .enUS
                    ? "Readable Markdown document (\(chatStore.sessions.count) chats)"
                    : "将 \(chatStore.sessions.count) 条对话导出为易阅读的 Markdown (.md) 文档",
                onSelectMarkdown: { destination in exportHistory(destination, includePrivateData: false, asMarkdown: true) },
                markdownIncludeThinking: $settings.markdownExportIncludeThinking,
                markdownIncludeTimestamps: $settings.markdownExportIncludeTimestamps
            )
            .environment(\.nuwaFontScale, fontScale)
        }
        .sheet(isPresented: $showStudioExportSheet) {
            let charCount = chatStore.studioStore.characters.count
            let projCount = chatStore.studioStore.creationGroups.count
            ExportActionSheetView(
                title: settings.locale == .enUS ? "Export Characters & Projects" : "导出全部角色与项目备份",
                subtitle: settings.locale == .enUS
                    ? "Nuwa Studio JSON backup (\(charCount) characters, \(projCount) projects)"
                    : "包含全部角色卡、双轨记忆、创作项目与世界书（\(charCount) 角色 · \(projCount) 项目）",
                locale: settings.locale,
                busyMode: studioExportBusyMode,
                onSelect: { destination in
                    guard studioExportBusyMode == nil else { return }
                    studioExportBusyMode = destination
                    Task {
                        do {
                            let fileURL = try chatStore.studioStore.exportFullStudioBackupURL()
                            studioExportBusyMode = nil
                            showStudioExportSheet = false
                            ExportPresenter.presentAfterSheetDismissal(fileURL: fileURL, destination: destination) { completed in
                                if completed {
                                    chatStore.showToast(
                                        settings.locale == .enUS ? "Exported Studio backup JSON" : "已导出全部角色与项目备份"
                                    )
                                }
                            }
                        } catch {
                            studioExportBusyMode = nil
                            showStudioExportSheet = false
                            chatStore.showToast("导出失败：\(error.localizedDescription)")
                        }
                    }
                },
                onCancel: {
                    if studioExportBusyMode == nil {
                        showStudioExportSheet = false
                    }
                }
            )
            .environment(\.nuwaFontScale, fontScale)
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.zip, .json, .png, NuwaShareTypes.sessionUTType, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    do {
                        let outcome = try await chatStore.importFromFileWithOutcome(url)
                        chatStore.showToast(ChatStore.importSummaryToast(for: outcome, singleShare: false))
                    } catch {
                        chatStore.showToast("导入失败：\(error.localizedDescription)")
                    }
                }
            case .failure(let error):
                chatStore.showToast("选择文件失败：\(error.localizedDescription)")
            }
        }
        .nuwaTextPrompt(
            "通过 DeepSeek 链接导入", isPresented: $showShareLinkAlert, text: $shareLinkDraft,
            placeholder: "粘贴 DeepSeek 分享链接或官方数据导出 ZIP 链接",
            message: "支持直接粘贴 DeepSeek 分享链接（含完整分享文案）或官方数据导出 ZIP 下载链接。",
            cancel: "取消", confirm: "导入", onCancel: { shareLinkDraft = "" }
        ) { raw in
            shareLinkDraft = ""
            Task { await runShareLinkImport(raw) }
        }
        .alert("删除后，所有对话都将被清空且无法找回", isPresented: $showDeleteAllConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                chatStore.deleteAllSessions()
            }
        } message: {
            Text("对话附件、草稿、角色绑定及本次对话的角色调用记录也将删除。角色卡、长期记忆及 API Key 会保留。")
        }
        .alert(
            settings.locale == .zhCN ? "停用全部压缩记忆并还原原文？" : "Disable All Memories & Restore Original Context?",
            isPresented: $showClearCompactionsConfirm
        ) {
            Button(L10n.t("cancel", locale: settings.locale), role: .cancel) {}
            Button(settings.locale == .zhCN ? "一键还原" : "Restore All") {
                let isZh = settings.locale == .zhCN
                let store = chatStore
                store.clearAllHistoryCompactions(settings: settings) { count in
                    if count > 0 {
                        store.showToast(
                            isZh
                                ? "已还原 \(count) 个对话的完整原文"
                                : "Restored original context for \(count) chats"
                        )
                    } else {
                        store.showToast(isZh ? "当前没有需要还原的压缩记忆" : "No compacted memories to restore")
                    }
                }
            }
        } message: {
            Text(
                settings.locale == .zhCN
                    ? "将把所有对话中的上下文压缩记忆标记为停用并关闭全部自动压缩（不会删除任何聊天记录或旧记忆，随时可重新启用）。"
                    : "This marks all compacted memory blocks as inactive and turns off auto compaction across all chats. No messages or memories will be deleted."
            )
        }
        .alert(
            L10n.t("autoCompactCautionTitle", locale: settings.locale),
            isPresented: $showEnableAutoCompactConfirm
        ) {
            Button(L10n.t("cancel", locale: settings.locale), role: .cancel) {}
            Button(L10n.t("autoCompactCautionConfirmBtn", locale: settings.locale)) {
                if !settings.isUsingRankAIFree { settings.allowExternalCompaction = true }
                settings.autoCompactEnabled = true
                chatStore.showToast(
                    settings.locale == .zhCN
                        ? "已允许按需开启自动上下文压缩"
                        : "Per-chat auto compaction enabled"
                )
            }
        } message: {
            Text(L10n.t("autoCompactCautionDesc", locale: settings.locale))
        }
        .alert("退出登录", isPresented: $showSignOutConfirm) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) {
                settings.signOutAll()
                dismiss()
            }
        } message: {
            Text("将清除本地保存的 RankChord 账号、DeepSeek 账号与 API Key 凭据，历史对话仍保留在设备上。")
        }
        .alert("版本检查", isPresented: $updateAlertPresented) {
            if let url = updateResult?.storeUrl, updateResult?.hasUpdate == true {
                Button("前往 App Store") { openURL(url) }
            }
            Button("好的", role: .cancel) {}
        } message: {
            if let updateErrorText {
                Text(updateErrorText)
            } else if let res = updateResult {
                if res.hasUpdate {
                    Text("发现新版本 v\(res.latestVersion)（当前 v\(res.currentVersion)）。\n\(res.releaseNotes)")
                } else {
                    Text("当前 v\(res.currentVersion) (\(res.buildNumber)) 已是最新版本。\n\(res.releaseNotes)")
                }
            }
        }
        .nuwaPresentationDragIndicatorVisible()
    }

    // MARK: - Root Settings Page (1:1 SettingsDialog.tsx)

    @ViewBuilder
    private var rootPage: some View {
        let loc = settings.locale
        groupTitle(L10n.t("groupAccount", locale: loc))
        groupCard {
            navRow(
                icon: "person",
                label: L10n.t("accountManage", locale: loc),
                value: settings.profileDisplayName
            ) {
                syncAccountDrafts()
                withAnimation(.easeInOut(duration: 0.2)) { page = .account }
            }
            .accessibilityIdentifier("nuwa.settings.row.account")
            if settings.isRankAIChannelActive || settings.isDeepSeekChannelActive || settings.visibleBalanceText != nil {
                rowDivider
                navRow(
                    icon: "creditcard",
                    label: L10n.t("apiBalance", locale: loc),
                    value: (settings.isUsingRankAIFree && !settings.shouldShowRankAIGiftUi)
                        ? L10n.t("apiBalanceFree", locale: loc)
                        : (settings.visibleBalanceText ?? L10n.t("topUp", locale: loc)),
                    valueAccent: (settings.isUsingRankAIFree && !settings.shouldShowRankAIGiftUi) || settings.visibleBalanceText != nil,
                    valueDanger: (!settings.isUsingRankAIFree || settings.shouldShowRankAIGiftUi) && settings.isBalanceLow
                ) {
                    if settings.isRankAIChannelActive {
                        withAnimation(.easeInOut(duration: 0.2)) { page = .balance }
                    } else if settings.isDeepSeekChannelActive {
                        openURL(topUpURL)
                    } else {
                        syncAccountDrafts()
                        withAnimation(.easeInOut(duration: 0.2)) { page = .account }
                    }
                }
            }
            rowDivider
            navRow(
                icon: "externaldrive",
                label: L10n.t("dataManage", locale: loc),
                value: "\(chatStore.sessions.count) 条对话"
            ) {
                withAnimation(.easeInOut(duration: 0.2)) { page = .data }
            }
            .accessibilityIdentifier("nuwa.settings.row.data")
        }

        groupTitle(L10n.t("groupApp", locale: loc))
        groupCard {
            selectRow(
                icon: "globe",
                label: L10n.t("language", locale: loc),
                value: settings.locale.displayName,
                options: AppLocale.allCases.map { item in
                    SettingsDropdownOption(
                        id: item.rawValue,
                        label: item.displayName,
                        isSelected: settings.locale == item
                    ) {
                        settings.locale = item
                    }
                }
            )
            rowDivider
            selectRow(
                icon: "sun.max",
                label: L10n.t("appearance", locale: loc),
                value: settings.themePreference.displayName,
                options: ThemePreference.allCases.map { item in
                    SettingsDropdownOption(
                        id: item.rawValue,
                        label: item.displayName,
                        isSelected: settings.themePreference == item
                    ) {
                        settings.themePreference = item
                        NuwaApp.applyWindowUserInterfaceStyle(item)
                    }
                }
            )
            .accessibilityIdentifier("nuwa.settings.row.appearance")
            rowDivider
            visualEffectSwitchRow(locale: loc)
            rowDivider
            selectRow(
                icon: "textformat.size",
                label: L10n.t("fontSize", locale: loc),
                value: settings.followSystemFontSize
                    ? L10n.t("fontSizeFollowSystem", locale: loc)
                    : fontSizeLabel(settings.chatFontSize, locale: loc),
                options: [
                    SettingsDropdownOption(
                        id: "system",
                        label: L10n.t("fontSizeFollowSystem", locale: loc),
                        isSelected: settings.followSystemFontSize
                    ) {
                        settings.followSystemFontSize = true
                    }
                ] + SettingsStore.fontSizeOptions.map { size in
                    SettingsDropdownOption(
                        id: String(Int(size)),
                        label: fontSizeLabel(size, locale: loc),
                        isSelected: !settings.followSystemFontSize && settings.chatFontSize == size
                    ) {
                        settings.followSystemFontSize = false
                        settings.chatFontSize = size
                    }
                }
            )
            .accessibilityIdentifier("nuwa.settings.row.fontSize")
            rowDivider
            navRow(
                icon: "sparkles",
                label: L10n.t("location", locale: loc),
                value: LocationCatalog.displayName(for: settings.location, locale: loc)
            ) {
                withAnimation(.easeInOut(duration: 0.2)) { page = .location }
            }
            .accessibilityIdentifier("nuwa.settings.row.location")
            rowDivider
            pickerRow(
                icon: "clock",
                label: loc == .enUS ? "Include date & context" : "附带日期与环境上下文"
            ) {
                Toggle(
                    loc == .enUS ? "Include date & context" : "附带日期与环境上下文",
                    isOn: $settings.includeTimeContext
                )
                .labelsHidden()
                .accessibilityIdentifier("nuwa.settings.toggle.includeTimeContext")
            }
            rowDivider
            navRow(
                icon: "text.alignleft",
                label: loc == .enUS ? "Max output tokens" : "最大输出 Token",
                value: settings.maxOutputTokens.map(String.init) ?? (loc == .enUS ? "Default" : "跟随默认")
            ) {
                showMaxOutputTokensSheet = true
            }
            .accessibilityIdentifier("nuwa.settings.row.maxOutputTokens")
            rowDivider
            pickerRow(
                icon: "sparkles",
                label: loc == .enUS ? "Always expand thinking" : "思考过程全程展开"
            ) {
                Toggle(
                    loc == .enUS ? "Always expand thinking" : "思考过程全程展开",
                    isOn: $settings.alwaysExpandThinking
                )
                .labelsHidden()
                .accessibilityIdentifier("nuwa.settings.toggle.alwaysExpandThinking")
            }
            rowDivider
            pickerRow(
                icon: "text.badge.star",
                label: loc == .enUS ? "Auto-generate chat title" : "自动生成对话标题"
            ) {
                Toggle(
                    loc == .enUS ? "Auto-generate chat title" : "自动生成对话标题",
                    isOn: Binding(
                        get: { settings.effectiveAutoGenerateTitle },
                        set: { settings.autoGenerateTitle = $0 }
                    )
                )
                .labelsHidden()
                .accessibilityIdentifier("nuwa.settings.toggle.autoGenerateTitle")
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                let title = loc == .enUS ? "Haptic feedback" : "触感反馈"
                rowDivider
                pickerRow(icon: "waveform.path", label: title) {
                    Toggle(title, isOn: $settings.hapticFeedbackEnabled)
                        .labelsHidden()
                        .accessibilityIdentifier("hapticFeedback")
                }
            }
            rowDivider
            pickerRow(
                icon: "plus.bubble",
                label: loc == .enUS ? "Pull up for new chat" : "上滑创建新会话"
            ) {
                Toggle(
                    loc == .enUS ? "Pull up for new chat" : "上滑创建新会话",
                    isOn: $settings.pullUpNewChatEnabled
                )
                .labelsHidden()
                .accessibilityIdentifier("nuwa.settings.toggle.pullUpNewChat")
            }
        }

        groupTitle(L10n.t("groupVoice", locale: loc))
        groupCard {
            selectRow(
                icon: "speaker.wave.2",
                label: L10n.t("ttsVoice", locale: loc),
                value: settings.ttsVoice.displayName,
                options: TtsVoiceOption.allCases.map { v in
                    SettingsDropdownOption(
                        id: v.rawValue,
                        label: v.displayName,
                        isSelected: settings.ttsVoice == v
                    ) {
                        settings.ttsVoice = v
                    }
                }
            )
            rowDivider
            selectRow(
                icon: "waveform",
                label: L10n.t("speechEngine", locale: loc),
                value: settings.speechEngine.displayName,
                options: SpeechEngineOption.allCases.map { eng in
                    SettingsDropdownOption(
                        id: eng.rawValue,
                        label: eng.displayName,
                        isSelected: settings.speechEngine == eng
                    ) {
                        settings.speechEngine = eng
                    }
                }
            )
        }
        Text("自动模式仅在使用 DeepSeek 官方 API Key 时启用云端语音。账号登录时使用 iOS 原生语音。")
            .font(NuwaFont.badge(fontScale))
            .foregroundStyle(Color.nuwaLabelTertiary)
            .padding(.horizontal, 12)
            .padding(.top, 6)

        groupTitle(L10n.t("groupAbout", locale: loc))
        groupCard {
            HStack(spacing: 12) {
                Image(systemName: "info.circle")
                    .font(NuwaFont.sized(16, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .frame(width: 22)
                Text(L10n.t("version", locale: loc))
                    .font(NuwaFont.rowTitle(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer()
                Text("v\(AppUpdateService.currentVersion) (\(AppUpdateService.buildNumber))")
                    .font(NuwaFont.control(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: max(52, 36 + 16 * fontScale))
            rowDivider
            navRow(
                icon: "arrow.down.circle",
                label: isCheckingUpdate ? L10n.t("checkingUpdate", locale: loc) : L10n.t("checkUpdate", locale: loc),
                value: nil
            ) {
                if !isCheckingUpdate {
                    Task { await checkUpdates() }
                }
            }
            rowDivider
            navRow(
                icon: "doc.text",
                label: L10n.t("releaseNotes", locale: loc),
                value: nil
            ) {
                withAnimation(.easeInOut(duration: 0.2)) { page = .changelog }
                Task { await loadChangelog() }
            }
            rowDivider
            navRow(
                icon: "exclamationmark.bubble",
                label: L10n.t("feedbackReport", locale: loc),
                value: nil
            ) {
                withAnimation(.easeInOut(duration: 0.2)) { page = .feedback }
            }
            .accessibilityIdentifier("nuwa.settings.row.feedback")
            rowDivider
            navRow(
                icon: "book",
                label: L10n.t("docs", locale: loc),
                value: nil
            ) {
                openURL(docsURL)
            }
            rowDivider
            navRow(
                icon: "hand.raised",
                label: L10n.t("privacyPolicy", locale: loc),
                value: nil
            ) {
                openURL(privacyPolicyURL)
            }
        }

        groupCard {
            Button {
                showSignOutConfirm = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(NuwaFont.sized(16, scale: fontScale))
                        .foregroundStyle(.red)
                        .frame(width: 22)
                    Text(L10n.t("signOut", locale: loc))
                        .font(NuwaFont.rowTitleMedium(fontScale))
                        .foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(minHeight: max(52, 36 + 16 * fontScale))
                .contentShape(Rectangle())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.99, showHighlightFill: true))
        }
        .padding(.top, 16)

        VStack(spacing: 4) {
            Button {
                if let url = URL(string: "https://beian.miit.gov.cn/") {
                    openURL(url)
                }
            } label: {
                Text("粤ICP备2026010599号-2A")
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))

            Text(loc == .enUS
                 ? "AI-generated content. Please verify carefully and use lawfully."
                 : "内容由 AI 生成，请仔细甄别，并合法使用")
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaLabelTertiary.opacity(0.85))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
        .padding(.bottom, 6)
    }

    // MARK: - Subpage: 账号管理

    @ViewBuilder
    private var accountPage: some View {
        let loc = settings.locale
        groupCard {
            VStack(alignment: .leading, spacing: 0) {
                rankChordAccountSection(locale: loc)

                rowDivider

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if !settings.dshToken.isEmpty {
                                    Image("DeepSeekLogo")
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 22, height: 22)
                                        .clipShape(Circle())
                                        .overlay(Circle().strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75))
                                }
                                Text("DeepSeek API 账号")
                                    .font(NuwaFont.controlMedium(fontScale))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                            }
                            if !settings.dshToken.isEmpty {
                                Text(settings.isUsingDeepSeekAccount
                                     ? "当前生效：\(settings.dshAccountLabel.isEmpty ? "DeepSeek API 账号" : settings.dshAccountLabel)"
                                     : (settings.isUsingRankAIFree
                                        ? "已登录（当前使用 RankChord 账号）"
                                        : "已登录（当前使用自定义 API Key）"))
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            } else {
                                Text("通过 DeepSeek 开放平台授权登录，免手动复制 API Key")
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                        }
                        Spacer()
                        if settings.dshToken.isEmpty {
                            Button {
                                deepSeekAuthGeneration = settings.providerGeneration
                                showDeepSeekAuth = true
                            } label: {
                                Text("账号登录")
                                    .font(NuwaFont.sized(13, weight: .semibold, scale: fontScale))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Color.nuwaBrand, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                        } else {
                            HStack(spacing: 8) {
                                if !settings.isUsingDeepSeekAccount {
                                    Button("切换使用") {
                                        _ = settings.selectSavedChannel(.deepseekAccount)
                                    }
                                    .font(NuwaFont.captionMedium(fontScale))
                                    .foregroundStyle(Color.nuwaBrandText)
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .nuwaPillSurface(selected: true)
                                    .buttonStyle(NuwaTactileButtonStyle())
                                }
                                Button("退出") {
                                    settings.signOutDeepSeekAccount()
                                }
                                .font(NuwaFont.captionMedium(fontScale))
                                .foregroundStyle(.red)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .nuwaPillSurface(destructive: true)
                                .buttonStyle(NuwaTactileButtonStyle())
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .padding(16)
            }
        }
        .padding(.top, 8)

        HStack {
            Text("自定义 API 配置")
                .font(NuwaFont.sectionHeader(fontScale))
                .foregroundStyle(Color.nuwaLabelTertiary)
            Spacer()
            SettingsSelectTrigger(rootAnchorBox: rootAnchorBox) { frame in
                openDropdown(
                    anchorFrame: frame,
                    options: ProviderPreset.presets.map { preset in
                        SettingsDropdownOption(
                            id: preset.id,
                            label: preset.name,
                            isSelected: apiBaseUrlDraft == preset.baseUrl && apiProtocolDraft == preset.apiProtocol
                        ) {
                            apiProtocolDraft = preset.apiProtocol
                            apiBaseUrlDraft = preset.baseUrl
                            apiModelDraft = preset.defaultModel
                            keyVerifyError = nil
                        }
                    }
                )
            } label: {
                HStack(spacing: 4) {
                    Text("填充模板")
                        .font(NuwaFont.captionMedium(fontScale))
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(Color.nuwaBrandText)
                .padding(.vertical, 4)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 6)

        groupCard {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSelectTrigger(rootAnchorBox: rootAnchorBox) { frame in
                    openDropdown(
                        anchorFrame: frame,
                        options: ApiProtocol.allCases.map { proto in
                            SettingsDropdownOption(
                                id: proto.rawValue,
                                label: proto.displayName,
                                isSelected: apiProtocolDraft == proto
                            ) {
                                apiProtocolDraft = proto
                                let base = apiBaseUrlDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                let model = apiModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                if proto == .gemini {
                                    if base.isEmpty || base.contains("api.deepseek.com") || base.contains("api.openai.com") || base.contains("api.anthropic.com") {
                                        apiBaseUrlDraft = AIClient.defaultGeminiBaseUrl
                                    }
                                    if model.isEmpty || model.lowercased().hasPrefix("deepseek-") || model.lowercased().hasPrefix("gpt-") || model.lowercased().hasPrefix("claude-") {
                                        apiModelDraft = AIClient.defaultGeminiModel
                                    }
                                } else if proto == .anthropic &&
                                    (base.isEmpty || base.contains("api.deepseek.com") || base.contains("generativelanguage.googleapis.com")) &&
                                    (model.isEmpty || model == "deepseek-chat" || model.lowercased().hasPrefix("gemini-")) {
                                    if base.contains("generativelanguage.googleapis.com") {
                                        apiBaseUrlDraft = "https://api.deepseek.com"
                                    }
                                    apiModelDraft = "deepseek-flash"
                                } else if proto == .openai && base.contains("generativelanguage.googleapis.com") {
                                    apiBaseUrlDraft = "https://api.deepseek.com"
                                    if model.lowercased().hasPrefix("gemini-") {
                                        apiModelDraft = "deepseek-chat"
                                    }
                                }
                            }
                        }
                    )
                } label: {
                    HStack {
                        Text("接口协议")
                            .font(NuwaFont.sublabel(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        Spacer()
                        HStack(spacing: 5) {
                            Text(apiProtocolDraft.displayName)
                                .font(NuwaFont.control(fontScale))
                                .foregroundStyle(Color.nuwaLabelSecondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.nuwaLabelTertiary)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }

                labeledInput("API 地址 (Base URL)", placeholder: apiProtocolDraft == .gemini ? AIClient.defaultGeminiBaseUrl : "https://api.deepseek.com", text: $apiBaseUrlDraft)
                labeledInput("模型名称", placeholder: apiProtocolDraft == .gemini ? AIClient.defaultGeminiModel : "deepseek-flash / gpt-4o / gemini-flash-latest", text: $apiModelDraft)

                VStack(alignment: .leading, spacing: 6) {
                    Text("API Key")
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                    HStack {
                        Group {
                            if showApiKey {
                                TextField("sk-...", text: apiKeyField)
                            } else {
                                SecureField("sk-...", text: apiKeyField)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(NuwaFont.sublabel(fontScale))

                        Button {
                            showApiKey.toggle()
                        } label: {
                            Image(systemName: showApiKey ? "eye.slash" : "eye")
                                .foregroundStyle(Color.nuwaLabelTertiary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.9))
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .frame(minHeight: max(42, 28 + 14 * fontScale))
                    .background(sheetBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if let keyVerifyError {
                    Text(keyVerifyError)
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(.red)
                }

                Button {
                    keyVerification?.cancel()
                    keyVerification = Task { await verifyAndSaveApiKey() }
                } label: {
                    HStack(spacing: 8) {
                        if verifyingKey {
                            ProgressView().tint(.white).controlSize(.small)
                        }
                        Text(verifyingKey ? "正在验证..." : "验证并保存 API Key")
                            .font(NuwaFont.sized(14, weight: .semibold, scale: fontScale))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: max(42, 28 + 14 * fontScale))
                    .background(
                        (verifyingKey || apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            ? Color.nuwaBrand.opacity(0.4)
                            : Color.nuwaBrand,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.98))
                .disabled(verifyingKey || apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if !settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && settings.authMode != .apiKey {
                    Button {
                        if settings.selectSavedChannel(.apiKey) {
                            syncAccountDrafts()
                            chatStore.showToast("已切换为自定义 API Key")
                        }
                    } label: {
                        Text("切换为已保存的 API Key")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaBrandText)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: max(38, 26 + 12 * fontScale))
                            .nuwaPillSurface(selected: true)
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                }
            }
            .padding(16)
        }
        Text("仅在点击「验证并保存 API Key」并通过校验后才会切换为自定义 API，查看或编辑草稿不会影响当前登录状态。")
            .font(NuwaFont.badge(fontScale))
            .foregroundStyle(Color.nuwaLabelTertiary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
        Text(
            settings.locale == .zhCN
                ? "聊天记录仅保存在当前设备本地，换机或跨设备请前往「数据管理」导出并导入备份包。"
                : "Chat history is stored locally on this device. To move chats to another device, use Export / Import in Data Management."
        )
        .font(NuwaFont.badge(fontScale))
        .foregroundStyle(Color.nuwaLabelTertiary)
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    /// 渲染账号管理页顶部的 RankChord 账号状态卡（支持登录、启用个人托管密钥、编辑资料、赠金即将到期提醒及登出）。
    @ViewBuilder
    private func rankChordAccountSection(locale loc: AppLocale) -> some View {
        let signedIn = settings.isRankChordSignedIn
        let isActive = settings.isUsingRankAIFree
        let showGiftUi = settings.shouldShowRankAIGiftUi
        let displayName = settings.rcUser?.displayName ?? L10n.t("rcAccountLabel", locale: loc)
        let soonestLot = (showGiftUi && isActive)
            ? settings.accountBalance?.grantedLots?.first(where: { $0.expiresAt != nil && (Double($0.remainingBalance) ?? 0) > 0 })
            : nil

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if signedIn {
                        RankChordAvatarImage(urlString: settings.rcUser?.avatarUrl, size: 22)
                    }
                    Text(signedIn ? displayName : L10n.t("rcAccountLabel", locale: loc))
                        .font(NuwaFont.controlMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .lineLimit(1)
                    if !showGiftUi {
                        Text(L10n.t("rankaiFreeLimitedBadge", locale: loc))
                            .font(NuwaFont.sized(11, weight: .semibold, scale: fontScale))
                            .foregroundStyle(isDarkAppearance
                                ? Color(red: 251 / 255, green: 191 / 255, blue: 36 / 255)
                                : Color(red: 217 / 255, green: 119 / 255, blue: 6 / 255))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255)
                                    .opacity(isDarkAppearance ? 0.22 : 0.14),
                                in: Capsule()
                            )
                    }
                }

                if signedIn {
                    let emailText = settings.rcUser?.primaryEmail.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let activeTarget = emailText.isEmpty ? displayName : emailText
                    let subLabel = isActive
                        ? L10n.t("rcAccountActive", locale: loc).replacingOccurrences(of: "{name}", with: activeTarget)
                        : L10n.t("rcAccountInactive", locale: loc)
                    Text(subLabel)
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                        .lineLimit(1)

                    if showGiftUi, isActive,
                       let granted = settings.accountBalance?.grantedBalance,
                       let toppedUp = settings.accountBalance?.toppedUpBalance {
                        Text(L10n.t("rankaiBalanceBreakdown", locale: loc)
                            .replacingOccurrences(of: "{granted}", with: granted)
                            .replacingOccurrences(of: "{toppedUp}", with: toppedUp))
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                    }

                    if let lot = soonestLot, let expLabel = formatLotExpiry(lot.expiresAt, locale: loc) {
                        Text(L10n.t("rankaiBalanceExpiringSoon", locale: loc)
                            .replacingOccurrences(of: "{amount}", with: lot.remainingBalance)
                            .replacingOccurrences(of: "{time}", with: expLabel))
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(isDarkAppearance
                                ? Color(red: 251 / 255, green: 191 / 255, blue: 36 / 255)
                                : Color(red: 217 / 255, green: 119 / 255, blue: 6 / 255))
                    }
                } else {
                    Text(L10n.t("rcAccountSignedOutDesc", locale: loc))
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }
            }

            Spacer(minLength: 8)

            if signedIn {
                HStack(spacing: 8) {
                    if !isActive {
                        Button(L10n.t("rankaiFreeEnableButton", locale: loc)) {
                            let generation = settings.rankChordGeneration
                            Task {
                                if !settings.hasPersonalRankAIKey {
                                    await RankChordAccountService.exchangeManagedRankAIKey(settings: settings, force: true)
                                }
                                guard settings.rankChordGeneration == generation else { return }
                                chatStore.showToast(settings.enableRankAIFree()
                                    ? L10n.t("rankaiFreeEnabledToast", locale: loc)
                                    : (loc == .enUS ? "Unable to obtain your personal key. Please retry." : "暂未取得个人密钥，请重试"))
                            }
                        }
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .nuwaPillSurface(selected: true)
                        .buttonStyle(NuwaTactileButtonStyle())
                    } else {
                        Button(L10n.t("rcAccountEditProfileButton", locale: loc)) {
                            showRankChordProfile = true
                        }
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .nuwaPillSurface()
                        .buttonStyle(NuwaTactileButtonStyle())
                    }

                    Button(loc == .enUS ? "Out" : "退出") {
                        RankChordAccountService.logout(settings: settings)
                        chatStore.showToast(L10n.t("rcAccountLogoutSuccess", locale: loc))
                    }
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .nuwaPillSurface(destructive: true)
                    .buttonStyle(NuwaTactileButtonStyle())
                }
                .fixedSize(horizontal: true, vertical: false)
            } else {
                Button(L10n.t("rcAccountSignInButton", locale: loc)) {
                    showRankChordAuth = true
                }
                .font(NuwaFont.sized(13, weight: .semibold, scale: fontScale))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.nuwaBrand, in: Capsule())
                .buttonStyle(NuwaTactileButtonStyle())
            }
        }
        .padding(16)
    }

    private static let lotFormatterLock = NSLock()
    private static let lotIsoFractionalParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let lotIsoStandardParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let lotDisplayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        df.dateFormat = "MM-dd HH:mm"
        return df
    }()

    /// 线程安全地解析赠金批次 ISO8601 到期时间并按北京时间格式化（当日到期显示“今日 24:00”，其余显示 `MM-dd HH:mm`）。
    private func formatLotExpiry(_ iso: String?, locale: AppLocale) -> String? {
        guard let iso, !iso.isEmpty else { return nil }
        Self.lotFormatterLock.lock()
        let parsedDate = Self.lotIsoFractionalParser.date(from: iso) ?? Self.lotIsoStandardParser.date(from: iso)
        Self.lotFormatterLock.unlock()
        guard let expDate = parsedDate else { return nil }
        let todayCst = RankChordAccountService.beijingDateString()
        let lotCst = RankChordAccountService.beijingDateString(for: expDate)
        if lotCst == todayCst {
            return locale == .enUS ? "today 24:00 CST" : "今日 24:00"
        }
        Self.lotFormatterLock.lock()
        defer { Self.lotFormatterLock.unlock() }
        return Self.lotDisplayFormatter.string(from: expDate)
    }

    // MARK: - Subpage: 数据管理

    /// 根据 `chatStore` 当前归档解析或数据库合并进度动态生成历史导入行的副标题文案。
    private var importProgressSubtitle: String {
        guard chatStore.importingHistory else {
            return "支持 DeepSeek 官方导出 ZIP 或 Nuwa JSON，按 ID 增量合并"
        }
        if let progress = chatStore.importProgress {
            if progress.phase == .merging {
                return "正在写入本地数据库（共 \(progress.sessions) 个会话）…"
            }
            if progress.sessions > 0 {
                let imgPart = progress.images > 0 ? "，\(progress.images) 个附件" : ""
                return "正在导入：已读取 \(progress.sessions) 个会话\(imgPart)…"
            }
        }
        return "正在解析归档文件，请稍候…"
    }

    @ViewBuilder
    private var dataPage: some View {
        let loc = settings.locale
        let historyBusy = chatStore.importingHistory
        groupCard {
            actionCell(
                title: L10n.t("oneClickMigrate", locale: loc),
                subtitle: "登录官方网页端自动触发导出并合并到本机",
                buttonTitle: "一键导入",
                primary: true,
                disabled: historyBusy,
                showDeepSeekLogo: true
            ) {
                if settings.hasUsedOneClickMigration || !chatStore.sessions.isEmpty {
                    showMigrationChooser = true
                } else {
                    launchMigration(clearSession: false, forceReExport: false)
                }
            }
            rowDivider
            actionCell(
                title: L10n.t("shareLinkImport", locale: loc),
                subtitle: importingShareLink && !shareImportStage.isEmpty
                    ? shareImportStage
                    : "粘贴 DeepSeek 分享链接或官方数据导出 ZIP 下载链接，直接导入对话",
                buttonTitle: importingShareLink ? "导入中…" : "链接导入",
                disabled: historyBusy || importingShareLink
            ) {
                if !importingShareLink {
                    showShareLinkAlert = true
                }
            }
            rowDivider
            actionCell(
                title: L10n.t("importHistory", locale: loc),
                subtitle: importProgressSubtitle,
                buttonTitle: historyBusy ? "导入中…" : "导入",
                disabled: historyBusy
            ) {
                isImporting = true
            }
            rowDivider
            actionCell(
                title: L10n.t("exportHistory", locale: loc),
                subtitle: "导出标准 DeepSeek 格式 ZIP，可发送到其他软件或保存到「文件」与 iCloud Drive",
                buttonTitle: loc == .enUS ? "Export" : "导出",
                disabled: historyBusy
            ) {
                showExportSheet = true
            }
            rowDivider
            actionCell(
                title: loc == .enUS ? "Export Studio Backup" : "导出全部角色与项目备份",
                subtitle: loc == .enUS
                    ? "Export all character cards, memories, projects & worldbooks as JSON (restorable via Import)"
                    : "一键备份全部角色卡、记忆、创作项目与世界书为 JSON，随时可通过上方「导入」无损恢复",
                buttonTitle: loc == .enUS ? "Export" : "备份",
                disabled: historyBusy
            ) {
                showStudioExportSheet = true
            }
            rowDivider
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("icloudAutoBackup", locale: loc))
                        .font(NuwaFont.rowTitleMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Text(CloudBackupPolicy.configuredContainer == nil
                         ? "此版本未配置 iCloud 云盘。可在上方导出历史对话，选择保存完整备份到文件。"
                         : "进入应用时自动备份，每小时最多一次。标准快照不含文档原件和历史摘要。")
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { settings.icloudAutoBackup },
                    set: { next in
                        if !next {
                            settings.icloudAutoBackup = false
                            chatStore.cancelCloudBackup()
                            return
                        }
                        guard !checkingCloudBackup else { return }
                        checkingCloudBackup = true
                        Task { @MainActor in
                            defer { checkingCloudBackup = false }
                            let available = await Task.detached(priority: .utility) {
                                DeepSeekZipExporter.isIcloudAvailable()
                            }.value
                            guard available else {
                                chatStore.showToast("iCloud 容器不可用，请确认账号、云盘和此版本的授权，或保存完整备份到文件。")
                                return
                            }
                            settings.icloudAutoBackup = true
                            chatStore.maybeAutoBackupToIcloud(settings: settings)
                        }
                    }
                ))
                .labelsHidden()
                .tint(Color.nuwaBrand)
                .disabled(checkingCloudBackup || CloudBackupPolicy.configuredContainer == nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .padding(.top, 8)

        groupCard {
            if !settings.isUsingRankAIFree {
                Toggle(isOn: $settings.allowExternalCompaction) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(loc == .zhCN ? "允许 RankAI 整理记忆" : "Allow RankAI compaction")
                            .font(NuwaFont.rowTitleMedium(fontScale))
                        Text(L10n.t("contextStatusAutoCompactDesc", locale: loc))
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
                .tint(Color.nuwaBrand)
                rowDivider
                Toggle(isOn: $settings.allowAutomaticCharacterMemory) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(loc == .zhCN ? "自动提炼角色记忆" : "Automatic character memory")
                            .font(NuwaFont.rowTitleMedium(fontScale))
                        Text(loc == .zhCN
                             ? "将近期对话和角色资料交给当前模型提炼，可能产生额外费用。切换渠道后需重新授权。"
                             : "Send recent dialogue and character details to your selected model. Extra charges may apply. Switching providers resets permission.")
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
                .tint(Color.nuwaBrand)
                rowDivider
            }
            Toggle(isOn: $settings.allowCompactionImageText) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(loc == .zhCN ? "允许压缩使用图片文字" : "Include image text in compaction")
                        .font(NuwaFont.rowTitleMedium(fontScale))
                    Text(loc == .zhCN
                         ? "在本机识别历史图片文字，并将摘录发送给 RankAI 压缩，费用由平台承担。压缩不上传原图，已排除的图片不会识别。手动和自动压缩均适用，切换渠道需重新授权。"
                         : "Recognize text on this device and send excerpts to RankAI for platform-paid compaction. Original images stay local during compaction. Excluded images are skipped. Applies to manual and automatic compaction until you change providers.")
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .tint(Color.nuwaBrand)
            rowDivider
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(loc == .zhCN ? "自动上下文压缩" : "Auto Context Compaction")
                        .font(NuwaFont.rowTitleMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Text(
                        settings.autoCompactEnabled && settings.mayUseSponsoredCompaction
                            ? (loc == .zhCN ? "已允许按会话自动压缩（仅开启开关的对话会触发）" : "Allowed per session when toggled on")
                            : (loc == .zhCN ? "已全局关闭，所有对话均不会自动压缩记忆" : "Disabled globally across all chats")
                    )
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { settings.autoCompactEnabled && settings.mayUseSponsoredCompaction },
                    set: { next in
                        if next {
                            showEnableAutoCompactConfirm = true
                        } else {
                            chatStore.disableAllAutoCompact(settings: settings)
                        }
                    }
                ))
                .labelsHidden()
                .tint(Color.nuwaBrand)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            rowDivider
            actionCell(
                title: loc == .zhCN ? "停用全部压缩记忆（还原原文）" : "Disable All Compacted Memories",
                subtitle: loc == .zhCN
                    ? "无损停用全部会话的记忆压缩块并关闭自动压缩（不删除旧记忆，随时可在各对话内重新启用）"
                    : "Losslessly disables all memory blocks and turns off auto compaction (memories can be re-enabled anytime)",
                buttonTitle: loc == .zhCN ? "一键还原" : "Restore All",
                destructive: false,
                disabled: historyBusy
            ) {
                showClearCompactionsConfirm = true
            }
        }
        .padding(.top, 12)

        groupCard {
            actionCell(
                title: L10n.t("deleteAll", locale: loc),
                subtitle: "清空本机全部历史会话，保留 API Key 与设置",
                buttonTitle: L10n.t("delete", locale: loc),
                destructive: true,
                disabled: historyBusy
            ) {
                showDeleteAllConfirm = true
            }
        }
        .padding(.top, 12)
    }

    // MARK: - Subpage: 位置信息

    @ViewBuilder
    private var locationPage: some View {
        let currentRegionCode = settings.location?.region ?? ""
        let currentRegionLabel: String = {
            if currentRegionCode.isEmpty { return "不设置" }
            if let r = LocationCatalog.regions.first(where: { $0.code == currentRegionCode }) {
                return settings.locale == .zhCN ? r.zh : r.en
            }
            return currentRegionCode
        }()

        groupTitle("国家或地区")
        groupCard {
            VStack(spacing: 0) {
                plainSelectRow(
                    label: "国家 / 地区",
                    value: currentRegionLabel,
                    options: [
                        SettingsDropdownOption(
                            id: "",
                            label: "不设置",
                            isSelected: currentRegionCode.isEmpty
                        ) {
                            settings.location = nil
                        }
                    ] + LocationCatalog.regions.map { r in
                        SettingsDropdownOption(
                            id: r.code,
                            label: settings.locale == .zhCN ? r.zh : r.en,
                            isSelected: currentRegionCode == r.code
                        ) {
                            if r.code == "CN" {
                                settings.location = UserLocation(region: "CN", province: "北京市", city: "北京市")
                            } else {
                                settings.location = UserLocation(region: r.code, province: nil, city: nil)
                            }
                        }
                    }
                )

                if settings.location?.region == "CN" {
                    let currentProv = settings.location?.province ?? "北京市"
                    rowDivider
                    plainSelectRow(
                        label: "省份 / 直辖市",
                        value: currentProv,
                        options: LocationCatalog.chinaProvinces.map { p in
                            SettingsDropdownOption(
                                id: p.name,
                                label: p.name,
                                isSelected: currentProv == p.name
                            ) {
                                let firstCity = p.cities.first
                                settings.location = UserLocation(region: "CN", province: p.name, city: firstCity)
                            }
                        }
                    )

                    if let prov = LocationCatalog.chinaProvinces.first(where: { $0.name == currentProv }),
                       prov.cities.count > 1 {
                        let currentCity = settings.location?.city ?? prov.cities[0]
                        rowDivider
                        plainSelectRow(
                            label: "城市",
                            value: currentCity,
                            options: prov.cities.map { c in
                                SettingsDropdownOption(
                                    id: c,
                                    label: c,
                                    isSelected: currentCity == c
                                ) {
                                    settings.location = UserLocation(region: "CN", province: prov.name, city: c)
                                }
                            }
                        )
                    }
                }
            }
        }
        Text("位置信息仅在联网搜索与本地上下文提醒时随本轮请求发送，用于提供更准确的本地天气与资讯。")
            .font(NuwaFont.caption(fontScale))
            .foregroundStyle(Color.nuwaLabelTertiary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
    }

    // MARK: - Subpage: 更新日志

    @ViewBuilder
    private var changelogPage: some View {
        if changelogLoading {
            HStack {
                Spacer()
                ProgressView("正在加载更新日志...")
                    .font(NuwaFont.sublabel(fontScale))
                    .padding(.vertical, 40)
                Spacer()
            }
        } else if changelogFailed {
            VStack(spacing: 12) {
                Text("加载更新日志失败，请稍后重试")
                    .font(NuwaFont.sublabel(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                Button("重试") {
                    Task { await loadChangelog() }
                }
                .font(NuwaFont.pill(fontScale))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .nuwaPillSurface()
                .buttonStyle(NuwaTactileButtonStyle())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else {
            LazyVStack(spacing: 10) {
                ForEach(changelogItems) { item in
                    groupCard {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("v\(item.version)")
                                    .font(NuwaFont.sized(15, weight: .semibold, scale: fontScale))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                                Spacer()
                                Text(String(item.createdAt.prefix(10)))
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                            Text(item.changelog.isEmpty ? "包含体验优化与问题修复。" : item.changelog)
                                .font(NuwaFont.caption(fontScale))
                                .foregroundStyle(Color.nuwaLabelSecondary)
                                .lineSpacing(3)
                        }
                        .padding(14)
                    }
                }
            }
            .padding(.top, 8)
        }
    }

    // MARK: - Helpers

    private func groupTitle(_ text: String) -> some View {
        Text(text)
            .font(NuwaFont.sectionHeader(fontScale))
            .foregroundStyle(Color.nuwaLabelTertiary)
            .padding(.horizontal, 12)
            .padding(.top, 14)
            .padding(.bottom, 6)
    }

    private func groupCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(isDarkAppearance ? 0.07 : 0.05))
            .frame(height: 0.75)
            .padding(.leading, 50)
    }

    private func navRow(
        icon: String,
        label: String,
        value: String?,
        valueAccent: Bool = false,
        valueDanger: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(NuwaFont.sized(16, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .frame(width: 22)
                Text(label)
                    .font(NuwaFont.rowTitle(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .font(valueAccent ? NuwaFont.controlMedium(fontScale) : NuwaFont.control(fontScale))
                        .foregroundStyle(valueDanger ? .red : (valueAccent ? Color.nuwaBrandText : Color.nuwaLabelTertiary))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelTertiary.opacity(0.7))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: max(52, 36 + 16 * fontScale))
            .contentShape(Rectangle())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.985, showHighlightFill: true, highlightCornerRadius: 12))
    }

    /// 渲染三档视觉效果模式（自动 / 流畅 / 精致）胶囊分段切换行，并在自动模式下实时提示当前生效档位。
    @ViewBuilder
    private func visualEffectSwitchRow(locale: AppLocale) -> some View {
        let activeBadge: String? = {
            guard settings.visualEffectMode == .auto else { return nil }
            let activeName = settings.effectiveVisualTier == .smooth
                ? L10n.t("visualModeSmooth", locale: locale)
                : L10n.t("visualModeVisual", locale: locale)
            return locale == .enUS ? "Active: \(activeName)" : "当前：\(activeName)"
        }()

        HStack(spacing: 8) {
            Image(systemName: "wand.and.stars")
                .font(NuwaFont.sized(16, scale: fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("visualEffectMode", locale: locale))
                    .font(NuwaFont.rowTitle(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let activeBadge {
                    Text(activeBadge)
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 3) {
                ForEach(VisualEffectMode.allCases) { mode in
                    let selected = settings.visualEffectMode == mode
                    Button {
                        if settings.visualEffectMode != mode {
                            withAnimation(.easeOut(duration: 0.16)) {
                                settings.visualEffectMode = mode
                            }
                        }
                    } label: {
                        Text(mode.displayName(locale: locale))
                            .font(selected ? NuwaFont.captionMedium(fontScale) : NuwaFont.caption(fontScale))
                            .foregroundStyle(selected ? .white : Color.nuwaLabelSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .background(
                                selected ? Color.nuwaBrand : Color.clear,
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.92))
                    .accessibilityIdentifier("nuwa.settings.visualMode.\(mode.rawValue)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .padding(3)
            .background(Color.nuwaControlFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func fontSizeLabel(_ size: Double, locale: AppLocale) -> String {
        size == 16
            ? (locale == .enUS ? "16px (Default)" : "16px（默认）")
            : "\(Int(size))px"
    }

    private func openDropdown(anchorFrame: CGRect, options: [SettingsDropdownOption]) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        withAnimation(.easeOut(duration: 0.16)) {
            activeDropdown = ActiveSettingsDropdown(anchorFrame: anchorFrame, options: options)
        }
    }

    private func closeDropdown() {
        withAnimation(.easeOut(duration: 0.14)) {
            activeDropdown = nil
        }
    }

    private func selectRow(
        icon: String,
        label: String,
        value: String,
        options: [SettingsDropdownOption]
    ) -> some View {
        SettingsSelectTrigger(rootAnchorBox: rootAnchorBox) { frame in
            openDropdown(anchorFrame: frame, options: options)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(NuwaFont.sized(16, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .frame(width: 22)
                Text(label)
                    .font(NuwaFont.rowTitle(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Text(value)
                        .font(NuwaFont.control(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: max(52, 36 + 16 * fontScale))
            .contentShape(Rectangle())
        }
    }

    private func plainSelectRow(
        label: String,
        value: String,
        options: [SettingsDropdownOption]
    ) -> some View {
        SettingsSelectTrigger(rootAnchorBox: rootAnchorBox) { frame in
            openDropdown(anchorFrame: frame, options: options)
        } label: {
            HStack(spacing: 12) {
                Text(label)
                    .font(NuwaFont.rowTitle(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Text(value)
                        .font(NuwaFont.control(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: max(50, 34 + 16 * fontScale))
            .contentShape(Rectangle())
        }
    }

    /// 在根容器顶层绘制自适应上下展开方向、带选中项自动居中定位与点击/拖拽外部关闭手势的毛玻璃下拉菜单遮罩。
    @ViewBuilder
    private func settingsDropdownOverlay(
        _ dropdown: ActiveSettingsDropdown,
        containerSize: CGSize
    ) -> some View {
        let horizontalMargin: CGFloat = 16
        let verticalMargin: CGFloat = 16
        let menuWidth = min(max(200, 224 * min(1.25, max(1.0, fontScale))), max(160, containerSize.width - horizontalMargin * 2))
        let rowHeight = max(44, 28 + 16 * fontScale)
        let contentHeight = CGFloat(dropdown.options.count) * rowHeight + 12
        let maxHeight = min(300, max(160, containerSize.height - 96))
        let menuHeight = min(contentHeight, maxHeight)

        let spaceBelow = containerSize.height - dropdown.anchorFrame.maxY - verticalMargin
        let spaceAbove = dropdown.anchorFrame.minY - verticalMargin
        let openBelow = spaceBelow >= min(menuHeight, 160) || spaceBelow >= spaceAbove
        let rawTop = openBelow
            ? dropdown.anchorFrame.maxY + 6
            : dropdown.anchorFrame.minY - 6 - menuHeight
        let menuTop = min(max(verticalMargin, rawTop), max(verticalMargin, containerSize.height - menuHeight - verticalMargin))
        let rawLeft = dropdown.anchorFrame.maxX - menuWidth
        let menuLeft = min(max(horizontalMargin, rawLeft), max(horizontalMargin, containerSize.width - menuWidth - horizontalMargin))

        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.001)
                .frame(width: containerSize.width, height: containerSize.height)
                .contentShape(Rectangle())
                .onTapGesture {
                    closeDropdown()
                }
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { _ in
                            closeDropdown()
                        }
                )

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: contentHeight > maxHeight) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(dropdown.options.enumerated()), id: \.element.id) { idx, opt in
                            if idx > 0 {
                                Rectangle()
                                    .fill(Color.primary.opacity(isDarkAppearance ? 0.08 : 0.06))
                                    .frame(height: 0.5)
                                    .padding(.horizontal, 12)
                            }
                            Button {
                                opt.onSelect()
                                closeDropdown()
                            } label: {
                                HStack(spacing: 10) {
                                    Text(opt.label)
                                        .font(opt.isSelected ? NuwaFont.controlMedium(fontScale) : NuwaFont.control(fontScale))
                                        .foregroundStyle(opt.isSelected ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    if opt.isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Color.nuwaBrandText)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: rowHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.985, showHighlightFill: true, highlightCornerRadius: 10))
                            .accessibilityIdentifier("nuwa.settings.dropdown.\(opt.id)")
                            .id(opt.id)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .onAppear {
                    if let selected = dropdown.options.first(where: { $0.isSelected }) {
                        proxy.scrollTo(selected.id, anchor: .center)
                    }
                }
            }
            .frame(width: menuWidth, height: menuHeight)
            .nuwaGlassCard(
                cornerRadius: 18,
                tint: isDarkAppearance ? Color.white.opacity(0.08) : Color.white.opacity(0.38)
            )
            .offset(x: menuLeft, y: menuTop)
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: openBelow ? .topTrailing : .bottomTrailing)))
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
    }

    private func pickerRow<Control: View>(icon: String, label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(NuwaFont.sized(16, scale: fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .frame(width: 22)
            Text(label)
                .font(NuwaFont.rowTitle(fontScale))
                .foregroundStyle(Color.nuwaLabelPrimary)
            Spacer()
            control()
                .font(NuwaFont.control(fontScale))
                .tint(Color.nuwaLabelSecondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: max(52, 36 + 16 * fontScale))
    }

    private func actionCell(
        title: String,
        subtitle: String,
        buttonTitle: String,
        primary: Bool = false,
        destructive: Bool = false,
        disabled: Bool = false,
        showDeepSeekLogo: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    if showDeepSeekLogo {
                        Image("DeepSeekLogo")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
                            )
                    }
                    Text(title)
                        .font(NuwaFont.rowTitleMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                }
                Text(subtitle)
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            }
            Spacer(minLength: 8)
            Button(action: action) {
                Text(buttonTitle)
                    .font(NuwaFont.pill(fontScale))
                    .foregroundStyle(primary ? .white : (destructive ? .red : Color.nuwaLabelPrimary))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background {
                        if primary {
                            Capsule().fill(Color.nuwaBrand)
                        }
                    }
                    .modifier(OptionalGlassCapsule(enabled: !primary, tint: destructive ? .red : nil))
                    .opacity(disabled ? 0.5 : 1)
                    .contentShape(Capsule())
            }
            .buttonStyle(NuwaTactileButtonStyle())
            .disabled(disabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func labeledInput(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(NuwaFont.sublabel(fontScale))
                .padding(.horizontal, 12)
                .frame(minHeight: max(42, 28 + 14 * fontScale))
                .background(sheetBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    /// 当本地已存在会话或曾使用过一键迁移时展示的迁移策略选择遮罩（重新导出并更新 / 下载上次导出 / 切换其他账号）。
    private var migrationChooser: some View {
        let english = settings.locale == .enUS
        let content = VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    Image("DeepSeekLogo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
                        )
                    Text(english ? "Choose Migration Method" : "选择迁移方式")
                        .font(NuwaFont.navTitle(fontScale))
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer()
                Button {
                    showMigrationChooser = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .accessibilityLabel(L10n.t("cancel", locale: settings.locale))
            }

            Text(english
                ? "You already have local conversations. Continue with the current account or switch accounts."
                : "检测到本地已有会话记录，请选择继续当前账号导出或切换账号。")
                .font(NuwaFont.sublabel(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .padding(.bottom, 4)

            migrationChoice(english ? "Re-export & Update (Recommended)" : "重新导出并更新（推荐）", primary: true) {
                launchMigration(clearSession: false, forceReExport: true)
            }
            migrationChoice(english ? "Download Previous Export" : "直接下载上次导出（当前账号）") {
                launchMigration(clearSession: false, forceReExport: false)
            }
            migrationChoice(english ? "Switch Account" : "切换其他账号") {
                launchMigration(clearSession: true, forceReExport: false)
            }
        }
        .foregroundStyle(Color.nuwaLabelPrimary)
        .padding(20)

        return ZStack {
            Color.black.opacity(0.36)
                .ignoresSafeArea()
                .onTapGesture { showMigrationChooser = false }
                .accessibilityHidden(true)

            Group {
                if #available(iOS 16.0, *) {
                    ViewThatFits(in: .vertical) {
                        content.fixedSize(horizontal: false, vertical: true)
                        ScrollView { content }
                    }
                } else {
                    ScrollView { content }
                        .frame(maxHeight: 420)
                }
            }
            .frame(maxWidth: 380)
            .background(cardBg, in: RoundedRectangle(cornerRadius: 24))
            .padding(20)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { showMigrationChooser = false }
        }
    }

    private func migrationChoice(_ title: String, primary: Bool = false, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        return Button(action: action) {
            Text(title)
                .font(NuwaFont.sized(15, weight: primary ? .semibold : .medium, scale: fontScale))
                .foregroundStyle(primary ? .white : Color.nuwaLabelPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: max(46, 30 + 16 * fontScale))
                .background(primary ? Color.nuwaBrand : Color.clear, in: shape)
                .overlay(shape.strokeBorder(primary ? .clear : Color.nuwaControlBorder))
                .contentShape(shape)
        }
        .buttonStyle(NuwaTactileButtonStyle())
    }

    /// 异步打包全量历史会话为标准或含私有附件原件的 ZIP 归档，或在触发时按设置读取的 Markdown 导出选项写出 `.md` 文档，并在导出选择 Sheet 关闭后拉起系统保存或分享面板。
    private func exportHistory(_ destination: ExportDestination, includePrivateData: Bool, asMarkdown: Bool = false) {
        guard exportBusyMode == nil else { return }
        exportBusyMode = destination
        Task {
            do {
                let fileURL: URL
                if asMarkdown {
                    fileURL = try await chatStore.exportAllSessionsMarkdownURL(options: settings.markdownExportOptions)
                } else {
                    fileURL = try await chatStore.exportAllSessionsZipURL(includePrivateData: includePrivateData && destination == .save)
                }
                exportBusyMode = nil
                showExportSheet = false
                ExportPresenter.presentAfterSheetDismissal(fileURL: fileURL, destination: destination) { completed in
                    if completed {
                        chatStore.showToast(
                            asMarkdown
                                ? (settings.locale == .enUS ? "Exported Markdown document" : "已导出 Markdown 文档")
                                : (settings.locale == .enUS ? "Exported chat history ZIP" : "已导出历史对话 ZIP")
                        )
                    }
                }
            } catch {
                exportBusyMode = nil
                showExportSheet = false
                chatStore.showToast("导出失败：\(error.localizedDescription)")
            }
        }
    }

    /// 配置会话清理或强制重导出参数并拉起迁移页。使用标记只在导出文件真正回来后写入。
    private func launchMigration(clearSession: Bool, forceReExport: Bool) {
        showMigrationChooser = false
        migrationOptions = MigrationLaunchOptions(clearSession: clearSession, forceReExport: forceReExport)
    }

    /// 将当前已生效的 API 协议、地址、模型及密钥草稿同步到设置表单本地状态。
    private func syncAccountDrafts() {
        apiProtocolDraft = settings.apiProtocol
        apiBaseUrlDraft = settings.apiBaseUrl
        apiModelDraft = settings.apiModel
        providerKey = ProviderKeyDraft(saved: settings)
        keyVerifyError = nil
    }

    /// 在线校验自定义 API Key 有效性，确认代际与表单快照一致后落盘保存并强制刷新账号余额。
    private func verifyAndSaveApiKey() async {
        guard !Task.isCancelled else { return }
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let selectedAPI = apiProtocolDraft
        let effectiveBase = ProviderRouting.baseURL(apiBaseUrlDraft, api: selectedAPI)
        let trimmedModel = apiModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        verifyingKey = true
        keyVerifyError = nil
        defer { verifyingKey = false }
        do {
            let expected = settings.providerGeneration
            try await AIClient.verifyApiKey(
                apiKey: trimmed,
                apiProtocol: selectedAPI,
                baseUrl: effectiveBase
            )
            guard !Task.isCancelled, settings.providerGeneration == expected,
                  selectedAPI == apiProtocolDraft, trimmed == apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                  effectiveBase == ProviderRouting.baseURL(apiBaseUrlDraft, api: selectedAPI),
                  trimmedModel == apiModelDraft.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            try settings.installAPIKey(trimmed, api: selectedAPI, baseURL: effectiveBase, model: trimmedModel)
            syncAccountDrafts()
            await settings.refreshBalance(force: true)
            chatStore.showToast("API Key 验证通过并已保存")
        } catch {
            keyVerifyError = "校验失败：\(error.localizedDescription)"
        }
    }

    /// 识别并异步导入粘贴的 DeepSeek 单会话分享链接或官方全量导出 ZIP 下载链接，成功后关闭设置面板。
    private func runShareLinkImport(_ raw: String) async {
        importingShareLink = true
        shareImportStage = "正在识别链接…"
        defer {
            importingShareLink = false
            shareImportStage = ""
        }
        do {
            let result = try await chatStore.importFromLink(raw) { stage in
                shareImportStage = stage
            }
            switch result {
            case .share(let session):
                chatStore.showToast("已导入「\(session.title)」")
            case .archive(let outcome):
                chatStore.showToast(ChatStore.importSummaryToast(for: outcome, singleShare: false))
            }
            dismiss()
        } catch {
            chatStore.showToast(error.localizedDescription)
        }
    }

    /// 调用 `AppUpdateService` 检查 App Store 最新版本信息并弹出结果提示框。
    private func checkUpdates() async {
        isCheckingUpdate = true
        updateErrorText = nil
        defer { isCheckingUpdate = false }
        do {
            updateResult = try await AppUpdateService.checkAppStoreUpdate()
            updateAlertPresented = true
        } catch {
            updateErrorText = "检查更新失败：\(error.localizedDescription)"
            updateAlertPresented = true
        }
    }

    /// 从 `dl.rankchord.com/api/releases` 拉取并按版本号去重解析历史发布更新日志。
    private func loadChangelog() async {
        guard changelogItems.isEmpty else { return }
        changelogLoading = true
        changelogFailed = false
        defer { changelogLoading = false }
        guard let url = URL(string: "https://dl.rankchord.com/api/releases") else {
            changelogFailed = true
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                changelogFailed = true
                return
            }
            if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = obj["releases"] as? [[String: Any]] {
                var seen = Set<String>()
                var entries: [ReleaseHistoryEntry] = []
                for item in list {
                    guard let ver = item["version"] as? String, !ver.isEmpty, !seen.contains(ver) else { continue }
                    seen.insert(ver)
                    entries.append(
                        ReleaseHistoryEntry(
                            id: (item["id"] as? String) ?? ver,
                            version: ver.replacingOccurrences(of: "^v", with: "", options: .regularExpression),
                            changelog: (item["changelog"] as? String) ?? "",
                            createdAt: (item["createdAt"] as? String) ?? ""
                        )
                    )
                }
                changelogItems = entries
            }
        } catch {
            changelogFailed = true
        }
    }
}

/// 按条件为非主按钮胶囊附加 `nuwaPillSurface` 毛玻璃胶囊描边样式的修饰器。
private struct OptionalGlassCapsule: ViewModifier {
    let enabled: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        if enabled {
            content.nuwaPillSurface(selected: false, destructive: tint == .red)
        } else {
            content
        }
    }
}

/// 单次回复最大输出 Token 配置弹窗（预设档位 + 自定义 256–131072 数值输入，不影响记忆压缩与标题总结）。
private struct MaxOutputTokensSheetView: View {
    let initialValue: Int?
    let locale: AppLocale
    let onSave: (Int?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.nuwaFontScale) private var fontScale
    @State private var text: String

    private let presets: [Int?] = [nil, 4096, 8192, 16384, 32768, 65536]

    init(initialValue: Int?, locale: AppLocale, onSave: @escaping (Int?) -> Void) {
        self.initialValue = initialValue
        self.locale = locale
        self.onSave = onSave
        _text = State(initialValue: initialValue.map(String.init) ?? "")
    }

    private var isEn: Bool { locale == .enUS }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var parsedValue: Int? { Int(trimmed) }
    private var isValid: Bool {
        if trimmed.isEmpty { return true }
        guard let value = parsedValue else { return false }
        return (256...131_072).contains(value)
    }

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 16) {
                Text(
                    isEn
                        ? "Set an explicit max output limit per reply (256–131072). Leave empty to follow the model default. Does not affect compaction or auto-title."
                        : "限制模型单次回复的最大输出长度（256–131072）。留空则跟随模型默认上限；不影响记忆压缩与标题总结。"
                )
                .font(NuwaFont.caption(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                    ForEach(Array(presets.enumerated()), id: \.offset) { _, preset in
                        let selected = preset == nil ? trimmed.isEmpty : parsedValue == preset
                        Button {
                            text = preset.map(String.init) ?? ""
                        } label: {
                            Text(preset.map(String.init) ?? (isEn ? "Default" : "默认"))
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(selected ? Color.nuwaBrand.opacity(0.14) : Color.secondary.opacity(0.12))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(selected ? Color.nuwaBrand : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(isEn ? "Custom (256–131072, empty = default)" : "自定义（256–131072，留空为默认）")
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                    TextField(isEn ? "Model default" : "跟随模型默认", text: $text)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .nuwaOnChange(of: text) { next in
                            let filtered = String(next.filter(\.isNumber).prefix(6))
                            if filtered != next { text = filtered }
                        }
                    if !isValid {
                        Text(isEn ? "Enter a number between 256 and 131072" : "请输入 256 到 131072 之间的整数")
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.red)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle(isEn ? "Max output tokens" : "最大输出 Token")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isEn ? "Cancel" : "取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEn ? "Save" : "保存") {
                        onSave(trimmed.isEmpty ? nil : parsedValue.map { min(131_072, max(256, $0)) })
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
