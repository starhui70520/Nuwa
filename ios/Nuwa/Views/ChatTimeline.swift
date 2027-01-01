import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// 模块职责：基于 `UICollectionViewCompositionalLayout` + `UICollectionViewDiffableDataSource` 实现支持千轮长对话、120Hz 高刷流式自增高、思考折叠顶边锚定、跨尺寸阅读位置保持及底部阻尼上滑新建对话的高性能聊天时间线容器。
/// 调用链与依赖：上游由 `ChatView` 驱动并注入单行 SwiftUI 渲染闭包；下游桥接 UIKit `TimelineCollectionView`、`TimelineLayout`、`TimelineCell`（iOS 16+ `UIHostingConfiguration` / iOS 15 `LegacyCellHostingController`）与 `TimelineReplyState`。
/// 核心约束：
/// 1. 流式布局防抖与防递归：流式生成期间通过 `TimelineLayout.suppressLastItemOffsetAdjustment` 屏蔽 UIKit 默认自增高偏移补偿，由 `syncStreamingLayout` 合并至下一 RunLoop 帧统一贴底；单帧同步 `contentOffset` 修正硬限制最多 4 次（`applyBoundedLayoutOffset`），彻底杜绝 iOS 18+ `UICollectionViewRecursion` 死循环崩溃。
/// 2. 折叠零跳动锚定：用户点击“已思考”展开/收起前，预先记录目标 Cell 顶边相对视口的精确像素偏移（`captureDisclosureAnchor`），在接下来 120ms 的多轮自增高布局中持续锁住该 Cell 顶边不跳变。
/// 3. 切会话首屏直达底部/命中行：会话切换时在 `layoutIfNeeded()` 前直接 `scrollToItem` 至末尾或搜索命中行，避免 2,400 条消息长会话在切入瞬间白白实例化顶部不可见 Cell 0..8。
/// 4. 防误触底部上滑新对话：仅当用户起手拖拽前已静止停留在距绝对底部 4pt 以内、非减速回弹态、非生成中且持续越界拉满 136pt 保持 ≥0.18s 时才武装触发新建会话。

/// 连接流式增量事件与底层 `TimelineCollectionView` 下一帧合并布局贴底的轻量级主线程协调器。
@MainActor
final class TimelineStreamingCoordinator {
    var onLiveRowUpdated: (() -> Void)?
}

/// 时间线全局外观与交互派生状态包（实现 `Equatable` 以便仅在实际关联属性变化时按需重配可见 Cell）。
struct ChatTimelineAppearance: Equatable {
    let fontSize: Double
    let locale: AppLocale
    let isGenerating: Bool
    let editingMessageID: UUID?
    let disclosureOverrides: [UUID: Bool]
    let alwaysExpandThinking: Bool
    let compactionAfterMessage: [UUID: CompactionSpan]
    let compactionExpandedIDs: Set<UUID>
    let compactingProgress: CompactionProgress?
    let searchBlinkMessageID: UUID?
    let searchBlinkToken: Int
    var characterModeKey: String? = nil
    var extractingMemoryCharacterId: String? = nil
    var invocations: [String: [CharacterInvocationRecord]] = [:]
    var pinnedMemoryAnchors: Set<UUID> = []
}

/// 聊天消息时间线顶层 SwiftUI 容器：组合底层 `UICollectionView`、底部阻尼上滑新建对话胶囊提示与悬浮“回到底部”玻璃按钮。
struct ChatTimeline<Row: View>: View {
    let sessionId: UUID
    @Binding var isAtBottom: Bool
    let timelineVersion: UInt64
    let messages: [ChatMessage]
    let versions: [UUID: MessageVersionInfo]
    let appearance: ChatTimelineAppearance
    let topInset: CGFloat
    let bottomInset: CGFloat
    let topSafeInset: CGFloat
    let bottomSafeInset: CGFloat
    let usesSystemSafeAreaBars: Bool
    let topCommand: Int
    let disclosureAnchorID: UUID?
    let disclosureAnchorToken: Int
    let jumpTargetMessageID: UUID?
    let jumpTargetToken: Int
    let onJumpHandled: (UUID) -> Void
    let streamingCoordinator: TimelineStreamingCoordinator
    let animateBoundaryJumps: Bool
    let latestLabel: String
    let pullUpHintLabel: String
    let pullUpReleaseLabel: String
    let pullUpNewChatEnabled: Bool
    let hapticEnabled: Bool
    let onBackgroundTap: () -> Void
    let onBeginDragging: () -> Void
    let onPullUpCreateNewSession: () -> Void
    @ViewBuilder let row: (ChatMessage) -> Row

    @State private var latestCommand = 0
    @State private var pullOverscroll: CGFloat = 0
    @State private var pullProgress: CGFloat = 0
    @State private var pullArmed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaVisualTier) private var visualTier
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            collectionView
                .ignoresSafeArea(.container, edges: .vertical)

            if pullOverscroll > 24 {
                pullUpNewChatPill
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, (usesSystemSafeAreaBars ? 14 : bottomSafeInset + bottomInset + 14) + min(18, (pullOverscroll - 24) * 0.18))
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }

            if !isAtBottom {
                Button {
                    isAtBottom = true
                    latestCommand += 1
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .frame(width: 38, height: 38)
                        .nuwaGlass(in: Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                .accessibilityIdentifier("nuwa.timeline.scrollToBottomButton")
                .accessibilityLabel(latestLabel)
                .padding(.trailing, 16)
                .padding(.bottom, usesSystemSafeAreaBars ? 12 : bottomSafeInset + bottomInset + 12)
            }
        }
    }

    private var pullUpNewChatPill: some View {
        let clampedProgress = min(1, max(0, pullProgress))
        return HStack(spacing: 8) {
            if pullArmed {
                Image(systemName: "plus.bubble.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: max(0.08, clampedProgress))
                        .stroke(Color.nuwaBrand, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 15, height: 15)
            }

            Text(pullArmed ? pullUpReleaseLabel : pullUpHintLabel)
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(pullArmed ? Color.white : Color.nuwaLabelPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background {
            if pullArmed {
                Capsule().fill(Color.nuwaBrand)
            } else {
                Color.clear.nuwaGlass(in: Capsule(), interactive: false)
            }
        }
        .scaleEffect(pullArmed ? 1.03 : (0.94 + 0.06 * clampedProgress))
        .opacity(min(1, max(0, Double((pullOverscroll - 24) / 28))))
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82), value: pullArmed)
        .accessibilityIdentifier("nuwa.timeline.pullUpNewChatPill")
    }

    @ViewBuilder
    private var collectionView: some View {
        TimelineCollection(
            sessionId: sessionId,
            isAtBottom: $isAtBottom,
            timelineVersion: timelineVersion,
            messages: messages,
            versions: versions,
            appearance: appearance,
            colorScheme: colorScheme,
            visualTier: visualTier,
            topInset: topInset,
            bottomInset: bottomInset,
            topSafeInset: topSafeInset,
            bottomSafeInset: bottomSafeInset,
            usesSystemSafeAreaBars: usesSystemSafeAreaBars,
            topCommand: topCommand,
            latestCommand: latestCommand,
            disclosureAnchorID: disclosureAnchorID,
            disclosureAnchorToken: disclosureAnchorToken,
            jumpTargetMessageID: jumpTargetMessageID,
            jumpTargetToken: jumpTargetToken,
            onJumpHandled: onJumpHandled,
            streamingCoordinator: streamingCoordinator,
            animateBoundaryJumps: animateBoundaryJumps && !reduceMotion,
            pullUpNewChatEnabled: pullUpNewChatEnabled,
            hapticEnabled: hapticEnabled,
            onBackgroundTap: onBackgroundTap,
            onBeginDragging: onBeginDragging,
            onPullUpProgress: { overscroll, progress, armed in
                if abs(pullOverscroll - overscroll) > 0.5 || pullArmed != armed {
                    pullOverscroll = overscroll
                    pullProgress = progress
                    pullArmed = armed
                }
            },
            onPullUpCreateNewSession: onPullUpCreateNewSession,
            row: row
        )
    }
}

/// 将 `TimelineCollectionView` 与 `UICollectionViewDiffableDataSource` 桥接至 SwiftUI 的表示层。
private struct TimelineCollection<Row: View>: UIViewRepresentable {
    let sessionId: UUID
    @Binding var isAtBottom: Bool
    let timelineVersion: UInt64
    let messages: [ChatMessage]
    let versions: [UUID: MessageVersionInfo]
    let appearance: ChatTimelineAppearance
    let colorScheme: ColorScheme
    let visualTier: NuwaVisualTier
    let topInset: CGFloat
    let bottomInset: CGFloat
    let topSafeInset: CGFloat
    let bottomSafeInset: CGFloat
    let usesSystemSafeAreaBars: Bool
    let topCommand: Int
    let latestCommand: Int
    let disclosureAnchorID: UUID?
    let disclosureAnchorToken: Int
    let jumpTargetMessageID: UUID?
    let jumpTargetToken: Int
    let onJumpHandled: (UUID) -> Void
    let streamingCoordinator: TimelineStreamingCoordinator
    let animateBoundaryJumps: Bool
    let pullUpNewChatEnabled: Bool
    let hapticEnabled: Bool
    let onBackgroundTap: () -> Void
    let onBeginDragging: () -> Void
    let onPullUpProgress: (CGFloat, CGFloat, Bool) -> Void
    let onPullUpCreateNewSession: () -> Void
    let row: (ChatMessage) -> Row

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TimelineCollectionView {
        let layout = TimelineLayout { _, _ in
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(120))
            let item = NSCollectionLayoutItem(layoutSize: size)
            let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = 18
            section.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 0, bottom: 16, trailing: 0)
            return section
        }
        let view = TimelineCollectionView(frame: .zero, timelineLayout: layout)
        view.accessibilityIdentifier = "nuwa.timeline.collectionView"
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.delaysContentTouches = false
        view.canCancelContentTouches = true
        view.keyboardDismissMode = .interactive
        if #available(iOS 16.0, *) {
            view.selfSizingInvalidation = .enabled
        }
        view.allowsSelection = false
        view.usesSystemSafeAreaBars = usesSystemSafeAreaBars

        #if compiler(>=6.2)
        if #available(iOS 26.0, *), usesSystemSafeAreaBars {
            view.contentInsetAdjustmentBehavior = .scrollableAxes
            // On ≤4GB devices, keep native Liquid Glass chrome buttons while skipping dual full-width
            // soft edge-blur passes during scrolling to prevent iOS 26 GPU/CPU spikes.
            let useSoftEdge = visualTier == .visual && !ChatMemoryBudget.isConstrainedDevice
            view.topEdgeEffect.isHidden = !useSoftEdge
            view.topEdgeEffect.style = useSoftEdge ? .soft : .hard
            view.bottomEdgeEffect.isHidden = !useSoftEdge
            view.bottomEdgeEffect.style = useSoftEdge ? .soft : .hard
        } else {
            view.contentInsetAdjustmentBehavior = .never
            if #available(iOS 26.0, *) {
                view.topEdgeEffect.isHidden = true
                view.bottomEdgeEffect.isHidden = true
            }
        }
        #else
        view.contentInsetAdjustmentBehavior = .never
        #endif
        view.applyInsets(top: topInset, bottom: bottomInset, hardwareTop: topSafeInset, hardwareBottom: bottomSafeInset)

        streamingCoordinator.onLiveRowUpdated = { [weak view] in
            view?.syncStreamingLayout()
        }
        context.coordinator.connect(view)
        return view
    }

    func updateUIView(_ view: TimelineCollectionView, context: Context) {
        streamingCoordinator.onLiveRowUpdated = { [weak view] in
            view?.syncStreamingLayout()
        }
        context.coordinator.update(self, view: view)
    }

    /// 管理 Diffable 快照增量应用、可见 Cell 最小化重配置、滚动跟随判定及底部上滑蓄力状态机的主线程协调器。
    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate, UIGestureRecognizerDelegate {
        private var input: TimelineCollection
        private var renderedSessionId: UUID?
        private var renderedVersion: UInt64 = .max
        private var renderedAppearance: ChatTimelineAppearance?
        private var renderedColorScheme: ColorScheme?
        private var renderedVisualTier: NuwaVisualTier?
        private var renderedMessages: [ChatMessage] = []
        private var indices: [UUID: Int] = [:]
        private var itemIDs: [UUID] = []
        private var dataSource: UICollectionViewDiffableDataSource<Int, UUID>?
        private var isApplyingSnapshot = false
        private var handledJumpToken = 0
        private var canPullUpNewChat = false
        private var pullUpArmed = false
        private var pullChargeStartUptime: TimeInterval = 0
        private var pullHoldArmWorkItem: DispatchWorkItem?
        private var lastReportedPullOverscroll: CGFloat = 0
        private let pullArmedHaptic = UIImpactFeedbackGenerator(style: .medium)
        private let pullUnarmedHaptic = UIImpactFeedbackGenerator(style: .light)

        init(_ input: TimelineCollection) {
            self.input = input
        }

        func connect(_ view: TimelineCollectionView) {
            view.delegate = self
            let backgroundTap = UITapGestureRecognizer(target: self, action: #selector(didTapBackground))
            backgroundTap.cancelsTouchesInView = false
            backgroundTap.delaysTouchesBegan = false
            backgroundTap.delaysTouchesEnded = false
            backgroundTap.delegate = self
            view.addGestureRecognizer(backgroundTap)
            view.onDisclosureSettled = { [weak self, weak view] following in
                guard let self, let view else { return }
                self.publish(following, from: view)
            }
            view.onLegacyReconfigureNeeded = { [weak self, weak view] indexPaths in
                guard let self, let view, let dataSource = self.dataSource, !self.isApplyingSnapshot else { return }
                var snapshot = dataSource.snapshot()
                let ids = indexPaths
                    .compactMap { dataSource.itemIdentifier(for: $0) }
                    .filter { snapshot.indexOfItem($0) != nil }
                guard !ids.isEmpty else { return }
                snapshot.reconfigureItems(ids)
                self.isApplyingSnapshot = true
                defer { self.isApplyingSnapshot = false }
                UIView.performWithoutAnimation {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    dataSource.apply(snapshot, animatingDifferences: false)
                    view.setNeedsLayout()
                    view.layoutIfNeeded()
                    CATransaction.commit()
                }
            }
            let registration = UICollectionView.CellRegistration<TimelineCell<Row>, UUID> { [weak self] cell, _, id in
                self?.configure(cell, id: id)
            }
            dataSource = UICollectionViewDiffableDataSource(collectionView: view) { view, indexPath, id in
                view.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
            }
        }

        @objc private func didTapBackground() {
            input.onBackgroundTap()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var hitView = touch.view
            while let current = hitView, current !== gestureRecognizer.view {
                if current is UIControl || current is UITextField || current is UITextView {
                    return false
                }
                if let cell = current as? UICollectionViewCell,
                   let cv = gestureRecognizer.view as? UICollectionView,
                   let ip = cv.indexPath(for: cell),
                   let id = dataSource?.itemIdentifier(for: ip),
                   id == input.appearance.editingMessageID {
                    return false
                }
                hitView = current.superview
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func update(_ updated: TimelineCollection, view: TimelineCollectionView) {
            let previous = input
            input = updated
            if !updated.pullUpNewChatEnabled && (canPullUpNewChat || lastReportedPullOverscroll > 0 || pullUpArmed) {
                canPullUpNewChat = false
                resetPullUpNewChat()
            }
            guard let dataSource, !isApplyingSnapshot else { return }

            #if compiler(>=6.2)
            if #available(iOS 26.0, *), updated.usesSystemSafeAreaBars, renderedVisualTier != updated.visualTier {
                renderedVisualTier = updated.visualTier
                let useSoftEdge = updated.visualTier == .visual && !ChatMemoryBudget.isConstrainedDevice
                view.topEdgeEffect.isHidden = !useSoftEdge
                view.topEdgeEffect.style = useSoftEdge ? .soft : .hard
                view.bottomEdgeEffect.isHidden = !useSoftEdge
                view.bottomEdgeEffect.style = useSoftEdge ? .soft : .hard
            } else {
                renderedVisualTier = updated.visualTier
            }
            #else
            renderedVisualTier = updated.visualTier
            #endif

            let sessionSwitched = renderedSessionId != updated.sessionId
            if sessionSwitched {
                renderedSessionId = updated.sessionId
                view.resetForSessionSwitch()
            }

            view.applyInsets(
                top: updated.topInset,
                bottom: updated.bottomInset,
                hardwareTop: updated.topSafeInset,
                hardwareBottom: updated.bottomSafeInset
            )

            let isStreamingReply = updated.appearance.isGenerating && updated.messages.last?.isStreaming == true
            view.setStreamingState(active: isStreamingReply, lastIndex: updated.messages.count - 1)

            // When user taps a disclosure (已思考), pin that cell's top edge BEFORE reconfiguring so it NEVER jumps!
            let disclosureToggled = !sessionSwitched && previous.disclosureAnchorToken != updated.disclosureAnchorToken
            if disclosureToggled,
               let anchorID = updated.disclosureAnchorID,
               let anchorIP = dataSource.indexPath(for: anchorID) {
                view.captureDisclosureAnchor(for: anchorIP)
            }

            var reloadedFromEmpty = false
            let messagesChanged = sessionSwitched
                || renderedVersion != updated.timelineVersion
                || renderedMessages.count != updated.messages.count
                || renderedMessages.last?.id != updated.messages.last?.id
            if messagesChanged {
                var uniqueIds: [UUID] = []
                uniqueIds.reserveCapacity(updated.messages.count)
                var nextIndices = [UUID: Int](minimumCapacity: updated.messages.count)
                for (index, message) in updated.messages.enumerated() where nextIndices[message.id] == nil {
                    nextIndices[message.id] = index
                    uniqueIds.append(message.id)
                }
                renderedVersion = updated.timelineVersion
                renderedMessages = updated.messages
                indices = nextIndices
                if sessionSwitched || itemIDs != uniqueIds {
                    let forceReload = sessionSwitched || itemIDs.isEmpty
                    itemIDs = uniqueIds
                    var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
                    snapshot.appendSections([0])
                    snapshot.appendItems(uniqueIds)
                    isApplyingSnapshot = true
                    defer { isApplyingSnapshot = false }
                    if forceReload {
                        reloadedFromEmpty = true
                        dataSource.applySnapshotUsingReloadData(snapshot)
                        if sessionSwitched {
                            // Jump straight to search-hit message if a jump is pending, otherwise last item BEFORE layoutIfNeeded()
                            // so UIKit never wastes CPU dequeuing unseen top cells 0..8 on 2,400-msg sessions.
                            let pendingTargetIdx: Int? = {
                                guard updated.jumpTargetToken != handledJumpToken,
                                      let targetId = updated.jumpTargetMessageID
                                else { return nil }
                                return nextIndices[targetId]
                            }()
                            if let targetIdx = pendingTargetIdx, let targetId = updated.jumpTargetMessageID {
                                let targetIP = IndexPath(item: targetIdx, section: 0)
                                if view.bounds.width > 0 && view.bounds.height > 0 {
                                    view.scrollToItem(at: targetIP, at: .centeredVertically, animated: false)
                                }
                                view.setNeedsLayout()
                                view.layoutIfNeeded()
                                beginSearchJump(to: targetId, at: targetIP, in: view, animated: false)
                            } else {
                                if !uniqueIds.isEmpty && view.bounds.width > 0 && view.bounds.height > 0 {
                                    let lastIP = IndexPath(item: uniqueIds.count - 1, section: 0)
                                    view.scrollToItem(at: lastIP, at: .bottom, animated: false)
                                }
                                view.setNeedsLayout()
                                view.layoutIfNeeded()
                                view.jump(toBottom: true, animated: false)
                            }
                        }
                    } else {
                        dataSource.apply(snapshot, animatingDifferences: false)
                    }
                }
                view.setNeedsLayout()
            }

            let appearanceChanged = renderedAppearance != updated.appearance
            let colorSchemeChanged = renderedColorScheme != updated.colorScheme
            renderedAppearance = updated.appearance
            renderedColorScheme = updated.colorScheme

            if disclosureToggled {
                UIView.performWithoutAnimation {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    var changedIPs: [IndexPath] = []
                    for case let cell as TimelineCell<Row> in view.visibleCells {
                        if let id = cell.key?.message.id, configure(cell, id: id), let ip = view.indexPath(for: cell) {
                            changedIPs.append(ip)
                        }
                    }
                    if #available(iOS 16.0, *) {
                        view.setNeedsLayout()
                        view.layoutIfNeeded()
                    } else if !changedIPs.isEmpty {
                        view.invalidateLegacyCellSizes(at: changedIPs)
                    } else {
                        view.setNeedsLayout()
                        view.layoutIfNeeded()
                    }
                    CATransaction.commit()
                }
                if !view.isNearBottom {
                    publish(false, from: view)
                }
            } else if !reloadedFromEmpty && (messagesChanged || appearanceChanged || colorSchemeChanged) {
                var reconfiguredIPs: [IndexPath] = []
                for case let cell as TimelineCell<Row> in view.visibleCells {
                    if let id = cell.key?.message.id, configure(cell, id: id), let ip = view.indexPath(for: cell) {
                        reconfiguredIPs.append(ip)
                    }
                }
                if #available(iOS 16.0, *) {} else if !reconfiguredIPs.isEmpty {
                    UIView.performWithoutAnimation {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        view.invalidateLegacyCellSizes(at: reconfiguredIPs)
                        view.syncBottomOffsetAfterLegacyResizeIfNeeded()
                        CATransaction.commit()
                    }
                }
            }

            if previous.topCommand != updated.topCommand {
                view.jump(toBottom: false, animated: updated.animateBoundaryJumps)
                publish(false, from: view)
            } else if previous.latestCommand != updated.latestCommand {
                view.jump(toBottom: true, animated: updated.animateBoundaryJumps)
            } else if updated.jumpTargetToken != handledJumpToken,
                      let targetId = updated.jumpTargetMessageID,
                      let targetIdx = indices[targetId] {
                let targetIP = IndexPath(item: targetIdx, section: 0)
                beginSearchJump(to: targetId, at: targetIP, in: view, animated: updated.animateBoundaryJumps)
            }
        }

        private func beginSearchJump(to id: UUID, at indexPath: IndexPath, in view: TimelineCollectionView, animated: Bool) {
            let session = input.sessionId
            let token = input.jumpTargetToken
            // Reserve this request across SwiftUI updates. Only consume it after the
            // actual hosted cell has settled, including an initial zero-sized layout.
            handledJumpToken = token
            publish(false, from: view)
            view.jump(toItemAt: indexPath, animated: animated) { [weak self] in
                guard let self, self.input.sessionId == session, self.input.jumpTargetToken == token,
                      self.input.jumpTargetMessageID == id, self.dataSource?.itemIdentifier(for: indexPath) == id else { return }
                self.input.onJumpHandled(id)
            }
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            guard let cell = cell as? TimelineCell<Row>, let id = dataSource?.itemIdentifier(for: indexPath) else { return }
            configure(cell, id: id)
        }

        @discardableResult
        private func configure(_ cell: TimelineCell<Row>, id: UUID) -> Bool {
            guard let index = indices[id] else { return false }
            let message = renderedMessages[index]
            let appearance = input.appearance
            let isLast = input.messages.last?.id == id
            let compactionSpan = appearance.compactionAfterMessage[id]
            let isEditing = appearance.editingMessageID == id
            let cellDependsOnGenerating = isLast || isEditing || message.role == .user || message.errorMessage != nil
            let key = TimelineCellKey(
                message: message,
                version: input.versions[id],
                fontSize: appearance.fontSize,
                locale: appearance.locale,
                isGenerating: cellDependsOnGenerating ? appearance.isGenerating : false,
                isLast: isLast,
                isEditing: isEditing,
                disclosureExpanded: appearance.disclosureOverrides[id],
                compactionSpan: compactionSpan,
                compactionExpanded: compactionSpan.map { appearance.compactionExpandedIDs.contains($0.id) } ?? false,
                memoryPinned: appearance.pinnedMemoryAnchors.contains(id),
                compactingProgress: (isLast && appearance.isGenerating) ? appearance.compactingProgress : nil,
                searchBlinkToken: appearance.searchBlinkMessageID == id ? appearance.searchBlinkToken : 0,
                colorScheme: input.colorScheme,
                characterModeKey: appearance.characterModeKey,
                replyState: TimelineReplyState(
                    alwaysExpandThinking: appearance.alwaysExpandThinking,
                    extractingMemoryCharacterId: appearance.extractingMemoryCharacterId,
                    invocations: appearance.invocations[id.uuidString]
                        ?? appearance.invocations[id.uuidString.lowercased()] ?? []
                )
            )
            guard cell.key != key else { return false }
            cell.update(key: key, row: input.row(message))
            return true
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            if let view = scrollView as? TimelineCollectionView {
                view.beginDragging()
                // Strict anti-accidental-trigger latch: ONLY arm bottom pull-up when the user
                // starts dragging while ALREADY resting stationary right at the true bottom
                // (not 40pt above and not catching an active deceleration bounce).
                canPullUpNewChat = input.pullUpNewChatEnabled && view.isStrictlyAtBottomForPull && !view.isDecelerating && !input.appearance.isGenerating && !renderedMessages.isEmpty
                pullUpArmed = false
                pullChargeStartUptime = 0
                if canPullUpNewChat && input.hapticEnabled {
                    pullArmedHaptic.prepare()
                }
            }
            input.onBeginDragging()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let view = scrollView as? TimelineCollectionView, view.isDragging || view.isDecelerating else { return }
            updateFollowing(view)
            updatePullUpNewChat(view)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
            guard let view = scrollView as? TimelineCollectionView else { return }
            let shouldTriggerNewChat = input.pullUpNewChatEnabled && canPullUpNewChat && pullUpArmed && !input.appearance.isGenerating && !renderedMessages.isEmpty
            resetPullUpNewChat()
            if !willDecelerate { updateFollowing(view) }
            if shouldTriggerNewChat {
                input.onPullUpCreateNewSession()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            resetPullUpNewChat()
            if let view = scrollView as? TimelineCollectionView { updateFollowing(view) }
        }

        private func updatePullUpNewChat(_ view: TimelineCollectionView) {
            guard view.isDragging, input.pullUpNewChatEnabled, canPullUpNewChat, !input.appearance.isGenerating else {
                if lastReportedPullOverscroll > 0 || pullUpArmed {
                    resetPullUpNewChat()
                }
                return
            }
            let rawOverscroll = view.bottomOverscrollDistance
            if rawOverscroll <= 1 {
                if lastReportedPullOverscroll > 0 || pullUpArmed {
                    pullUpArmed = false
                    lastReportedPullOverscroll = 0
                    input.onPullUpProgress(0, 0, false)
                }
                return
            }
            let deadzone: CGFloat = 28
            let triggerSpan: CGFloat = 108
            if rawOverscroll <= deadzone {
                pullChargeStartUptime = 0
                pullHoldArmWorkItem?.cancel()
                pullHoldArmWorkItem = nil
            } else if pullChargeStartUptime == 0 {
                pullChargeStartUptime = ProcessInfo.processInfo.systemUptime
            }
            let linearProgress = min(1, max(0, (rawOverscroll - deadzone) / triggerSpan))
            // Progressive heavy viscous feel: slow initial ramp requiring deliberate sustained pull (~250pt finger travel)
            let progress = CGFloat(pow(Double(linearProgress), 1.32))
            let elapsed = pullChargeStartUptime > 0 ? (ProcessInfo.processInfo.systemUptime - pullChargeStartUptime) : 0
            let reachedDistance = rawOverscroll >= (deadzone + triggerSpan)
            let heldLongEnough = pullChargeStartUptime > 0 && elapsed >= 0.18
            let armed = heldLongEnough && reachedDistance
            if reachedDistance && !armed && pullHoldArmWorkItem == nil {
                let remaining = max(0.016, 0.18 - elapsed)
                let work = DispatchWorkItem { [weak self, weak view] in
                    guard let self, let view else { return }
                    self.pullHoldArmWorkItem = nil
                    if view.isDragging && self.canPullUpNewChat {
                        self.updatePullUpNewChat(view)
                    }
                }
                pullHoldArmWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
            } else if !reachedDistance {
                pullHoldArmWorkItem?.cancel()
                pullHoldArmWorkItem = nil
            }
            if armed != pullUpArmed {
                if armed || !reachedDistance {
                    pullUpArmed = armed
                    if input.hapticEnabled {
                        if armed {
                            pullArmedHaptic.impactOccurred(intensity: 0.9)
                        } else {
                            pullUnarmedHaptic.impactOccurred(intensity: 0.55)
                        }
                    }
                }
            }
            lastReportedPullOverscroll = rawOverscroll
            input.onPullUpProgress(rawOverscroll, progress, pullUpArmed)
        }

        private func resetPullUpNewChat() {
            pullHoldArmWorkItem?.cancel()
            pullHoldArmWorkItem = nil
            canPullUpNewChat = false
            pullUpArmed = false
            pullChargeStartUptime = 0
            if lastReportedPullOverscroll > 0 {
                lastReportedPullOverscroll = 0
                input.onPullUpProgress(0, 0, false)
            }
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            (scrollView as? TimelineCollectionView)?.finishBoundaryAnimation()
        }

        private func updateFollowing(_ view: TimelineCollectionView) {
            let following = view.isNearBottom
            guard view.followsLatest != following else { return }
            view.followsLatest = following
            publish(following, from: view)
        }

        private func publish(_ following: Bool, from view: TimelineCollectionView) {
            Task { @MainActor [weak self, weak view] in
                guard let self, let view else { return }
                if !view.hasDisclosureAnchor && view.followsLatest != following {
                    view.followsLatest = following
                }
                if input.isAtBottom != following {
                    input.isAtBottom = following
                }
            }
        }
    }
}

/// 自定义组合布局：在流式输出活跃时清零末尾 Cell 自增高产生的系统自动 `contentOffsetAdjustment`，防止与手动贴底或用户上滑回看位置冲突。
private final class TimelineLayout: UICollectionViewCompositionalLayout {
    var suppressLastItemOffsetAdjustment = false
    var lastItemIndex = -1

    override func invalidationContext(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(
            forPreferredLayoutAttributes: preferredAttributes,
            withOriginalAttributes: originalAttributes
        )
        if suppressLastItemOffsetAdjustment,
           preferredAttributes.representedElementCategory == .cell,
           preferredAttributes.indexPath.item == lastItemIndex {
            context.contentOffsetAdjustment = .zero
        }
        return context
    }
}

/// 单个时间线 Cell 的完整渲染输入等价键：仅当该键不等时才更新内部 SwiftUI 宿主视图，隔离无关行重绘。
private struct TimelineCellKey: Equatable {
    let message: ChatMessage
    let version: MessageVersionInfo?
    let fontSize: Double
    let locale: AppLocale
    let isGenerating: Bool
    let isLast: Bool
    let isEditing: Bool
    let disclosureExpanded: Bool?
    let compactionSpan: CompactionSpan?
    let compactionExpanded: Bool
    let memoryPinned: Bool
    let compactingProgress: CompactionProgress?
    let searchBlinkToken: Int
    let colorScheme: ColorScheme
    let characterModeKey: String?
    let replyState: TimelineReplyState
}

/// iOS 15 兼容层自增高 Cell 布局刷新与高度漂移检测协议。
@MainActor
private protocol LegacySelfSizingTimelineCell: AnyObject {
    func flushLegacyHostLayout()
    func needsLegacyHeightInvalidation(for width: CGFloat) -> Bool
}

/// iOS 15 专用的 Cell 内嵌 `UIHostingController`：通过反向抵消 `additionalSafeAreaInsets` 消除窗口安全区传递造成的 `sizeThatFits` 高度膨胀。
private final class LegacyCellHostingController<Content: View>: UIHostingController<Content> {
    var onDidLayout: (() -> Void)?
    private var isAdjustingSafeArea = false

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        guard !isAdjustingSafeArea else { return }
        let current = view.safeAreaInsets
        guard abs(current.top) > 0.01 || abs(current.left) > 0.01 || abs(current.bottom) > 0.01 || abs(current.right) > 0.01 else {
            return
        }
        isAdjustingSafeArea = true
        additionalSafeAreaInsets = UIEdgeInsets(
            top: additionalSafeAreaInsets.top - current.top,
            left: additionalSafeAreaInsets.left - current.left,
            bottom: additionalSafeAreaInsets.bottom - current.bottom,
            right: additionalSafeAreaInsets.right - current.right
        )
        isAdjustingSafeArea = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onDidLayout?()
    }
}

/// 时间线消息复用单元：iOS 16+ 采用复用友好的 `UIHostingConfiguration`（保留底层 `AttributeGraph`）并消除 1px 浮点舍入抖动；iOS 15 回退至自适应高度的 `LegacyCellHostingController`。
private final class TimelineCell<Row: View>: UICollectionViewCell, LegacySelfSizingTimelineCell {
    private(set) var key: TimelineCellKey?

    private var legacyHost: LegacyCellHostingController<AnyView>?
    private var isMeasuringLegacy = false
    private var pendingLegacyInvalidation = false
    private var lastInvalidatedLegacyHeight: CGFloat = 0

    override var safeAreaInsets: UIEdgeInsets { .zero }

    private var enclosingTimelineView: TimelineCollectionView? {
        var cursor = superview
        while let current = cursor {
            if let cv = current as? TimelineCollectionView { return cv }
            cursor = current.superview
        }
        return nil
    }

    private func findParentViewController() -> UIViewController? {
        var responder: UIResponder? = superview
        while let next = responder {
            if let vc = next as? UIViewController { return vc }
            responder = next.next
        }
        return nil
    }

    private func syncLegacyHostParent() {
        guard let host = legacyHost else { return }
        guard window != nil, let parentVC = findParentViewController() else {
            if host.parent != nil {
                host.willMove(toParent: nil)
                host.removeFromParent()
            }
            return
        }
        if host.parent !== parentVC {
            if host.parent != nil {
                host.willMove(toParent: nil)
                host.removeFromParent()
            }
            parentVC.addChild(host)
            if host.view.superview !== contentView {
                contentView.addSubview(host.view)
            }
            host.didMove(toParent: parentVC)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if #available(iOS 16.0, *) {} else {
            syncLegacyHostParent()
        }
    }

    func flushLegacyHostLayout() {
        guard let host = legacyHost else { return }
        isMeasuringLegacy = true
        defer { isMeasuringLegacy = false }
        host.view.invalidateIntrinsicContentSize()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
    }

    private func measureLegacyHeight(for width: CGFloat, flushLayout: Bool) -> CGFloat? {
        guard let host = legacyHost, width > 1 else { return nil }
        if flushLayout {
            flushLegacyHostLayout()
        }
        isMeasuringLegacy = true
        defer { isMeasuringLegacy = false }
        let measured = host.sizeThatFits(in: CGSize(width: width, height: .infinity))
        guard measured.height.isFinite, measured.height > 0 else { return nil }
        return max(1, ceil(measured.height))
    }

    func needsLegacyHeightInvalidation(for width: CGFloat) -> Bool {
        guard let targetHeight = measureLegacyHeight(for: width, flushLayout: true) else { return false }
        if abs(targetHeight - bounds.height) > 0.5 {
            lastInvalidatedLegacyHeight = targetHeight
            return true
        }
        return false
    }

    private func checkLegacyHeightDriftIfNeeded() {
        guard !isMeasuringLegacy,
              !pendingLegacyInvalidation,
              key != nil,
              bounds.width > 1,
              bounds.height > 1,
              window != nil,
              let cv = enclosingTimelineView,
              !cv.isTracking,
              !cv.isDragging,
              let measured = measureLegacyHeight(for: bounds.width, flushLayout: false),
              abs(measured - bounds.height) > 1.5,
              abs(measured - lastInvalidatedLegacyHeight) > 0.5
        else { return }

        lastInvalidatedLegacyHeight = measured
        pendingLegacyInvalidation = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingLegacyInvalidation = false
            guard self.key != nil,
                  self.window != nil,
                  let cv = self.enclosingTimelineView,
                  !cv.isTracking,
                  !cv.isDragging,
                  let ip = cv.indexPath(for: self),
                  let latest = self.measureLegacyHeight(for: self.bounds.width, flushLayout: false),
                  abs(latest - self.bounds.height) > 1.5
            else { return }
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cv.invalidateLegacyCellSizes(at: [ip])
                cv.syncBottomOffsetAfterLegacyResizeIfNeeded()
                CATransaction.commit()
            }
        }
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let proposedHeight = layoutAttributes.size.height
        if #available(iOS 16.0, *) {
            let fitted = super.preferredLayoutAttributesFitting(layoutAttributes)
            let scale = max(1, traitCollection.displayScale)
            let deltaInPixels = abs(fitted.size.height - proposedHeight) * scale
            // SwiftUI can round differently by one pixel as UIKit settles the scroll bounds.
            if proposedHeight > 0, deltaInPixels <= 1.001 {
                fitted.size.height = proposedHeight
            }
            return fitted
        } else {
            let targetWidth = layoutAttributes.size.width
            let fitted: UICollectionViewLayoutAttributes
            if targetWidth > 1,
               let measuredHeight = measureLegacyHeight(for: targetWidth, flushLayout: false),
               let copied = layoutAttributes.copy() as? UICollectionViewLayoutAttributes {
                copied.size = CGSize(width: targetWidth, height: measuredHeight)
                fitted = copied
            } else {
                fitted = super.preferredLayoutAttributesFitting(layoutAttributes)
            }
            let scale = max(1, traitCollection.displayScale)
            let deltaInPixels = abs(fitted.size.height - proposedHeight) * scale
            if proposedHeight > 0, deltaInPixels <= 1.001 {
                fitted.size.height = proposedHeight
            }
            return fitted
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        key = nil
        lastInvalidatedLegacyHeight = 0
        // Keep UIHostingContentView alive across cell reuse on iOS 16+ so UIKit reuses the
        // existing SwiftUI AttributeGraph instead of destroying & rebuilding it on every scroll cell.
        if #available(iOS 16.0, *) {} else {
            legacyHost?.rootView = AnyView(EmptyView())
        }
    }

    func update(key: TimelineCellKey, row: Row) {
        self.key = key
        lastInvalidatedLegacyHeight = 0
        contentView.clipsToBounds = false
        let wrapped = row
            .environment(\.colorScheme, key.colorScheme)
            .environment(\.nuwaFontScale, CGFloat(key.fontSize / 16.0))
        if #available(iOS 16.0, *) {
            contentConfiguration = UIHostingConfiguration {
                wrapped
            }
            .margins(.all, 0)
        } else {
            let root = AnyView(wrapped.fixedSize(horizontal: false, vertical: true))
            if let host = legacyHost {
                host.rootView = root
                host.view.invalidateIntrinsicContentSize()
                host.view.setNeedsLayout()
            } else {
                let host = LegacyCellHostingController(rootView: root)
                host.view.backgroundColor = .clear
                host.view.translatesAutoresizingMaskIntoConstraints = false
                host.view.setContentCompressionResistancePriority(.required, for: .vertical)
                host.view.setContentHuggingPriority(.defaultLow, for: .vertical)
                host.onDidLayout = { [weak self] in
                    self?.checkLegacyHeightDriftIfNeeded()
                }
                contentView.addSubview(host.view)
                let bottomConstraint = host.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
                bottomConstraint.priority = .defaultHigh
                NSLayoutConstraint.activate([
                    host.view.topAnchor.constraint(equalTo: contentView.topAnchor),
                    host.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                    host.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                    bottomConstraint,
                ])
                legacyHost = host
                syncLegacyHostParent()
            }
        }
    }
}

/// 定制版 `UICollectionView`：负责悬浮顶栏/输入栏安全区内边距对齐、流式输出帧合并贴底、思考展开锚定及键盘弹出时的阅读锚点恢复。
private final class TimelineCollectionView: UICollectionView {
    private let timelineLayout: TimelineLayout

    var followsLatest = true
    var usesSystemSafeAreaBars = false
    var onDisclosureSettled: ((Bool) -> Void)?
    var onLegacyReconfigureNeeded: (([IndexPath]) -> Void)?
    private var isStreaming = false
    private var lastItemIndex = -1
    private var isSyncingStreaming = false
    private var pendingStreamingSync = false
    private var isReconcilingInsets = false
    private var isInLayoutSubviews = false
    private var isAdjustingOffset = false
    private var layoutOffsetPasses = 0
    private var scheduledOffsetPassReset = false
    private var pinnedToTop = false
    private var animatingBoundary = false
    private var laidOutSize = CGSize.zero
    private var lastAdjustedInset = UIEdgeInsets.zero
    private var chromeTopInset: CGFloat = 0
    private var chromeBottomInset: CGFloat = 0
    private var hardwareTopInset: CGFloat = 0
    private var hardwareBottomInset: CGFloat = 0
    private var focusAnchor: (IndexPath, CGFloat)?
    private var disclosureAnchor: (IndexPath, CGFloat)?
    private var searchJumpTask: Task<Void, Never>?
    var hasDisclosureAnchor: Bool { disclosureAnchor != nil }
    private var disclosureAnchorGeneration = 0
    private weak var touchedInput: UIView?
    private lazy var focusProbe = TimelineFocusProbe { [weak self] input in
        guard let self, !followsLatest else { return }
        focusAnchor = readingPosition(in: visibleViewport)
        touchedInput = input
    }

    init(frame: CGRect, timelineLayout: TimelineLayout) {
        self.timelineLayout = timelineLayout
        super.init(frame: frame, collectionViewLayout: timelineLayout)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func touchesShouldCancel(in view: UIView) -> Bool {
        true
    }

    private func isValidIndexPath(_ ip: IndexPath) -> Bool {
        ip.section >= 0 && ip.section < numberOfSections && ip.item >= 0 && ip.item < numberOfItems(inSection: ip.section)
    }

    private func layoutFrame(for ip: IndexPath) -> CGRect? {
        guard isValidIndexPath(ip) else { return nil }
        return collectionViewLayout.layoutAttributesForItem(at: ip)?.frame
    }

    private var effectiveInset: UIEdgeInsets { adjustedContentInset }
    private var topOffset: CGFloat { -effectiveInset.top }
    private var bottomOffset: CGFloat { max(topOffset, contentSize.height + effectiveInset.bottom - bounds.height) }
    private var visibleViewport: CGRect {
        CGRect(
            x: contentOffset.x,
            y: contentOffset.y + effectiveInset.top,
            width: bounds.width,
            height: max(0, bounds.height - effectiveInset.top - effectiveInset.bottom)
        )
    }
    var isNearBottom: Bool { contentOffset.y >= bottomOffset - 40 }
    var isStrictlyAtBottomForPull: Bool { contentOffset.y >= bottomOffset - 4 }
    var bottomOverscrollDistance: CGFloat { max(0, contentOffset.y - bottomOffset) }

    func setStreamingState(active: Bool, lastIndex: Int) {
        isStreaming = active
        lastItemIndex = lastIndex
        timelineLayout.suppressLastItemOffsetAdjustment = active
        timelineLayout.lastItemIndex = lastIndex
    }

    /// Coalesces live streaming self-sizing + bottom offset to the next runloop turn (never re-entering
    /// layout synchronously mid-SwiftUI-update, preventing iOS 26 layout recursion and frame spikes).
    func syncStreamingLayout() {
        guard !pendingStreamingSync,
              disclosureAnchor == nil,
              !isDragging, !isTracking, !isDecelerating,
              bounds.width > 0, bounds.height > 0
        else { return }
        pendingStreamingSync = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingStreamingSync = false
            self.performCoalescedStreamingSync()
        }
    }

    private func performCoalescedStreamingSync() {
        guard !isSyncingStreaming,
              !isInLayoutSubviews,
              disclosureAnchor == nil,
              !isDragging, !isTracking, !isDecelerating,
              bounds.width > 0, bounds.height > 0
        else { return }
        isSyncingStreaming = true
        defer { isSyncingStreaming = false }

        if #available(iOS 16.0, *) {
            // UIHostingConfiguration + selfSizingInvalidation = .enabled automatically invalidates
            // cell sizing ONLY when line wrapping actually changes intrinsic height, and layoutSubviews()
            // pins contentOffset to bottomOffset in the same CATransaction. Avoid forcing synchronous
            // cell.invalidateIntrinsicContentSize() + layoutIfNeeded() on same-line token updates.
            guard followsLatest && !animatingBoundary else { return }
            setNeedsLayout()
            if abs(contentOffset.y - bottomOffset) > 0.5 {
                setOffsetImmediate(bottomOffset)
            }
        } else {
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let lastIP = IndexPath(item: lastItemIndex, section: 0)
                var heightChanged = false
                if lastItemIndex >= 0,
                   isValidIndexPath(lastIP),
                   let cell = cellForItem(at: lastIP) as? LegacySelfSizingTimelineCell {
                    heightChanged = cell.needsLegacyHeightInvalidation(for: bounds.width)
                }
                if heightChanged {
                    invalidateLegacyCellSizes(at: [lastIP])
                }
                if followsLatest && !animatingBoundary {
                    setOffsetImmediate(bottomOffset)
                }
                CATransaction.commit()
            }
        }
    }

    /// Explicitly feeds updated self-sized cell heights into `UICollectionViewCompositionalLayout`'s
    /// preferred-sizes solver on iOS 15, falling back to `reconfigureItems` if any item height remains stale.
    @discardableResult
    func invalidateLegacyCellSizes(at indexPaths: [IndexPath]) -> Bool {
        guard bounds.width > 1, !indexPaths.isEmpty else { return false }
        let uniqueSorted = Array(Set(indexPaths)).filter { isValidIndexPath($0) }.sorted()
        guard !uniqueSorted.isEmpty else { return false }

        var invalidatedAny = false
        var expectedHeights: [(IndexPath, CGFloat)] = []

        for ip in uniqueSorted {
            guard let cell = cellForItem(at: ip),
                  let original = collectionViewLayout.layoutAttributesForItem(at: ip)
            else { continue }

            if let legacyCell = cell as? LegacySelfSizingTimelineCell {
                legacyCell.flushLegacyHostLayout()
            }
            guard let originalCopy = original.copy() as? UICollectionViewLayoutAttributes else { continue }
            if originalCopy.size.width <= 1 {
                originalCopy.size.width = bounds.width
            }
            let preferred = cell.preferredLayoutAttributesFitting(originalCopy)
            expectedHeights.append((ip, preferred.size.height))

            if abs(preferred.size.height - original.size.height) > 0.5 {
                if collectionViewLayout.shouldInvalidateLayout(
                    forPreferredLayoutAttributes: preferred,
                    withOriginalAttributes: original
                ) {
                    let context = collectionViewLayout.invalidationContext(
                        forPreferredLayoutAttributes: preferred,
                        withOriginalAttributes: original
                    )
                    collectionViewLayout.invalidateLayout(with: context)
                }
                invalidatedAny = true
            }
        }

        if invalidatedAny {
            setNeedsLayout()
            layoutIfNeeded()
        }

        var unresolved: [IndexPath] = []
        for (ip, targetHeight) in expectedHeights {
            let solvedHeight = collectionViewLayout.layoutAttributesForItem(at: ip)?.size.height ?? 0
            if abs(solvedHeight - targetHeight) > 1.0 {
                unresolved.append(ip)
            }
        }
        if !unresolved.isEmpty && !isTracking && !isDragging {
            onLegacyReconfigureNeeded?(unresolved)
            invalidatedAny = true
        }
        return invalidatedAny
    }

    func resetForSessionSwitch() {
        cancelSearchJump()
        followsLatest = true
        pinnedToTop = false
        animatingBoundary = false
        disclosureAnchor = nil
        disclosureAnchorGeneration += 1
        clearFocusAnchor()
    }

    func syncBottomOffsetAfterLegacyResizeIfNeeded() {
        guard disclosureAnchor == nil,
              followsLatest,
              !animatingBoundary,
              !isDragging,
              !isTracking,
              !isDecelerating
        else { return }
        setOffsetImmediate(bottomOffset)
    }

    func applyInsets(top: CGFloat, bottom: CGFloat, hardwareTop: CGFloat, hardwareBottom: CGFloat) {
        chromeTopInset = max(0, top)
        chromeBottomInset = max(0, bottom)
        hardwareTopInset = max(0, hardwareTop)
        hardwareBottomInset = max(0, hardwareBottom)
        reconcileInsets(adjustOffset: !isInLayoutSubviews)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        guard !isInLayoutSubviews else { return }
        reconcileInsets(adjustOffset: true)
    }

    override func adjustedContentInsetDidChange() {
        super.adjustedContentInsetDidChange()
        guard usesSystemSafeAreaBars, !isInLayoutSubviews, !isReconcilingInsets else { return }
        if disclosureAnchor == nil && !isDragging && !isTracking && !isDecelerating {
            if followsLatest {
                setOffsetImmediate(bottomOffset)
            } else if pinnedToTop {
                setOffsetImmediate(topOffset)
            }
        }
    }

    /// Guarantees the first message NEVER hides behind the floating top header and the last message
    /// NEVER hides behind the floating composer — unaffected by drawer scale transforms.
    private func reconcileInsets(adjustOffset: Bool = true) {
        guard !isReconcilingInsets else { return }
        isReconcilingInsets = true
        defer { isReconcilingInsets = false }

        let next: UIEdgeInsets
        if usesSystemSafeAreaBars {
            if safeAreaInsets.top > hardwareTopInset + 10 || safeAreaInsets.bottom > hardwareBottomInset + 10 {
                next = .zero
            } else {
                let requiredTop = hardwareTopInset + chromeTopInset
                let requiredBottom = hardwareBottomInset + chromeBottomInset
                next = UIEdgeInsets(
                    top: max(0, requiredTop - safeAreaInsets.top),
                    left: 0,
                    bottom: max(0, requiredBottom - safeAreaInsets.bottom),
                    right: 0
                )
            }
        } else {
            next = UIEdgeInsets(
                top: max(safeAreaInsets.top, hardwareTopInset) + chromeTopInset,
                left: 0,
                bottom: max(safeAreaInsets.bottom, hardwareBottomInset) + chromeBottomInset,
                right: 0
            )
        }

        guard abs(contentInset.top - next.top) > 0.5 || abs(contentInset.bottom - next.bottom) > 0.5 else {
            return
        }
        let anchor = (adjustOffset && !followsLatest && !pinnedToTop && !isDragging && disclosureAnchor == nil && laidOutSize.height > 0)
            ? readingPosition(in: visibleViewport)
            : nil
        contentInset = next
        if !usesSystemSafeAreaBars {
            verticalScrollIndicatorInsets = next
        }
        guard adjustOffset, disclosureAnchor == nil, bounds.width > 0, bounds.height > 0 else { return }
        if followsLatest && !isDragging && !isTracking && !isDecelerating {
            setOffsetImmediate(bottomOffset)
        } else if pinnedToTop && !isDragging && !isTracking && !isDecelerating {
            setOffsetImmediate(topOffset)
        } else if let (ip, relativeY) = anchor,
                  let frame = layoutFrame(for: ip) {
            setOffsetImmediate(max(topOffset, min(bottomOffset, frame.minY - effectiveInset.top - relativeY)))
        }
    }

    /// Captures the exact visual top edge of the cell whose thinking disclosure is toggling,
    /// and holds that anchor across all self-sizing passes until layout settles.
    func captureDisclosureAnchor(for indexPath: IndexPath) {
        cancelSearchJump()
        guard isValidIndexPath(indexPath) else { return }
        pinnedToTop = false
        animatingBoundary = false
        followsLatest = false
        clearFocusAnchor()

        let currentFrame = cellForItem(at: indexPath)?.frame ?? layoutFrame(for: indexPath)
        if let currentFrame {
            disclosureAnchor = (indexPath, currentFrame.minY - contentOffset.y)
            disclosureAnchorGeneration += 1
            let gen = disclosureAnchorGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, self.disclosureAnchorGeneration == gen else { return }
                self.disclosureAnchor = nil
                if !self.isDragging && !self.isTracking && !self.isDecelerating {
                    let nearBottom = self.isNearBottom
                    self.followsLatest = nearBottom
                    self.onDisclosureSettled?(nearBottom)
                }
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        focusProbe.view?.removeGestureRecognizer(focusProbe)
        window?.addGestureRecognizer(focusProbe)
        if window != nil && !isInLayoutSubviews {
            reconcileInsets(adjustOffset: true)
        }
    }

    func beginDragging() {
        cancelSearchJump()
        pinnedToTop = false
        animatingBoundary = false
        disclosureAnchor = nil
        disclosureAnchorGeneration += 1
        clearFocusAnchor()
    }

    func finishBoundaryAnimation() {
        animatingBoundary = false
        setNeedsLayout()
    }

    private func clearFocusAnchor() {
        focusAnchor = nil
        touchedInput = nil
    }

    private func scheduleOffsetPassResetIfNeeded() {
        guard !scheduledOffsetPassReset else { return }
        scheduledOffsetPassReset = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledOffsetPassReset = false
            self.layoutOffsetPasses = 0
        }
    }

    override func layoutSubviews() {
        if isInLayoutSubviews {
            super.layoutSubviews()
            return
        }
        isInLayoutSubviews = true
        defer { isInLayoutSubviews = false }

        let previousSize = laidOutSize
        let previousInset = lastAdjustedInset
        let sizeChanged = previousSize != bounds.size
        var readingAnchor: (IndexPath, CGFloat)?
        if disclosureAnchor == nil, sizeChanged, !followsLatest, !pinnedToTop, !isDragging, previousSize.height > 0 {
            let oldViewport = CGRect(
                x: contentOffset.x,
                y: contentOffset.y + previousInset.top,
                width: previousSize.width,
                height: max(0, previousSize.height - previousInset.top - previousInset.bottom)
            )
            if previousSize.width == bounds.width, previousSize.height > bounds.height,
               touchedInput?.isFirstResponder == true, let focusAnchor {
                readingAnchor = focusAnchor
            } else {
                readingAnchor = readingPosition(in: oldViewport)
            }
        }
        if sizeChanged { clearFocusAnchor() }
        laidOutSize = bounds.size
        if sizeChanged { reconcileInsets(adjustOffset: false) }
        lastAdjustedInset = effectiveInset

        if isStreaming && disclosureAnchor == nil && !sizeChanged && !isDragging && !isTracking && !isDecelerating {
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                super.layoutSubviews()
                if (followsLatest || pinnedToTop) && !animatingBoundary {
                    applyBoundedLayoutOffset(pinnedToTop ? topOffset : bottomOffset)
                }
                CATransaction.commit()
            }
            return
        }

        super.layoutSubviews()

        guard bounds.width > 0, bounds.height > 0 else { return }

        if let (anchorIP, relativeToOffset) = disclosureAnchor, !isDragging && !isTracking {
            if let frame = layoutFrame(for: anchorIP) {
                applyBoundedLayoutOffset(max(topOffset, min(bottomOffset, frame.minY - relativeToOffset)))
            }
        } else if (followsLatest || pinnedToTop) && !isDragging && !isTracking && !isDecelerating && (!animatingBoundary || sizeChanged) {
            animatingBoundary = false
            applyBoundedLayoutOffset(pinnedToTop ? topOffset : bottomOffset)
        } else if let (indexPath, relativeY) = readingAnchor,
                  let frame = layoutFrame(for: indexPath) {
            applyBoundedLayoutOffset(max(topOffset, min(bottomOffset, frame.minY - effectiveInset.top - relativeY)))
        }
    }

    func jump(toBottom: Bool, animated: Bool) {
        cancelSearchJump()
        clearFocusAnchor()
        disclosureAnchor = nil
        disclosureAnchorGeneration += 1
        followsLatest = toBottom
        pinnedToTop = !toBottom
        guard bounds.width > 0, bounds.height > 0 else { return }
        let y = toBottom ? bottomOffset : topOffset
        guard y.isFinite else { return }
        let distance = abs(contentOffset.y - y)
        animatingBoundary = animated && distance > 1 && distance <= bounds.height
        setContentOffset(CGPoint(x: 0, y: y), animated: animatingBoundary)
        setNeedsLayout()
    }

    private func cancelSearchJump() {
        searchJumpTask?.cancel()
        searchJumpTask = nil
    }

    func jump(toItemAt indexPath: IndexPath, animated: Bool, onSettled: @escaping @MainActor () -> Void) {
        cancelSearchJump()
        clearFocusAnchor()
        disclosureAnchor = nil
        disclosureAnchorGeneration += 1
        followsLatest = false
        pinnedToTop = false
        animatingBoundary = false
        guard isValidIndexPath(indexPath) else { return }
        if bounds.width > 0, bounds.height > 0 {
            animatingBoundary = animated && window != nil
            scrollToItem(at: indexPath, at: .centeredVertically, animated: animatingBoundary)
        }
        setNeedsLayout()
        // UIKit can start with estimated heights while the search keyboard and drawer
        // are leaving. Reconcile outside layoutSubviews, never recursively during layout.
        let started = ProcessInfo.processInfo.systemUptime
        searchJumpTask = Task { @MainActor [weak self] in
            var previous: (cell: CGRect, viewport: CGRect)?
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 20_000_000) } catch { return }
                guard let self, !Task.isCancelled, self.isValidIndexPath(indexPath) else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                guard elapsed < 5 else { return }
                // UIKit omits didEndScrollingAnimation for an already-centred item.
                if self.animatingBoundary && elapsed < 0.6 { continue }
                self.animatingBoundary = false
                guard let sample = self.searchJumpSample(at: indexPath) else {
                    previous = nil
                    continue
                }
                if previous?.cell == sample.cell, previous?.viewport == sample.viewport {
                    self.searchJumpTask = nil
                    onSettled()
                    return
                }
                previous = sample
            }
        }
    }

    private func searchJumpSample(at ip: IndexPath) -> (cell: CGRect, viewport: CGRect)? {
        guard let window, !isInLayoutSubviews, !isTracking, !isDragging, !isDecelerating,
              bounds.width > 0, bounds.height > 0 else { return nil }
        layoutIfNeeded()
        let viewport = visibleViewport
        guard !viewport.isEmpty, let frame = layoutFrame(for: ip), !frame.isEmpty else { return nil }
        // Center a short reply inside the readable space, not underneath either
        // floating bar. Align an oversized message at its top.
        let y = frame.minY - effectiveInset.top - max(0, (viewport.height - frame.height) * 0.5)
        let target = max(topOffset, min(bottomOffset, y))
        if abs(target - contentOffset.y) > 0.5 {
            setOffsetImmediate(target)
            setNeedsLayout()
            return nil
        }
        guard let cell = cellForItem(at: ip), cell.window === window, indexPath(for: cell) == ip else { return nil }
        let actual = cell.convert(cell.bounds, to: window)
        let visible = convert(viewport, to: window).intersection(window.bounds)
        guard !actual.isEmpty, !visible.isEmpty, actual.intersects(visible),
              visible.minX <= actual.midX, actual.midX <= visible.maxX,
              actual.minY >= visible.minY - 1,
              actual.minY + min(actual.height, visible.height) <= visible.maxY + 1 else { return nil }
        return (actual.integral, visible.integral)
    }

    /// Caps synchronous contentOffset updates per runloop turn so self-sizing cells on iOS 18
    /// can never trigger `UICollectionViewRecursion` ("stuck in its update/layout loop").
    private func applyBoundedLayoutOffset(_ y: CGFloat) {
        guard layoutOffsetPasses < 4 else { return }
        guard abs(contentOffset.y - y) > 0.5 else { return }
        layoutOffsetPasses += 1
        scheduleOffsetPassResetIfNeeded()
        setOffsetImmediate(y)
    }

    private func setOffsetImmediate(_ y: CGFloat) {
        guard !isAdjustingOffset, y.isFinite, bounds.width > 0, bounds.height > 0 else { return }
        guard abs(contentOffset.y - y) > 0.5 else { return }
        isAdjustingOffset = true
        defer { isAdjustingOffset = false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentOffset = CGPoint(x: 0, y: y)
        CATransaction.commit()
    }

    private func readingPosition(in viewport: CGRect) -> (IndexPath, CGFloat)? {
        guard let cell = visibleCells.filter({ $0.frame.intersects(viewport) }).min(by: { $0.frame.minY < $1.frame.minY }),
              let indexPath = indexPath(for: cell) else { return nil }
        return (indexPath, cell.frame.minY - viewport.minY)
    }
}

/// 挂载于 `UIWindow` 的非阻塞焦点探测手势：在用户点击非底部状态下的消息内嵌可编辑文本框前提前捕获当前视口阅读锚点。
private final class TimelineFocusProbe: UIGestureRecognizer {
    let onFocus: (UIView) -> Void

    init(onFocus: @escaping (UIView) -> Void) {
        self.onFocus = onFocus
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        var ancestor = touches.first?.view
        while let view = ancestor {
            if view is UITextField || (view as? UITextView)?.isEditable == true {
                if !view.isFirstResponder { onFocus(view) }
                break
            }
            ancestor = view.superview
        }
        state = .failed
    }
}
