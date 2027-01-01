import SwiftUI
import UIKit

/// 模块职责：提供顶栏四色上下文窗口压力圆环触发器（`ContextStatusTriggerButton`）、三端统一的“会话设置与上下文记忆”管理面板（`ContextMemorySheetView`）以及按轮次自选导出 Markdown/ZIP 面板（`SelectiveRoundsExportSheetView`）。
/// 调用链与依赖：上游由 `ChatView` 顶栏与弹窗层挂载；下游依赖 `ChatStore`、`SettingsStore`、`SpeechService`、`ContextCompaction`、`CompactionRejection` 与 `ExportPresenter`。
/// 核心约束：
/// 1. 隐私与代付二次确认：非 RankAI 免费通道首次开启会话自动压缩（`.enableAutoCompact`）或单次手动整理（`.manualDisclosure`）前必须弹窗披露数据发往平台代付端点的范围，且审批严格校验当时的 `providerGeneration` 与会话 ID 未变更。
/// 2. 停用记忆防误删保护：存在已停用历史记忆时手动重新整理须经 `.overwriteDisabled` 确认，且“全部还原原文”仅停用而不物理删除记忆块，支持跨重启一键重新启用。
/// 3. 创作模式实测输入口径隔离：多角色创作会话（`creationSession`）仅展示单次请求的 `latestSingleRequestInput`，不将导演与角色多次子调用合并值与单窗口上限直接混比。

/// 上下文窗口占用压力四级颜色分级（绿 <50%、黄 50%~75%、橙 75%~90%、红 ≥90%）。
enum ContextPressureLevel {
    case green
    case yellow
    case orange
    case red

    init(pressure: Double) {
        if pressure >= 0.9 {
            self = .red
        } else if pressure >= 0.75 {
            self = .orange
        } else if pressure >= 0.5 {
            self = .yellow
        } else {
            self = .green
        }
    }

    var color: Color {
        switch self {
        case .green: return Color(red: 34 / 255, green: 197 / 255, blue: 94 / 255)
        case .yellow: return Color(red: 234 / 255, green: 179 / 255, blue: 8 / 255)
        case .orange: return Color(red: 249 / 255, green: 115 / 255, blue: 22 / 255)
        case .red: return Color(red: 239 / 255, green: 68 / 255, blue: 68 / 255)
        }
    }
}

extension ContextStats {
    func showsSessionSettings(character: Bool, automatic: Bool, compacting: Bool) -> Bool {
        totalRounds >= 1 || !activeCompactions.isEmpty || compacting || (!character && automatic)
    }
}

/// 嵌于聊天顶栏右侧胶囊内的紧凑四色圆环上下文状态按钮（后台正在分批整理记忆时切换为匀速旋转动画，尊重系统减弱动态效果设置）。
struct ContextStatusTriggerButton: View {
    let stats: ContextStats
    let compactProgress: CompactionProgress?
    let locale: AppLocale
    let onTap: () -> Void

    @State private var spinning = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isCompacting: Bool { compactProgress != nil }

    var body: some View {
        let level = ContextPressureLevel(pressure: stats.pressure)
        let trimFraction = isCompacting ? 0.35 : max(0.08, min(1.0, stats.pressure))

        Button(action: onTap) {
            ZStack {
                Circle()
                    .stroke(
                        Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12),
                        lineWidth: 2.3
                    )
                    .frame(width: 17, height: 17)

                Circle()
                    .trim(from: 0, to: trimFraction)
                    .stroke(
                        level.color,
                        style: StrokeStyle(lineWidth: 2.3, lineCap: .round)
                    )
                    .frame(width: 17, height: 17)
                    .rotationEffect(.degrees(spinning && !reduceMotion ? 270 : -90))
                    .animation(
                        spinning && !reduceMotion
                            ? .linear(duration: 0.95).repeatForever(autoreverses: false)
                            : .default,
                        value: spinning
                    )
            }
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
        .accessibilityIdentifier("nuwa.header.contextButton")
        .accessibilityLabel(locale == .enUS ? "Chat settings and memory" : "会话设置与记忆")
        .accessibilityValue(Text(verbatim: locale == .enUS
            ? (stats.totalRounds == 1 ? "1 turn" : "\(stats.totalRounds) turns")
            : "\(stats.totalRounds) 轮"))
        .onAppear {
            spinning = isCompacting && !reduceMotion
        }
        .nuwaOnChange(of: isCompacting) { active in
            spinning = active && !reduceMotion
        }
    }
}

/// 会话设置与上下文记忆主面板：集成回复自动朗读开关、上下文 Token 估算与实测进度条、会话级自动压缩开关、零成本带记忆交接开新对话、自选轮次导出入口及已整理记忆块的查看/编辑/撤销/批量恢复。
struct ContextMemorySheetView: View {
    @ObservedObject var chatStore: ChatStore
    @ObservedObject var settings: SettingsStore
    @ObservedObject var speech: SpeechService
    let sessionId: UUID?
    let onOpenMemorySettings: () -> Void

    private enum SheetConfirmAlert {
        case restoreAll
        case overwriteDisabled
        case enableAutoCompact
        case manualDisclosure
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale
    @State private var activeConfirmAlert: SheetConfirmAlert? = nil
    @State private var showSelectiveExportSheet = false
    @State private var fixedMemoryTarget: FixedMemoryDraft?
    @State private var pendingManual: (session: UUID, provider: UUID, purge: Bool, retry: Bool)?
    @State private var autoProvider: UUID?
    @State private var showDetails = false

    private var loc: AppLocale { settings.locale }

    private var sheetBg: Color {
        colorScheme == .dark
            ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255)
            : Color(red: 245 / 255, green: 246 / 255, blue: 248 / 255)
    }

    private var cardBg: Color {
        colorScheme == .dark
            ? Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255)
            : Color.white
    }

    var body: some View {
        let resolvedSessionId = sessionId ?? chatStore.activeSessionId
        let session = resolvedSessionId.flatMap { chatStore.session(withId: $0) }
        let cachedTimeline = (resolvedSessionId != nil && chatStore.activeSessionId == resolvedSessionId) ? chatStore.activeTimeline : nil
        let visible: [ChatMessage] = cachedTimeline?.messages
            ?? (session?.hasLoadedMessages == true ? (session?.visibleMessages() ?? []) : [])
        let stats: ContextStats = cachedTimeline?.contextStats
            ?? ContextCompaction.inspectContextStats(
                visibleMessages: visible,
                compactions: session?.compactions,
                compactionsUpdatedAt: session?.compactionsUpdatedAt,
                retryState: session?.compactionRetry
            )
        let autoCompactEnabled = chatStore.studioStore.isCharacterSession(resolvedSessionId) ||
            (settings.autoCompactEnabled && session?.autoCompact == true)
        let compactProgress = resolvedSessionId.flatMap { chatStore.compactingProgress[$0] }
        let compacting = compactProgress != nil

        ZStack {
            sheetBg.ignoresSafeArea()

            VStack(spacing: 0) {
                // Header
                HStack {
                    Color.clear.frame(width: 36, height: 36)
                    Text(loc == .enUS ? "Chat Settings" : "会话设置")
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
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.9))
                    .accessibilityIdentifier("nuwa.contextSheet.closeButton")
                    .accessibilityLabel(L10n.t("close", locale: loc))
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 10)

                GeometryReader { proxy in
                    let wide = proxy.size.width >= 672 && proxy.size.width > proxy.size.height && fontScale <= 1.2
                    ScrollView {
                        if session == nil {
                            readoutControls
                                .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .padding(.horizontal, 16)
                            Text(loc == .enUS ? "Start a chat to manage images, summaries and exports."
                                              : "开始对话后，可在这里管理图片、整理记忆和导出对话。")
                                .font(NuwaFont.caption(fontScale)).foregroundStyle(.secondary)
                                .padding(.horizontal, 24)
                        } else {
                            sessionPanes(wide: wide) {
                                VStack(alignment: .leading, spacing: 14) {
                                    if !wide { contextOverview(stats, session: session, compacting: compacting) }
                                    sessionControls(id: resolvedSessionId, autoCompactEnabled: autoCompactEnabled)
                                }
                                .frame(maxWidth: .infinity)
                                VStack(alignment: .leading, spacing: 14) {
                                    if wide { contextOverview(stats, session: session, compacting: compacting) }
                                    contextTools(stats: stats, session: session, visible: visible,
                                                 resolvedSessionId: resolvedSessionId,
                                                 autoCompactEnabled: autoCompactEnabled, compacting: compacting)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .frame(maxWidth: wide ? 1040 : 620)
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                            .padding(.bottom, 20)
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .nuwaNoScrollEdgeEffect()
                }

                if session != nil {
                    compactFooter(stats: stats, compactProgress: compactProgress, resolvedSessionId: resolvedSessionId)
                }

            }
        }
        .environment(\.nuwaFontScale, fontScale)
        .nuwaPresentationDragIndicatorVisible()
        .sheet(item: $fixedMemoryTarget) { target in
            FixedMemoryEditor(target: target, store: chatStore, settings: settings)
        }
        .alert(
            confirmAlertTitle,
            isPresented: Binding(
                get: { activeConfirmAlert != nil },
                set: { if !$0 { activeConfirmAlert = nil } }
            )
        ) {
            Button(L10n.t("compactMemoryCancel", locale: loc), role: .cancel) {
                activeConfirmAlert = nil
            }
            if activeConfirmAlert == .overwriteDisabled {
                Button(L10n.t("compactOverwriteDisabledConfirmBtn", locale: loc), role: .destructive) {
                    activeConfirmAlert = nil
                    runManualCompact(purgeDisabled: true)
                }
            } else if activeConfirmAlert == .enableAutoCompact {
                Button(L10n.t("autoCompactCautionConfirmBtn", locale: loc)) {
                    activeConfirmAlert = nil
                    let sid = resolvedSessionId ?? chatStore.ensureActiveSessionForSettings()
                    guard autoProvider == settings.providerGeneration else { return }
                    chatStore.setSessionAutoCompact(sid, enabled: true, settings: settings)
                    chatStore.showToast(L10n.t("contextStatusAutoCompactOnToast", locale: loc))
                }
            } else if activeConfirmAlert == .manualDisclosure {
                Button(loc == .enUS ? "Allow once" : "仅本次允许") {
                    activeConfirmAlert = nil
                    guard let pending = pendingManual, pending.provider == settings.providerGeneration,
                          pending.session == (sessionId ?? chatStore.activeSessionId) else { return }
                    pendingManual = nil
                    runManualCompact(purgeDisabled: pending.purge, retryFailedOnly: pending.retry, approval: pending.provider)
                }
            } else {
                Button(L10n.t("compactMemoryRestoreAllConfirmBtn", locale: loc), role: .destructive) {
                    activeConfirmAlert = nil
                    if let sid = resolvedSessionId {
                        let cleared = chatStore.clearSessionCompactions(sid)
                        if cleared > 0 {
                            chatStore.showToast(L10n.t("compactMemoryRestoreAllToastUndoHint", locale: loc))
                        }
                    }
                }
            }
        } message: {
            if activeConfirmAlert == .overwriteDisabled {
                Text(
                    L10n.t("compactOverwriteDisabledConfirmDesc", locale: loc)
                        .replacingOccurrences(of: "{count}", with: String(stats.disabledCompactions.count))
                )
            } else if activeConfirmAlert == .enableAutoCompact {
                Text(L10n.t("autoCompactCautionDesc", locale: loc) + (settings.mayUseSponsoredCompaction ? "" :
                    (loc == .enUS ? " Allow RankAI summaries in Settings to activate this." : "还需在设置中允许 RankAI 整理记忆后才会生效。")))
            } else if activeConfirmAlert == .manualDisclosure {
                Text(L10n.t("sponsoredCompactionNotice", locale: loc))
            } else {
                Text(
                    L10n.t("compactMemoryRestoreAllConfirmDesc", locale: loc)
                        .replacingOccurrences(of: "{spans}", with: String(stats.activeCompactions.count))
                        .replacingOccurrences(of: "{rounds}", with: String(stats.compactedRounds))
                )
            }
        }
        .sheet(isPresented: $showSelectiveExportSheet) {
            if let sid = resolvedSessionId {
                SelectiveRoundsExportSheetView(
                    chatStore: chatStore,
                    sessionId: sid,
                    visibleMessages: visible,
                    locale: loc,
                    // 自选轮次 Markdown 导出选项绑定到设置：面板内切换即持久化，导出时按当前值渲染
                    markdownIncludeThinking: $settings.markdownExportIncludeThinking,
                    markdownIncludeTimestamps: $settings.markdownExportIncludeTimestamps
                )
                .environment(\.nuwaFontScale, fontScale)
            }
        }
    }

    @ViewBuilder
    private func sessionPanes<Content: View>(wide: Bool, @ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 16.0, *) {
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) :
                                AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            layout { content() }
        } else if wide {
            HStack(alignment: .top, spacing: 14, content: content)
        } else {
            VStack(alignment: .leading, spacing: 14, content: content)
        }
    }

    private var readoutControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: (speech.isSpeaking || !settings.ttsMuted) ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(!settings.ttsMuted ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(loc == .enUS ? "Auto Voice Readout" : "回复自动语音朗读")
                        .font(NuwaFont.controlMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Text(loc == .enUS
                        ? "Automatically read assistant replies aloud upon completion"
                        : "开启后，助手生成完回复会自动为您朗读")
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }

                Spacer(minLength: 8)

                Toggle("", isOn: Binding(
                    get: { !settings.ttsMuted },
                    set: { enabled in
                        settings.ttsMuted = !enabled
                        if !enabled && speech.isSpeaking {
                            speech.stopSpeaking()
                        }
                        chatStore.showToast(enabled
                            ? (loc == .enUS ? "Voice readout enabled" : "已开启自动语音朗读")
                            : (loc == .enUS ? "Voice readout muted" : "已静音语音朗读"))
                    }
                ))
                .labelsHidden()
                .tint(Color.nuwaBrand)
            }

            if speech.isSpeaking {
                Button {
                    speech.stopSpeaking()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(loc == .enUS ? "Stop current readout" : "停止当前朗读")
                            .font(NuwaFont.captionMedium(fontScale))
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .nuwaPillSurface(destructive: true)
                }
                .buttonStyle(NuwaTactileButtonStyle())
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sessionControls(id resolvedSessionId: UUID?, autoCompactEnabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            readoutControls
            Divider().padding(.horizontal, 16)
            if chatStore.studioStore.isCharacterSession(resolvedSessionId) {
                HStack {
                    Label(loc == .enUS ? "Auto-summarize" : "自动整理记忆", systemImage: "sparkles")
                        .font(NuwaFont.controlMedium(fontScale))
                    Spacer()
                    Text(settings.mayUseSponsoredCompaction ? (loc == .enUS ? "On" : "已开启")
                                                          : (loc == .enUS ? "Needs permission" : "待授权"))
                        .font(NuwaFont.captionMedium(fontScale)).foregroundStyle(Color.nuwaLabelSecondary)
                }
                .padding(16)
            } else {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.t("contextStatusAutoCompactLabel", locale: loc))
                            .font(NuwaFont.controlMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        Text(L10n.t("contextStatusAutoCompactDesc", locale: loc))
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { autoCompactEnabled },
                        set: { next in
                            if next {
                                autoProvider = settings.providerGeneration
                                activeConfirmAlert = .enableAutoCompact
                            } else {
                                let sid = resolvedSessionId ?? chatStore.ensureActiveSessionForSettings()
                                chatStore.setSessionAutoCompact(sid, enabled: false, settings: settings)
                                chatStore.showToast(L10n.t("contextStatusAutoCompactOffToast", locale: loc))
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(Color.nuwaBrand)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if autoCompactEnabled && !settings.mayUseSponsoredCompaction {
                Button(action: onOpenMemorySettings) {
                    Label(loc == .enUS ? "Allow RankAI summaries in Settings" : "前往设置允许 RankAI 整理记忆", systemImage: "lock.shield")
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                }
                .padding(.horizontal, 16).padding(.bottom, 14)
                .accessibilityIdentifier("nuwa.contextSheet.permissions")
            }
            Divider().padding(.horizontal, 16)
            FixedMemorySection(store: chatStore, settings: settings, controller: chatStore.fixedRules, session: resolvedSessionId)
            Divider().padding(.horizontal, 16)
            ImageMemorySection(store: chatStore, settings: settings, controller: chatStore.imageMemory, session: resolvedSessionId)
        }
        .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private func contextTools(stats: ContextStats, session: ChatSession?, visible: [ChatMessage],
                              resolvedSessionId: UUID?, autoCompactEnabled: Bool, compacting: Bool) -> some View {
        let character = chatStore.studioStore.isCharacterSession(resolvedSessionId)
        // Handoff to New Chat card (0 cost, works offline & >1M tokens)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("handoffLabel", locale: loc))
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Text(
                    stats.activeCompactions.isEmpty
                        ? L10n.t("handoffDescNoMemory", locale: loc)
                        : L10n.t("handoffDescWithMemory", locale: loc)
                            .replacingOccurrences(of: "{count}", with: String(stats.activeCompactions.count))
                )
                .font(NuwaFont.caption(fontScale))
                .foregroundStyle(Color.nuwaLabelTertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                let handoffDisabled = chatStore.isGenerating || chatStore.importingHistory || stats.totalRounds == 0
                Button {
                    let text = ContextCompaction.buildSessionHandoffText(
                        visibleMessages: visible,
                        compactions: session?.compactions
                    )
                    guard !text.isEmpty else { return }
                    UIPasteboard.general.string = text
                    chatStore.showToast(L10n.t("handoffCopiedToast", locale: loc))
                } label: {
                    Text(L10n.t("handoffCopyBtn", locale: loc))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .nuwaPillSurface()
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .disabled(handoffDisabled)

                Button {
                    guard let sid = resolvedSessionId else { return }
                    Task { @MainActor in
                        guard await chatStore.startHandoffSession(sid) else { return }
                        dismiss()
                        chatStore.showToast(L10n.t("handoffNewChatToast", locale: loc))
                    }
                } label: {
                    Text(L10n.t("handoffNewChatBtn", locale: loc))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            handoffDisabled ? Color.nuwaBrand.opacity(0.38) : Color.nuwaBrand,
                            in: Capsule()
                        )
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .disabled(handoffDisabled)

                if stats.totalRounds > 0, resolvedSessionId != nil {
                    Button {
                        showSelectiveExportSheet = true
                    } label: {
                        Text(loc == .enUS ? "Export Turns" : "自选轮次导出")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaBrandText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .nuwaPillSurface(selected: true)
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                    .disabled(chatStore.isGenerating || chatStore.importingHistory)
                }

                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

        // Section Header + One-Click Restore All (with confirmation)
        HStack {
            Text(
                L10n.t("contextStatusMemoryListTitle", locale: loc)
                    .replacingOccurrences(of: "{count}", with: String(stats.activeCompactions.count))
            )
            .font(NuwaFont.sectionHeader(fontScale))
            .foregroundStyle(Color.nuwaLabelTertiary)
            Spacer()
            if !character && !stats.activeCompactions.isEmpty {
                Button(L10n.t("compactMemoryRestoreAll", locale: loc)) {
                    activeConfirmAlert = .restoreAll
                }
                .font(NuwaFont.caption(fontScale))
                .foregroundStyle(Color.red)
                .disabled(chatStore.isGenerating || chatStore.importingHistory)
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)

        if !stats.disabledCompactions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(
                    L10n.t("compactMemoryUndoRestoreHint", locale: loc)
                        .replacingOccurrences(of: "{count}", with: String(stats.disabledCompactions.count))
                )
                .font(NuwaFont.caption(fontScale))
                .foregroundStyle(Color.nuwaLabelPrimary)

                Button {
                    guard let sid = resolvedSessionId else { return }
                    let restored = chatStore.restoreDisabledCompactions(sid)
                    if restored > 0 {
                        chatStore.showToast(
                            L10n.t("compactMemoryUndoRestoreToast", locale: loc)
                                .replacingOccurrences(of: "{count}", with: String(restored))
                        )
                    }
                } label: {
                    Text(
                        L10n.t("compactMemoryUndoRestoreBtn", locale: loc)
                            .replacingOccurrences(of: "{count}", with: String(stats.disabledCompactions.count))
                    )
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.nuwaBrand, in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .disabled(chatStore.isGenerating || chatStore.importingHistory || compacting)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.nuwaBrand.opacity(colorScheme == .dark ? 0.16 : 0.08),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.nuwaBrand.opacity(0.28), lineWidth: 0.75)
            )
        }

        if stats.activeCompactions.isEmpty {
            Text(
                L10n.t(
                    autoCompactEnabled ? "contextStatusMemoryEmpty" : "contextStatusMemoryEmptyManual",
                    locale: loc
                )
            )
                .font(NuwaFont.sublabel(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .multilineTextAlignment(.center)
                .padding(.vertical, 28)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
                .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else {
            LazyVStack(spacing: 10) {
                ForEach(stats.activeCompactions, id: \.span.id) { item in
                    MemoryListItemCard(
                        span: item.span,
                        locale: loc,
                        cardBg: cardBg,
                        editorBg: sheetBg,
                        allowRestore: !character,
                        onSave: { updatedSummary in
                            guard let sid = resolvedSessionId else { return }
                            chatStore.updateCompactionSummary(
                                sessionId: sid,
                                spanId: item.span.id,
                                summary: updatedSummary
                            )
                            chatStore.showToast(L10n.t("compactMemorySavedToast", locale: loc))
                        },
                        onRestore: {
                            guard let sid = resolvedSessionId else { return }
                            chatStore.deleteCompactionSpan(sessionId: sid, spanId: item.span.id)
                            chatStore.showToast(L10n.t("compactMemoryRestoredToast", locale: loc))
                        }
                    )
                    .contextMenu {
                        if let sid = resolvedSessionId {
                            let draft = FixedMemoryDraft(session: sid, entry: .summary(item.span),
                                existing: session?.fixedMemories ?? [])
                            FixedMemoryAction(locale: loc, saved: draft.original != nil) { fixedMemoryTarget = draft }
                        }
                    }
                }
            }
        }
    }

    private func compactFooter(stats: ContextStats, compactProgress: CompactionProgress?, resolvedSessionId: UUID?) -> some View {
        // Sticky Footer
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.nuwaControlBorder)
                .frame(height: 0.75)

            HStack(spacing: 12) {
                Text(footerHint(progress: compactProgress, canManualCompact: stats.canManualCompact))
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .lineLimit(2)

                Spacer(minLength: 8)

                if compactProgress != nil {
                    Button {
                        if let sid = resolvedSessionId {
                            chatStore.stopCompaction(sid)
                        }
                    } label: {
                        Text(L10n.t("compactMemoryStopButton", locale: loc))
                            .font(NuwaFont.pill(fontScale))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .nuwaPillSurface(destructive: true)
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                } else {
                    let disabled = chatStore.isGenerating || chatStore.importingHistory || !stats.canManualCompact
                    Button {
                        if !stats.disabledCompactions.isEmpty {
                            activeConfirmAlert = .overwriteDisabled
                        } else {
                            runManualCompact(purgeDisabled: false)
                        }
                    } label: {
                        Text(L10n.t("compactMemoryNowButton", locale: loc))
                            .font(NuwaFont.pill(fontScale))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(
                                disabled ? Color.nuwaBrand.opacity(0.38) : Color.nuwaBrand,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                    .disabled(disabled)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(cardBg.ignoresSafeArea(edges: .bottom))
    }

    private func contextOverview(_ stats: ContextStats, session: ChatSession?, compacting: Bool) -> some View {
        let level = ContextPressureLevel(pressure: stats.pressure)
        let creation = chatStore.studioStore.activeBinding(for: session?.id)?.mode == .creationSession
        // Old director and writer calls were combined. Only a single request is comparable here.
        let measured = creation ? stats.latestSingleRequestInput : stats.latestMeasuredInput
        let unavailable = loc == .enUS ? "Unavailable" : "暂无"
        let measuredText = measured.map { "\($0) tokens" } ?? unavailable
        return VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("contextStatusCurrentTokens", locale: loc)
                .replacingOccurrences(of: "{tokens}", with: ContextCompaction.formatTokens(stats.estimatedProjectedTokens)))
                .font(NuwaFont.bodyMedium(fontScale))
                .foregroundStyle(Color.nuwaLabelPrimary)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                    Capsule()
                        .fill(level.color)
                        .frame(width: max(geo.size.width * 0.04, geo.size.width * CGFloat(stats.pressure)))
                        .animation(.easeOut(duration: 0.25), value: stats.pressure)
                }
            }
            .frame(height: 7)

            Button { showDetails.toggle() } label: {
                HStack {
                    Text(loc == .enUS ? "\(stats.totalRounds) turns · \(stats.compactedRounds) summarized"
                                      : "共 \(stats.totalRounds) 轮 · 已整理 \(stats.compactedRounds) 轮")
                    Spacer()
                    Text(loc == .enUS ? "Details" : "详情")
                    Image(systemName: showDetails ? "chevron.up" : "chevron.down")
                }
                .font(NuwaFont.captionMedium(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("nuwa.contextSheet.details")
            if showDetails {
                Text(L10n.t("contextStatusMeasuredInput", locale: loc)
                    .replacingOccurrences(of: "{measured}", with: measuredText))
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Text(L10n.t("contextStatusEstimateScope", locale: loc))
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.t("contextStatusBreakdown", locale: loc)
                    .replacingOccurrences(of: "{total}", with: String(stats.totalRounds))
                    .replacingOccurrences(of: "{compacted}", with: String(stats.compactedRounds))
                    .replacingOccurrences(of: "{tail}", with: String(stats.recentUncompactedCount))
                    .replacingOccurrences(of: "{earlier}", with: String(stats.uncompactedCount - stats.recentUncompactedCount)))
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !compacting, stats.retryableBlockCount > 0, let retry = session?.compactionRetry {
                retryControls(retry, count: stats.retryableBlockCount)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func retryControls(_ retry: CompactionRetryState, count: Int) -> some View {
        let reason = retry.rejection.flatMap(CompactionRejection.init(rawValue:))?.message(english: loc == .enUS)
            ?? retry.statusCode.map { "HTTP \($0)" }
            ?? (loc == .enUS ? "Unfinished" : "未完成")
        return VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("compactMemoryPartial", locale: loc)
                .replacingOccurrences(of: "{succeeded}", with: String(retry.succeeded))
                .replacingOccurrences(of: "{total}", with: String(retry.total))
                .replacingOccurrences(of: "{reason}", with: reason))
                .font(NuwaFont.caption(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                runManualCompact(purgeDisabled: false, retryFailedOnly: true)
            } label: {
                Text(L10n.t("compactRetryUnfinished", locale: loc)
                    .replacingOccurrences(of: "{count}", with: String(count)))
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaBrand)
            }
            .buttonStyle(NuwaTactileButtonStyle())
            .disabled(chatStore.isGenerating || chatStore.importingHistory)
            .accessibilityIdentifier("nuwa.contextSheet.retryCompaction")
        }
    }

    private var confirmAlertTitle: String {
        switch activeConfirmAlert {
        case .overwriteDisabled:
            return L10n.t("compactOverwriteDisabledConfirmTitle", locale: loc)
        case .enableAutoCompact:
            return L10n.t("autoCompactCautionTitle", locale: loc)
        case .manualDisclosure:
            return loc == .enUS ? "Send to RankAI for compaction?" : "允许 RankAI 整理本次对话？"
        case .restoreAll, .none:
            return L10n.t("compactMemoryRestoreAllConfirmTitle", locale: loc)
        }
    }

    private func runManualCompact(purgeDisabled: Bool, retryFailedOnly: Bool = false, approval: UUID? = nil) {
        guard let sid = sessionId ?? chatStore.activeSessionId else { return }
        let provider = settings.providerGeneration
        if !settings.mayUseSponsoredCompaction, approval != provider {
            pendingManual = (sid, provider, purgeDisabled, retryFailedOnly)
            activeConfirmAlert = .manualDisclosure
            return
        }
        Task {
            guard provider == settings.providerGeneration else { return }
            let outcome = await chatStore.compactSession(
                sid,
                source: .manual,
                settings: settings,
                purgeDisabled: purgeDisabled,
                retryFailedOnly: retryFailedOnly,
                manualApproval: approval
            )
            switch outcome.status {
            case .busy:
                break
            case .success:
                let key = outcome.hasAttachmentLimits ? "compactionAttachmentLimits" : "compactMemorySuccess"
                chatStore.showToast(L10n.t(key, locale: loc))
            case .empty:
                chatStore.showToast(L10n.t("compactMemoryEmpty", locale: loc))
            case .aborted:
                if outcome.succeeded > 0 {
                    chatStore.showToast(
                        L10n.t("compactMemoryStoppedPartial", locale: loc)
                            .replacingOccurrences(of: "{succeeded}", with: String(outcome.succeeded))
                    )
                } else {
                    chatStore.showToast(L10n.t("compactMemoryAborted", locale: loc))
                }
            case .partial:
                let reason = outcome.errorMessage ?? L10n.t("compactMemoryFailed", locale: loc)
                chatStore.showToast(
                    L10n.t("compactMemoryPartial", locale: loc)
                        .replacingOccurrences(of: "{succeeded}", with: String(outcome.succeeded))
                        .replacingOccurrences(of: "{total}", with: String(outcome.total))
                        .replacingOccurrences(of: "{reason}", with: reason)
                )
            case .failed:
                let reason = outcome.errorMessage ?? L10n.t("compactMemoryFailed", locale: loc)
                chatStore.showToast(
                    L10n.t("compactMemoryFailedDetail", locale: loc)
                        .replacingOccurrences(of: "{reason}", with: reason)
                )
            }
        }
    }

    private func footerHint(progress: CompactionProgress?, canManualCompact: Bool) -> String {
        if let progress {
            if progress.total > 1 {
                return L10n.t("compactMemoryProgress", locale: loc)
                    .replacingOccurrences(of: "{done}", with: String(progress.done))
                    .replacingOccurrences(of: "{total}", with: String(progress.total))
            }
            return L10n.t("compactMemoryRunning", locale: loc)
        }
        return L10n.t(canManualCompact ? "contextStatusAutoHint" : "contextStatusUpToDate", locale: loc)
    }
}

/// 会话设置面板内的单条已整理记忆折叠卡片：支持展示提取关键词胶囊、多行编辑摘要正文及单段撤销还原。
private struct MemoryListItemCard: View {
    let span: CompactionSpan
    let locale: AppLocale
    let cardBg: Color
    let editorBg: Color
    let allowRestore: Bool
    let onSave: (String) -> Void
    let onRestore: () -> Void

    @State private var expanded = false
    @State private var editing = false
    @State private var draft = ""
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    expanded.toggle()
                    if !expanded { editing = false }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(span.title)
                        .font(NuwaFont.controlMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .lineLimit(1)

                    if span.editedByUser == true {
                        Circle()
                            .fill(Color.nuwaBrand)
                            .frame(width: 6, height: 6)
                    }

                    Spacer(minLength: 8)

                    Text(L10n.t(expanded ? "compactMemoryCollapse" : "compactMemoryExpand", locale: locale))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.99, showHighlightFill: true))

            if expanded {
                Rectangle()
                    .fill(Color.nuwaControlBorder)
                    .frame(height: 0.75)
                    .padding(.horizontal, 14)

                VStack(alignment: .leading, spacing: 10) {
                    if let keywords = span.keywords, !keywords.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(keywords, id: \.self) { kw in
                                    Text(kw)
                                        .font(NuwaFont.badge(fontScale))
                                        .foregroundStyle(Color.nuwaBrandText)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Color.nuwaBrand.opacity(0.11), in: Capsule())
                                }
                            }
                        }
                    }

                    if editing {
                        CompactionSummaryEditor(text: $draft, background: editorBg)
                            .frame(minHeight: 160, maxHeight: 240)
                    } else {
                        Text(span.summary)
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        if editing {
                            Button {
                                editing = false
                                draft = span.summary
                            } label: {
                                Text(L10n.t("compactMemoryCancel", locale: locale))
                                    .font(NuwaFont.captionMedium(fontScale))
                                    .foregroundStyle(Color.nuwaLabelSecondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .nuwaPillSurface()
                            }
                            .buttonStyle(NuwaTactileButtonStyle())

                            let canSave = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            Button {
                                let cleaned = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !cleaned.isEmpty else { return }
                                onSave(cleaned)
                                editing = false
                            } label: {
                                Text(L10n.t("compactMemorySave", locale: locale))
                                    .font(NuwaFont.captionMedium(fontScale))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6)
                                    .background(canSave ? Color.nuwaBrand : Color.nuwaBrand.opacity(0.4), in: Capsule())
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                            .disabled(!canSave)
                        } else {
                            if allowRestore {
                                Button(action: onRestore) {
                                    Text(L10n.t("compactMemoryRestore", locale: locale))
                                        .font(NuwaFont.captionMedium(fontScale))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .nuwaPillSurface(destructive: true)
                                }
                                .buttonStyle(NuwaTactileButtonStyle())
                            }

                            Button {
                                draft = span.summary
                                editing = true
                            } label: {
                                Text(L10n.t("compactMemoryEdit", locale: locale))
                                    .font(NuwaFont.captionMedium(fontScale))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .nuwaPillSurface()
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                        }
                    }
                }
                .padding(14)
            }
        }
        .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// 兼容 iOS 15 与 iOS 16+（隐藏默认滚动底色）的多行记忆摘要文本编辑器，由 `ContextMemorySheetView` 与 `CompactionCardView` 共享。
struct CompactionSummaryEditor: View {
    @Binding var text: String
    let background: Color
    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                TextEditor(text: $text)
                    .scrollContentBackground(.hidden)
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
            } else {
                TextEditor(text: $text)
                    .font(NuwaFont.caption(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
            }
        }
        .padding(8)
        .background(background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
        )
    }
}

// MARK: - Selective Rounds Export Sheet (.md & .zip, 1:1 Android SelectiveRoundsExportSheet parity)

/// 自选对话轮次导出面板：默认全选当前可见问答轮次，支持自由勾选并导出为 Markdown（`.md`）文档或标准归档备份包（`.zip`）；
/// 面板底部提供「包含深度思考 / 包含消息时间」两个绑定到设置的开关（仅影响 Markdown 导出，切换即持久化），`.zip` 路径不受影响。
struct SelectiveRoundsExportSheetView: View {
    @ObservedObject var chatStore: ChatStore
    let sessionId: UUID
    let visibleMessages: [ChatMessage]
    let locale: AppLocale
    /// Markdown 导出选项绑定：包含深度思考折叠块（初始值由调用方从设置传入，切换即写回持久化，缺省为契约默认值）。
    var markdownIncludeThinking: Binding<Bool> = .constant(MarkdownExportOptions().includeThinking)
    /// Markdown 导出选项绑定：包含用户消息发送时间（初始值由调用方从设置传入，切换即写回持久化，缺省为契约默认值）。
    var markdownIncludeTimestamps: Binding<Bool> = .constant(MarkdownExportOptions().includeTimestamps)

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale
    @State private var selectedIndices: Set<Int> = []
    @State private var initialized = false
    @State private var exporting = false

    private var isEn: Bool { locale == .enUS }

    var body: some View {
        let rounds = ContextCompaction.contextRounds(in: visibleMessages)
        let sheetBg = colorScheme == .dark
            ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255)
            : Color(red: 245 / 255, green: 246 / 255, blue: 248 / 255)
        let cardBg = colorScheme == .dark
            ? Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255)
            : Color.white

        VStack(spacing: 0) {
            HStack {
                Button {
                    if selectedIndices.count == rounds.count {
                        selectedIndices.removeAll()
                    } else {
                        selectedIndices = Set(rounds.indices)
                    }
                } label: {
                    Text(selectedIndices.count == rounds.count
                        ? (isEn ? "Clear" : "取消全选")
                        : (isEn ? "Select All" : "全选"))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle())

                Text(isEn ? "Export Selected Turns" : "自选轮次导出")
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
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.9))
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 10)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(Array(rounds.enumerated()), id: \.offset) { idx, round in
                        let selected = selectedIndices.contains(idx)
                        Button {
                            if selected {
                                selectedIndices.remove(idx)
                            } else {
                                selectedIndices.insert(idx)
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 18, weight: .medium))
                                    .foregroundStyle(selected ? Color.nuwaBrand : Color.nuwaLabelTertiary)
                                    .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(isEn ? "Turn \(idx + 1)" : "第 \(idx + 1) 轮")
                                        .font(NuwaFont.badge(fontScale))
                                        .foregroundStyle(Color.nuwaBrandText)
                                    Text(round.question.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? (isEn ? "(Attachment)" : "（附件消息）")
                                        : round.question.content.trimmingCharacters(in: .whitespacesAndNewlines))
                                        .font(NuwaFont.controlMedium(fontScale))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .lineLimit(1)
                                    Text(round.reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines))
                                        .font(NuwaFont.caption(fontScale))
                                        .foregroundStyle(Color.nuwaLabelSecondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(12)
                            .background(cardBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.99, showHighlightFill: true))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
            .nuwaNoScrollEdgeEffect()

            // Markdown 导出选项（仅影响「导出 Markdown (.md)」，备份包导出不受影响）
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: markdownIncludeThinking) {
                    Text(isEn ? "Include deep thinking" : "包含深度思考")
                        .font(NuwaFont.controlMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                }
                .tint(Color.nuwaBrand)
                .accessibilityIdentifier("nuwa.selectiveExport.toggle.markdownIncludeThinking")
                Toggle(isOn: markdownIncludeTimestamps) {
                    Text(isEn ? "Include message time" : "包含消息时间")
                        .font(NuwaFont.controlMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                }
                .tint(Color.nuwaBrand)
                .accessibilityIdentifier("nuwa.selectiveExport.toggle.markdownIncludeTimestamps")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .disabled(exporting)

            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color.nuwaControlBorder)
                    .frame(height: 0.75)

                HStack(spacing: 10) {
                    Button {
                        runSelectiveExport(asMarkdown: true)
                    } label: {
                        Text(isEn ? "Export Markdown (.md)" : "导出 Markdown (.md)")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .nuwaPillSurface()
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                    .disabled(selectedIndices.isEmpty || exporting)

                    Button {
                        runSelectiveExport(asMarkdown: false)
                    } label: {
                        Text(isEn ? "Export Archive (.zip)" : "导出备份包 (.zip)")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(
                                (selectedIndices.isEmpty || exporting) ? Color.nuwaBrand.opacity(0.4) : Color.nuwaBrand,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                    .disabled(selectedIndices.isEmpty || exporting)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(cardBg.ignoresSafeArea(edges: .bottom))
        }
        .background(sheetBg.ignoresSafeArea())
        .onAppear {
            if !initialized {
                initialized = true
                selectedIndices = Set(rounds.indices)
            }
        }
    }

    private func runSelectiveExport(asMarkdown: Bool) {
        guard !exporting, !selectedIndices.isEmpty else { return }
        exporting = true
        let picked = selectedIndices
        Task {
            do {
                let fileURL = try await chatStore.exportSelectedRoundsURL(
                    sessionId: sessionId,
                    roundIndices: picked,
                    asMarkdown: asMarkdown,
                    options: MarkdownExportOptions(
                        includeThinking: markdownIncludeThinking.wrappedValue,
                        includeTimestamps: markdownIncludeTimestamps.wrappedValue
                    )
                )
                exporting = false
                dismiss()
                ExportPresenter.presentAfterSheetDismissal(fileURL: fileURL, destination: .share) { completed in
                    if completed {
                        chatStore.showToast(L10n.t("sessionExported", locale: locale))
                    }
                }
            } catch {
                exporting = false
                chatStore.showToast("导出失败：\(error.localizedDescription)")
            }
        }
    }
}
