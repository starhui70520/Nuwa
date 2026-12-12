import SwiftUI
import UIKit

struct SessionDrawerView: View {
    @ObservedObject var listStore: SessionListStore
    @ObservedObject var settings: SettingsStore
    let activeSessionId: UUID?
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
    @State private var renamingSession: SessionSummaryItem?
    @State private var renameDraft = ""

    private static let initialVisibleRows = 120
    private static let visibleRowsStep = 120
    private static let selectImpact = UIImpactFeedbackGenerator(style: .light)
    private let topUpURL = URL(string: "https://platform.deepseek.com/top_up")!

    private var loc: AppLocale { settings.locale }

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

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
            if !item.isPinned {
                allPinned = false
            }
        }
        return SelectionStateSnapshot(validIds: valid, allPinned: !valid.isEmpty && allPinned)
    }

    private struct WindowedGroups {
        let buckets: [SessionBucket]
        let renderedCount: Int
        let totalCount: Int
    }

    /// Materializes at most `visibleRowLimit` rows from zero-copy `SessionBucketSlice` ranges (~0.02ms, ~120 structs
    /// instead of duplicating 50,000 `SessionSummaryItem`s in RAM).
    private func windowedGroups(from slices: [SessionBucketSlice], summaries: [SessionSummaryItem]) -> WindowedGroups {
        guard !slices.isEmpty, !summaries.isEmpty else {
            return WindowedGroups(buckets: [], renderedCount: 0, totalCount: 0)
        }
        let cap = max(Self.initialVisibleRows, visibleRowLimit)
        var result: [SessionBucket] = []
        var remaining = cap
        for slice in slices {
            if remaining <= 0 { break }
            let lower = max(0, min(slice.range.lowerBound, summaries.count))
            let upper = max(lower, min(slice.range.upperBound, summaries.count))
            guard upper > lower else { continue }
            let take = min(remaining, upper - lower)
            result.append(SessionBucket(kind: slice.kind, sessions: Array(summaries[lower..<(lower + take)])))
            remaining -= take
        }
        return WindowedGroups(buckets: result, renderedCount: cap - remaining, totalCount: summaries.count)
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
        if isSearchFocused {
            isSearchFocused = false
        }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.isKeyWindow {
                window.endEditing(true)
            }
        }
    }

    var body: some View {
        let windowed: WindowedGroups = query.isEmpty
            ? windowedGroups(from: listStore.defaultBucketSlices, summaries: listStore.summaries)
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
        VStack(spacing: 0) {
            // Top Header: Multi-Select Header OR 44pt Search Pill (1:1 Android 0.1.31 mobile sider)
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
                .padding(.bottom, 12)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(NuwaFont.sized(15.5, weight: .regular, scale: fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                        .onTapGesture {
                            if !isSearchFocused && !suppressSearchFocus {
                                isSearchFocused = true
                            }
                        }
                    TextField(L10n.t("searchPlaceholder", locale: loc), text: $searchText)
                        .focused($isSearchFocused)
                        .accessibilityIdentifier("nuwa.drawer.searchField")
                        .submitLabel(.search)
                        .onSubmit {
                            dismissSearchFocus()
                        }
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
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 12)
            }

            // Session list / Empty state + Overlaid Gradient-Transition Bottom Profile Bar
            ZStack(alignment: .bottom) {
                if listStore.summaries.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Text(L10n.t("emptyTitle", locale: loc))
                            .font(NuwaFont.bodyMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        Text(L10n.t("emptySubtitle", locale: loc))
                            .font(NuwaFont.sublabel(fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                            .multilineTextAlignment(.center)
                        Button {
                            dismissSearchFocus()
                            onCreateNewSession()
                            onClose()
                        } label: {
                            Text(L10n.t("newChat", locale: loc))
                                .font(NuwaFont.pill(fontScale))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .frame(minHeight: max(40, 26 + 14 * fontScale))
                                .background(Color.nuwaBrand, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(NuwaTactileButtonStyle())
                        .padding(.top, 6)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 68)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissSearchFocus()
                    }
                } else if groups.isEmpty {
                    VStack {
                        Spacer()
                        if !query.isEmpty && searchResult?.query != query {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(L10n.t("emptySearch", locale: loc))
                                .font(NuwaFont.sublabel(fontScale))
                                .foregroundStyle(Color.nuwaLabelTertiary)
                        }
                        Spacer()
                    }
                    .padding(.bottom, 68)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissSearchFocus()
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(groups.enumerated()), id: \.element.id) { groupIdx, group in
                                HStack(alignment: .center) {
                                    Text(group.kind.localizedTitle(locale: loc))
                                        .font(NuwaFont.sectionHeader(fontScale))
                                        .foregroundStyle(Color.nuwaLabelTertiary)
                                    Spacer()
                                    if groupIdx == 0 && !selectMode {
                                        Button {
                                            dismissSearchFocus()
                                            triggerLightHaptic()
                                            enterSelectMode(initialId: nil)
                                        } label: {
                                            MultiSelectGlyph()
                                                .foregroundStyle(Color.nuwaLabelTertiary)
                                                .frame(width: 32, height: 28)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.92))
                                        .accessibilityLabel(L10n.t("multiSelect", locale: loc))
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, groupIdx == 0 ? 4 : 20)
                                .padding(.bottom, 6)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if isSearchFocused {
                                        dismissSearchFocus()
                                    }
                                }

                                ForEach(group.sessions) { session in
                                    sessionRow(session)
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
                                    if nextCap > visibleRowLimit {
                                        visibleRowLimit = nextCap
                                    }
                                }
                            }

                            Color.clear
                                .frame(height: isSearchFocused ? 420 : 82)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if isSearchFocused {
                                        dismissSearchFocus()
                                    }
                                }
                        }
                        .padding(.horizontal, 12)
                    }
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
                        .frame(height: 14)
                        .allowsHitTesting(false)
                    }
                }

                // Bottom bar: Smooth vertical gradient transition over scrolling session list
                Group {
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
                        .padding(.bottom, 12)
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
                                        if let onOpenBalance {
                                            onOpenBalance()
                                        } else {
                                            onOpenSettings()
                                        }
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
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.98))
                            .layoutPriority(-1)
                            .accessibilityIdentifier("nuwa.drawer.settingsButton")
                            .accessibilityLabel(L10n.t("settings", locale: loc))
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                    }
                }
                .padding(.top, 26)
                .background {
                    LinearGradient(
                        stops: [
                            .init(color: Color.nuwaSidebarFill.opacity(0.0), location: 0.0),
                            .init(color: Color.nuwaSidebarFill.opacity(0.52), location: 0.22),
                            .init(color: Color.nuwaSidebarFill.opacity(0.90), location: 0.44),
                            .init(color: Color.nuwaSidebarFill, location: 0.64),
                            .init(color: Color.nuwaSidebarFill, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
        .nuwaOnChange(of: isSearchFocused) { focused in
            if focused && suppressSearchFocus {
                dismissSearchFocus()
                onSearchFocusChanged(false)
            } else {
                onSearchFocusChanged(focused)
            }
        }
        .nuwaOnChange(of: suppressSearchFocus) { suppressed in
            if suppressed {
                dismissSearchFocus()
            }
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
                if let target = deletingSession {
                    onDeleteSession(target.id)
                }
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
    private func sessionRow(_ session: SessionSummaryItem) -> some View {
        let isActive = !selectMode && session.id == activeSessionId
        let isSelected = selectedIds.contains(session.id)
        let hit: SearchHit? = (!query.isEmpty && searchResult?.query == query) ? searchResult?.hits[session.id] : nil
        let displayTitle = session.title.isEmpty ? L10n.t("untitledChat", locale: loc) : session.title

        HStack(spacing: 4) {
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
                .padding(.leading, 14)
                .padding(.trailing, isActive && !selectMode ? 4 : 14)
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
            .accessibilityIdentifier("nuwa.drawer.sessionRow")

            if isActive && !selectMode {
                Menu {
                    sessionMenuItems(for: session)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.nuwaBrandText.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .padding(.trailing, 6)
            }
        }
        .background(
            isActive ? Color.nuwaSidebarActive : (selectMode && isSelected ? Color.nuwaSidebarActive.opacity(0.65) : Color.clear),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .contextMenu {
            if !selectMode {
                sessionMenuItems(for: session)
            }
        }
    }

    @ViewBuilder
    private func sessionMenuItems(for session: SessionSummaryItem) -> some View {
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
        Button {
            enterSelectMode(initialId: session.id)
        } label: {
            Label(L10n.t("multiSelect", locale: loc), systemImage: "checkmark.circle")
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
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }
}

/// Crisp two-row multi-select bullet glyph matching the Android 0.1.31 sidebar header icon.
private struct MultiSelectGlyph: View {
    var body: some View {
        VStack(spacing: 4.5) {
            HStack(spacing: 3.5) {
                Circle().strokeBorder(lineWidth: 1.4).frame(width: 6, height: 6)
                Capsule().frame(width: 8, height: 1.5)
            }
            HStack(spacing: 3.5) {
                Circle().strokeBorder(lineWidth: 1.4).frame(width: 6, height: 6)
                Capsule().frame(width: 8, height: 1.5)
            }
        }
    }
}
