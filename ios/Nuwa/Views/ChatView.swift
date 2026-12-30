import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 模块职责：Nuwa iOS 客户端主聊天工作台根视图（`ChatView`），统筹响应式侧边栏抽屉（紧凑屏手势抽屉 + 宽屏常驻分栏）、悬浮液态玻璃顶栏、高性能消息时间线、底部多模态输入栏、按住说话极光浮层、靠近隔空投送（“碰一碰”）桥接以及设置/上下文记忆/角色工坊/世界书/导出等全量二级面板生命周期。
/// 调用链与依赖：上游由应用根场景在已完成鉴权后挂载；下游编排 `ChatStore`、`DraftStore`、`SessionListStore`、`CharacterStudioStore`、`SettingsStore`、`SpeechService`、`ChatTimeline`、`SessionDrawerView`、`ChatComposerView` 与 `ProximitySessionShareCoordinator`。
/// 核心约束：
/// 1. 高频状态重绘隔离：流式正文增量包裹在独立观察 `LiveReplyStore` 的 `LiveReplyRow` 内，打字草稿与录音状态包裹在 `ChatComposerContainer` 内，15Hz 录音电平包裹在 `HoldToTalkAuroraOverlayView` 内，确保打字、说话与 120Hz 流式生成均不触发 `ChatView` 整树重算。
/// 2. 键盘与抽屉几何防抖：抽屉展开或侧栏搜索框刚收起（`holdKeyboardFreeze` 380ms 窗口）期间临时启用 `.ignoresSafeArea(.keyboard)`，避免键盘退场动画与弹簧抽屉位移叠加引发布局抖动。
/// 3. iOS 15 多文件选择器避坑：两个 `.fileImporter`（历史归档导入与普通附件选择）分别挂载在独立的零尺寸 `Color.clear` 锚点节点上，规避同一节点链式调用导致内层选择器静默失效的系统缺陷；多附件采取带前置体积检查的串行安全作用域读取，防止 4GB 设备并发读入大文件 OOM。
struct ChatView: View {
    @ObservedObject var chatStore: ChatStore
    let draftStore: DraftStore
    let listStore: SessionListStore
    @ObservedObject var studioStore: CharacterStudioStore
    @ObservedObject var settings: SettingsStore
    let speech: SpeechService

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nuwaFontScale) private var fontScale
    @Environment(\.nuwaVisualTier) private var visualTier

    @State private var drawerOpen = false
    @State private var pendingDrawerSelection: DrawerSelection?

    private enum DrawerDestination {
        case session(UUID, UUID?, String?)
        case character(String)
        case creation(String)
        case newChat
    }

    private struct DrawerSelection {
        let token = UUID()
        let destination: DrawerDestination
        let origin: UUID?
        let jumpToken: Int
        let provider: UUID
    }
    @SceneStorage("chat.sidebarVisible") private var sidebarVisible = true

    @State private var showSettings = false
    @State private var settingsInitialPage: SettingsSubpage = .root
    @State private var settingsSearchProvider: WebSearchProvider?
    @State private var showRankChordUpgradeLogin = false
    @State private var showMigrationWeb = false
    @State private var showZipImporter = false
    @State private var showAttachmentFilePicker = false
    @State private var isAttachmentPanelOpen = false
    @State private var isInlineCameraOpen = false
    @State private var showContextMemory = false
    @State private var openMemoryPermissions = false
    @State private var compactionExpandedIDs: Set<UUID> = []
    @State private var exportingSessionTarget: SessionSummaryItem?
    @State private var exportingBatchIds: Set<UUID>?
    @State private var sessionExportBusyMode: ExportDestination?
    @State private var showCharacterStudio = false
    @State private var characterStudioEditingCard: CharacterCard?
    @State private var characterStudioCreateNew = false
    @State private var characterStudioAttachGroupId: String?
    @State private var showProjectWorldbookSheet = false
    @State private var projectSheetEditingGroup: CreationGroup?
    @State private var exportingProjectGroupId: String?
    @State private var projectExportBusyMode: ExportDestination?

    private struct HistoricalRegeneratePrompt: Identifiable {
        let id: UUID
        let followingRounds: Int
    }

    @State private var editingMessageId: UUID?
    @State private var pendingHistoricalRegenerate: HistoricalRegeneratePrompt?
    @State private var billingSheetTarget: ReplyBillingEstimate?
    @State private var textSelectionTarget: TextSelectionSheetItem?
    @State private var fixedMemoryTarget: FixedMemoryDraft?
    @State private var replyEditTarget: ReplyEditDraft?
    @State private var searchPanelResults: [WebSearchResultItem]?
    @State private var searchPanelHighlightIndex: Int?
    @State private var previewImage: UIImage?

    @State private var scrollToTopToken = 0
    @State private var isAtBottom = true
    @State private var disclosureOverrides: [UUID: Bool] = [:]
    @State private var disclosureAnchorID: UUID?
    @State private var disclosureAnchorToken = 0
    @State private var searchBlinkMessageId: UUID?
    @State private var searchBlinkQuery: String?
    @State private var searchBlinkToken = 0
    @State private var headerHeight: CGFloat = 58
    @State private var composerHeight: CGFloat = 114
    @State private var streamingCoordinator = TimelineStreamingCoordinator()
    @State private var sidebarSearchFocus = SidebarSearchFocusBox()
    @State private var wideSidebarSearchFocused = false
    @State private var holdKeyboardFreeze = false
    @State private var keyboardFreezeTask: Task<Void, Never>?
    @State private var proximityShareCoordinator = ProximitySessionShareCoordinator()
    @State private var useNewChatPushTransition = false
    @State private var newChatTransitionResetTask: Task<Void, Never>?

    private var usesSystemSafeAreaBars: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return true
        }
        #endif
        return false
    }

    private let topUpURL = URL(string: "https://platform.deepseek.com/top_up")!

    var body: some View {
        attachSheetsAndImporters(to: attachLifecycleObservers(to: rootStage))
            .modifier(LegacyDrawerCompletion(progress: legacyDrawerProgress,
                                             token: pendingDrawerSelection?.token,
                                             onClosed: finishDrawerSelection))
    }

    private var proximityShareKey: String {
        let session = chatStore.activeSession
        let sid = chatStore.activeSessionId?.uuidString ?? ""
        let count = session?.messages.count ?? 0
        let title = session?.title ?? ""
        return "\(sid)|\(count)|\(title)|\(chatStore.isGenerating)|\(chatStore.importingHistory)|\(drawerOpen)|\(showSettings)|\(showContextMemory)|\(showCharacterStudio)|\(showProjectWorldbookSheet)|\(exportingSessionTarget != nil)|\(settings.showMigrationPrompt)|\(previewImage != nil)|\(chatStore.pendingIncomingFile != nil)"
    }

    private var rootStage: some View {
        let ignoreKeyboardLayout = drawerOpen || holdKeyboardFreeze || wideSidebarSearchFocused
        return ZStack {
            Color.nuwaSidebarFill.ignoresSafeArea()

            GeometryReader { safeGeo in
                let safeFrame = safeGeo.frame(in: .named("nuwaRoot"))
                GeometryReader { fullGeo in
                    let fullFrame = fullGeo.frame(in: .named("nuwaRoot"))
                    let topSafe = max(0, safeFrame.minY - fullFrame.minY)
                    let bottomSafe = max(0, fullFrame.maxY - safeFrame.maxY)
                    let leadingSafe = max(0, safeFrame.minX - fullFrame.minX)
                    let trailingSafe = max(0, fullFrame.maxX - safeFrame.maxX)
                    let wide = fullGeo.size.width >= 680
                    let drawerWidth = wide
                        ? min(fullGeo.size.width * 0.35, 300 + leadingSafe)
                        : min(fullGeo.size.width * 0.82, 310 + leadingSafe)
                    let showSidebar = wide ? sidebarVisible : drawerOpen

                    ZStack(alignment: .leading) {
                        ChatDrawerLayout(
                            size: fullGeo.size,
                            drawerWidth: drawerWidth,
                            wide: wide,
                            wideOpen: sidebarVisible,
                            compactOpen: $drawerOpen,
                            gestureEnabled: !settings.showMigrationPrompt && !showSettings &&
                                !showContextMemory && !showCharacterStudio && !showProjectWorldbookSheet &&
                                exportingSessionTarget == nil && exportingBatchIds == nil &&
                                exportingProjectGroupId == nil &&
                                billingSheetTarget == nil && textSelectionTarget == nil && editingMessageId == nil && previewImage == nil,
                            hapticEnabled: UIDevice.current.userInterfaceIdiom == .phone && settings.hapticFeedbackEnabled,
                            dismissKeyboard: dismissKeyboardAndPanels
                        ) {
                            SessionDrawerView(
                                listStore: listStore,
                                studioStore: studioStore,
                                settings: settings,
                                activeSessionId: chatStore.activeSessionId,
                                bottomSafeInset: bottomSafe,
                                isOpen: showSidebar,
                                suppressSearchFocus: !showSidebar || showSettings || showCharacterStudio || showProjectWorldbookSheet || settings.showMigrationPrompt || previewImage != nil,
                                onSearchFocusChanged: { focused in
                                    sidebarSearchFocus.isFocused = focused
                                    if !focused {
                                        sidebarSearchFocus.lastDismissedAt = Date()
                                    }
                                    if wide {
                                        if wideSidebarSearchFocused && !focused {
                                            freezeKeyboardBriefly()
                                        }
                                        wideSidebarSearchFocused = focused
                                    } else if wideSidebarSearchFocused {
                                        wideSidebarSearchFocused = false
                                    }
                                },
                                onSelectSession: { sid, mid, q in
                                    if mid != nil {
                                        dismissKeyboardAndPanels()
                                        freezeKeyboardBriefly()
                                    }
                                    selectFromDrawer(.session(sid, mid, q), wide: wide)
                                },
                                onCreateNewSession: { selectFromDrawer(.newChat, wide: wide) },
                                onTogglePin: { chatStore.togglePin($0) },
                                onBranchSession: { id in
                                    if !wide { closeDrawer() }
                                    dismissKeyboardAndPanels()
                                    Task {
                                        await chatStore.branchSession(id, locale: settings.locale)
                                    }
                                },
                                onSetSessionsPinned: { chatStore.setSessionsPinned($0, pinned: $1) },
                                onRenameSession: { chatStore.renameSession($0, title: $1) },
                                onRegenerateTitle: { id in
                                    chatStore.regenerateSessionTitle(id, settings: settings)
                                },
                                onExportSession: { id in
                                    guard let target = listStore.summaries.first(where: { $0.id == id }) else { return }
                                    if !wide { closeDrawer() }
                                    dismissKeyboardAndPanels()
                                    exportingSessionTarget = target
                                },
                                onExportSessions: { ids in
                                    guard !ids.isEmpty else { return }
                                    if !wide { closeDrawer() }
                                    dismissKeyboardAndPanels()
                                    if ids.count == 1, let singleId = ids.first,
                                       let target = listStore.summaries.first(where: { $0.id == singleId }) {
                                        exportingSessionTarget = target
                                    } else {
                                        exportingBatchIds = ids
                                    }
                                },
                                onShareSession: { id in
                                    Task {
                                        do {
                                            let session = try await chatStore.sessionForSharing(id)
                                            ProximitySessionShareCoordinator.presentShareSheet(for: session)
                                        } catch {
                                            chatStore.showToast(error.localizedDescription)
                                        }
                                    }
                                },
                                onDeleteSession: { chatStore.deleteSession($0) },
                                onDeleteSessions: { chatStore.deleteSessions($0) },
                                onSearch: { await chatStore.searchDrawer(query: $0) },
                                onClose: { if !wide { closeDrawer() } },
                                onOpenSettings: { openSettingsFromDrawer(initialPage: .root) },
                                onOpenBalance: { openSettingsFromDrawer(initialPage: .balance) },
                                onOpenCharacterHub: { card in
                                    if !wide { closeDrawer() }
                                    dismissKeyboardAndPanels()
                                    characterStudioEditingCard = card
                                    characterStudioCreateNew = false
                                    characterStudioAttachGroupId = nil
                                    showCharacterStudio = true
                                },
                                onCreateCharacter: {
                                    if !wide { closeDrawer() }
                                    dismissKeyboardAndPanels()
                                    characterStudioEditingCard = nil
                                    characterStudioCreateNew = true
                                    characterStudioAttachGroupId = nil
                                    showCharacterStudio = true
                                },
                                onStartCharacterChat: { charId in
                                    selectFromDrawer(.character(charId), wide: wide)
                                },
                                onDeleteCharacter: { charId in
                                    studioStore.deleteCharacter(charId) { sid in
                                        chatStore.deleteSession(sid)
                                    }
                                },
                                onOpenCreationGroupSheet: { grp in
                                    if !wide { closeDrawer() }
                                    dismissKeyboardAndPanels()
                                    projectSheetEditingGroup = grp
                                    showProjectWorldbookSheet = true
                                },
                                onStartCreationSession: { gid in
                                    selectFromDrawer(.creation(gid), wide: wide)
                                },
                                onDeleteCreationGroup: { gid in
                                    studioStore.deleteCreationGroup(gid)
                                }
                            )
                            .padding(.top, topSafe)
                            .padding(.leading, leadingSafe)
                        } surface: {
                            mainSurface(
                                sidebarShown: showSidebar,
                                drawerModal: !wide && (drawerOpen || pendingDrawerSelection != nil),
                                topSafe: topSafe,
                                bottomSafe: bottomSafe,
                                leadingSafe: (wide && sidebarVisible) ? 0 : leadingSafe,
                                trailingSafe: trailingSafe
                            ) {
                                if wide {
                                    if sidebarVisible {
                                        dismissKeyboardAndPanels()
                                    }
                                    sidebarVisible.toggle()
                                } else if drawerOpen {
                                    closeDrawer()
                                } else {
                                    dismissKeyboardAndPanels()
                                    withAnimation(reduceMotion ? nil : .interpolatingSpring(mass: 1.0, stiffness: 340, damping: 37)) {
                                        drawerOpen = true
                                    }
                                }
                            }
                        }

                        if settings.showMigrationPrompt {
                            MigrationPromptModalView(
                                settings: settings,
                                onStartOneClickMigration: {
                                    showMigrationWeb = true
                                },
                                onStartZipImport: { showZipImporter = true }
                            )
                            .transition(.opacity)
                            .zIndex(50)
                        }

                        if let previewImage {
                            ImageLightboxOverlay(
                                image: previewImage,
                                topSafeInset: topSafe,
                                bottomSafeInset: bottomSafe
                            ) {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    self.previewImage = nil
                                }
                            }
                            .transition(.opacity)
                            .zIndex(60)
                        }
                    }
                    .nuwaOnChange(of: wide) { isWide in
                        pendingDrawerSelection = nil
                        closeDrawer()
                        if !isWide {
                            wideSidebarSearchFocused = false
                        }
                    }
                }
                .ignoresSafeArea(.container, edges: .all)
            }
            .ignoresSafeArea(ignoreKeyboardLayout ? .keyboard : [], edges: .bottom)
            .coordinateSpace(name: "nuwaRoot")
        }
    }

    private func attachLifecycleObservers<V: View>(to content: V) -> some View {
        content
            .task(id: chatStore.historyLoaded) {
                guard chatStore.historyLoaded else { return }
                chatStore.checkPendingMigration()
                chatStore.maybeAutoBackupToIcloud(settings: settings)
                syncProximityShare()
            }
            .nuwaOnChange(of: scenePhase) { phase in
                if phase != .active { pendingDrawerSelection = nil }
                if phase == .active {
                    chatStore.checkPendingMigration()
                    chatStore.maybeAutoBackupToIcloud(settings: settings)
                    syncProximityShare()
                } else if phase == .background {
                    speech.cancelRecording()
                    chatStore.flushPendingSave()
                }
            }
            .nuwaOnChange(of: settings.providerGeneration) { _ in pendingDrawerSelection = nil }
            .nuwaOnChange(of: chatStore.activeSearchScope) { scope in
                settings.leaveOtherSearchScopes(scope)
            }
            .nuwaOnChange(of: chatStore.activeSessionId) { _ in
                pendingDrawerSelection = nil
                speech.stopSpeaking()
                speech.cancelRecording()
                editingMessageId = nil
                isAttachmentPanelOpen = false
                isInlineCameraOpen = false
                isAtBottom = true
                disclosureOverrides.removeAll()
                compactionExpandedIDs.removeAll()
                disclosureAnchorID = nil
            }
            .nuwaOnChange(of: showSettings) { open in
                if open {
                    isAttachmentPanelOpen = false
                    isInlineCameraOpen = false
                } else {
                    settingsInitialPage = .root
                    settingsSearchProvider = nil
                }
                if open || !sidebarSearchFocus.isFocused {
                    dismissKeyboard()
                }
            }
            .nuwaOnChange(of: drawerOpen) { wasOpen, isOpen in
                if isOpen { pendingDrawerSelection = nil }
                if wasOpen && !isOpen {
                    if sidebarSearchFocus.isFocused || sidebarSearchFocus.wasRecentlyDismissed {
                        freezeKeyboardBriefly()
                    }
                    sidebarSearchFocus.isFocused = false
                    dismissKeyboard()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                if !drawerOpen && !sidebarSearchFocus.isFocused && !wideSidebarSearchFocused && holdKeyboardFreeze {
                    keyboardFreezeTask?.cancel()
                    holdKeyboardFreeze = false
                }
            }
            .onAppear {
                syncProximityShare()
                chatStore.onAutoReadAloudReply = { messageId, text in
                    speech.toggleSpeak(messageId: messageId, text: text, settings: settings)
                }
            }
            .onDisappear {
                pendingDrawerSelection = nil
                proximityShareCoordinator.purgeCachedConfiguration()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                proximityShareCoordinator.purgeCachedConfiguration()
            }
            .nuwaOnChange(of: proximityShareKey) { _ in
                syncProximityShare()
            }
            .nuwaOnChange(of: chatStore.pendingIncomingFile) { incoming in
                guard incoming != nil else { return }
                resetOverlaysForIncomingShare()
            }
            .nuwaOnChange(of: chatStore.shareToChatFocusToken) { _ in
                resetOverlaysForIncomingShare()
            }
    }

    private func attachSheetsAndImporters<V: View>(to content: V) -> some View {
        let incomingBinding = Binding<IncomingFileRequest?>(
            get: { (showSettings || showMigrationWeb || showContextMemory || showCharacterStudio || showProjectWorldbookSheet || exportingSessionTarget != nil || exportingProjectGroupId != nil || billingSheetTarget != nil || fixedMemoryTarget != nil || replyEditTarget != nil || textSelectionTarget != nil || searchPanelResults != nil) ? nil : chatStore.pendingIncomingFile },
            set: { if $0 == nil { chatStore.dismissPendingIncomingFile() } }
        )
        let searchResultsBinding = Binding<Bool>(
            get: { searchPanelResults != nil },
            set: { if !$0 { searchPanelResults = nil } }
        )
        let visualTierValue = settings.effectiveVisualTier
        return content
            .sheet(isPresented: $showSettings, onDismiss: { settingsInitialPage = .root }) {
                SettingsView(settings: settings, chatStore: chatStore, initialPage: settingsInitialPage,
                             initialSearchProvider: settingsSearchProvider)
                    .environment(\.nuwaFontScale, fontScale)
                    .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(isPresented: $showRankChordUpgradeLogin) {
                RankChordLoginSheetView(
                    settings: settings,
                    onToast: { chatStore.showToast($0) }
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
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
                    showRankChordUpgradeLogin = true
                }
            } message: {
                Text(L10n.t("legacyFreeUpgradeDesc", locale: settings.locale))
            }
            .alert(
                settings.locale == .enUS ? "Regenerate earlier reply?" : "重新生成该历史回复？",
                isPresented: Binding(
                    get: { pendingHistoricalRegenerate != nil },
                    set: { if !$0 { pendingHistoricalRegenerate = nil } }
                ),
                presenting: pendingHistoricalRegenerate
            ) { prompt in
                Button(L10n.t("cancel", locale: settings.locale), role: .cancel) {
                    pendingHistoricalRegenerate = nil
                }
                Button(settings.locale == .enUS ? "Regenerate" : "继续重新生成") {
                    let targetId = prompt.id
                    pendingHistoricalRegenerate = nil
                    chatStore.regenerateReply(messageId: targetId, settings: settings)
                }
            } message: { prompt in
                Text(
                    settings.locale == .enUS
                        ? "There are \(prompt.followingRounds) later turn(s) below this reply. Regenerating creates a new branch and temporarily hides later turns (nothing is lost — tap \"< 1/2 >\" below the message anytime to switch back)."
                        : "该条回复下方还有 \(prompt.followingRounds) 轮后续对话。重新生成将创建新分支并暂时折叠后续内容（原剧情不会丢失，随时可点击消息下方的「< 1/2 >」切回原分支）。"
                )
            }
            .sheet(isPresented: $showContextMemory, onDismiss: {
                guard openMemoryPermissions else { return }
                openMemoryPermissions = false
                settingsInitialPage = .chat
                showSettings = true
            }) {
                ContextMemorySheetView(
                    chatStore: chatStore,
                    settings: settings,
                    speech: speech,
                    sessionId: chatStore.activeSessionId,
                    onOpenMemorySettings: {
                        openMemoryPermissions = true
                        showContextMemory = false
                    }
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(isPresented: $showCharacterStudio) {
                CharacterStudioSheet(
                    studioStore: studioStore,
                    settings: settings,
                    initialEditingCharacter: characterStudioEditingCard,
                    createNewImmediately: characterStudioCreateNew,
                    attachToGroupIdOnSave: characterStudioAttachGroupId,
                    hasActiveSessionMessages: chatStore.activeTimeline?.messages.isEmpty == false,
                    onStartCharacterChat: { charId in
                        chatStore.openCharacterSession(charId)
                    },
                    onExtractMemories: { charId in
                        chatStore.extractCharacterMemoriesFromActiveSession(characterId: charId, settings: settings)
                    },
                    onDeleteCharacter: { charId in
                        studioStore.deleteCharacter(charId) { sid in
                            chatStore.deleteSession(sid)
                        }
                    },
                    onToast: { chatStore.showToast($0) },
                    onDismiss: {
                        showCharacterStudio = false
                        characterStudioEditingCard = nil
                        characterStudioCreateNew = false
                        characterStudioAttachGroupId = nil
                    }
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(isPresented: $showProjectWorldbookSheet) {
                CreationGroupWorldbookSheet(
                    studioStore: studioStore,
                    initialGroup: projectSheetEditingGroup,
                    onRequestCreateCharacterForGroup: { gid in
                        showProjectWorldbookSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            characterStudioEditingCard = nil
                            characterStudioCreateNew = true
                            characterStudioAttachGroupId = gid
                            showCharacterStudio = true
                        }
                    },
                    onStartCreationSession: { gid in
                        chatStore.startNewCreationSession(groupId: gid)
                    },
                    onExportProjectPackage: { gid in
                        showProjectWorldbookSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            exportingProjectGroupId = gid
                        }
                    },
                    onToast: { chatStore.showToast($0) },
                    onDismiss: {
                        showProjectWorldbookSheet = false
                        projectSheetEditingGroup = nil
                    }
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(isPresented: Binding(
                get: { exportingProjectGroupId != nil },
                set: { if !$0 { exportingProjectGroupId = nil } }
            )) {
                if let gid = exportingProjectGroupId {
                    let grpName = studioStore.groupById(gid)?.name ?? "创作项目"
                    ExportActionSheetView(
                        title: "导出项目包",
                        subtitle: "「\(grpName)」项目设定、角色卡与世界书 JSON",
                        locale: settings.locale,
                        busyMode: projectExportBusyMode,
                        onSelect: { destination in
                            guard projectExportBusyMode == nil else { return }
                            projectExportBusyMode = destination
                            do {
                                let url = try studioStore.exportProjectPackageURL(groupId: gid)
                                projectExportBusyMode = nil
                                exportingProjectGroupId = nil
                                ExportPresenter.presentAfterSheetDismissal(fileURL: url, destination: destination) { done in
                                    if done { chatStore.showToast("已导出项目「\(grpName)」JSON") }
                                }
                            } catch {
                                projectExportBusyMode = nil
                                exportingProjectGroupId = nil
                                chatStore.showToast("导出失败：\(error.localizedDescription)")
                            }
                        },
                        onCancel: {
                            if projectExportBusyMode == nil { exportingProjectGroupId = nil }
                        }
                    )
                    .environment(\.nuwaFontScale, fontScale)
                    .environment(\.nuwaVisualTier, visualTierValue)
                }
            }
            .sheet(item: $billingSheetTarget) { estimate in
                ReplyBillingSheetView(estimate: estimate, locale: settings.locale)
                    .environment(\.nuwaFontScale, fontScale)
                    .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(item: $fixedMemoryTarget) { target in
                FixedMemoryEditor(target: target, store: chatStore, settings: settings)
            }
            .sheet(item: $replyEditTarget) { target in
                ReplyEditor(target: target, store: chatStore, locale: settings.locale)
            }
            .sheet(item: $textSelectionTarget) { item in
                MessageTextSelectionSheetView(
                    text: item.text,
                    fontSize: settings.effectiveChatFontSize,
                    locale: settings.locale,
                    onCopied: {
                        chatStore.showToast(L10n.t("copied", locale: settings.locale))
                    }
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(
                isPresented: Binding(
                    get: { exportingBatchIds != nil },
                    set: { if !$0 { exportingBatchIds = nil } }
                )
            ) {
                let ids = exportingBatchIds ?? []
                ExportActionSheetView(
                    title: settings.locale == .enUS ? "Export Selected Chats" : "批量导出对话",
                    subtitle: settings.locale == .enUS ? "\(ids.count) chats selected" : "已选 \(ids.count) 个对话",
                    locale: settings.locale,
                    busyMode: sessionExportBusyMode,
                    onSelect: { destination in
                        guard sessionExportBusyMode == nil, !ids.isEmpty else { return }
                        sessionExportBusyMode = destination
                        Task {
                            do {
                                let fileURL = try await chatStore.exportSelectedSessionsZipURL(ids)
                                sessionExportBusyMode = nil
                                exportingBatchIds = nil
                                ExportPresenter.presentAfterSheetDismissal(fileURL: fileURL, destination: destination) { completed in
                                    if completed {
                                        chatStore.showToast(L10n.t("sessionExported", locale: settings.locale))
                                    }
                                }
                            } catch {
                                sessionExportBusyMode = nil
                                exportingBatchIds = nil
                                chatStore.showToast("导出失败：\(error.localizedDescription)")
                            }
                        }
                    },
                    onCancel: {
                        if sessionExportBusyMode == nil {
                            exportingBatchIds = nil
                        }
                    },
                    supportsMarkdown: true,
                    onSelectMarkdown: { destination in
                        guard sessionExportBusyMode == nil, !ids.isEmpty else { return }
                        sessionExportBusyMode = destination
                        Task {
                            do {
                                let fileURL = try await chatStore.exportSelectedSessionsMarkdownURL(
                                    ids, options: settings.markdownExportOptions
                                )
                                sessionExportBusyMode = nil
                                exportingBatchIds = nil
                                ExportPresenter.presentAfterSheetDismissal(fileURL: fileURL, destination: destination) { completed in
                                    if completed {
                                        chatStore.showToast(L10n.t("sessionExported", locale: settings.locale))
                                    }
                                }
                            } catch {
                                sessionExportBusyMode = nil
                                exportingBatchIds = nil
                                chatStore.showToast("导出失败：\(error.localizedDescription)")
                            }
                        }
                    },
                    markdownIncludeThinking: $settings.markdownExportIncludeThinking,
                    markdownIncludeTimestamps: $settings.markdownExportIncludeTimestamps
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(item: $exportingSessionTarget) { target in
                ExportActionSheetView(
                    title: L10n.t("exportSession", locale: settings.locale),
                    subtitle: target.title.isEmpty ? L10n.t("untitledChat", locale: settings.locale) : target.title,
                    locale: settings.locale,
                    busyMode: sessionExportBusyMode,
                    onSelect: { destination in
                        guard sessionExportBusyMode == nil else { return }
                        sessionExportBusyMode = destination
                        Task {
                            do {
                                let fileURL = try await chatStore.exportSingleSessionZipURL(target.id)
                                sessionExportBusyMode = nil
                                exportingSessionTarget = nil
                                ExportPresenter.presentAfterSheetDismissal(fileURL: fileURL, destination: destination) { completed in
                                    if completed {
                                        chatStore.showToast(L10n.t("sessionExported", locale: settings.locale))
                                    }
                                }
                            } catch {
                                sessionExportBusyMode = nil
                                exportingSessionTarget = nil
                                chatStore.showToast("导出失败：\(error.localizedDescription)")
                            }
                        }
                    },
                    onCancel: {
                        if sessionExportBusyMode == nil {
                            exportingSessionTarget = nil
                        }
                    },
                    supportsMarkdown: true,
                    onSelectMarkdown: { destination in
                        guard sessionExportBusyMode == nil else { return }
                        sessionExportBusyMode = destination
                        Task {
                            do {
                                let fileURL = try await chatStore.exportSingleSessionMarkdownURL(
                                    target.id, options: settings.markdownExportOptions
                                )
                                sessionExportBusyMode = nil
                                exportingSessionTarget = nil
                                ExportPresenter.presentAfterSheetDismissal(fileURL: fileURL, destination: destination) { completed in
                                    if completed {
                                        chatStore.showToast(L10n.t("sessionExported", locale: settings.locale))
                                    }
                                }
                            } catch {
                                sessionExportBusyMode = nil
                                exportingSessionTarget = nil
                                chatStore.showToast("导出失败：\(error.localizedDescription)")
                            }
                        }
                    },
                    markdownIncludeThinking: $settings.markdownExportIncludeThinking,
                    markdownIncludeTimestamps: $settings.markdownExportIncludeTimestamps
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(item: incomingBinding) { request in
                IncomingFileActionSheet(
                    request: request,
                    locale: settings.locale,
                    onChat: { chatStore.attachIncomingFileToChat(request, settings: settings) },
                    onImport: { chatStore.importPendingIncomingFile(request) },
                    onCancel: { chatStore.dismissPendingIncomingFile() }
                )
                .environment(\.nuwaFontScale, fontScale)
                .environment(\.nuwaVisualTier, visualTierValue)
            }
            .sheet(isPresented: $showMigrationWeb) {
                DeepSeekMigrationSheet { filePath, _ in
                    showMigrationWeb = false
                    if let filePath {
                        settings.hasUsedOneClickMigration = true
                        chatStore.importFromFilePath(filePath)
                    }
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: searchResultsBinding) {
                if let results = searchPanelResults {
                    SearchSourcesPanel(items: results, locale: settings.locale, highlightedIndex: searchPanelHighlightIndex) {
                        searchPanelResults = nil
                        searchPanelHighlightIndex = nil
                    }
                    .environment(\.nuwaFontScale, fontScale)
                    .environment(\.nuwaVisualTier, visualTierValue)
                    .nuwaPresentationDragIndicatorVisible()
                    .padding(.top, 12)
                }
            }
            .background {
                // Separate anchor views avoid the iOS 15 SwiftUI bug where chaining multiple `.fileImporter`
                // modifiers on the same View node causes the inner file picker button to silently do nothing.
                ZStack {
                    Color.clear
                        .frame(width: 0, height: 0)
                        .fileImporter(
                            isPresented: $showZipImporter,
                            allowedContentTypes: [.zip, .json, .png, NuwaShareTypes.sessionUTType, .data],
                            allowsMultipleSelection: false,
                            onCompletion: handleZipImportResult
                        )
                    Color.clear
                        .frame(width: 0, height: 0)
                        .fileImporter(
                            isPresented: $showAttachmentFilePicker,
                            allowedContentTypes: [.item],
                            allowsMultipleSelection: true,
                            onCompletion: handleAttachmentPickResult
                        )
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }

    private func resetOverlaysForIncomingShare() {
        dismissKeyboardAndPanels()
        if drawerOpen { drawerOpen = false }
        if showSettings { showSettings = false }
        if showContextMemory { showContextMemory = false }
        if showCharacterStudio { showCharacterStudio = false }
        if showProjectWorldbookSheet { showProjectWorldbookSheet = false }
        if exportingSessionTarget != nil { exportingSessionTarget = nil }
        if exportingProjectGroupId != nil { exportingProjectGroupId = nil }
        if billingSheetTarget != nil { billingSheetTarget = nil }
        if textSelectionTarget != nil { textSelectionTarget = nil }
        if searchPanelResults != nil { searchPanelResults = nil }
        if previewImage != nil { previewImage = nil }
    }

    private func handleZipImportResult(_ result: Result<[URL], Error>) {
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

    private func handleAttachmentPickResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let targetSession = chatStore.activeSessionId
            var regularFileURLs: [URL] = []
            for url in urls {
                let name = url.lastPathComponent
                let ext = (name as NSString).pathExtension.lowercased()
                if ext == NuwaShareTypes.sessionExtension {
                    chatStore.handleIncomingFileURL(url)
                    continue
                }
                if ext == "zip" {
                    chatStore.handlePickedAttachmentZipURL(url, settings: settings)
                    continue
                }
                regularFileURLs.append(url)
            }
            guard !regularFileURLs.isEmpty else { return }
            let selection = AttachmentRequestContext(settings: settings)
            // Read picked files sequentially with an upfront size check to prevent concurrent OOM spikes on 4GB devices.
            let selectedURLs = regularFileURLs
            draftStore.readFiles(for: targetSession) { token in
                for url in selectedURLs {
                    let name = url.lastPathComponent
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try selection.policy.read(url, name: name, isImage: AttachmentStore.isImageName(name))
                        let copy = await MainActor.run { () -> Task<Bool, Never>? in
                            guard draftStore.isReading(token) else { return nil }
                            return draftStore.addFile(
                                data: data,
                                fileName: name,
                                isImage: AttachmentStore.isImageName(name),
                                selectedContext: selection,
                                for: targetSession,
                                settings: settings,
                                onToast: { chatStore.showToast($0) }
                            )
                        }
                        _ = await copy?.value
                    } catch {
                        let reason = (error as? AttachmentDeliveryError)?.localizedDescription ?? "无法读取附件，请重新选择"
                        await MainActor.run { chatStore.showToast(reason) }
                    }
                }
            }
        case .failure(let error):
            chatStore.showToast("选择文件失败：\(error.localizedDescription)")
        }
    }

    @ViewBuilder
    private func mainSurface(
        sidebarShown: Bool,
        drawerModal: Bool,
        topSafe: CGFloat,
        bottomSafe: CGFloat,
        leadingSafe: CGFloat,
        trailingSafe: CGFloat,
        onToggleSidebar: @escaping () -> Void
    ) -> some View {
        let session = chatStore.activeSession
        let timeline = chatStore.activeTimeline
        let hasMessages = timeline?.messages.isEmpty == false
        let allowComposerPress = !drawerModal && !settings.showMigrationPrompt && previewImage == nil && !showSettings && !showCharacterStudio && !showProjectWorldbookSheet

        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            mainContentLayer(
                session: session,
                timeline: timeline,
                hasMessages: hasMessages,
                drawerModal: drawerModal,
                topSafe: topSafe,
                bottomSafe: bottomSafe,
                onToggleSidebar: onToggleSidebar
            )
            .overlay(alignment: .top) {
                if let toast = chatStore.toastMessage {
                    toastPill(toast)
                }
            }
            .safeAreaBar(edge: .top, spacing: 0) {
                topHeaderBar(
                    hasMessages: hasMessages,
                    sessionTitle: session?.title ?? "",
                    sidebarShown: sidebarShown,
                    drawerModal: drawerModal,
                    onToggleSidebar: onToggleSidebar
                )
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                bottomComposerBar(
                    drawerModal: drawerModal,
                    allowComposerPress: allowComposerPress,
                    onToggleSidebar: onToggleSidebar
                )
            }
            .overlay(alignment: .bottom) {
                HoldToTalkAuroraOverlayView(
                    speech: speech,
                    meter: speech.meter,
                    locale: settings.locale,
                    bottomSafeInset: bottomSafe
                )
                .ignoresSafeArea(.container, edges: .bottom)
            }
            .safeAreaPadding(.top, topSafe)
            .safeAreaPadding(.bottom, bottomSafe)
            .safeAreaPadding(.leading, leadingSafe)
            .safeAreaPadding(.trailing, trailingSafe)
        } else {
            legacyMainSurface(
                session: session,
                timeline: timeline,
                hasMessages: hasMessages,
                sidebarShown: sidebarShown,
                drawerModal: drawerModal,
                allowComposerPress: allowComposerPress,
                topSafe: topSafe,
                bottomSafe: bottomSafe,
                leadingSafe: leadingSafe,
                trailingSafe: trailingSafe,
                onToggleSidebar: onToggleSidebar
            )
        }
        #else
        legacyMainSurface(
            session: session,
            timeline: timeline,
            hasMessages: hasMessages,
            sidebarShown: sidebarShown,
            drawerModal: drawerModal,
            allowComposerPress: allowComposerPress,
            topSafe: topSafe,
            bottomSafe: bottomSafe,
            leadingSafe: leadingSafe,
            trailingSafe: trailingSafe,
            onToggleSidebar: onToggleSidebar
        )
        #endif
    }

    private func mainContentLayer(
        session: ChatSession?,
        timeline: ChatStore.ActiveTimeline?,
        hasMessages: Bool,
        drawerModal: Bool,
        topSafe: CGFloat,
        bottomSafe: CGFloat,
        onToggleSidebar: @escaping () -> Void
    ) -> some View {
        let newChatTransition: AnyTransition = useNewChatPushTransition
            ? .asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .move(edge: .top).combined(with: .opacity)
            )
            : .identity
        return ZStack {
            if chatStore.historyLoadFailed {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                    Text(settings.locale == .enUS ? "Couldn’t load conversations" : "无法读取对话记录")
                        .font(NuwaFont.navTitle(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Text(settings.locale == .enUS
                        ? "Your data hasn’t been changed. Reopen Nuwa to try again."
                        : "数据未被修改，请重新打开 Nuwa 后重试。")
                        .font(NuwaFont.sublabel(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, usesSystemSafeAreaBars ? 0 : topSafe + headerHeight)
                .padding(.bottom, usesSystemSafeAreaBars ? 0 : bottomSafe + composerHeight)
            } else if chatStore.activeSessionLoadFailed, let id = session?.id {
                VStack(spacing: 12) {
                    Text(settings.locale == .enUS ? "Couldn’t open this conversation." : "无法打开此对话。")
                    Button(settings.locale == .enUS ? "Retry" : "重试") { chatStore.selectSession(id) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !chatStore.historyLoaded || chatStore.activeSessionIsLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let session, let timeline, hasMessages {
                messageList(timeline, sessionId: session.id, topSafe: topSafe, bottomSafe: bottomSafe)
                    .transition(newChatTransition)
            } else {
                welcomeView(topSafe: topSafe, bottomSafe: bottomSafe)
                    .transition(newChatTransition)
            }
        }
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(!drawerModal)
        .accessibilityHidden(drawerModal)
        .overlay {
            if drawerModal && usesSystemSafeAreaBars {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onToggleSidebar)
                    .accessibilityHidden(true)
            }
        }
    }

    private var importBannerText: String {
        if let progress = chatStore.importProgress {
            if progress.phase == .merging {
                return "正在写入本地数据库（共 \(progress.sessions) 个会话）..."
            }
            if progress.sessions > 0 {
                let imgPart = progress.images > 0 ? "，\(progress.images) 个附件" : ""
                return "正在导入：已读取 \(progress.sessions) 个会话\(imgPart)..."
            }
        }
        return "正在导入并合并历史对话，请稍候..."
    }

    private func topHeaderBar(
        hasMessages: Bool,
        sessionTitle: String,
        sidebarShown: Bool,
        drawerModal: Bool,
        onToggleSidebar: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            if chatStore.importingHistory {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                    Text(importBannerText)
                        .font(NuwaFont.pill(fontScale))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.nuwaBrand)
            }

            let activeBinding = studioStore.activeBinding(for: chatStore.activeSessionId)
            let isCharacterSession = activeBinding?.mode == .characterChat
            let isCreationSession = activeBinding?.mode == .creationSession
            let roleTitle: String = {
                switch activeBinding?.mode {
                case .characterChat:
                    return studioStore.characterById(activeBinding?.characterId)?.name ?? ""
                case .creationSession:
                    if let g = studioStore.groupById(activeBinding?.groupId) {
                        return "项目 · \(g.name)"
                    }
                    return ""
                case nil:
                    return ""
                }
            }()
            let resolvedTitle: String = {
                if isCharacterSession && !roleTitle.isEmpty { return roleTitle }
                if !sessionTitle.isEmpty { return sessionTitle }
                return roleTitle
            }()

            ChatHeaderView(
                chatStore: chatStore,
                speech: speech,
                settings: settings,
                hasMessages: hasMessages || !roleTitle.isEmpty,
                sessionTitle: resolvedTitle,
                isCharacterSession: isCharacterSession,
                sidebarShown: sidebarShown,
                drawerModal: drawerModal,
                onOpenDrawer: onToggleSidebar,
                onOpenContextMemory: {
                    dismissKeyboardAndPanels()
                    showContextMemory = true
                },
                onScrollToTop: { scrollToTopToken += 1 },
                onCreateNewSession: {
                    if isCreationSession, let gid = activeBinding?.groupId {
                        chatStore.startNewCreationSession(groupId: gid)
                    } else if !isCharacterSession {
                        triggerNewChatWithPushAnimation(hasMessages: hasMessages)
                    }
                },
                onToast: { chatStore.showToast($0) }
            )
        }
    }

    private func bottomComposerBar(
        drawerModal: Bool,
        allowComposerPress: Bool,
        onToggleSidebar: @escaping () -> Void
    ) -> some View {
        let activeBinding = studioStore.activeBinding(for: chatStore.activeSessionId)
        let creationGroup: CreationGroup? = activeBinding?.mode == .creationSession
            ? studioStore.groupById(activeBinding?.groupId)
            : nil
        let creationCast: [CharacterCard] = {
            guard let grp = creationGroup else { return [] }
            return studioStore.cast(for: grp)
        }()

        return VStack(spacing: 4) {
            if let creationGroup {
                ActiveCreationComposerStripView(
                    group: creationGroup,
                    cast: creationCast,
                    onMentionCharacter: { name in
                        chatStore.insertCharacterMentionToDraft(name)
                    },
                    onOpenWorldbook: {
                        dismissKeyboardAndPanels()
                        projectSheetEditingGroup = creationGroup
                        showProjectWorldbookSheet = true
                    }
                )
            }
            ChatComposerContainer(
                draftStore: draftStore,
                settings: settings,
                speech: speech,
                sessionId: chatStore.activeSessionId,
                searchScope: chatStore.activeSearchScope,
                onOpenSearchSettings: { selected in
                    settingsSearchProvider = selected
                    openSettingsFromDrawer(initialPage: .searchTools)
                },
                isAttachmentPanelOpen: $isAttachmentPanelOpen,
                isInlineCameraOpen: $isInlineCameraOpen,
                isGenerating: chatStore.isActiveSessionGenerating,
                isImporting: chatStore.importingHistory || !chatStore.historyLoaded
                    || chatStore.activeSessionIsLoading || chatStore.activeSessionLoadFailed,
                allowPressEffect: allowComposerPress,
                onSend: sendMessage,
                isBusyNow: {
                    chatStore.isActiveSessionGenerating || chatStore.importingHistory || !chatStore.historyLoaded
                        || chatStore.activeSessionIsLoading || chatStore.activeSessionLoadFailed
                },
                currentSession: { chatStore.activeSessionId },
                onStop: {
                    speech.stopSpeaking()
                    chatStore.stopGenerating()
                },
                onPickFiles: { showAttachmentFilePicker = true },
                onRequireCredential: { showSettings = true },
                onToast: { chatStore.showToast($0) }
            )
        }
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(!drawerModal)
        .accessibilityHidden(drawerModal)
        .overlay {
            if drawerModal && usesSystemSafeAreaBars {
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea(.container, edges: .bottom)
                    .onTapGesture(perform: onToggleSidebar)
                    .accessibilityHidden(true)
            }
        }
    }

    private func toastPill(_ toast: String) -> some View {
        Text(toast)
            .font(NuwaFont.pill(fontScale))
            .foregroundStyle(Color.nuwaLabelPrimary)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .nuwaGlass(in: Capsule())
            .padding(.top, 8)
            .allowsHitTesting(false)
            .transition(.move(edge: .top).combined(with: .opacity))
            .zIndex(10)
    }

    private func legacyMainSurface(
        session: ChatSession?,
        timeline: ChatStore.ActiveTimeline?,
        hasMessages: Bool,
        sidebarShown: Bool,
        drawerModal: Bool,
        allowComposerPress: Bool,
        topSafe: CGFloat,
        bottomSafe: CGFloat,
        leadingSafe: CGFloat,
        trailingSafe: CGFloat,
        onToggleSidebar: @escaping () -> Void
    ) -> some View {
        ZStack {
            mainContentLayer(
                session: session,
                timeline: timeline,
                hasMessages: hasMessages,
                drawerModal: drawerModal,
                topSafe: topSafe,
                bottomSafe: bottomSafe,
                onToggleSidebar: onToggleSidebar
            )
            .padding(.leading, leadingSafe)
            .padding(.trailing, trailingSafe)

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                bottomComposerBar(
                    drawerModal: drawerModal,
                    allowComposerPress: allowComposerPress,
                    onToggleSidebar: onToggleSidebar
                )
                .padding(.leading, leadingSafe)
                .padding(.trailing, trailingSafe)
                .background(heightReader { height in
                    if height > 0, abs(composerHeight - height) > 0.5 {
                        composerHeight = height
                    }
                })
                .padding(.bottom, bottomSafe)
                .background {
                    if hasMessages {
                        ProgressiveEdgeBlur(edge: .bottom, baseColor: .nuwaChatBackground)
                            .padding(.top, -36)
                    }
                }
            }

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                HoldToTalkAuroraOverlayView(
                    speech: speech,
                    meter: speech.meter,
                    locale: settings.locale,
                    bottomSafeInset: bottomSafe
                )
            }
            .allowsHitTesting(false)

            if drawerModal {
                Color.clear
                    .contentShape(Rectangle())
                    .padding(.top, topSafe + headerHeight)
                    .onTapGesture(perform: onToggleSidebar)
                    .accessibilityHidden(true)
            }

            VStack(spacing: 0) {
                topHeaderBar(
                    hasMessages: hasMessages,
                    sessionTitle: session?.title ?? "",
                    sidebarShown: sidebarShown,
                    drawerModal: drawerModal,
                    onToggleSidebar: onToggleSidebar
                )
                .padding(.leading, leadingSafe)
                .padding(.trailing, trailingSafe)
                .background(heightReader { height in
                    if height > 0, abs(headerHeight - height) > 0.5 {
                        headerHeight = height
                    }
                })
                .padding(.top, topSafe)
                .background {
                    if hasMessages {
                        ProgressiveEdgeBlur(edge: .top, baseColor: .nuwaChatBackground)
                            .padding(.bottom, -32)
                    }
                }

                if let toast = chatStore.toastMessage {
                    toastPill(toast)
                }

                Spacer(minLength: 0)
            }
        }
    }

    private func heightReader(_ onChange: @escaping (CGFloat) -> Void) -> some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { onChange(proxy.size.height) }
                .nuwaOnChange(of: proxy.size.height) { newHeight in
                    onChange(newHeight)
                }
        }
    }

    private func welcomeView(topSafe: CGFloat, bottomSafe: CGFloat) -> some View {
        let activeBinding = studioStore.activeBinding(for: chatStore.activeSessionId)
        let activeChar = activeBinding?.mode == .characterChat ? studioStore.characterById(activeBinding?.characterId) : nil
        let activeGroup = activeBinding?.mode == .creationSession ? studioStore.groupById(activeBinding?.groupId) : nil

        return VStack(spacing: 14) {
            Spacer()
            if let activeChar {
                Button {
                    dismissKeyboardAndPanels()
                    characterStudioEditingCard = activeChar
                    characterStudioCreateNew = false
                    characterStudioAttachGroupId = nil
                    showCharacterStudio = true
                } label: {
                    CharacterAvatarBadgeView(
                        name: activeChar.name,
                        preset: activeChar.avatarPreset,
                        avatarUri: activeChar.avatarUri,
                        size: 64
                    )
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
                .accessibilityIdentifier("nuwa.character.welcomeAvatarButton")

                Text(activeChar.name)
                    .font(NuwaFont.sized(20, weight: .semibold, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)

                if !activeChar.openingGreeting.isEmpty {
                    Text(activeChar.openingGreeting)
                        .font(NuwaFont.sublabel(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .frame(maxWidth: 420)
                } else if !activeChar.combinedPersona.isEmpty {
                    Text(activeChar.combinedPersona)
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            } else if let activeGroup {
                Image(systemName: "folder.fill")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(Color.nuwaBrand)
                Text(activeGroup.name)
                    .font(NuwaFont.sized(20, weight: .semibold, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                if !activeGroup.description.isEmpty {
                    Text(activeGroup.description)
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            } else {
                NuwaChatWelcome(locale: settings.locale, scale: fontScale)
                if let report = chatStore.scaleStartupReport {
                    Text(verbatim: "Scale run")
                        .font(.caption)
                        .accessibilityIdentifier("nuwa.scale.startup")
                        .accessibilityLabel(Text(verbatim: report))
                }
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, usesSystemSafeAreaBars ? 0 : topSafe + headerHeight)
        .padding(.bottom, usesSystemSafeAreaBars ? 0 : bottomSafe + composerHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(perform: dismissKeyboardAndPanels)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nuwa.welcome.container")
    }

    private func messageList(_ timeline: ChatStore.ActiveTimeline, sessionId: UUID, topSafe: CGFloat, bottomSafe: CGFloat) -> some View {
        let messages = timeline.messages
        let versions = timeline.versions
        let last = messages.last
        let session = chatStore.activeSession
        let compactionAfterMessage = timeline.compactionAfterMessage
        let compactingProgress = session.flatMap { chatStore.compactingProgress[$0.id] }
        let activeBinding = studioStore.activeBinding(for: sessionId)
        let isCharacterSession = activeBinding?.mode == .characterChat
        let activeChar = isCharacterSession ? studioStore.characterById(activeBinding?.characterId) : nil
        let charModeKey: String? = isCharacterSession
            ? "\(activeChar?.id ?? "char")_\(activeChar?.updatedAt ?? 0)"
            : nil
        // Keep the request in the store until the compact drawer and search keyboard
        // have yielded the final bounds to the timeline. The sidebar may stay on iPad.
        let deferJump = drawerOpen || wideSidebarSearchFocused || holdKeyboardFreeze
        let jumpToken = chatStore.pendingJumpToken
        return ChatTimeline(
            sessionId: sessionId,
            isAtBottom: $isAtBottom,
            timelineVersion: timeline.version,
            messages: messages,
            versions: versions,
            appearance: ChatTimelineAppearance(
                fontSize: settings.effectiveChatFontSize,
                locale: settings.locale,
                isGenerating: chatStore.isActiveSessionGenerating,
                editingMessageID: editingMessageId,
                disclosureOverrides: disclosureOverrides,
                alwaysExpandThinking: settings.alwaysExpandThinking,
                compactionAfterMessage: compactionAfterMessage,
                compactionExpandedIDs: compactionExpandedIDs,
                compactingProgress: compactingProgress,
                searchBlinkMessageID: searchBlinkMessageId,
                searchBlinkToken: searchBlinkToken,
                characterModeKey: charModeKey,
                extractingMemoryCharacterId: studioStore.extractingMemoryCharacterId,
                invocations: studioStore.invocationsByMessageId,
                pinnedMemoryAnchors: Set((chatStore.activeSession?.fixedMemories ?? []).compactMap {
                    $0.kind == .summary || $0.kind == .message ? $0.sourceMessageIds.last : nil
                })
            ),
            topInset: headerHeight,
            bottomInset: composerHeight,
            topSafeInset: topSafe,
            bottomSafeInset: bottomSafe,
            usesSystemSafeAreaBars: usesSystemSafeAreaBars,
            topCommand: scrollToTopToken,
            disclosureAnchorID: disclosureAnchorID,
            disclosureAnchorToken: disclosureAnchorToken,
            jumpTargetMessageID: deferJump ? nil : chatStore.pendingJumpMessageId,
            jumpTargetToken: jumpToken,
            onJumpHandled: { targetId in
                guard chatStore.activeSessionId == sessionId, chatStore.pendingJumpToken == jumpToken,
                      chatStore.pendingJumpMessageId == targetId else { return }
                let q = chatStore.pendingJumpQuery
                chatStore.consumePendingJump()
                searchBlinkMessageId = targetId
                searchBlinkQuery = q
                searchBlinkToken &+= 1
            },
            streamingCoordinator: streamingCoordinator,
            animateBoundaryJumps: messages.count <= 240,
            latestLabel: settings.locale == .enUS ? "Scroll to latest" : "跳到最新消息",
            pullUpHintLabel: L10n.t("pullUpNewChatHint", locale: settings.locale),
            pullUpReleaseLabel: L10n.t("pullUpNewChatRelease", locale: settings.locale),
            pullUpNewChatEnabled: settings.pullUpNewChatEnabled && !isCharacterSession,
            hapticEnabled: UIDevice.current.userInterfaceIdiom == .phone && settings.hapticFeedbackEnabled,
            onBackgroundTap: dismissKeyboardAndPanels,
            onBeginDragging: {
                if isAttachmentPanelOpen {
                    isAttachmentPanelOpen = false
                }
            },
            onPullUpCreateNewSession: {
                triggerNewChatWithPushAnimation(hasMessages: true)
            }
        ) { message in
            Group {
                if message.id == last?.id && message.isStreaming && chatStore.isActiveSessionGenerating {
                    LiveReplyRow(
                        store: chatStore.liveReply,
                        fallback: message,
                        onUpdate: { streamingCoordinator.onLiveRowUpdated?() }
                    ) { reply in
                        messageRow(
                            message: reply,
                            versionInfo: versions[reply.id],
                            isLast: true,
                            compactionAfter: compactionAfterMessage[reply.id],
                            compactingProgress: compactingProgress
                        )
                    }
                } else {
                    messageRow(
                        message: message,
                        versionInfo: versions[message.id],
                        isLast: message.id == last?.id,
                        compactionAfter: compactionAfterMessage[message.id],
                        compactingProgress: nil
                    )
                }
            }
            .frame(maxWidth: 748)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
#if NUWA_STUDIO_LAB
            .overlay(alignment: .trailing) {
                // A character title alone cannot identify which conversation opened.
                // Include the handled query only on the actual target message.
                if message.role == .assistant {
                    let jump = message.id == searchBlinkMessageId ? searchBlinkQuery : nil
                    Text(verbatim: "✓")
                        .font(.caption)
                        .accessibilityIdentifier("nuwa.studio.reply")
                        .accessibilityLabel(Text(verbatim: message.content + " " + (jump ?? "-")))
                }
            }
#endif
        }
    }

    @ViewBuilder
    private func messageRow(
        message: ChatMessage,
        versionInfo: MessageVersionInfo?,
        isLast: Bool,
        compactionAfter: CompactionSpan?,
        compactingProgress: CompactionProgress?
    ) -> some View {
        let versionInfo = versionInfo ?? MessageVersionInfo(ids: [message.id], index: 0)
        let activeBinding = studioStore.activeBinding(for: chatStore.activeSessionId)
        let isCharacterSession = activeBinding?.mode == .characterChat
        let activeCharacter = isCharacterSession ? studioStore.characterById(activeBinding?.characterId) : nil

        if message.role == .user {
            let isEditing = !isCharacterSession && editingMessageId == message.id
            VStack(alignment: .trailing, spacing: 6) {
                if !message.files.isEmpty {
                    userFilesStrip(message.files, messageID: message.id, sessionID: chatStore.activeSessionId)
                }

                if isEditing {
                    InlineUserMessageEditor(
                        initialText: message.content,
                        hasFiles: !message.files.isEmpty,
                        fontSize: settings.effectiveChatFontSize,
                        locale: settings.locale,
                        isGenerating: chatStore.isActiveSessionGenerating,
                        onCancel: {
                            dismissKeyboard()
                            editingMessageId = nil
                        },
                        onSubmit: { updatedText in
                            dismissKeyboard()
                            speech.stopSpeaking()
                            chatStore.editUserMessage(messageId: message.id, newContent: updatedText, settings: settings)
                            editingMessageId = nil
                        }
                    )
                    .id(message.id)
                } else {
                    if !message.content.isEmpty {
                        HStack {
                            Spacer(minLength: 68)
                            Text(message.content)
                                .font(.system(size: settings.effectiveChatFontSize))
                                .foregroundStyle(Color.nuwaLabelPrimary)
                                .lineSpacing(CGFloat(settings.effectiveChatFontSize) * 0.22)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, ChatBubbleStyle.horizontalPadding)
                                .padding(.vertical, ChatBubbleStyle.verticalPadding)
                                .background(Color.nuwaBubbleFill, in: ChatBubbleStyle.sent)
                                .overlay {
                                    if searchBlinkMessageId == message.id && searchBlinkToken > 0 {
                                        SearchParagraphBlinkOverlay(token: searchBlinkToken, cornerRadius: 18)
                                            .clipShape(ChatBubbleStyle.sent)
                                    }
                                }
                                .modifier(messageActions(for: message.content, message: message))
                                .accessibilityIdentifier("nuwa.message.sentBubble")
                                .frame(maxWidth: ChatBubbleStyle.maxWidth, alignment: .trailing)
                        }
                    }

                    if !isCharacterSession {
                    HStack(spacing: 8) {
                        BranchSwitcherView(
                            versionInfo: versionInfo,
                            locale: settings.locale,
                            onDeleteCurrentBranch: chatStore.isActiveSessionGenerating ? nil : { targetId in
                                speech.stopSpeaking()
                                chatStore.deleteBranch(messageId: targetId, locale: settings.locale)
                            },
                            onPruneOtherBranches: chatStore.isActiveSessionGenerating ? nil : { targetId in
                                speech.stopSpeaking()
                                chatStore.pruneOtherBranches(keeping: targetId, locale: settings.locale)
                            }
                        ) { targetId in
                            chatStore.selectVersion(messageId: targetId)
                        }

                        if !message.content.isEmpty {
                            Button {
                                UIPasteboard.general.string = message.content
                                chatStore.showToast(L10n.t("copied", locale: settings.locale))
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())

                            Button {
                                textSelectionTarget = TextSelectionSheetItem(text: message.content)
                            } label: {
                                SelectTextOutlineIcon(tint: Color.nuwaLabelTertiary, size: 13)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .accessibilityLabel(L10n.t("selectText", locale: settings.locale))
                        }

                        if !chatStore.isActiveSessionGenerating {
                            Button {
                                editingMessageId = message.id
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                        }
                    }
                    }
                }
            }
        } else if isCharacterSession {
            let reply = ReplyPresentation(message)
            VStack(alignment: .leading, spacing: 4) {
            CharacterIMMessageRowView(
                message: message,
                reply: reply,
                character: activeCharacter,
                fontSize: settings.effectiveChatFontSize,
                locale: settings.locale,
                isLast: isLast,
                isGenerating: chatStore.isActiveSessionGenerating,
                searchBlinkQuery: searchBlinkMessageId == message.id ? searchBlinkQuery : nil,
                searchBlinkToken: searchBlinkMessageId == message.id ? searchBlinkToken : 0,
                onTapAvatar: {
                    if let activeCharacter {
                        dismissKeyboardAndPanels()
                        characterStudioEditingCard = activeCharacter
                        characterStudioCreateNew = false
                        characterStudioAttachGroupId = nil
                        showCharacterStudio = true
                    }
                },
                onCopyText: { copied in
                    UIPasteboard.general.string = copied
                    chatStore.showToast(L10n.t("copied", locale: settings.locale))
                },
                onSelectText: { selected in
                    if !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        textSelectionTarget = TextSelectionSheetItem(text: selected)
                    }
                },
                pinned: isFixed(message.id),
                onPinText: pinAction(for: message),
                onEditReply: editReplyAction(for: message),
                onRetry: {
                    requestRegenerate(messageId: message.id, isLast: isLast)
                },
                onOpenSources: { items, hiIdx in
                    searchPanelHighlightIndex = hiIdx
                    searchPanelResults = items
                }
            )
            if versionInfo.count > 1 {
                BranchSwitcherView(
                    versionInfo: versionInfo,
                    locale: settings.locale,
                    onDeleteCurrentBranch: chatStore.isActiveSessionGenerating ? nil : { targetId in
                        speech.stopSpeaking()
                        chatStore.deleteBranch(messageId: targetId, locale: settings.locale)
                    },
                    onPruneOtherBranches: chatStore.isActiveSessionGenerating ? nil : { targetId in
                        speech.stopSpeaking()
                        chatStore.pruneOtherBranches(keeping: targetId, locale: settings.locale)
                    }
                ) { targetId in
                    chatStore.selectVersion(messageId: targetId)
                }
                .padding(.leading, 44)
            }
            }
        } else {
            let refused = message.stopReason == "refusal"
            let reply = ReplyPresentation(message)
            let displayText = reply.answer
            let compactingBeforeReply = isLast && message.isStreaming && compactingProgress != nil && displayText.isEmpty && reply.steps.isEmpty
            let charCalls = studioStore.invocationsByMessageId[message.id.uuidString] ?? []

            VStack(alignment: .leading, spacing: 10) {
                if !charCalls.isEmpty {
                    CharacterInvocationTimelineView(
                        records: charCalls,
                        mayExtractMemory: CharacterCreationService.isCompletedReplyForMemory(message),
                        extractingCharacterId: studioStore.extractingMemoryCharacterId
                    ) { rec in
                        chatStore.extractCharacterMemoriesFromActiveSession(
                            characterId: rec.characterId,
                            invocation: rec,
                            settings: settings
                        )
                    }
                }
                if let recalled = message.recalledMemory, !recalled.roundNumbers.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                        Text(
                            L10n.t("recalledMemoryBadge", locale: settings.locale)
                                .replacingOccurrences(
                                    of: "{rounds}",
                                    with: recalled.roundNumbers.map(String.init).joined(separator: "、")
                                )
                        )
                        .font(NuwaFont.badge(fontScale))
                    }
                    .foregroundStyle(Color.nuwaBrandText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.nuwaBrand.opacity(0.11), in: Capsule())
                }

                if !compactingBeforeReply && (reply.hasDisclosure || !reply.steps.isEmpty) {
                    ReplyProcessView(
                        reply: reply,
                        fontSize: settings.effectiveChatFontSize,
                        locale: settings.locale,
                        expandedOverride: disclosureOverrides[message.id],
                        alwaysExpandThinking: settings.alwaysExpandThinking,
                        onToggleExpanded: { next in
                            var transaction = Transaction(animation: nil)
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                disclosureAnchorID = message.id
                                disclosureAnchorToken += 1
                                disclosureOverrides[message.id] = next
                            }
                        },
                        showResults: {
                            searchPanelHighlightIndex = nil
                            searchPanelResults = $0
                        },
                        onCopyCode: { _ in chatStore.showToast(L10n.t("copied", locale: settings.locale)) }
                    )
                    .id(message.id)
                }

                if !displayText.isEmpty {
                    let answer = MarkdownMessageView(
                        text: displayText,
                        citations: reply.citations,
                        searchSources: reply.sources,
                        fontSize: settings.effectiveChatFontSize,
                        isStreaming: message.isStreaming,
                        searchBlinkQuery: searchBlinkMessageId == message.id ? searchBlinkQuery : nil,
                        searchBlinkToken: searchBlinkMessageId == message.id ? searchBlinkToken : 0,
                        onCopyCode: { _ in chatStore.showToast(L10n.t("copied", locale: settings.locale)) },
                        onTapCitation: { citationNum in
                            let panelList = reply.sources.isEmpty ? reply.results : reply.sources
                            guard !panelList.isEmpty else { return }
                            searchPanelHighlightIndex = citationNum
                            searchPanelResults = panelList
                        }
                    )
                    .equatable()
                    .modifier(messageActions(for: reply.copyAnswer.isEmpty ? displayText : reply.copyAnswer, message: message))
                    if chatStore.scaleStartupReport != nil, message.role == .assistant,
                       message.id == searchBlinkMessageId, let query = searchBlinkQuery,
                       !query.isEmpty, displayText.contains(query) {
                        // Represent the actual rendered answer, never a checkmark at the
                        // far trailing edge of its padded, transformed collection cell.
                        answer.accessibilityRepresentation {
                            Text(verbatim: displayText)
                                .accessibilityLabel(Text(verbatim: query))
                                .accessibilityIdentifier("nuwa.scale.jump")
                        }
                    } else {
                        answer.accessibilityIdentifier("nuwa.message.receivedText")
                    }
                } else if compactingBeforeReply, let progress = compactingProgress {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(
                            progress.total > 1
                                ? L10n.t("replyCompactingContextProgress", locale: settings.locale)
                                    .replacingOccurrences(of: "{done}", with: String(progress.done))
                                    .replacingOccurrences(of: "{total}", with: String(progress.total))
                                : L10n.t("replyCompactingContext", locale: settings.locale)
                        )
                        .font(NuwaFont.sublabel(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                    }
                } else if message.isStreaming && !reply.hasDisclosure && reply.steps.isEmpty {
                    HStack(spacing: 8) {
                        NuwaThinkingSparklesView(
                            size: max(16, min(20, CGFloat(settings.effectiveChatFontSize) * 1.12)),
                            animating: true
                        )
                        Text(L10n.t("thinkingNow", locale: settings.locale))
                            .font(NuwaFont.sublabel(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                    }
                }

                if let error = message.errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(.red)
                        HStack(spacing: 12) {
                            if error.contains("API Key") || error.contains("401") {
                                Button {
                                    settingsInitialPage = .account
                                    showSettings = true
                                } label: {
                                    Text("更换 API Key")
                                        .font(NuwaFont.sized(12, weight: .semibold, scale: fontScale))
                                        .foregroundStyle(Color.nuwaBrandText)
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(NuwaTactileButtonStyle())
                            }
                            if (error.contains("余额不足") || error.contains("402"))
                                && (settings.isRankAIChannelActive || settings.isDeepSeekChannelActive) {
                                Button {
                                    if settings.isRankAIChannelActive {
                                        settingsInitialPage = .balance
                                        showSettings = true
                                    } else if settings.isDeepSeekChannelActive {
                                        openURL(topUpURL)
                                    }
                                } label: {
                                    Text("前往充值")
                                        .font(NuwaFont.sized(12, weight: .semibold, scale: fontScale))
                                        .foregroundStyle(Color.nuwaBrandText)
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(NuwaTactileButtonStyle())
                            }
                            if !chatStore.isActiveSessionGenerating {
                                Button {
                                    requestRegenerate(messageId: message.id, isLast: isLast)
                                } label: {
                                    Text("重试")
                                        .font(NuwaFont.sized(12, weight: .semibold, scale: fontScale))
                                        .foregroundStyle(Color.nuwaBrandText)
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(NuwaTactileButtonStyle())
                                .accessibilityIdentifier("nuwa.message.retry")
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !message.isStreaming {
                    if !refused && !reply.results.isEmpty {
                        SearchSourcesButton(items: reply.results, locale: settings.locale) {
                            searchPanelHighlightIndex = nil
                            searchPanelResults = reply.results
                        }
                    }
                    if !refused && !displayText.isEmpty {
                        if message.replyEdit != nil {
                            EditedReplyLabel(locale: settings.locale, action: editReplyAction(for: message))
                        }
                        Text(settings.locale == .enUS
                            ? "AI-generated content. Verify important information."
                            : "本回答由 AI 生成，内容仅供参考，请仔细甄别")
                            .font(NuwaFont.caption(fontScale).italic())
                            .foregroundStyle(Color.nuwaLabelTertiary)
                    }

                    HStack(spacing: 6) {
                        if !displayText.isEmpty {
                            let plainAnswer = reply.copyAnswer.isEmpty ? displayText : reply.copyAnswer
                            Button {
                                UIPasteboard.general.string = plainAnswer
                                chatStore.showToast(L10n.t("copied", locale: settings.locale))
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                    .frame(width: 30, height: 30)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())

                            Button {
                                textSelectionTarget = TextSelectionSheetItem(text: plainAnswer)
                            } label: {
                                SelectTextOutlineIcon(tint: Color.nuwaLabelTertiary, size: 16)
                                    .frame(width: 30, height: 30)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .accessibilityIdentifier("nuwa.message.selectTextButton")
                            .accessibilityLabel(L10n.t("selectText", locale: settings.locale))

                            if !refused {
                                MessageReadAloudButton(
                                    speech: speech,
                                    messageId: message.id,
                                    text: plainAnswer,
                                    settings: settings
                                )
                            }
                        }

                        if let billingEstimate = ReplyBilling.estimateForMessage(message, settings: settings) {
                            Button {
                                billingSheetTarget = billingEstimate
                            } label: {
                                CoinsOutlineIcon(tint: Color.nuwaLabelTertiary, size: 16)
                                    .frame(width: 30, height: 30)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .accessibilityIdentifier("nuwa.message.billingButton")
                            .accessibilityLabel(L10n.t("replyBillingTitle", locale: settings.locale))
                        }

                        if isLast && message.canContinueReply {
                            Button {
                                speech.stopSpeaking()
                                chatStore.continueReply(messageId: message.id, settings: settings)
                            } label: {
                                Text(L10n.t("continueGen", locale: settings.locale))
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaBrandText)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 28)
                                    .nuwaPillSurface(selected: true)
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                        }

                        BranchSwitcherView(
                            versionInfo: versionInfo,
                            locale: settings.locale,
                            onDeleteCurrentBranch: chatStore.isActiveSessionGenerating ? nil : { targetId in
                                speech.stopSpeaking()
                                chatStore.deleteBranch(messageId: targetId, locale: settings.locale)
                            },
                            onPruneOtherBranches: chatStore.isActiveSessionGenerating ? nil : { targetId in
                                speech.stopSpeaking()
                                chatStore.pruneOtherBranches(keeping: targetId, locale: settings.locale)
                            }
                        ) { targetId in
                            chatStore.selectVersion(messageId: targetId)
                        }

                        Spacer(minLength: 0)

                        if !refused && (message.errorMessage ?? "").isEmpty && !chatStore.isActiveSessionGenerating {
                            Button {
                                requestRegenerate(messageId: message.id, isLast: isLast)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                    .frame(width: 30, height: 30)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .accessibilityIdentifier("nuwa.message.regenerate")
                            .accessibilityLabel(settings.locale == .enUS ? "Regenerate" : "重新生成")
                        }
                    }
                }

                if let span = compactionAfter, let sessionId = chatStore.activeSessionId {
                    CompactionCardView(
                        span: span,
                        locale: settings.locale,
                        isExpanded: compactionExpandedIDs.contains(span.id),
                        onToggleExpanded: { next in
                            var transaction = Transaction(animation: nil)
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                disclosureAnchorID = message.id
                                disclosureAnchorToken += 1
                                if next {
                                    compactionExpandedIDs.insert(span.id)
                                } else {
                                    compactionExpandedIDs.remove(span.id)
                                }
                            }
                        },
                        onSave: { updatedSummary in
                            chatStore.updateCompactionSummary(
                                sessionId: sessionId,
                                spanId: span.id,
                                summary: updatedSummary
                            )
                            chatStore.showToast(L10n.t("compactMemorySavedToast", locale: settings.locale))
                        },
                        onRestore: {
                            compactionExpandedIDs.remove(span.id)
                            chatStore.deleteCompactionSpan(sessionId: sessionId, spanId: span.id)
                            chatStore.showToast(L10n.t("compactMemoryRestoredToast", locale: settings.locale))
                        }
                    )
                    .contextMenu {
                        let draft = FixedMemoryDraft(session: sessionId, entry: .summary(span),
                            existing: chatStore.activeSession?.fixedMemories ?? [])
                        FixedMemoryAction(locale: settings.locale, saved: draft.original != nil) {
                            fixedMemoryTarget = FixedMemoryDraft(session: sessionId, entry: .summary(span),
                                existing: chatStore.activeSession?.fixedMemories ?? [])
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func userFilesStrip(_ files: [FileAttachment], messageID: UUID, sessionID: UUID?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(files.enumerated()), id: \.offset) { index, file in
                    AttachmentThumbnail(file: file, pointSize: 72) { image in
                        if let thumb = image {
                            Button {
                                Task {
                                    if let full = await Task.detached(priority: .userInitiated, operation: {
                                        AttachmentStore.loadLocalImage(for: file)
                                    }).value {
                                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                                            previewImage = full
                                        }
                                    }
                                }
                            } label: {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 72, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .accessibilityIdentifier("nuwa.message.imageThumbnail")
                        } else {
                            HStack(spacing: 6) {
                                Image(systemName: file.isImage ? "photo" : "doc.text.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Color.nuwaBrandText)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.name)
                                        .font(NuwaFont.badge(fontScale))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .lineLimit(1)
                                    Text(AttachmentStore.formatByteSize(file.size))
                                        .font(NuwaFont.sized(10, scale: fontScale))
                                        .foregroundStyle(Color.nuwaLabelTertiary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color.nuwaBubbleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if file.excludeFromMemory == true {
                            Image(systemName: "eye.slash.fill")
                                .font(.caption2)
                                .foregroundStyle(.white)
                                .padding(4)
                                .background(Color.black.opacity(0.65), in: Circle())
                                .accessibilityLabel(Text(settings.locale == .enUS ? "Excluded from memory" : "已排除出记忆"))
                        }
                    }
                    .contextMenu {
                        let exclude = file.excludeFromMemory != true
                        Button {
                            chatStore.setAttachmentMemoryExcluded(exclude, sessionID: sessionID,
                                messageID: messageID, fileIndex: index, fileID: file.id)
                        } label: {
                            Label(settings.locale == .enUS
                                ? (exclude ? "Exclude from future memory" : "Include in future memory")
                                : (exclude ? "从后续历史与压缩中排除" : "允许后续历史与压缩使用"),
                                systemImage: exclude ? "eye.slash" : "eye")
                        }
                        .disabled(chatStore.importingHistory || chatStore.isGenerating || chatStore.draftStore.preparingSend)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func dismissKeyboardAndPanels() {
        if isAttachmentPanelOpen {
            isAttachmentPanelOpen = false
        }
        if isInlineCameraOpen {
            isInlineCameraOpen = false
        }
        dismissKeyboard()
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.isKeyWindow {
                window.endEditing(true)
            }
        }
    }

    private func freezeKeyboardBriefly(duration: Double = 0.38) {
        keyboardFreezeTask?.cancel()
        holdKeyboardFreeze = true
        keyboardFreezeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, duration) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            holdKeyboardFreeze = false
        }
    }

    // SessionDrawerView calls onClose immediately after selecting a destination.
    // Mounting a hosting cell during the compact drawer's spring can leave its
    // accessibility coordinates at an intermediate horizontal translation.
    private func selectFromDrawer(_ destination: DrawerDestination, wide: Bool) {
        if wide {
            pendingDrawerSelection = nil
            applyDrawerDestination(destination)
            return
        }
        guard drawerOpen else { return }
        pendingDrawerSelection = DrawerSelection(destination: destination, origin: chatStore.activeSessionId,
                                                 jumpToken: chatStore.pendingJumpToken, provider: settings.providerGeneration)
    }

    private func applyDrawerDestination(_ destination: DrawerDestination) {
        switch destination {
        case let .session(id, message, query):
            guard chatStore.sessionIndex(for: id) != nil else { return }
            chatStore.selectSession(id, targetMessageId: message, targetQuery: query)
        case let .character(id): chatStore.openCharacterSession(id)
        case let .creation(id): chatStore.startNewCreationSession(groupId: id)
        case .newChat: chatStore.createNewSession(silentIfAlreadyNew: true)
        }
    }

    private func finishDrawerSelection(_ token: UUID) {
        guard let pending = pendingDrawerSelection, pending.token == token else { return }
        pendingDrawerSelection = nil
        guard !drawerOpen, UIApplication.shared.applicationState == .active,
              pending.provider == settings.providerGeneration, pending.origin == chatStore.activeSessionId,
              pending.jumpToken == chatStore.pendingJumpToken, !chatStore.importingHistory else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { applyDrawerDestination(pending.destination) }
    }

    private var legacyDrawerProgress: CGFloat {
        if #available(iOS 17.0, *) { return 0 }
        return drawerOpen ? 1 : 0
    }

    private func closeDrawer() {
        if sidebarSearchFocus.isFocused || sidebarSearchFocus.wasRecentlyDismissed {
            freezeKeyboardBriefly()
        }
        sidebarSearchFocus.isFocused = false
        dismissKeyboard()
        let animation = Animation.interpolatingSpring(mass: 1.0, stiffness: 340, damping: 37)
        guard let token = pendingDrawerSelection?.token else {
            withAnimation(reduceMotion ? nil : animation) { drawerOpen = false }
            return
        }
        if reduceMotion || !UIView.areAnimationsEnabled {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { drawerOpen = false }
            DispatchQueue.main.async { finishDrawerSelection(token) }
        } else if #available(iOS 17.0, *) {
            withAnimation(animation, completionCriteria: .removed) {
                drawerOpen = false
            } completion: {
                DispatchQueue.main.async { finishDrawerSelection(token) }
            }
        } else {
            withAnimation(animation) { drawerOpen = false }
        }
    }

    private func openSettingsFromDrawer(initialPage: SettingsSubpage = .root) {
        settingsInitialPage = initialPage
        let shouldDefer = sidebarSearchFocus.isFocused || sidebarSearchFocus.wasRecentlyDismissed || holdKeyboardFreeze
        if shouldDefer {
            freezeKeyboardBriefly()
            sidebarSearchFocus.isFocused = false
            sidebarSearchFocus.lastDismissedAt = Date()
        }
        dismissKeyboard()
        if shouldDefer {
            DispatchQueue.main.async {
                showSettings = true
            }
        } else {
            showSettings = true
        }
    }

    private func syncProximityShare() {
        let eligible = !drawerOpen
            && !showSettings
            && !showContextMemory
            && !showCharacterStudio
            && !showProjectWorldbookSheet
            && exportingSessionTarget == nil
            && exportingProjectGroupId == nil
            && !settings.showMigrationPrompt
            && previewImage == nil
            && chatStore.pendingIncomingFile == nil
            && !chatStore.isGenerating
            && !chatStore.importingHistory
            && !chatStore.activeSessionIsLoading
            && !chatStore.activeSessionLoadFailed
        let descriptor: ShareableSessionDescriptor? = chatStore.activeSession.flatMap { session in
            guard session.hasLoadedMessages, !session.messages.isEmpty else { return nil }
            return ShareableSessionDescriptor(
                id: session.id,
                title: session.title,
                messageCount: session.messages.count,
                updatedAtTs: session.updatedAt.timeIntervalSince1970
            )
        }
        let store = chatStore
        proximityShareCoordinator.update(descriptor: descriptor, eligible: eligible) { id in
            try await store.sessionForSharing(id)
        }
    }

    private func triggerNewChatWithPushAnimation(hasMessages: Bool) {
        dismissKeyboardAndPanels()
        guard hasMessages, !reduceMotion else {
            chatStore.createNewSession()
            return
        }
        newChatTransitionResetTask?.cancel()
        useNewChatPushTransition = true
        withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.40)) {
            chatStore.createNewSession()
        }
        newChatTransitionResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            useNewChatPushTransition = false
        }
    }

    private func sendMessage() {
        dismissKeyboardAndPanels()
        guard settings.hasChatCredential else {
            showSettings = true
            return
        }
        if speech.isRecording {
            speech.finishRecording()
        }
        speech.stopSpeaking()
        chatStore.sendCurrentDraft(settings: settings)
    }

    private func isFixed(_ id: UUID) -> Bool {
        chatStore.activeSession?.fixedMemories?.contains { $0.kind == .message && $0.sourceMessageIds == [id] } == true
    }

    private func pinAction(for message: ChatMessage) -> ((String) -> Void)? {
        guard !message.isStreaming, message.status != .error, message.stopReason != "refusal",
              let session = chatStore.activeSessionId else { return nil }
        return { text in
            guard chatStore.activeSessionId == session,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let entry = FixedMemory(kind: .message, text: text, sourceMessageIds: [message.id])
            fixedMemoryTarget = FixedMemoryDraft(session: session, entry: entry,
                existing: chatStore.activeSession?.fixedMemories ?? [])
        }
    }

    private func messageActions(for text: String, message: ChatMessage) -> NuwaMessageActions {
        let pin = pinAction(for: message)
        return NuwaMessageActions(text: text, locale: settings.locale, onCopy: { copied in
            UIPasteboard.general.string = copied
            chatStore.showToast(L10n.t("copied", locale: settings.locale))
        }, onSelect: { selected in
            textSelectionTarget = TextSelectionSheetItem(text: selected)
        }, pinned: isFixed(message.id), onPin: pin.map { action in { action(text) } },
           onEditReply: editReplyAction(for: message))
    }

    private func editReplyAction(for message: ChatMessage) -> (() -> Void)? {
        guard message.canEditReply, let session = chatStore.activeSessionId,
              studioStore.activeBinding(for: session)?.mode != .creationSession,
              studioStore.invocationsByMessageId[message.id.uuidString]?.isEmpty != false else { return nil }
        return {
            do {
                let draft = try chatStore.replyEditDraft(session: session, message: message.id)
                dismissKeyboardAndPanels()
                speech.stopSpeaking()
                replyEditTarget = draft
            } catch {
                chatStore.showToast(((error as? ReplyEditError) ?? .changed).message(english: settings.locale == .enUS))
            }
        }
    }

    private func requestRegenerate(messageId: UUID, isLast: Bool) {
        speech.stopSpeaking()
        if chatStore.isGenerating {
            chatStore.regenerateReply(messageId: messageId, settings: settings)
            return
        }
        if !isLast, let messages = chatStore.activeTimeline?.messages {
            let following = Self.countFollowingRoundsAfter(messages: messages, messageId: messageId)
            if following > 0 {
                pendingHistoricalRegenerate = HistoricalRegeneratePrompt(id: messageId, followingRounds: following)
                return
            }
        }
        chatStore.regenerateReply(messageId: messageId, settings: settings)
    }

    static func countFollowingRoundsAfter(messages: [ChatMessage], messageId: UUID) -> Int {
        guard let idx = messages.firstIndex(where: { $0.id == messageId }),
              idx < messages.count - 1
        else { return 0 }
        let userTurns = messages[(idx + 1)...].reduce(0) { $0 + ($1.role == .user ? 1 : 0) }
        return max(1, userTurns)
    }
}

/// 记录侧边栏搜索框当前焦点状态及最近失焦时间戳的引用盒子，供抽屉收起或跳转设置页时判断是否需要短暂冻结键盘布局。
private final class SidebarSearchFocusBox {
    var isFocused = false
    var lastDismissedAt: Date?

    var wasRecentlyDismissed: Bool {
        guard let lastDismissedAt else { return false }
        return Date().timeIntervalSince(lastDismissedAt) < 0.45
    }
}

private enum DrawerHaptics {
    @MainActor static let impact = UIImpactFeedbackGenerator(style: .light)
}

/// Before SwiftUI's animation completion API, follow the same spring until its
/// remaining translation is smaller than a physical pixel. A stale token cannot
/// activate a session after another selection or a cancelled drawer transition.
private struct LegacyDrawerCompletion: AnimatableModifier {
    var progress: CGFloat
    let token: UUID?
    let onClosed: (UUID) -> Void

    var animatableData: CGFloat {
        get { progress }
        set {
            progress = newValue
            if #available(iOS 17.0, *) { return }
            guard let token, abs(newValue) < 0.0005 else { return }
            let complete = onClosed
            DispatchQueue.main.async { complete(token) }
        }
    }

    func body(content: Content) -> some View { content }
}

/// 响应式聊天抽屉容器：宽屏（≥680pt）呈现并排分栏，紧凑屏呈现带视差缩放、临界阻尼速度承接（`damping: 37`）与延迟 420ms 卸载非可见侧栏的侧滑抽屉。
private struct ChatDrawerLayout<Sidebar: View, Surface: View>: View {
    let size: CGSize
    let drawerWidth: CGFloat
    let wide: Bool
    let wideOpen: Bool
    @Binding var compactOpen: Bool
    let gestureEnabled: Bool
    let hapticEnabled: Bool
    let dismissKeyboard: () -> Void
    @ViewBuilder let sidebar: Sidebar
    @ViewBuilder let surface: Surface

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaVisualTier) private var visualTier
    @State private var dragOffset: CGFloat?
    @State private var dismissedKeyboardForDrag = false
    @State private var keepSidebarMounted = false
    @State private var unmountSidebarTask: Task<Void, Never>?

    private func drawerSpring(initialVelocity: Double = 0) -> Animation? {
        guard !reduceMotion else { return nil }
        let clamped = max(-18, min(18, initialVelocity))
        // Critically damped (2 * sqrt(340) ≈ 36.9) with continuous finger velocity handoff:
        // glides seamlessly from finger release with zero mid-air braking and zero left-bezel overshoot.
        return .interpolatingSpring(mass: 1.0, stiffness: 340, damping: 37, initialVelocity: clamped)
    }

    var body: some View {
        Group {
            if #available(iOS 18.0, *) {
                layers.gesture(
                    ChatDrawerPan(
                        enabled: !wide && gestureEnabled,
                        canBegin: { canBeginDrag(at: $0, moving: $1) },
                        onChange: updateDrag,
                        onEnd: finishDrag,
                        onCancel: cancelDrag
                    )
                )
            } else {
                layers.background(
                    LegacyDrawerPanInstaller(
                        enabled: !wide && gestureEnabled,
                        canBegin: { canBeginDrag(at: $0, moving: $1) },
                        onChange: updateDrag,
                        onEnd: finishDrag,
                        onCancel: cancelDrag
                    )
                    .allowsHitTesting(false)
                )
            }
        }
        .nuwaOnChange(of: compactOpen) { isOpen in
            if isOpen {
                unmountSidebarTask?.cancel()
                unmountSidebarTask = nil
                if !keepSidebarMounted { keepSidebarMounted = true }
            } else if dragOffset == nil {
                scheduleSidebarUnmount()
            }
            guard !wide, hapticEnabled else { return }
            DrawerHaptics.impact.impactOccurred(intensity: 0.85)
        }
    }

    private func scheduleSidebarUnmount() {
        unmountSidebarTask?.cancel()
        unmountSidebarTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled, !compactOpen, dragOffset == nil else { return }
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                keepSidebarMounted = false
            }
        }
    }

    private var layers: some View {
        let open = wide ? wideOpen : compactOpen
        let shouldRenderSidebar = wide ? open : (open || dragOffset != nil || keepSidebarMounted)
        let inset = wide && open ? drawerWidth : 0
        let surfaceWidth = max(0, size.width - inset)
        let offset = wide ? inset : dragOffset ?? (compactOpen ? drawerWidth : 0)
        let progress: CGFloat = wide ? 0 : (drawerWidth > 0 ? min(1, max(0, offset / drawerWidth)) : 0)
        let isSmooth = visualTier == .smooth
        let parallax: CGFloat = isSmooth ? 16 : 24
        let cardScale: CGFloat = (wide || isSmooth) ? 1 : (1 - 0.055 * progress)
        let cornerRadius: CGFloat = (wide || isSmooth) ? 0 : 28 * progress
        let cardShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let borderOpacity = wide ? 0 : min(1, Double(progress) * 6)
        let scrimOpacity = wide ? 0 : (colorScheme == .dark ? 0.34 : 0.14) * Double(progress)

        let showVisualCard = !wide && !isSmooth && progress > 0.001

        return ZStack(alignment: .leading) {
            if shouldRenderSidebar {
                sidebar
                    .frame(width: drawerWidth, height: size.height)
                    .clipped()
                    .offset(x: wide ? 0 : (progress - 1) * parallax)
                    .opacity(wide ? 1 : (isSmooth ? 1 : (0.35 + 0.65 * Double(progress))))
                    .allowsHitTesting(open)
                    .accessibilityHidden(!open)
                    .transition(
                        wide
                            ? .identity
                            : .asymmetric(
                                insertion: .offset(x: -parallax),
                                removal: .identity
                            )
                    )
            }

            // Single stable structural surface branch across `.smooth` and `.visual` so switching
            // Visual Mode never tears down TimelineCollectionView, and zero offscreen shadow/stroke
            // layers render while scrolling with the drawer closed (`progress == 0`).
            surface
                .frame(width: surfaceWidth, height: size.height)
                .background(Color.nuwaChatBackground)
                .clipShape(cardShape)
                .overlay(alignment: .leading) {
                    if isSmooth && borderOpacity > 0.001 {
                        Rectangle()
                            .fill(Color.nuwaControlBorder)
                            .frame(width: 0.75)
                            .opacity(borderOpacity)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if isSmooth && scrimOpacity > 0.001 {
                        Color.black
                            .opacity(scrimOpacity)
                            .allowsHitTesting(false)
                    } else if showVisualCard {
                        cardShape
                            .strokeBorder(
                                colorScheme == .dark
                                    ? Color.white.opacity(0.08 * Double(progress))
                                    : Color.black.opacity(0.06 * Double(progress)),
                                lineWidth: 0.75
                            )
                            .opacity(borderOpacity)
                            .allowsHitTesting(false)
                    }
                }
                .background {
                    if showVisualCard {
                        cardShape
                            .fill(Color.nuwaChatBackground)
                            .shadow(
                                color: Color.black.opacity((colorScheme == .dark ? 0.42 : 0.10) * Double(progress)),
                                radius: 18 * progress,
                                x: -6 * progress,
                                y: 0
                            )
                            .opacity(borderOpacity)
                            .allowsHitTesting(false)
                    }
                }
                .scaleEffect(cardScale, anchor: .leading)
                .nuwaGeometryGroup()
                .position(x: offset + surfaceWidth / 2, y: size.height / 2)
        }
        .frame(width: size.width, height: size.height)
        .nuwaOnChange(of: wide) { _ in dragOffset = nil }
        .nuwaOnChange(of: gestureEnabled) { enabled in
            if !enabled { cancelDrag() }
        }
    }

    private func canBeginDrag(at start: CGPoint, moving direction: CGPoint, edgeOnly: Bool = false) -> Bool {
        guard !wide, gestureEnabled, drawerWidth > 0,
              abs(direction.x) > abs(direction.y) * 1.25 else { return false }
        if compactOpen { return direction.x < 0 }
        return direction.x > 0 && (edgeOnly ? (0..<36).contains(start.x) : start.x >= 0)
    }

    private func updateDrag(_ translation: CGFloat) {
        if dragOffset == nil {
            dismissedKeyboardForDrag = false
            unmountSidebarTask?.cancel()
            unmountSidebarTask = nil
            if !keepSidebarMounted { keepSidebarMounted = true }
            if hapticEnabled {
                DrawerHaptics.impact.prepare()
            }
        }
        if !dismissedKeyboardForDrag && compactOpen && translation < -4 {
            dismissedKeyboardForDrag = true
            dismissKeyboard()
        }
        let start = compactOpen ? drawerWidth : 0
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dragOffset = min(drawerWidth, max(0, start + translation))
        }
    }

    private func finishDrag(_ translation: CGFloat, _ predictedTranslation: CGFloat) {
        guard let activeDrag = dragOffset, drawerWidth > 0 else { return }
        dismissedKeyboardForDrag = false
        let start = compactOpen ? 1.0 : 0
        let current = start + translation / drawerWidth
        let predicted = start + predictedTranslation / drawerWidth
        let open = compactOpen
            ? !(current < 0.72 || (current < 0.86 && predicted < 0.55))
            : current > 0.28 || (current > 0.14 && predicted > 0.45)
        if open != compactOpen { dismissKeyboard() }
        let targetOffset: CGFloat = open ? drawerWidth : 0
        let distance = targetOffset - activeDrag
        let vx = (predictedTranslation - translation) / 0.2
        let unitVelocity = abs(distance) > 1 ? Double(vx / distance) : 0
        withAnimation(drawerSpring(initialVelocity: unitVelocity)) {
            compactOpen = open
            dragOffset = nil
        }
        if !open {
            scheduleSidebarUnmount()
        }
    }

    private func cancelDrag() {
        dismissedKeyboardForDrag = false
        guard dragOffset != nil else { return }
        withAnimation(drawerSpring()) { dragOffset = nil }
        if !compactOpen {
            scheduleSidebarUnmount()
        }
    }
}

/// 面向 iOS 15–17 的 UIKit `UIPanGestureRecognizer` 抽屉手势桥接器：在 `gestureRecognizerShouldBegin` 中同步拒绝点击与纵向滚动，彻底规避早期 SwiftUI `DragGesture` 吞噬按钮点击的缺陷。
private struct LegacyDrawerPanInstaller: UIViewRepresentable {
    let enabled: Bool
    let canBegin: (CGPoint, CGPoint) -> Bool
    let onChange: (CGFloat) -> Void
    let onEnd: (CGFloat, CGFloat) -> Void
    let onCancel: () -> Void

    func makeUIView(context: Context) -> LegacyDrawerPanHostProbeView {
        let view = LegacyDrawerPanHostProbeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.configure(
            enabled: enabled,
            canBegin: canBegin,
            onChange: onChange,
            onEnd: onEnd,
            onCancel: onCancel
        )
        return view
    }

    func updateUIView(_ uiView: LegacyDrawerPanHostProbeView, context: Context) {
        uiView.configure(
            enabled: enabled,
            canBegin: canBegin,
            onChange: onChange,
            onEnd: onEnd,
            onCancel: onCancel
        )
    }

    static func dismantleUIView(_ uiView: LegacyDrawerPanHostProbeView, coordinator: ()) {
        uiView.detachPan()
    }
}

/// 向上攀爬响应链至 `ChatView` 根宿主视图并安装水平抽屉拖拽手势的零交互探测视图，支持在水平拖拽确认瞬间主动取消并行的 `UIScrollView` 纵向滚动手势。
private final class LegacyDrawerPanHostProbeView: UIView, UIGestureRecognizerDelegate {
    private struct WeakScrollPan {
        weak var recognizer: UIPanGestureRecognizer?
    }

    private lazy var pan: UIPanGestureRecognizer = {
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        recognizer.maximumNumberOfTouches = 1
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.cancelsTouchesInView = true
        recognizer.delegate = self
        return recognizer
    }()

    private weak var attachedHost: UIView?
    private var simultaneousScrollPans: [WeakScrollPan] = []
    private var isPanEnabled = true
    private var canBegin: ((CGPoint, CGPoint) -> Bool)?
    private var onChange: ((CGFloat) -> Void)?
    private var onEnd: ((CGFloat, CGFloat) -> Void)?
    private var onCancel: (() -> Void)?

    func configure(
        enabled: Bool,
        canBegin: @escaping (CGPoint, CGPoint) -> Bool,
        onChange: @escaping (CGFloat) -> Void,
        onEnd: @escaping (CGFloat, CGFloat) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.isPanEnabled = enabled
        self.canBegin = canBegin
        self.onChange = onChange
        self.onEnd = onEnd
        self.onCancel = onCancel
        pan.isEnabled = enabled
        attachPanIfNeeded()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachPanIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detachPan()
        } else {
            attachPanIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil && attachedHost == nil {
            attachPanIfNeeded()
        }
    }

    /// Walks up the responder chain to the root `UIHostingController.view` of `ChatView`
    /// so `pan` sits in the true ancestor chain of every subview (timeline, welcome screen, and drawer).
    private func resolveHostingRootView() -> UIView? {
        var responder: UIResponder? = superview
        var topVC: UIViewController?
        while let current = responder {
            if let vc = current as? UIViewController, vc.view.window != nil {
                topVC = vc
            }
            responder = current.next
        }
        return topVC?.view ?? window
    }

    private func attachPanIfNeeded() {
        guard window != nil, let target = resolveHostingRootView() else { return }
        if attachedHost !== target {
            detachPan()
            target.addGestureRecognizer(pan)
            attachedHost = target
        }
        pan.isEnabled = isPanEnabled
    }

    func detachPan() {
        pan.view?.removeGestureRecognizer(pan)
        attachedHost = nil
        simultaneousScrollPans.removeAll()
    }

    private func cancelSimultaneousScrollPans() {
        for entry in simultaneousScrollPans {
            guard let scrollPan = entry.recognizer,
                  scrollPan.state == .began || scrollPan.state == .changed
            else { continue }
            scrollPan.isEnabled = false
            scrollPan.isEnabled = true
        }
        simultaneousScrollPans.removeAll()
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let host = recognizer.view else { return }
        let dx = recognizer.translation(in: host).x
        switch recognizer.state {
        case .began:
            cancelSimultaneousScrollPans()
            onChange?(dx)
        case .changed:
            onChange?(dx)
        case .ended:
            simultaneousScrollPans.removeAll()
            let vx = recognizer.velocity(in: host).x
            onEnd?(dx, dx + vx * 0.2)
        case .cancelled, .failed:
            simultaneousScrollPans.removeAll()
            onCancel?()
        default:
            break
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        guard isPanEnabled,
              let host = pan.view,
              let canBegin
        else { return false }
        let translation = pan.translation(in: host)
        let location = pan.location(in: host)
        let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        return canBegin(start, translation)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard isPanEnabled else { return false }
        simultaneousScrollPans.removeAll { $0.recognizer == nil }
        var view = touch.view
        while let current = view {
            if current is UIControl || current is UITextField || ((current as? UITextView)?.isEditable == true && current.isFirstResponder) {
                return false
            }
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled {
                let horizontalInsets = scroll.adjustedContentInset.left + scroll.adjustedContentInset.right
                if scroll.alwaysBounceHorizontal ||
                    scroll.contentSize.width + horizontalInsets > scroll.bounds.width + 1 {
                    return false
                }
            }
            if current === gestureRecognizer.view { break }
            view = current.superview
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if let scrollPan = otherGestureRecognizer as? UIPanGestureRecognizer, scrollPan.view is UIScrollView {
            if !simultaneousScrollPans.contains(where: { $0.recognizer === scrollPan }) {
                simultaneousScrollPans.append(WeakScrollPan(recognizer: scrollPan))
            }
            return true
        }
        // Allow SwiftUI's internal press/tap gesture recognizer on `_UIHostingView` to coexist during
        // `touchesBegan` on iOS 15 so it cannot prematurely fail our horizontal drawer pan before movement.
        if !(otherGestureRecognizer is UIPanGestureRecognizer) && !(otherGestureRecognizer is UILongPressGestureRecognizer) {
            return true
        }
        return false
    }
}

/// 面向 iOS 18+ 原生 `UIGestureRecognizerRepresentable` 的紧凑屏水平抽屉拖拽手势实现。
@available(iOS 18.0, *)
private struct ChatDrawerPan: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let canBegin: (CGPoint, CGPoint) -> Bool
    let onChange: (CGFloat) -> Void
    let onEnd: (CGFloat, CGFloat) -> Void
    let onCancel: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, canBegin: canBegin)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.isEnabled = enabled
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.canBegin = canBegin
        pan.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let dx = context.converter.localTranslation?.x ?? 0
        switch pan.state {
        case .began:
            context.coordinator.cancelSimultaneousScrollPans()
            onChange(dx)
        case .changed:
            onChange(dx)
        case .ended:
            context.coordinator.clearSimultaneousScrollPans()
            let velocity = context.converter.localVelocity?.x ?? 0
            onEnd(dx, dx + velocity * 0.2)
        case .cancelled, .failed:
            context.coordinator.clearSimultaneousScrollPans()
            onCancel()
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private struct WeakScrollPan {
            weak var recognizer: UIPanGestureRecognizer?
        }

        let converter: CoordinateSpaceConverter
        var canBegin: (CGPoint, CGPoint) -> Bool
        private var simultaneousScrollPans: [WeakScrollPan] = []

        init(converter: CoordinateSpaceConverter, canBegin: @escaping (CGPoint, CGPoint) -> Bool) {
            self.converter = converter
            self.canBegin = canBegin
        }

        func cancelSimultaneousScrollPans() {
            for box in simultaneousScrollPans {
                guard let pan = box.recognizer, pan.isEnabled else { continue }
                pan.isEnabled = false
                pan.isEnabled = true
            }
            simultaneousScrollPans.removeAll()
        }

        func clearSimultaneousScrollPans() {
            simultaneousScrollPans.removeAll()
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let translation = converter.localTranslation else { return false }
            let location = converter.localLocation
            return canBegin(CGPoint(x: location.x - translation.x, y: location.y - translation.y), translation)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            simultaneousScrollPans.removeAll()
            var view = touch.view
            while let current = view {
                if current is UIControl || current is UITextField || (current as? UITextView)?.isEditable == true {
                    return false
                }
                if let scroll = current as? UIScrollView, scroll.isScrollEnabled {
                    let horizontalInsets = scroll.adjustedContentInset.left + scroll.adjustedContentInset.right
                    if scroll.alwaysBounceHorizontal ||
                        scroll.contentSize.width + horizontalInsets > scroll.bounds.width + 1 {
                        return false
                    }
                }
                if current === gesture.view { break }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(
            _ gesture: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGesture: UIGestureRecognizer
        ) -> Bool {
            if let scrollPan = otherGesture as? UIPanGestureRecognizer, scrollPan.view is UIScrollView {
                if !simultaneousScrollPans.contains(where: { $0.recognizer === scrollPan }) {
                    simultaneousScrollPans.append(WeakScrollPan(recognizer: scrollPan))
                }
                return true
            }
            return false
        }
    }
}

/// 局部隔离订阅 `LiveReplyStore` 的流式末尾消息行包装器：仅刷新正在流式输出的最后一行并通知时间线合并贴底，避免牵连历史行重绘。
private struct LiveReplyRow<Content: View>: View {
    @ObservedObject var store: LiveReplyStore
    let fallback: ChatMessage
    let onUpdate: () -> Void
    @ViewBuilder let content: (ChatMessage) -> Content

    var body: some View {
        content(store.message?.id == fallback.id ? store.message ?? fallback : fallback)
            .transaction { $0.animation = nil }
            .nuwaOnChange(of: store.revision) { _ in
                onUpdate()
            }
    }
}
// MARK: - Isolated Floating Liquid Glass Header

/// 悬浮液态玻璃顶栏：承载侧边栏开关、会话标题（双击回顶/角色对方正在输入提示）、四色上下文压力圆环、朗读静音开关及新建会话快捷键（`Cmd+N`）。
private struct ChatHeaderView: View {
    @ObservedObject var chatStore: ChatStore
    @ObservedObject var speech: SpeechService
    @ObservedObject var settings: SettingsStore
    let hasMessages: Bool
    let sessionTitle: String
    var isCharacterSession: Bool = false
    let sidebarShown: Bool
    let drawerModal: Bool
    let onOpenDrawer: () -> Void
    let onOpenContextMemory: () -> Void
    let onScrollToTop: () -> Void
    let onCreateNewSession: () -> Void
    let onToast: (String) -> Void

    @Environment(\.nuwaFontScale) private var fontScale

    private func actionWidth(includingContext: Bool) -> CGFloat {
        let baseCount: Int = isCharacterSession ? 1 : 2
        let slots: Int = includingContext ? baseCount + 1 : baseCount
        let gaps: Int = (slots - 1) * 2
        return CGFloat(8 + slots * 36 + gaps)
    }

    var body: some View {
        // A first reply commits without adding a row or changing a character's title.
        // Observe the live session here so the controls follow that same revision.
        let contextStats = chatStore.activeTimeline?.contextStats
        let compactProgress = chatStore.activeSessionId.flatMap { chatStore.compactingProgress[$0] }
        let autoCompactEnabled = chatStore.activeSession?.autoCompact == true
        let showContext = contextStats?.showsSessionSettings(
            character: isCharacterSession, automatic: autoCompactEnabled, compacting: compactProgress != nil
        ) == true
        HStack(spacing: 10) {
            Button(action: onOpenDrawer) {
                VStack(alignment: .leading, spacing: 5.5) {
                    Capsule().frame(width: 16, height: 1.7)
                    Capsule().frame(width: 10, height: 1.7)
                }
                .foregroundStyle(Color.nuwaLabelPrimary)
                .frame(width: 42, height: 42)
                .nuwaGlass(in: Circle(), interactive: true)
                .contentShape(Circle())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
            .accessibilityIdentifier("nuwa.header.drawerButton")
            .accessibilityLabel(settings.locale == .enUS
                ? (sidebarShown ? "Hide sidebar" : "Show sidebar")
                : (sidebarShown ? "隐藏边栏" : "打开边栏"))

            if hasMessages {
                let displayTitle = sessionTitle.isEmpty ? L10n.t("untitledChat", locale: settings.locale) : sessionTitle
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle)
                        .font(NuwaFont.navTitle(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .lineLimit(1)
                        .accessibilityIdentifier("nuwa.header.title")
                    if isCharacterSession && chatStore.isActiveSessionGenerating {
                        Text(settings.locale == .enUS ? "Typing..." : "对方正在输入...")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                            .lineLimit(1)
                    }
                }
                // Attach the gesture to the title itself, before expanding its layout slot.
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: onScrollToTop)
                .accessibilityAction(named: Text(settings.locale == .enUS ? "Scroll to top" : "回到顶部"), onScrollToTop)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(!drawerModal)
                .accessibilityHidden(drawerModal)
            } else {
                Spacer(minLength: 0)
            }

            HStack(spacing: 2) {
                if showContext, let stats = contextStats {
                    ContextStatusTriggerButton(
                        stats: stats,
                        compactProgress: compactProgress,
                        locale: settings.locale,
                        onTap: onOpenContextMemory
                    )
                }

                Button {
                    if speech.isSpeaking {
                        speech.stopSpeaking()
                        settings.ttsMuted = true
                    } else {
                        settings.ttsMuted.toggle()
                        onToast(settings.ttsMuted ? "已静音朗读" : "已取消朗读静音")
                    }
                } label: {
                    Image(systemName: (speech.isSpeaking || !settings.ttsMuted) ? "speaker.wave.2" : "speaker.slash")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(speech.isSpeaking ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                .accessibilityIdentifier("nuwa.header.ttsButton")
                .accessibilityLabel("朗读开关")

                if !isCharacterSession {
                    Button(action: onCreateNewSession) {
                        Image(systemName: "plus.bubble")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                    .keyboardShortcut("n", modifiers: .command)
                    .accessibilityIdentifier("nuwa.header.newChatButton")
                    .accessibilityLabel(L10n.t("newChat", locale: settings.locale))
                }
            }
            .padding(.horizontal, 4)
            .frame(width: actionWidth(includingContext: showContext), height: 42)
            .background {
                Color.clear
                    .nuwaGlass(in: Capsule(), interactive: false)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // Rebuild the interaction region when the first reply adds a button.
            .id((isCharacterSession ? 2 : 0) + (showContext ? 1 : 0))
            .zIndex(1)
            .allowsHitTesting(!drawerModal)
            .accessibilityHidden(drawerModal)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}

// MARK: - Isolated Composer Container (Typing & Audio Level NEVER Trigger ChatView Re-renders!)

/// 局部隔离订阅 `DraftStore` 与 `SpeechService` 的输入栏容器：将文本键入、草稿附件变化与按住说话状态与 `ChatView` 主视图解耦。
private struct ChatComposerContainer: View {
    @ObservedObject var draftStore: DraftStore
    @ObservedObject var settings: SettingsStore
    @ObservedObject var speech: SpeechService
    let sessionId: UUID?
    let searchScope: WebSearchScope
    let onOpenSearchSettings: (WebSearchProvider) -> Void
    @State private var searchConsent: SearchConsent?
    @Binding var isAttachmentPanelOpen: Bool
    @Binding var isInlineCameraOpen: Bool
    let isGenerating: Bool
    let isImporting: Bool
    let allowPressEffect: Bool
    let onSend: () -> Void
    let isBusyNow: () -> Bool
    let currentSession: () -> UUID?
    let onStop: () -> Void
    let onPickFiles: () -> Void
    let onRequireCredential: () -> Void
    let onToast: (String) -> Void

    private var textBinding: Binding<String> {
        Binding(
            get: { draftStore.draft(for: sessionId).text },
            set: { draftStore.setText($0, for: sessionId) }
        )
    }

    var body: some View {
        let currentDraft = draftStore.draft(for: sessionId)
        ChatComposerView(
            text: textBinding,
            attachments: currentDraft.attachments,
            sessionID: sessionId,
            providerID: settings.providerGeneration,
            thinkingEnabled: $settings.thinkingEnabled,
            searchEnabled: settings.searchIsOn(in: searchScope),
            searchProvider: settings.searchProvider,
            onToggleSearch: toggleSearch,
            onSelectSearch: selectSearch,
            onSearchSettings: { onOpenSearchSettings(settings.searchProvider) },
            isAttachmentPanelOpen: $isAttachmentPanelOpen,
            isInlineCameraOpen: $isInlineCameraOpen,
            locale: settings.locale,
            hasActiveCredential: settings.hasChatCredential,
            canSend: draftStore.canSend(for: sessionId, isBusy: isImporting || isGenerating),
            isGenerating: isGenerating,
            isRecording: speech.isRecording,
            isTranscribing: speech.isTranscribing,
            isHoldToTalk: speech.isHoldToTalk,
            hapticFeedbackEnabled: UIDevice.current.userInterfaceIdiom == .phone && settings.hapticFeedbackEnabled,
            allowPressEffect: allowPressEffect,
            isBusyNow: {
                isBusyNow() || speech.isRecording || speech.isTranscribing
            },
            onSend: onSend,
            onStop: onStop,
            onStartHoldVoice: {
                guard !isBusyNow(), !speech.isRecording, !speech.isTranscribing else { return }
                guard settings.hasChatCredential else {
                    onRequireCredential()
                    return
                }
                let ticket = draftStore.beginVoiceInput(for: sessionId)
                let provider = settings.providerGeneration
                speech.startHoldRecording(settings: settings) { transcript in
                    guard settings.providerGeneration == provider,
                          draftStore.acceptVoiceInput(transcript, ticket: ticket, activeSession: currentSession()) else { return }
                    if draftStore.canSend(for: sessionId, isBusy: isBusyNow()) { onSend() }
                }
            },
            onHoldCancelChange: { speech.setHoldCanceling($0) },
            onReleaseHoldVoice: { speech.releaseHoldRecording() },
            beginPhotoSelection: {
                let selection = AttachmentRequestContext(settings: settings)
                return draftStore.beginPhotoSelection(for: sessionId, onToast: onToast) { data, fileName, assetId in
                    draftStore.addFile(
                        data: data, fileName: fileName, isImage: true, sourcePhotoAssetId: assetId,
                        selectedContext: selection, for: sessionId, settings: settings, onToast: onToast
                    )
                }
            },
            onPickFiles: onPickFiles,
            onRetryAttachment: { fileId in
                draftStore.retryAttachment(fileId: fileId, for: sessionId, settings: settings, onToast: onToast)
            },
            onRemoveAttachment: { fileId in
                draftStore.removeAttachment(fileId: fileId, for: sessionId)
            },
            onRequireCredential: onRequireCredential,
            onToast: onToast
        )
        .nuwaOnChange(of: speech.errorMessage) { newError in
            if let newError { onToast(newError) }
        }
        .nuwaOnChange(of: searchScope) { _ in searchConsent = nil }
        .alert(item: $searchConsent) { approval in
            let en = settings.locale == .enUS
            return Alert(title: Text(en ? "Enable Search in this chat?" : "在本会话开启智能搜索？"),
                message: Text(approval.detail),
                primaryButton: .default(Text(en ? "Enable" : "开启")) {
                    guard settings.searchGeneration == approval.id, searchScope == approval.scope else { return }
                    settings.setSearch(true, in: searchScope)
                }, secondaryButton: .cancel(Text(en ? "Cancel" : "取消")))
        }
    }

    private struct SearchConsent: Identifiable {
        let id: UUID
        let scope: WebSearchScope
        let detail: String
    }

    private func selectSearch(_ provider: WebSearchProvider) {
        guard provider == .native || settings.savedSearchProfile(provider) != nil else {
            onOpenSearchSettings(provider)
            return
        }
        guard provider != settings.searchProvider else { return }
        settings.selectSearchProvider(provider)
        let en = settings.locale == .enUS
        let name = provider.label(english: en)
        onToast(en ? "\(name) selected. Tap Search to enable it." : "已选择\(name)，轻点「智能搜索」开启。")
    }

    private func toggleSearch() {
        let provider = settings.searchProvider
        let active = settings.searchIsOn(in: searchScope)
        if active || (provider == .native && searchScope.binding == nil) {
            withAnimation(.easeInOut(duration: 0.16)) { settings.setSearch(!active, in: searchScope) }
            return
        }
        let en = settings.locale == .enUS
        let detail: String
        if provider == .native {
            detail = en ? "The current model channel may use role-play context to search the web. Leaving this chat turns search off."
                : "当前模型渠道可能根据角色对话内容联网检索。离开本会话后自动关闭。"
        } else {
            guard let profile = settings.savedSearchProfile(provider), let url = try? profile.validatedURL() else {
                onOpenSearchSettings(provider)
                return
            }
            let name = provider == .custom ? (url.host ?? provider.label(english: en)) : provider.label(english: en)
            detail = en ? "While enabled, \(name) receives the text of each question you send or retry, up to 400 characters. No attachments, chat history, role cards or memories are added. Separate fees may apply. Leaving this chat turns search off."
                : "开启期间，会把每次发送或重试的问题正文交给\(name)检索，限 400 字。不附加文件、历史、角色卡或记忆，可能单独计费。离开本会话后自动关闭。"
        }
        searchConsent = SearchConsent(id: settings.searchGeneration, scope: searchScope, detail: detail)
    }
}

// MARK: - Isolated Inline User Message Editor (Zero ChatView / UIHostingConfiguration Rebuilds While Typing!)

/// 消息行内嵌的用户历史提问编辑器：在组件内部持有独立 `@State draftText`，确保编辑打字期间零触发外层 `ChatView` 或 `UIHostingConfiguration` 重建。
private struct InlineUserMessageEditor: View {
    let initialText: String
    let hasFiles: Bool
    let fontSize: Double
    let locale: AppLocale
    let isGenerating: Bool
    let onCancel: () -> Void
    let onSubmit: (String) -> Void

    @State private var draftText: String
    @FocusState private var isFocused: Bool
    @State private var legacyFocused = false
    @Environment(\.nuwaFontScale) private var fontScale

    init(
        initialText: String,
        hasFiles: Bool,
        fontSize: Double,
        locale: AppLocale,
        isGenerating: Bool,
        onCancel: @escaping () -> Void,
        onSubmit: @escaping (String) -> Void
    ) {
        self.initialText = initialText
        self.hasFiles = hasFiles
        self.fontSize = fontSize
        self.locale = locale
        self.isGenerating = isGenerating
        self.onCancel = onCancel
        self.onSubmit = onSubmit
        _draftText = State(initialValue: initialText)
    }

    var body: some View {
        let canSaveEdit = !isGenerating && (!draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasFiles)
        VStack(alignment: .trailing, spacing: 10) {
            if #available(iOS 16.0, *) {
                TextField("修改提问内容", text: $draftText, axis: .vertical)
                    .focused($isFocused)
                    .lineLimit(1...8)
                    .font(.system(size: fontSize))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                NuwaLegacyMultilineTextField(
                    placeholder: "修改提问内容",
                    text: $draftText,
                    uiFont: UIFont.systemFont(ofSize: CGFloat(fontSize)),
                    minLines: 1,
                    maxLines: 8,
                    isFocused: $legacyFocused
                )
                .padding(12)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            HStack(spacing: 8) {
                Button(action: onCancel) {
                    Text(L10n.t("cancel", locale: locale))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .nuwaPillSurface()
                }
                .buttonStyle(NuwaTactileButtonStyle())

                Button {
                    onSubmit(draftText)
                } label: {
                    Text(locale == .enUS ? "Send" : "发送")
                        .font(NuwaFont.sized(13, weight: .semibold, scale: fontScale))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(canSaveEdit ? Color.nuwaBrand : Color.nuwaBrand.opacity(0.4), in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .disabled(!canSaveEdit)
            }
        }
        .padding(12)
        .background(Color.nuwaDrawerCardFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75))
        .onAppear {
            DispatchQueue.main.async {
                isFocused = true
                legacyFocused = true
            }
        }
    }
}

// MARK: - Isolated Per-Message ReadAloud Button

/// 单条助手回复底部的独立朗读/停止按钮：局部观察 `SpeechService.speakingMessageId` 以切换喇叭图标高亮态。
private struct MessageReadAloudButton: View {
    @ObservedObject var speech: SpeechService
    let messageId: UUID
    let text: String
    let settings: SettingsStore

    var body: some View {
        let active = speech.speakingMessageId == messageId
        Button {
            speech.toggleSpeak(messageId: messageId, text: text, settings: settings)
        } label: {
            Image(systemName: active ? "speaker.slash.fill" : "speaker.wave.2")
                .font(.system(size: 16))
                .foregroundStyle(active ? Color.nuwaBrandText : Color.nuwaLabelTertiary)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(NuwaTactileButtonStyle())
    }
}
