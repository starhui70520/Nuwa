import SwiftUI
import UIKit

/// 模块职责：渲染左侧侧边抽屉导航栏（`SessionDrawerView`），统一承载全库即时搜索、角色列表、创作项目折叠树、按时间分桶的常规聊天记录（支持单条菜单与批量置顶/导出/删除）以及底部用户头像、实时余额与设置入口。
/// 调用链与依赖：由 `ChatView` 侧滑容器挂载；观测 `SessionListStore`、`CharacterStudioStore` 与 `SettingsStore`，消费 `SessionDrawerSnapshot` 与 `SessionSearchSnapshot`，并通过闭包回调驱动 `ChatView` / `ChatStore` 执行会话切换、分支、重命名、分享与角色/项目编辑。
/// 核心约束：
/// 1. 增量窗口化与版本对齐：常规会话与项目内子会话均以 `120` 条为步长按需分页（`visibleRowLimit` / `visibleProjectRows`），抽屉关闭时自动回收窗口上限；全文搜索带 `180ms` 防抖且严格校验 `result.revision == listStore.revision`，杜绝过期快照闪烁。
/// 2. 零穿透底栏：滚动区严格裁剪在 `100%` 不透明底部栏（含 `bottomSafeInset`）上方，并配顶部/底部同色渐变过渡层，防止会话列表滚入底部用户栏背后。

/// 侧边栏会话、角色与创作项目一体化抽屉视图。
struct SessionDrawerView: View {
    @ObservedObject var listStore: SessionListStore
    @ObservedObject var studioStore: CharacterStudioStore
    @ObservedObject var settings: SettingsStore
    let activeSessionId: UUID?
    let bottomSafeInset: CGFloat
    let isOpen: Bool
    let suppressSearchFocus: Bool
    let onSearchFocusChanged: (Bool) -> Void
    let onSelectSession: (UUID, UUID?, String?) -> Void
    let onCreateNewSession: () -> Void
    let onTogglePin: (UUID) -> Void
    let onBranchSession: (UUID) -> Void
    let onSetSessionsPinned: (Set<UUID>, Bool) -> Void
    let onRenameSession: (UUID, String) -> Void
    var onRegenerateTitle: (UUID) -> Void = { _ in }
    let onExportSession: (UUID) -> Void
    var onExportSessions: ((Set<UUID>) -> Void)? = nil
    let onShareSession: (UUID) -> Void
    let onDeleteSession: (UUID) -> Void
    let onDeleteSessions: (Set<UUID>) -> Void
    let onSearch: (String) async -> SessionSearchSnapshot?
    let onClose: () -> Void
    let onOpenSettings: () -> Void
    var onOpenBalance: (() -> Void)? = nil
    let onOpenCharacterHub: (CharacterCard?) -> Void
    let onCreateCharacter: () -> Void
    let onStartCharacterChat: (String) -> Void
    let onDeleteCharacter: (String) -> Void
    let onOpenCreationGroupSheet: (CreationGroup?) -> Void
    let onStartCreationSession: (String) -> Void
    let onDeleteCreationGroup: (String) -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale
    @FocusState private var isSearchFocused: Bool
    @State private var searchText = ""
    @State private var searchResult: SessionSearchSnapshot?
    @State private var visibleRowLimit = 120
    @State private var selectMode = false
    @State private var selectedIds: Set<UUID> = []
    @State private var showBatchDeleteConfirm = false
    @State private var deletingSession: SessionSummaryItem?
    @State private var deletingCharacter: CharacterCard?
    @State private var deletingGroup: CreationGroup?
    @State private var renamingSession: SessionSummaryItem?
    @State private var renameDraft = ""
    @State private var charactersExpanded = false
    @State private var expandedGroupIds: Set<String> = []
    @State private var visibleProjectRows: [String: Int] = [:]

    private static let initialVisibleRows = 120
    private static let visibleRowsStep = 120
    private static let maxCollapsedCharacters = 3
    private static let selectImpact = UIImpactFeedbackGenerator(style: .light)
    private let topUpURL = URL(string: "https://platform.deepseek.com/top_up")!

    private var loc: AppLocale { settings.locale }
    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearchMode: Bool { !query.isEmpty }

    /// 触发搜索任务的复合输入键（绑定当前去空白检索词与会话目录版本号）。
    private struct SearchInput: Equatable {
        let query: String
        let listRevision: UInt64
    }

    /// 多选模式下仍存在于当前目录中的有效会话 ID 集合及“是否全部已置顶”聚合状态快照。
    private struct SelectionStateSnapshot {
        let validIds: Set<UUID>
        let allPinned: Bool
    }

    /// 扫描当前会话摘要列表，剔除多选集合中已被外部删除的失效 ID 并计算批量置顶/取消置顶切换态。
    private func computeSelectionSnapshot() -> SelectionStateSnapshot {
        guard selectMode, !selectedIds.isEmpty else {
            return SelectionStateSnapshot(validIds: [], allPinned: false)
        }
        var valid = Set<UUID>()
        valid.reserveCapacity(selectedIds.count)
        var allPinned = true
        for item in listStore.summaries where selectedIds.contains(item.id) {
            valid.insert(item.id)
            if !item.isPinned { allPinned = false }
            if valid.count == selectedIds.count { break }
        }
        return SelectionStateSnapshot(validIds: valid, allPinned: !valid.isEmpty && allPinned)
    }

    /// 分页裁剪后的会话分组桶集合以及当前已渲染行数与总行数指标。
    private struct WindowedGroups {
        let buckets: [SessionRowBucket]
        let renderedCount: Int
        let totalCount: Int
    }

    /// 按当前 `visibleRowLimit` 窗口上限裁剪常规会话快照中的时间分桶列表。
    private func windowedOrdinaryGroups(_ drawer: SessionDrawerSnapshot?) -> WindowedGroups {
        guard let drawer else {
            return WindowedGroups(buckets: [], renderedCount: 0, totalCount: 0)
        }
        let visible = min(max(Self.initialVisibleRows, visibleRowLimit), drawer.ordinaryCount)
        return WindowedGroups(
            buckets: drawer.ordinaryRows(in: 0..<visible), renderedCount: visible, totalCount: drawer.ordinaryCount
        )
    }

    /// 返回与当前查询词及 `listStore.revision` 严格匹配的生效搜索结果快照。
    private var currentSearch: SessionSearchSnapshot? {
        guard isOpen, let result = searchResult, result.query == query,
              result.revision == listStore.revision else { return nil }
        return result
    }

    /// 按当前 `visibleRowLimit` 窗口上限裁剪搜索命中会话的分桶列表。
    private func windowedSearchGroups() -> WindowedGroups {
        guard let result = currentSearch else {
            return WindowedGroups(buckets: [], renderedCount: 0, totalCount: 0)
        }
        let visible = min(max(Self.initialVisibleRows, visibleRowLimit), result.count)
        return WindowedGroups(
            buckets: result.rows(in: 0..<visible), renderedCount: visible, totalCount: result.count
        )
    }

    /// 在已开启触感反馈的 iPhone 设备上触发多选勾选轻触震动。
    private func triggerLightHaptic() {
        guard UIDevice.current.userInterfaceIdiom == .phone && settings.hapticFeedbackEnabled else { return }
        Self.selectImpact.impactOccurred(intensity: 0.75)
    }

    /// 双重释放 SwiftUI `@FocusState` 与当前 KeyWindow UIKit 第一响应者焦点，确保软键盘彻底收起。
    private func dismissSearchFocus() {
        if isSearchFocused { isSearchFocused = false }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.isKeyWindow {
                window.endEditing(true)
            }
        }
    }

    var body: some View {
        let drawer = isSearchMode ? nil : listStore.drawerSnapshot(for: studioStore)
        let drawerInput = isOpen && !isSearchMode && drawer == nil ? listStore.drawerRevision(for: studioStore) : nil
        let windowed = isSearchMode ? windowedSearchGroups() : windowedOrdinaryGroups(drawer)
        let groups = windowed.buckets
        let selection = computeSelectionSnapshot()
        let validSelectedIds = selection.validIds
        let allSelectedPinned = selection.allPinned
        let searchInput = SearchInput(
            query: isOpen ? query : "",
            listRevision: isOpen && !query.isEmpty ? listStore.revision : 0
        )

        let filteredCharacters: [CharacterCard] = query.isEmpty
            ? studioStore.characters
            : studioStore.characters.filter { c in
                c.name.localizedCaseInsensitiveContains(query)
                    || c.aliases.contains { $0.localizedCaseInsensitiveContains(query) }
                    || c.combinedPersona.localizedCaseInsensitiveContains(query)
                    || c.openingGreeting.localizedCaseInsensitiveContains(query)
                    || c.memories.contains { m in
                        m.content.localizedCaseInsensitiveContains(query)
                            || m.keywords.contains { $0.localizedCaseInsensitiveContains(query) }
                    }
            }

        let visibleCharacters: [CharacterCard] = (charactersExpanded || isSearchMode || filteredCharacters.count <= Self.maxCollapsedCharacters)
            ? filteredCharacters
            : Array(filteredCharacters.prefix(Self.maxCollapsedCharacters))

        let filteredGroups: [CreationGroup] = query.isEmpty
            ? studioStore.creationGroups
            : studioStore.creationGroups.filter { g in
                g.name.localizedCaseInsensitiveContains(query)
                    || g.description.localizedCaseInsensitiveContains(query)
            }

        let activeBinding = studioStore.activeBinding(for: activeSessionId)

        VStack(spacing: 0) {
#if NUWA_STUDIO_LAB
            if isOpen, let drawer {
                studioWindowProbe(drawer, ordinary: windowed.renderedCount)
            }
#endif
            // Top Header: Multi-Select Header OR Full-Capsule Search Bar
            if selectMode {
                HStack(spacing: 12) {
                    Text(loc == .enUS ? "\(validSelectedIds.count) selected" : "已选择 \(validSelectedIds.count) 个对话")
                        .font(NuwaFont.navTitle(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Spacer()
                    Button {
                        exitSelectMode()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                            .frame(width: 36, height: 36)
                            .nuwaGlass(in: Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                    .accessibilityLabel("退出多选")
                }
                .frame(minHeight: max(44, 28 + 16 * fontScale))
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 10)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(NuwaFont.sized(15.5, weight: .regular, scale: fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                    TextField(L10n.t("searchPlaceholder", locale: loc), text: $searchText)
                        .focused($isSearchFocused)
                        .accessibilityIdentifier("nuwa.drawer.searchField")
                        .submitLabel(.search)
                        .onSubmit { dismissSearchFocus() }
                        .font(NuwaFont.control(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .frame(maxWidth: .infinity, minHeight: max(44, 28 + 16 * fontScale))
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(Color.nuwaLabelTertiary)
                                .frame(width: 30, height: 30)
                                .contentShape(Circle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                        .accessibilityIdentifier("nuwa.drawer.clearSearch")
                        .accessibilityLabel(loc == .enUS ? "Clear search" : "清空搜索")
                    }
                    if isSearchFocused {
                        Button {
                            dismissSearchFocus()
                        } label: {
                            Text(L10n.t("cancel", locale: loc))
                                .font(NuwaFont.captionMedium(fontScale))
                                .foregroundStyle(Color.nuwaBrandText)
                                .padding(.horizontal, 4)
                                .frame(minHeight: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.92))
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: max(44, 28 + 16 * fontScale))
                .nuwaGlass(
                    in: Capsule(),
                    tint: colorScheme == .dark ? .white.opacity(0.08) : nil,
                    interactive: false
                )
                .contentShape(Capsule())
                .onTapGesture {
                    if !isSearchFocused && !suppressSearchFocus {
                        isSearchFocused = true
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 10)
            }

            // Middle Scrollable 3-Section Area (strictly clipped ABOVE the solid footer so ZERO bleed can ever occur!)
            ZStack {
                if isSearchMode && currentSearch == nil && filteredCharacters.isEmpty && filteredGroups.isEmpty {
                    VStack {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { dismissSearchFocus() }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            // 1. 角色 (Characters)
                            if !selectMode && (!isSearchMode || !filteredCharacters.isEmpty) {
                                sectionHeader(
                                    title: loc == .enUS ? "Characters" : "角色",
                                    topPadding: 2,
                                    addId: "nuwa.drawer.addCharacterButton",
                                    addLabel: loc == .enUS ? "New character" : "新建角色",
                                    onAdd: isSearchMode ? nil : {
                                        dismissSearchFocus()
                                        onCreateCharacter()
                                    }
                                )

                                ForEach(visibleCharacters) { card in
                                    let isActiveChar = activeBinding?.mode == .characterChat && activeBinding?.characterId == card.id
                                    characterRow(card, isActive: isActiveChar)
                                }

                                if !isSearchMode && filteredCharacters.count > Self.maxCollapsedCharacters {
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            charactersExpanded.toggle()
                                        }
                                    } label: {
                                        Text(charactersExpanded ? "收起" : "展开")
                                            .font(NuwaFont.sublabel(fontScale))
                                            .foregroundStyle(Color.nuwaLabelTertiary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.leading, 44)
                                            .padding(.vertical, 6)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            // 2. 项目 (Projects)
                            if !selectMode && (!isSearchMode || !filteredGroups.isEmpty) {
                                sectionHeader(
                                    title: loc == .enUS ? "Projects" : "项目",
                                    topPadding: 10,
                                    addId: "nuwa.drawer.addProjectButton",
                                    addLabel: loc == .enUS ? "New project" : "新建项目",
                                    onAdd: isSearchMode ? nil : {
                                        dismissSearchFocus()
                                        onOpenCreationGroupSheet(nil)
                                    }
                                )

                                ForEach(filteredGroups) { group in
                                    let expanded = expandedGroupIds.contains(group.id)
                                    projectRow(group, isExpanded: expanded)

                                    if expanded && !isSearchMode {
                                        projectSessions(group.id, drawer: drawer)

                                        Button {
                                            dismissSearchFocus()
                                            onStartCreationSession(group.id)
                                            onClose()
                                        } label: {
                                            Text("+ 新建会话")
                                                .font(NuwaFont.captionMedium(fontScale))
                                                .foregroundStyle(Color.nuwaBrandText)
                                                .padding(.leading, 36)
                                                .padding(.vertical, 5)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            // 3. 聊天 (Chats)
                            let showChatsSection = !isSearchMode || !groups.isEmpty || (filteredCharacters.isEmpty && filteredGroups.isEmpty)
                            if showChatsSection {
                                sectionHeader(
                                    title: isSearchMode
                                        ? (loc == .enUS ? "Search Results" : "搜索结果")
                                        : (loc == .enUS ? "Chats" : "聊天"),
                                    topPadding: selectMode ? 2 : 10,
                                    resultCount: currentSearch?.count,
                                    addId: "nuwa.drawer.addChatButton",
                                    addLabel: loc == .enUS ? "New chat" : "新建聊天",
                                    onAdd: (selectMode || isSearchMode) ? nil : {
                                        dismissSearchFocus()
                                        onCreateNewSession()
                                        onClose()
                                    }
                                )

                                if !isSearchMode && drawer == nil {
                                    ProgressView().controlSize(.small)
                                        .frame(maxWidth: .infinity)
                                } else if groups.isEmpty {
                                    Text(
                                        isSearchMode
                                            ? L10n.t("emptySearch", locale: loc)
                                            : (loc == .enUS ? "No chats yet" : "暂无聊天记录，点击开始聊天")
                                    )
                                    .font(NuwaFont.sublabel(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        dismissSearchFocus()
                                        if !isSearchMode {
                                            onCreateNewSession()
                                            onClose()
                                        }
                                    }
                                } else {
                                    ForEach(Array(groups.enumerated()), id: \.element.id) { groupIdx, group in
                                        if groups.count > 1 || group.kind == .pinned {
                                            Text(group.kind.localizedTitle(locale: loc))
                                                .font(NuwaFont.badge(fontScale))
                                                .foregroundStyle(Color.nuwaLabelTertiary.opacity(0.85))
                                                .padding(.horizontal, 12)
                                                .padding(.top, groupIdx == 0 ? 2 : 12)
                                                .padding(.bottom, 3)
                                        }

                                        ForEach(group) { session in
                                            sessionRow(session, indented: false, showProjectIcon: false)
                                        }
                                    }

                                    if windowed.renderedCount < windowed.totalCount {
                                        HStack {
                                            Spacer()
                                            Text(loc == .enUS
                                                ? "Showing \(windowed.renderedCount) of \(windowed.totalCount) conversations…"
                                                : "已加载 \(windowed.renderedCount) / \(windowed.totalCount) 个对话…")
                                                .font(NuwaFont.caption(fontScale))
                                                .foregroundStyle(Color.nuwaLabelTertiary)
                                            Spacer()
                                        }
                                        .padding(.vertical, 12)
                                        .onAppear {
                                            let nextCap = min(windowed.totalCount, visibleRowLimit + Self.visibleRowsStep)
                                            if nextCap > visibleRowLimit { visibleRowLimit = nextCap }
                                        }
                                    }
                                }
                            }

                            Color.clear
                                .frame(height: isSearchFocused ? 360 : 20)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if isSearchFocused { dismissSearchFocus() }
                                }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 2)
                    }
                    .clipped()
                    .nuwaScrollDismissesKeyboardInteractively()
                    .nuwaNoScrollEdgeEffect()
                    .overlay(alignment: .top) {
                        LinearGradient(
                            stops: [
                                .init(color: Color.nuwaSidebarFill, location: 0.0),
                                .init(color: Color.nuwaSidebarFill.opacity(0.45), location: 0.55),
                                .init(color: Color.nuwaSidebarFill.opacity(0.0), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 12)
                        .allowsHitTesting(false)
                    }
                    .overlay(alignment: .bottom) {
                        // Soft bottom melt lip sits STRICTLY ABOVE the solid footer (zero overlap with user info!)
                        LinearGradient(
                            stops: [
                                .init(color: Color.nuwaSidebarFill.opacity(0.0), location: 0.0),
                                .init(color: Color.nuwaSidebarFill.opacity(0.55), location: 0.45),
                                .init(color: Color.nuwaSidebarFill.opacity(0.92), location: 0.82),
                                .init(color: Color.nuwaSidebarFill, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 22)
                        .allowsHitTesting(false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            // 100% Opaque Solid Bottom Footer (with bottomSafeInset INSIDE the opaque background so scrolled
            // items can NEVER bleed behind or underneath the bottom-left user info bar on any iPhone/iOS!)
            VStack(spacing: 0) {
                if selectMode {
                    HStack(spacing: 0) {
                        Button {
                            onSetSessionsPinned(validSelectedIds, !allSelectedPinned)
                            exitSelectMode()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: allSelectedPinned ? "pin.slash" : "pin")
                                    .font(NuwaFont.sized(15, weight: .medium, scale: fontScale))
                                Text(L10n.t(allSelectedPinned ? "unpin" : "pin", locale: loc))
                                    .font(NuwaFont.controlMedium(fontScale))
                            }
                            .foregroundStyle(validSelectedIds.isEmpty ? Color.nuwaLabelTertiary : Color.nuwaLabelPrimary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle())
                        .disabled(validSelectedIds.isEmpty)

                        Rectangle()
                            .fill(Color.nuwaControlBorder)
                            .frame(width: 0.75, height: 18)

                        if let onExportSessions {
                            Button {
                                let ids = validSelectedIds
                                exitSelectMode()
                                onExportSessions(ids)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.arrow.down")
                                        .font(NuwaFont.sized(15, weight: .medium, scale: fontScale))
                                    Text(loc == .enUS ? "Export" : "导出")
                                        .font(NuwaFont.controlMedium(fontScale))
                                }
                                .foregroundStyle(validSelectedIds.isEmpty ? Color.nuwaLabelTertiary : Color.nuwaLabelPrimary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .disabled(validSelectedIds.isEmpty)

                            Rectangle()
                                .fill(Color.nuwaControlBorder)
                                .frame(width: 0.75, height: 18)
                        }

                        Button {
                            showBatchDeleteConfirm = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "trash")
                                    .font(NuwaFont.sized(15, weight: .medium, scale: fontScale))
                                Text(L10n.t("delete", locale: loc))
                                    .font(NuwaFont.controlMedium(fontScale))
                            }
                            .foregroundStyle(validSelectedIds.isEmpty ? Color.nuwaLabelTertiary : .red)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle())
                        .disabled(validSelectedIds.isEmpty)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 10)
                } else {
                    HStack(spacing: 8) {
                        Button {
                            dismissSearchFocus()
                            onOpenSettings()
                        } label: {
                            HStack(spacing: 10) {
                                RankChordAvatarImage(
                                    urlString: settings.isUsingRankAIFree ? settings.rcUser?.avatarUrl : nil,
                                    size: 34,
                                    useDeepSeekDefault: settings.isUsingDeepSeekAccount
                                )

                                Text(settings.profileDisplayName)
                                    .font(NuwaFont.sized(15.5, weight: .medium, scale: fontScale))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .frame(minHeight: 50, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.98))
                        .layoutPriority(1)
                        .accessibilityIdentifier("nuwa.drawer.profileButton")

                        if let balance = settings.visibleBalanceText {
                            Button {
                                dismissSearchFocus()
                                if settings.isRankAIChannelActive {
                                    if let onOpenBalance { onOpenBalance() } else { onOpenSettings() }
                                } else if settings.isDeepSeekChannelActive {
                                    openURL(topUpURL)
                                } else {
                                    onOpenSettings()
                                }
                            } label: {
                                Text(balance)
                                    .font(NuwaFont.badge(fontScale).monospacedDigit())
                                    .foregroundStyle(settings.isBalanceLow ? .red : Color.nuwaBrandText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        (settings.isBalanceLow ? Color.red : Color.nuwaBrand).opacity(0.14),
                                        in: Capsule()
                                    )
                                    .lineLimit(1)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.95))
                            .fixedSize()
                            .layoutPriority(2)
                            .accessibilityLabel(L10n.t("topUp", locale: loc))
                        }

                        Button {
                            dismissSearchFocus()
                            onOpenSettings()
                        } label: {
                            HStack(spacing: 0) {
                                Spacer(minLength: 4)
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                    .fixedSize()
                            }
                            .frame(minWidth: 36, maxWidth: .infinity, minHeight: 50)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.98))
                        .layoutPriority(-1)
                        .accessibilityIdentifier("nuwa.drawer.settingsButton")
                        .accessibilityLabel(L10n.t("settings", locale: loc))
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                }

                if bottomSafeInset > 0 {
                    Color.nuwaSidebarFill
                        .frame(height: bottomSafeInset)
                }
            }
            .frame(maxWidth: .infinity)
            .background(Color.nuwaSidebarFill)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("nuwa.drawer.footerBar")
        }
        .background(Color.nuwaSidebarFill)
        .task(id: drawerInput) {
            guard drawerInput != nil, !Task.isCancelled else { return }
            await listStore.prepareDrawer(for: studioStore)
        }
        .task(id: searchInput) {
            guard !Task.isCancelled else { return }
            searchResult = nil
            guard isOpen, !searchInput.query.isEmpty else { return }
            visibleRowLimit = Self.initialVisibleRows
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            let result = await onSearch(searchInput.query)
            guard !Task.isCancelled, searchInput.listRevision == listStore.revision else { return }
            searchResult = result
        }
        .nuwaOnChange(of: studioStore.creationGroups.count) { _ in
            if expandedGroupIds.isEmpty, let first = studioStore.creationGroups.first {
                expandedGroupIds = [first.id]
            }
        }
        .nuwaOnChange(of: isSearchFocused) { focused in
            if focused && suppressSearchFocus {
                dismissSearchFocus()
                onSearchFocusChanged(false)
            } else {
                onSearchFocusChanged(focused)
            }
        }
        .nuwaOnChange(of: suppressSearchFocus) { suppressed in
            if suppressed { dismissSearchFocus() }
        }
        .task(id: isOpen) {
            guard isOpen else { return }
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            await settings.refreshBalance()
        }
        .nuwaOnChange(of: isOpen) { open in
            if !open {
                dismissSearchFocus()
                exitSelectMode()
                visibleProjectRows.removeAll()
                if visibleRowLimit != Self.initialVisibleRows {
                    visibleRowLimit = Self.initialVisibleRows
                }
            }
        }
        .nuwaTextPrompt(
            L10n.t("rename", locale: loc),
            isPresented: Binding(get: { renamingSession != nil }, set: { if !$0 { renamingSession = nil } }),
            text: $renameDraft, placeholder: L10n.t("untitledChat", locale: loc),
            cancel: L10n.t("cancel", locale: loc), confirm: L10n.t("confirm", locale: loc)
        ) { title in
            if let target = renamingSession { onRenameSession(target.id, title) }
            renamingSession = nil
        }
        .alert("永久删除对话", isPresented: Binding(
            get: { deletingSession != nil },
            set: { if !$0 { deletingSession = nil } }
        )) {
            Button(L10n.t("cancel", locale: loc), role: .cancel) { deletingSession = nil }
            Button(L10n.t("delete", locale: loc), role: .destructive) {
                if let target = deletingSession { onDeleteSession(target.id) }
                deletingSession = nil
            }
        } message: {
            Text("删除后，该对话将不可恢复。确认删除吗？")
        }
        .alert("删除选中的 \(validSelectedIds.count) 个对话", isPresented: $showBatchDeleteConfirm) {
            Button(L10n.t("cancel", locale: loc), role: .cancel) {}
            Button(L10n.t("delete", locale: loc), role: .destructive) {
                onDeleteSessions(validSelectedIds)
                exitSelectMode()
            }
        } message: {
            Text("删除后，选中的对话将不可恢复。确认删除吗？")
        }
        .alert("删除角色", isPresented: Binding(
            get: { deletingCharacter != nil },
            set: { if !$0 { deletingCharacter = nil } }
        )) {
            Button("取消", role: .cancel) { deletingCharacter = nil }
            Button("删除", role: .destructive) {
                if let target = deletingCharacter { onDeleteCharacter(target.id) }
                deletingCharacter = nil
            }
        } message: {
            Text("删除后将清除该角色的记忆与专属单聊记录，确认删除吗？")
        }
        .alert("删除项目", isPresented: Binding(
            get: { deletingGroup != nil },
            set: { if !$0 { deletingGroup = nil } }
        )) {
            Button("取消", role: .cancel) { deletingGroup = nil }
            Button("删除", role: .destructive) {
                if let target = deletingGroup { onDeleteCreationGroup(target.id) }
                deletingGroup = nil
            }
        } message: {
            Text("删除后将清除该项目的世界书词条，确认删除吗？")
        }
    }

    // MARK: - Section Header & Rows

    /// 渲染带可选右侧 `+` 新建按钮及无障碍搜索计数标签的分区标题栏。
    @ViewBuilder
    private func sectionHeader(
        title: String,
        topPadding: CGFloat,
        resultCount: Int? = nil,
        addId: String,
        addLabel: String,
        onAdd: (() -> Void)?
    ) -> some View {
        HStack(alignment: .center) {
            Group {
                if let resultCount {
                    Text(title)
                        .accessibilityIdentifier("nuwa.drawer.searchCount")
                        .accessibilityLabel(Text(verbatim: "\(title) \(resultCount)"))
                } else {
                    Text(title)
                }
            }
            .font(NuwaFont.sectionHeader(fontScale))
            .foregroundStyle(Color.nuwaLabelTertiary)
            Spacer()
            if let onAdd {
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                        .frame(width: 28, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.86))
                .accessibilityIdentifier(addId)
                .accessibilityLabel(addLabel)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, topPadding)
        .padding(.bottom, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            if isSearchFocused { dismissSearchFocus() }
        }
    }

    /// 渲染单个角色行（含头像徽标、当前活跃单聊高亮及长按编辑/管理/删除上下文菜单）。
    @ViewBuilder
    private func characterRow(_ card: CharacterCard, isActive: Bool) -> some View {
        Button {
            dismissSearchFocus()
            onStartCharacterChat(card.id)
            onClose()
        } label: {
            HStack(spacing: 10) {
                CharacterAvatarBadgeView(
                    name: card.name,
                    preset: card.avatarPreset,
                    avatarUri: card.avatarUri,
                    size: 28
                )
                Text(card.name)
                    .font(isActive ? NuwaFont.rowTitleMedium(fontScale) : NuwaFont.rowTitle(fontScale))
                    .foregroundStyle(isActive ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: max(42, 26 + 16 * fontScale), alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            NuwaTactileButtonStyle(
                pressedScale: 0.985,
                pressedOpacity: 0.78,
                showHighlightFill: !isActive,
                highlightCornerRadius: 14
            )
        )
        .background(
            isActive ? Color.nuwaSidebarActive : Color.clear,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .contextMenu {
            Button {
                dismissSearchFocus()
                onOpenCharacterHub(card)
            } label: {
                Label("编辑角色卡与记忆", systemImage: "pencil")
            }
            Button {
                dismissSearchFocus()
                onOpenCharacterHub(nil)
            } label: {
                Label("管理全部角色", systemImage: "person.2")
            }
            Button(role: .destructive) {
                deletingCharacter = card
            } label: {
                Label("删除角色", systemImage: "trash")
            }
        }
        .accessibilityIdentifier("nuwa.drawer.characterRow")
    }

#if NUWA_STUDIO_LAB
    /// Observe the live drawer state. Page growth is driven only by the existing
    /// onAppear / "Show more" handlers and real gestures in the test runner.
    private func studioWindowProbe(_ drawer: SessionDrawerSnapshot, ordinary: Int) -> some View {
        let first = StudioScaleFixture.projectID(0)
        let count = drawer.projectCount(first)
        let project = expandedGroupIds.contains(first)
            ? min(visibleProjectRows[first] ?? Self.initialVisibleRows, count) : 0
        let grouped = studioStore.creationGroups.reduce(0) { $0 + drawer.projectCount($1.id) }
        let read = StudioScaleFixture.bindingReadMS.withLock { $0 }
        let label = "catalog=\(listStore.summaries.count) bindings=\(studioStore.bindingsBySessionId.count) " +
            "projects=\(studioStore.creationGroups.count) grouped=\(grouped) ordinary=\(drawer.ordinaryCount) " +
            "first=\(count) chats=\(ordinary) project=\(project) read_ms=\(read)"
        return Text(verbatim: "·")
            .font(.caption2)
            .accessibilityIdentifier("nuwa.studio.window")
            .accessibilityLabel(Text(verbatim: label))
    }
#endif

    /// 按项目独立分页窗口渲染展开项目下的绑定会话列表与“加载更多”自动续页触发器。
    @ViewBuilder
    private func projectSessions(_ groupId: String, drawer: SessionDrawerSnapshot?) -> some View {
        if let drawer {
            let count = drawer.projectCount(groupId)
            let visible = min(visibleProjectRows[groupId] ?? Self.initialVisibleRows, count)
            ForEach(drawer.projectRows(groupId, in: 0..<visible)) { session in
                sessionRow(session, indented: true, showProjectIcon: true)
            }
            if visible < count {
                Button {
                    visibleProjectRows[groupId] = min(count, visible + Self.visibleRowsStep)
                } label: {
                    Text(loc == .enUS ? "Show more (\(visible) of \(count))" : "加载更多（\(visible) / \(count)）")
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                        .padding(.leading, 36)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("nuwa.drawer.moreProjectSessions")
                .onAppear {
                    guard isOpen, expandedGroupIds.contains(groupId) else { return }
                    visibleProjectRows[groupId] = min(count, visible + Self.visibleRowsStep)
                }
            }
        }
    }

    /// 渲染可展开/折叠的创作项目文件夹行及新建会话、编辑世界书、删除项目上下文菜单。
    @ViewBuilder
    private func projectRow(_ group: CreationGroup, isExpanded: Bool) -> some View {
        Button {
            dismissSearchFocus()
            withAnimation(.easeInOut(duration: 0.16)) {
                if isExpanded {
                    expandedGroupIds.remove(group.id)
                    visibleProjectRows[group.id] = nil
                } else {
                    expandedGroupIds.insert(group.id)
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .frame(width: 24)
                Text(group.name)
                    .font(NuwaFont.rowTitle(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: max(42, 26 + 16 * fontScale), alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            NuwaTactileButtonStyle(
                pressedScale: 0.985,
                pressedOpacity: 0.78,
                showHighlightFill: true,
                highlightCornerRadius: 14
            )
        )
        .contextMenu {
            Button {
                dismissSearchFocus()
                onStartCreationSession(group.id)
                onClose()
            } label: {
                Label("新建项目会话", systemImage: "plus.bubble")
            }
            Button {
                dismissSearchFocus()
                onOpenCreationGroupSheet(group)
            } label: {
                Label("编辑项目与世界书", systemImage: "book.closed")
            }
            Button(role: .destructive) {
                deletingGroup = group
            } label: {
                Label("删除项目", systemImage: "trash")
            }
        }
        .accessibilityIdentifier("nuwa.drawer.projectRow")
    }

    /// 为搜索摘要文本中的 `[start, end)` 字符区间着色品牌高亮前景色与半透明底色。
    private func highlightedAttributed(_ text: String, start: Int, end: Int) -> AttributedString {
        var attr = AttributedString(text)
        guard start >= 0, end > start, end <= text.count else { return attr }
        let sIdx = text.index(text.startIndex, offsetBy: start)
        let eIdx = text.index(text.startIndex, offsetBy: end)
        if let attrStart = AttributedString.Index(sIdx, within: attr),
           let attrEnd = AttributedString.Index(eIdx, within: attr) {
            attr[attrStart..<attrEnd].foregroundColor = Color.nuwaBrandText
            attr[attrStart..<attrEnd].backgroundColor = Color.nuwaBrand.opacity(0.16)
        }
        return attr
    }

    /// 渲染单条会话行，支持常规/项目缩进样式、置顶图标、多选勾选态以及搜索标题或正文命中高亮摘要。
    @ViewBuilder
    private func sessionRow(_ session: SessionSummaryItem, indented: Bool, showProjectIcon: Bool) -> some View {
        let isActive = !selectMode && session.id == activeSessionId
        let isSelected = selectedIds.contains(session.id)
        let hit = currentSearch?.hit(for: session)
        let charPrefix: String = {
            guard isSearchMode, let bind = studioStore.bindingsBySessionId[session.id.uuidString],
                  bind.mode == .characterChat else { return "" }
            if let c = studioStore.characterById(bind.characterId) { return "\(c.name) · " }
            return "角色 · "
        }()
        let baseTitle = session.title.isEmpty ? L10n.t("untitledChat", locale: loc) : session.title
        let displayTitle = charPrefix.isEmpty ? baseTitle : "\(charPrefix)\(baseTitle)"

        Button {
            dismissSearchFocus()
            if selectMode {
                triggerLightHaptic()
                toggleSelected(session.id)
            } else {
                let targetMsgId = (hit?.isTitleHit == false) ? hit?.messageId : nil
                onSelectSession(session.id, targetMsgId, targetMsgId != nil ? query : nil)
                onClose()
            }
        } label: {
            HStack(spacing: 10) {
                if selectMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20))
                        .foregroundStyle(isSelected ? Color.nuwaBrand : Color.nuwaLabelTertiary)
                } else if showProjectIcon {
                    Image(systemName: "bubble.left")
                        .font(.system(size: 13.5))
                        .foregroundStyle(isActive ? Color.nuwaBrandText : Color.nuwaLabelTertiary)
                } else if session.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.nuwaBrandText)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if let hit, hit.isTitleHit, hit.highlightEnd > hit.highlightStart {
                        Text(highlightedAttributed(hit.snippet, start: hit.highlightStart, end: hit.highlightEnd))
                            .font(isActive ? NuwaFont.rowTitleMedium(fontScale) : NuwaFont.rowTitle(fontScale))
                            .foregroundStyle(isActive ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                            .lineLimit(1)
                    } else {
                        Text(displayTitle)
                            .font(isActive ? NuwaFont.rowTitleMedium(fontScale) : NuwaFont.rowTitle(fontScale))
                            .foregroundStyle(isActive ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                            .lineLimit(1)
                    }

                    if let hit, !hit.isTitleHit, !hit.snippet.isEmpty {
                        Text(highlightedAttributed(hit.snippet, start: hit.highlightStart, end: hit.highlightEnd))
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 4)
            }
            .padding(.leading, indented ? 28 : 14)
            .padding(.trailing, 14)
            .padding(.vertical, hit != nil && hit?.isTitleHit == false ? 8 : 6)
            .frame(maxWidth: .infinity, minHeight: max(46, 30 + 16 * fontScale), alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            NuwaTactileButtonStyle(
                pressedScale: 0.985,
                pressedOpacity: 0.78,
                showHighlightFill: !isActive,
                highlightCornerRadius: 16
            )
        )
        .background(
            isActive ? Color.nuwaSidebarActive : (selectMode && isSelected ? Color.nuwaSidebarActive.opacity(0.65) : Color.clear),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .contextMenu {
            if !selectMode {
                sessionMenuItems(for: session, allowMultiSelect: !indented)
            }
        }
        .accessibilityIdentifier("nuwa.drawer.sessionRow")
    }

    /// 构建单条会话长按菜单（置顶、分支对话、进入多选、重命名、导出、AirDrop/碰一碰分享、删除）。
    @ViewBuilder
    private func sessionMenuItems(for session: SessionSummaryItem, allowMultiSelect: Bool) -> some View {
        Button {
            onTogglePin(session.id)
        } label: {
            Label(L10n.t(session.isPinned ? "unpin" : "pin", locale: loc), systemImage: session.isPinned ? "pin.slash" : "pin")
        }
        Button {
            dismissSearchFocus()
            onBranchSession(session.id)
        } label: {
            Label(L10n.t("branchSession", locale: loc), systemImage: "arrow.triangle.branch")
        }
        if allowMultiSelect {
            Button {
                enterSelectMode(initialId: session.id)
            } label: {
                Label(L10n.t("multiSelect", locale: loc), systemImage: "checkmark.circle")
            }
        }
        Button {
            renameDraft = session.title
            renamingSession = session
        } label: {
            Label(L10n.t("rename", locale: loc), systemImage: "pencil")
        }
        Button {
            dismissSearchFocus()
            onRegenerateTitle(session.id)
        } label: {
            Label(L10n.t("aiGenerateTitle", locale: loc), systemImage: "sparkles")
        }
        Button {
            dismissSearchFocus()
            onExportSession(session.id)
        } label: {
            Label(L10n.t("exportSession", locale: loc), systemImage: "square.and.arrow.down")
        }
        Button {
            dismissSearchFocus()
            onShareSession(session.id)
        } label: {
            Label(loc == .enUS ? "Share (AirDrop / Tap)" : "分享对话（支持碰一碰）", systemImage: "square.and.arrow.up")
        }
        Button(role: .destructive) {
            deletingSession = session
        } label: {
            Label(L10n.t("delete", locale: loc), systemImage: "trash")
        }
    }

    /// 收起搜索键盘并切换进入会话批量多选模式。
    private func enterSelectMode(initialId: UUID?) {
        dismissSearchFocus()
        withAnimation(.easeInOut(duration: 0.16)) {
            selectMode = true
            selectedIds = initialId.map { [$0] } ?? []
        }
    }

    /// 退出会话批量多选模式并清空已选集合。
    private func exitSelectMode() {
        withAnimation(.easeInOut(duration: 0.16)) {
            selectMode = false
            selectedIds.removeAll()
        }
    }

    /// 切换指定会话 ID 在多选集合中的勾选状态。
    private func toggleSelected(_ id: UUID) {
        if selectedIds.contains(id) { selectedIds.remove(id) } else { selectedIds.insert(id) }
    }
}
