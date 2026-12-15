import SwiftUI
import UIKit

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
    let onExportSession: (UUID) -> Void
    var onExportSessions: ((Set<UUID>) -> Void)? = nil
    let onShareSession: (UUID) -> Void
    let onDeleteSession: (UUID) -> Void
    let onDeleteSessions: (Set<UUID>) -> Void
    let onSearch: (String) async -> [UUID: SearchHit]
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
    @State private var searchResult: (query: String, buckets: [SessionBucket], hits: [UUID: SearchHit], totalCount: Int)?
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

    private static let initialVisibleRows = 120
    private static let visibleRowsStep = 120
    private static let maxCollapsedCharacters = 3
    private static let selectImpact = UIImpactFeedbackGenerator(style: .light)
    private let topUpURL = URL(string: "https://platform.deepseek.com/top_up")!

    private var loc: AppLocale { settings.locale }
    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearchMode: Bool { !query.isEmpty }

    private struct SearchInput: Equatable {
        let query: String
        let listRevision: UInt64
    }

    private struct SelectionStateSnapshot {
        let validIds: Set<UUID>
        let allPinned: Bool
    }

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
        }
        return SelectionStateSnapshot(validIds: valid, allPinned: !valid.isEmpty && allPinned)
    }

    private struct WindowedGroups {
        let buckets: [SessionBucket]
        let renderedCount: Int
        let totalCount: Int
    }

    private func windowedOrdinaryGroups(
        from slices: [SessionBucketSlice],
        summaries: [SessionSummaryItem],
        excludedIds: Set<String>
    ) -> WindowedGroups {
        guard !slices.isEmpty, !summaries.isEmpty else {
            return WindowedGroups(buckets: [], renderedCount: 0, totalCount: 0)
        }
        let cap = max(Self.initialVisibleRows, visibleRowLimit)
        var result: [SessionBucket] = []
        var remaining = cap
        var rendered = 0
        for slice in slices {
            if remaining <= 0 { break }
            let lower = max(0, min(slice.range.lowerBound, summaries.count))
            let upper = max(lower, min(slice.range.upperBound, summaries.count))
            guard upper > lower else { continue }
            if excludedIds.isEmpty {
                let take = min(remaining, upper - lower)
                result.append(SessionBucket(kind: slice.kind, sessions: Array(summaries[lower..<(lower + take)])))
                remaining -= take
                rendered += take
            } else {
                var filtered: [SessionSummaryItem] = []
                for idx in lower..<upper {
                    if remaining <= 0 { break }
                    let s = summaries[idx]
                    if !excludedIds.contains(s.id.uuidString) {
                        filtered.append(s)
                        remaining -= 1
                        rendered += 1
                    }
                }
                if !filtered.isEmpty {
                    result.append(SessionBucket(kind: slice.kind, sessions: filtered))
                }
            }
        }
        let totalUnbound = max(rendered, summaries.count - excludedIds.count)
        return WindowedGroups(buckets: result, renderedCount: rendered, totalCount: totalUnbound)
    }

    private func windowedGroups(from sourceBuckets: [SessionBucket], totalCount: Int) -> WindowedGroups {
        guard !sourceBuckets.isEmpty else {
            return WindowedGroups(buckets: [], renderedCount: 0, totalCount: 0)
        }
        let cap = max(Self.initialVisibleRows, visibleRowLimit)
        if totalCount <= cap {
            return WindowedGroups(buckets: sourceBuckets, renderedCount: totalCount, totalCount: totalCount)
        }
        var result: [SessionBucket] = []
        var remaining = cap
        for bucket in sourceBuckets {
            if remaining <= 0 { break }
            if bucket.sessions.count <= remaining {
                result.append(bucket)
                remaining -= bucket.sessions.count
            } else {
                result.append(SessionBucket(kind: bucket.kind, sessions: Array(bucket.sessions.prefix(remaining))))
                remaining = 0
                break
            }
        }
        return WindowedGroups(buckets: result, renderedCount: cap - remaining, totalCount: totalCount)
    }

    private func triggerLightHaptic() {
        guard UIDevice.current.userInterfaceIdiom == .phone && settings.hapticFeedbackEnabled else { return }
        Self.selectImpact.impactOccurred(intensity: 0.75)
    }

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
        let boundSessionIds: Set<String> = isSearchMode ? [] : Set(studioStore.bindingsBySessionId.keys)
        let windowed: WindowedGroups = query.isEmpty
            ? windowedOrdinaryGroups(
                from: listStore.defaultBucketSlices,
                summaries: listStore.summaries,
                excludedIds: boundSessionIds
            )
            : windowedGroups(
                from: searchResult?.query == query ? (searchResult?.buckets ?? []) : [],
                totalCount: searchResult?.query == query ? (searchResult?.totalCount ?? 0) : 0
            )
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
        let summaryById: [String: SessionSummaryItem] = studioStore.creationGroups.isEmpty
            ? [:]
            : Dictionary(uniqueKeysWithValues: listStore.summaries.filter { boundSessionIds.contains($0.id.uuidString) }.map { ($0.id.uuidString, $0) })

        VStack(spacing: 0) {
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
                if isSearchMode && searchResult?.query != query && filteredCharacters.isEmpty && filteredGroups.isEmpty {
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
                                        let groupSessions: [SessionSummaryItem] = studioStore.bindingsBySessionId.values
                                            .filter { $0.groupId == group.id }
                                            .compactMap { summaryById[$0.sessionId] }
                                            .sorted { $0.updatedAt > $1.updatedAt }

                                        ForEach(groupSessions) { session in
                                            sessionRow(session, indented: true, showProjectIcon: true)
                                        }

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
                                    addId: "nuwa.drawer.addChatButton",
                                    addLabel: loc == .enUS ? "New chat" : "新建聊天",
                                    onAdd: (selectMode || isSearchMode) ? nil : {
                                        dismissSearchFocus()
                                        onCreateNewSession()
                                        onClose()
                                    }
                                )

                                if groups.isEmpty {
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

                                        ForEach(group.sessions) { session in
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
                                if settings.isUsingRankAIFree {
                                    if let onOpenBalance { onOpenBalance() } else { onOpenSettings() }
                                } else {
                                    openURL(topUpURL)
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
        .task(id: searchInput) {
            guard isOpen else { return }
            guard !searchInput.query.isEmpty else {
                searchResult = nil
                return
            }
            visibleRowLimit = Self.initialVisibleRows
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            let hits = await onSearch(searchInput.query)
            guard !Task.isCancelled else { return }
            let summariesSnapshot = listStore.summaries
            let grouped = await Task.detached(priority: .userInitiated) { () -> ([SessionBucket], Int) in
                var matched: [SessionSummaryItem] = []
                matched.reserveCapacity(min(hits.count, summariesSnapshot.count))
                for item in summariesSnapshot where hits[item.id] != nil {
                    matched.append(item)
                }
                return (SessionListStore.groupSummaries(matched), matched.count)
            }.value
            if !Task.isCancelled {
                searchResult = (searchInput.query, grouped.0, hits, grouped.1)
            }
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
        .nuwaOnChange(of: isOpen) { open in
            if open {
                Task {
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    guard !Task.isCancelled else { return }
                    await settings.refreshBalance()
                }
            } else {
                dismissSearchFocus()
                exitSelectMode()
                if visibleRowLimit != Self.initialVisibleRows {
                    visibleRowLimit = Self.initialVisibleRows
                }
            }
        }
        .alert(L10n.t("rename", locale: loc), isPresented: Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        )) {
            TextField(L10n.t("untitledChat", locale: loc), text: $renameDraft)
            Button(L10n.t("cancel", locale: loc), role: .cancel) { renamingSession = nil }
            Button(L10n.t("confirm", locale: loc)) {
                if let target = renamingSession {
                    onRenameSession(target.id, renameDraft)
                }
                renamingSession = nil
            }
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

    @ViewBuilder
    private func sectionHeader(
        title: String,
        topPadding: CGFloat,
        addId: String,
        addLabel: String,
        onAdd: (() -> Void)?
    ) -> some View {
        HStack(alignment: .center) {
            Text(title)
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

    @ViewBuilder
    private func projectRow(_ group: CreationGroup, isExpanded: Bool) -> some View {
        Button {
            dismissSearchFocus()
            withAnimation(.easeInOut(duration: 0.16)) {
                if isExpanded { expandedGroupIds.remove(group.id) }
                else { expandedGroupIds.insert(group.id) }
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

    @ViewBuilder
    private func sessionRow(_ session: SessionSummaryItem, indented: Bool, showProjectIcon: Bool) -> some View {
        let isActive = !selectMode && session.id == activeSessionId
        let isSelected = selectedIds.contains(session.id)
        let hit: SearchHit? = (!query.isEmpty && searchResult?.query == query) ? searchResult?.hits[session.id] : nil
        let bind = studioStore.bindingsBySessionId[session.id.uuidString]
        let charPrefix: String = {
            guard isSearchMode, bind?.mode == .characterChat else { return "" }
            if let c = studioStore.characterById(bind?.characterId) { return "\(c.name) · " }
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

    private func enterSelectMode(initialId: UUID?) {
        dismissSearchFocus()
        withAnimation(.easeInOut(duration: 0.16)) {
            selectMode = true
            selectedIds = initialId.map { [$0] } ?? []
        }
    }

    private func exitSelectMode() {
        withAnimation(.easeInOut(duration: 0.16)) {
            selectMode = false
            selectedIds.removeAll()
        }
    }

    private func toggleSelected(_ id: UUID) {
        if selectedIds.contains(id) { selectedIds.remove(id) } else { selectedIds.insert(id) }
    }
}
