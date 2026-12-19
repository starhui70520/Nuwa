import SwiftUI

/// 模块职责：提供原生应用内 RankAI 额度与计费中心视图（余额概览、每日签到、赠金批次、PDF 用量明细单导出、激活码兑换与订阅管理、账单流水、调用历史分页及专属模型价目表）。
/// 调用链与依赖：作为子页面嵌入 `SettingsView`（`.balance`）；下游调用 `RankAIBalanceService`、`RankChordAccountService`、`SettingsStore` 及 `ExportPresenter`。
/// 核心约束：
/// 1. 账号代际安全：所有异步网络请求与写操作前后均通过 `canUseAccount` 校验 `settings.rankChordGeneration == accountGeneration` 且未登出，防止账号切换或视图销毁后产生跨账号状态污染。
/// 2. 按需懒加载：首屏仅请求钱包概览（`loadWallet`），其余四个标签页在首次切入且数据为空时才触发拉取；PDF 导出完成后通过后台任务清理临时文件。

/// RankAI 额度中心顶部五大功能标签枚举。
private enum RankAIBalanceTab: String, CaseIterable, Identifiable {
    case overview
    case subscriptions
    case journal
    case invocations
    case prices

    var id: String { rawValue }
}

/// PDF 用量明细单统计时间跨度选项（近 7 天、近 30 天、北京时间自然月）。
private enum RankAIPdfRange: String, CaseIterable, Identifiable {
    case days7 = "7d"
    case days30 = "30d"
    case month = "month"

    var id: String { rawValue }
}

/// 原生 RankAI 钱包余额、套餐订阅、账单流水、模型调用明细、模型定价与 PDF 报表导出主视图。
struct RankAIBalanceView: View {
    @ObservedObject var settings: SettingsStore
    let accountGeneration: UUID
    let cardBg: Color
    var onToast: (String) -> Void = { _ in }

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    @State private var tab: RankAIBalanceTab = .overview

    @State private var wallet: RankAIWallet?
    @State private var walletLoading = true
    @State private var walletError: String?
    @State private var checkingIn = false
    @State private var checkedInToday = false
    @State private var pdfRange: RankAIPdfRange = .days30
    @State private var pdfBusy = false

    @State private var subs: [RankAISubscription]?
    @State private var subsLoading = false
    @State private var subsError: String?
    @State private var redeemCode = ""
    @State private var redeeming = false
    @State private var togglingOverage = false

    @State private var journal: [RankAIJournalEntry]?
    @State private var journalLoading = false
    @State private var journalError: String?

    @State private var invSummary: RankAIInvocationSummary?
    @State private var invItems: [RankAIInvocationItem]?
    @State private var invNextCursor: String?
    @State private var invLoading = false
    @State private var invLoadingMore = false
    @State private var invError: String?

    @State private var prices: [RankAIModelPrice]?
    @State private var pricesLoading = false
    @State private var pricesError: String?
    @State private var priceSearch = ""

    private let rankAIConsoleURL = URL(string: "https://rankai.rankchord.com")!
    private var loc: AppLocale { settings.locale }
    private var isEn: Bool { loc == .enUS }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            tabBar

            switch tab {
            case .overview:
                overviewTab
            case .subscriptions:
                subscriptionsTab
            case .journal:
                journalTab
            case .invocations:
                invocationsTab
            case .prices:
                pricesTab
            }

            moreConsoleCard
        }
        .task {
            await loadWallet()
        }
        .nuwaOnChange(of: tab) { next in
            Task {
                switch next {
                case .overview:
                    if wallet == nil && !walletLoading { await loadWallet() }
                case .subscriptions:
                    if subs == nil && !subsLoading { await loadSubscriptions() }
                case .journal:
                    if journal == nil && !journalLoading { await loadJournal() }
                case .invocations:
                    if invItems == nil && !invLoading { await loadInvocations() }
                case .prices:
                    if prices == nil && !pricesLoading { await loadPrices() }
                }
            }
        }
    }

    // MARK: - Tab Bar

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(RankAIBalanceTab.allCases) { item in
                    let active = tab == item
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { tab = item }
                    } label: {
                        Text(tabLabel(item))
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(active ? Color.nuwaLabelPrimary : Color.nuwaLabelSecondary)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(
                                active
                                    ? (colorScheme == .dark ? Color.white.opacity(0.14) : Color.white)
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.96))
                }
            }
            .padding(4)
        }
        .background(
            colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    private func tabLabel(_ item: RankAIBalanceTab) -> String {
        switch item {
        case .overview: return isEn ? "Overview" : "概览"
        case .subscriptions: return isEn ? "Plans" : "套餐"
        case .journal: return isEn ? "Billing" : "账单"
        case .invocations: return isEn ? "Usage" : "调用"
        case .prices: return isEn ? "Pricing" : "价格"
        }
    }

    // MARK: - Overview Tab

    @ViewBuilder
    private var overviewTab: some View {
        if let err = walletError {
            errorBanner(err) { Task { await loadWallet() } }
        }

        // Hero Card
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(modeLabel)
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.2), in: Capsule())

                Spacer()

                Button {
                    Task { await loadWallet() }
                } label: {
                    Text(walletLoading ? "..." : (isEn ? "Refresh" : "刷新"))
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.18), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .disabled(walletLoading)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(isEn ? "Available Balance" : "总可用余额")
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.white.opacity(0.85))
                Text(wallet.map { "¥\(RankAIBalanceService.formatCredits($0.availableCredits))" } ?? "--")
                    .font(.system(size: 30 * fontScale, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
            }

            Rectangle()
                .fill(Color.white.opacity(0.2))
                .frame(height: 0.75)

            HStack(spacing: 8) {
                heroMetric(
                    label: isEn ? "Topped-up" : "充值余额",
                    value: wallet.map { "¥\(RankAIBalanceService.formatCredits($0.cashAvailableCredits))" } ?? "--"
                )
                heroMetric(
                    label: isEn ? "Granted" : "赠金余额",
                    value: wallet.map { "¥\(RankAIBalanceService.formatCredits($0.giftAvailableCredits))" } ?? "--"
                )
                heroMetric(
                    label: isEn ? "Reserved" : "预扣中",
                    value: wallet.map { "¥\(RankAIBalanceService.formatCredits($0.reservedCredits))" } ?? "--"
                )
            }

            if let w = wallet, SettingsStore.isDailyGrantMode(w.billingMode) {
                Button {
                    Task { await triggerCheckin() }
                } label: {
                    Text(checkedInToday
                        ? (isEn ? "Checked in today" : "今日已签到")
                        : (isEn ? "Daily Check-in" : "立即签到领赠金"))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color(red: 29 / 255, green: 78 / 255, blue: 216 / 255))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .disabled(checkingIn || checkedInToday)
                .padding(.top, 2)
            }
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 37 / 255, green: 99 / 255, blue: 235 / 255),
                    Color(red: 79 / 255, green: 70 / 255, blue: 229 / 255),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )

        // Consumption tiles
        if let w = wallet {
            HStack(spacing: 8) {
                if let today = w.todayConsumedCredits {
                    statTile(
                        label: isEn ? "Today" : "今日消耗",
                        value: "¥\(RankAIBalanceService.formatCredits(today))"
                    )
                }
                statTile(
                    label: isEn ? "This Month" : "本月消耗",
                    value: "¥\(RankAIBalanceService.formatCredits(w.monthConsumedCredits))"
                )
                statTile(
                    label: isEn ? "Lifetime" : "累计消耗",
                    value: "¥\(RankAIBalanceService.formatCredits(w.lifetimeConsumedCredits))"
                )
            }
        }

        // Gift Lots
        sectionCard(title: isEn ? "Active Grant Lots" : "有效赠金批次") {
            if let lots = wallet?.giftLots, !lots.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(lots.enumerated()), id: \.element.id) { idx, lot in
                        if idx > 0 { rowDivider }
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(lot.channelScope == "global" ? (isEn ? "General Grant" : "通用赠金") : lot.channelScope)
                                    .font(NuwaFont.bodyMedium(fontScale))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                                Text(lot.expiresAt.map {
                                    let ts = RankAIBalanceService.formatDateShort($0)
                                    return isEn ? "Expires \(ts)" : "\(ts) 到期"
                                } ?? (isEn ? "No expiry" : "长期有效"))
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                            Spacer()
                            Text("¥\(RankAIBalanceService.formatCredits(lot.remainingCredits))")
                                .font(NuwaFont.bodyMedium(fontScale).monospacedDigit())
                                .foregroundStyle(Color.green)
                        }
                        .padding(.vertical, 8)
                    }
                }
            } else {
                emptyRow(walletLoading ? "..." : (isEn ? "No expiring grant lots right now" : "当前暂无待到期的赠金批次"))
            }
        }

        // PDF Export Card
        sectionCard(title: isEn ? "Export PDF Usage Statement" : "导出 PDF 用量明细单") {
            VStack(alignment: .leading, spacing: 10) {
                Text(isEn
                    ? "Generate an official PDF usage statement to save to Files or share"
                    : "生成官方 PDF 用量报告，支持保存到「文件」或直接分享")
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)

                HStack(spacing: 6) {
                    ForEach(RankAIPdfRange.allCases) { r in
                        let selected = pdfRange == r
                        Button {
                            pdfRange = r
                        } label: {
                            Text(pdfRangeLabel(r))
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? Color.nuwaBrand.opacity(0.12) : Color.clear,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? Color.nuwaBrand : Color.nuwaControlBorder,
                                        lineWidth: 0.75
                                    )
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.96))
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        Task { await exportPdf(destination: .save) }
                    } label: {
                        Text(pdfBusy ? (isEn ? "Exporting..." : "生成中...") : (isEn ? "Save PDF" : "保存 PDF"))
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(Color.nuwaBrand, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                    .disabled(pdfBusy)

                    Button {
                        Task { await exportPdf(destination: .share) }
                    } label: {
                        Text(isEn ? "Share PDF" : "分享 PDF")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(NuwaTactileButtonStyle())
                    .disabled(pdfBusy)
                }
            }
        }
    }

    // MARK: - Subscriptions Tab

    @ViewBuilder
    private var subscriptionsTab: some View {
        sectionCard(title: isEn ? "Redeem Activation Code" : "激活码兑换套餐") {
            HStack(spacing: 8) {
                TextField(isEn ? "Enter activation code" : "输入激活码，如 RANK-XXXX", text: $redeemCode)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(NuwaFont.control(fontScale))
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Button {
                    Task { await redeemCodeAction() }
                } label: {
                    Text(redeeming ? "..." : (isEn ? "Redeem" : "立即兑换"))
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .background(
                            redeemCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Color.nuwaBrand.opacity(0.45)
                                : Color.nuwaBrand,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .disabled(redeeming || redeemCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }

        if let w = wallet {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(
                    get: { w.planAllowOverage },
                    set: { next in Task { await toggleOverage(next) } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEn ? "Fall back to wallet balance on overage" : "套餐用尽后自动顺延扣余额")
                            .font(NuwaFont.bodyMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        Text(isEn
                            ? "When off, requests pause once your monthly plan quota is exhausted"
                            : "关闭时，月度套餐额度耗尽后将暂停调用，不会扣减 RankAI 钱包余额")
                            .font(NuwaFont.badge(fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                    }
                }
                .disabled(togglingOverage)
            }
            .padding(14)
            .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }

        sectionCard(
            title: isEn ? "My Subscriptions" : "我的订阅套餐",
            actionTitle: isEn ? "Refresh" : "刷新",
            onAction: { Task { await loadSubscriptions() } }
        ) {
            if let err = subsError {
                errorBanner(err) { Task { await loadSubscriptions() } }
            } else if subsLoading && subs == nil {
                emptyRow("...")
            } else if let list = subs, !list.isEmpty {
                LazyVStack(spacing: 10) {
                    ForEach(list) { sub in
                        subscriptionCard(sub)
                    }
                }
            } else {
                emptyRow(isEn ? "No subscriptions yet" : "暂无订阅套餐，可在上方输入激活码开通")
            }
        }
    }

    /// 渲染单个订阅套餐卡片，支持百分比或精确额度进度条、折扣率及重置/到期时间展示。
    private func subscriptionCard(_ sub: RankAISubscription) -> some View {
        let total = Double(sub.monthlyCredits) ?? 0
        let rem = Double(sub.remainingCredits) ?? 0
        let pct = total > 0 ? max(0, min(100, Int(((rem / total) * 100).rounded()))) : 0
        let statusColor: Color = sub.status == "active" ? .green : (sub.status == "cancelled" ? .red : .secondary)
        let statusText: String = sub.status == "active"
            ? (isEn ? "Active" : "生效中")
            : (sub.status == "cancelled" ? (isEn ? "Cancelled" : "已取消") : (isEn ? "Expired" : "已过期"))

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(sub.name)
                    .font(NuwaFont.bodyMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .lineLimit(1)
                Spacer()
                if sub.discountBps > 0 && sub.discountBps < 10000 {
                    let disc = String(format: "%.1f", Double(sub.discountBps) / 1000.0).replacingOccurrences(of: ".0", with: "")
                    Text(isEn ? "\(disc)x" : "\(disc) 折")
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.nuwaBrand.opacity(0.12), in: Capsule())
                }
                Text(statusText)
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(statusColor.opacity(0.14), in: Capsule())
            }

            if sub.quotaDisplayMode != "hidden" && total > 0 {
                Text(sub.quotaDisplayMode == "percentage"
                    ? (isEn ? "Remaining \(pct)%" : "本周期剩余 \(pct)%")
                    : (isEn
                        ? "Remaining ¥\(RankAIBalanceService.formatCredits(sub.remainingCredits)) / ¥\(RankAIBalanceService.formatCredits(sub.monthlyCredits))"
                        : "本周期剩余 ¥\(RankAIBalanceService.formatCredits(sub.remainingCredits)) / ¥\(RankAIBalanceService.formatCredits(sub.monthlyCredits))"))
                    .font(NuwaFont.badge(fontScale).monospacedDigit())
                    .foregroundStyle(Color.nuwaLabelSecondary)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.gray.opacity(0.2))
                        Capsule().fill(Color.nuwaBrand)
                            .frame(width: geo.size.width * CGFloat(pct) / 100.0)
                    }
                }
                .frame(height: 6)
            }

            let cycleStr = sub.currentCycleEndsAt.isEmpty ? nil : "\(isEn ? "Reset" : "周期重置"): \(RankAIBalanceService.formatDateShort(sub.currentCycleEndsAt))"
            let endStr = sub.endsAt.isEmpty ? nil : "\(isEn ? "Expires" : "有效期至"): \(RankAIBalanceService.formatDateShort(sub.endsAt))"
            let footer = [cycleStr, endStr].compactMap { $0 }.joined(separator: " · ")
            if !footer.isEmpty {
                Text(footer)
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            }
        }
        .padding(12)
        .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Journal Tab

    @ViewBuilder
    private var journalTab: some View {
        sectionCard(
            title: isEn ? "Billing Journal" : "余额流水与账单",
            actionTitle: isEn ? "Refresh" : "刷新",
            onAction: { Task { await loadJournal() } }
        ) {
            if let err = journalError {
                errorBanner(err) { Task { await loadJournal() } }
            } else if journalLoading && journal == nil {
                emptyRow("...")
            } else if let list = journal, !list.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { idx, entry in
                        if idx > 0 { rowDivider }
                        let delta = Double(entry.deltaCredits) ?? 0
                        let isPos = delta > 0
                        let sign = isPos ? "+" : (delta < 0 ? "-" : "")
                        let formattedAbs = RankAIBalanceService.formatCredits(String(abs(delta)))
                        let detail = [entry.modelSlug, entry.reason.isEmpty ? entry.operation : entry.reason]
                            .filter { !$0.isEmpty }
                            .joined(separator: " · ")

                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(journalKindLabel(entry.kind))
                                    .font(NuwaFont.bodyMedium(fontScale))
                                    .foregroundStyle(Color.nuwaLabelPrimary)
                                if !detail.isEmpty {
                                    Text(detail)
                                        .font(NuwaFont.badge(fontScale))
                                        .foregroundStyle(Color.nuwaLabelTertiary)
                                        .lineLimit(1)
                                }
                                Text(RankAIBalanceService.formatDateShort(entry.createdAt))
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("\(sign)¥\(formattedAbs)")
                                    .font(NuwaFont.bodyMedium(fontScale).monospacedDigit())
                                    .foregroundStyle(isPos ? Color.green : Color.nuwaLabelPrimary)
                                Text(isEn
                                    ? "After ¥\(RankAIBalanceService.formatCredits(entry.balanceAfterCredits))"
                                    : "余额 ¥\(RankAIBalanceService.formatCredits(entry.balanceAfterCredits))")
                                    .font(NuwaFont.badge(fontScale).monospacedDigit())
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }
            } else {
                emptyRow(isEn ? "No billing records yet" : "暂无余额账单流水")
            }
        }
    }

    // MARK: - Invocations Tab

    @ViewBuilder
    private var invocationsTab: some View {
        if let sum = invSummary {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    statTile(label: isEn ? "Requests" : "调用次数", value: "\(sum.invocationCount)")
                    statTile(
                        label: isEn ? "Settled" : "实扣费用",
                        value: "¥\(RankAIBalanceService.formatCredits(sum.settledCredits))"
                    )
                }
                HStack(spacing: 8) {
                    statTile(
                        label: isEn ? "Tokens" : "总 Token",
                        value: RankAIBalanceService.formatCompactTokens(sum.inputTokens + sum.outputTokens)
                    )
                    statTile(
                        label: isEn ? "OK / Fail" : "成功/失败",
                        value: "\(sum.succeededCount) / \(sum.failedCount)"
                    )
                }
            }
        }

        sectionCard(
            title: isEn ? "Invocation History" : "模型调用记录",
            actionTitle: isEn ? "Refresh" : "刷新",
            onAction: { Task { await loadInvocations() } }
        ) {
            if let err = invError {
                errorBanner(err) { Task { await loadInvocations() } }
            } else if invLoading && invItems == nil {
                emptyRow("...")
            } else if let list = invItems, !list.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 { rowDivider }
                        let isOk = item.status == "succeeded" || item.status == "completed"
                        let isFail = item.status == "failed" || item.status == "blocked"
                        let badgeColor: Color = isOk ? .green : (isFail ? .red : .orange)
                        let badgeText = isOk ? (isEn ? "OK" : "成功") : (isFail ? (isEn ? "Fail" : "失败") : (isEn ? "Run" : "进行中"))
                        let durStr = item.durationMs.map { String(format: "%.1fs", $0 / 1000.0) }

                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.modelDisplayName.isEmpty ? item.logicalModel : item.modelDisplayName)
                                        .font(NuwaFont.bodyMedium(fontScale))
                                        .foregroundStyle(Color.nuwaLabelPrimary)
                                        .lineLimit(1)
                                    Text(badgeText)
                                        .font(NuwaFont.badge(fontScale))
                                        .foregroundStyle(badgeColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(badgeColor.opacity(0.14), in: Capsule())
                                }
                                Text("In \(RankAIBalanceService.formatCompactTokens(item.usage.inputTokens)) · Out \(RankAIBalanceService.formatCompactTokens(item.usage.outputTokens))\(item.usage.cachedInputTokens > 0 ? " · Cache \(RankAIBalanceService.formatCompactTokens(item.usage.cachedInputTokens))" : "")\(durStr.map { " · \($0)" } ?? "")")
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                                Text("\(RankAIBalanceService.formatDateShort(item.startedAt))\(item.errorCode.map { " · \($0)" } ?? "")")
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaLabelTertiary)
                            }
                            Spacer()
                            Text("¥\(RankAIBalanceService.formatCredits(item.settledCredits))")
                                .font(NuwaFont.bodyMedium(fontScale).monospacedDigit())
                                .foregroundStyle(Color.nuwaLabelPrimary)
                        }
                        .padding(.vertical, 8)
                    }
                    if invNextCursor != nil {
                        Button {
                            Task { await loadMoreInvocations() }
                        } label: {
                            Text(invLoadingMore ? (isEn ? "Loading..." : "加载中...") : (isEn ? "Load more" : "加载更多"))
                                .font(NuwaFont.captionMedium(fontScale))
                                .foregroundStyle(Color.nuwaBrandText)
                                .frame(maxWidth: .infinity)
                                .frame(height: 36)
                                .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.97))
                        .disabled(invLoadingMore)
                        .padding(.top, 10)
                    }
                }
            } else {
                emptyRow(isEn ? "No recent model invocations" : "近期暂无模型调用记录")
            }
        }
    }

    // MARK: - Model Prices Tab

    /// 按搜索关键词对模型公开名、slug 与所属套餐名进行大小写不敏感本地过滤。
    private var filteredPrices: [RankAIModelPrice] {
        guard let list = prices else { return [] }
        let q = priceSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter {
            $0.publicName.lowercased().contains(q)
                || $0.slug.lowercased().contains(q)
                || $0.packageName.lowercased().contains(q)
        }
    }

    @ViewBuilder
    private var pricesTab: some View {
        sectionCard(
            title: isEn ? "Model Pricing (CNY / 1M tokens)" : "专属模型价目（元 / 百万 Token）"
        ) {
            VStack(spacing: 10) {
                TextField(isEn ? "Search model name or slug..." : "搜索模型名称或标识...", text: $priceSearch)
                    .autocorrectionDisabled()
                    .font(NuwaFont.control(fontScale))
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                let matches = filteredPrices
                if let err = pricesError {
                    errorBanner(err) { Task { await loadPrices() } }
                } else if pricesLoading && prices == nil {
                    emptyRow("...")
                } else if matches.isEmpty {
                    emptyRow(isEn ? "No authorized model pricing available" : "当前账号暂无已授权模型价目")
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(matches) { model in
                            modelPriceCard(model)
                        }
                    }
                }
            }
        }
    }

    /// 渲染单个授权模型的输入/输出/缓存/思考单价、阶梯上下文定价及分时段折扣规则卡片。
    private func modelPriceCard(_ model: RankAIModelPrice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.publicName)
                        .font(NuwaFont.bodyMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .lineLimit(1)
                    Text(model.packageName.isEmpty ? model.slug : "\(model.slug) · \(model.packageName)")
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                        .lineLimit(1)
                }
                Spacer()
                Text(model.kind)
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.gray.opacity(0.14), in: Capsule())
            }

            HStack(spacing: 10) {
                pricePair(isEn ? "Input" : "输入", "¥\(RankAIBalanceService.formatPrice(model.inputTokenCredits))")
                pricePair(isEn ? "Output" : "输出", "¥\(RankAIBalanceService.formatPrice(model.outputTokenCredits))")
            }
            HStack(spacing: 10) {
                pricePair(isEn ? "Cache Hit" : "缓存命中", "¥\(RankAIBalanceService.formatPrice(model.cachedInputTokenCredits))")
                if (Double(model.reasoningTokenCredits) ?? 0) > 0 {
                    pricePair(isEn ? "Reasoning" : "思考", "¥\(RankAIBalanceService.formatPrice(model.reasoningTokenCredits))")
                } else if (Double(model.requestCredits) ?? 0) > 0 {
                    pricePair("/req", "¥\(RankAIBalanceService.formatPrice(model.requestCredits))")
                } else {
                    Spacer().frame(maxWidth: .infinity)
                }
            }

            if !model.contextTiers.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(isEn ? "Context Tiers" : "阶梯上下文定价")
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    ForEach(model.contextTiers) { tier in
                        Text("≥ \(RankAIBalanceService.formatCompactTokens(tier.minInputTokens)): \(isEn ? "In" : "输入") ¥\(RankAIBalanceService.formatPrice(tier.inputTokenCredits)) / \(isEn ? "Out" : "输出") ¥\(RankAIBalanceService.formatPrice(tier.outputTokenCredits))")
                            .font(NuwaFont.badge(fontScale).monospacedDigit())
                            .foregroundStyle(Color.nuwaLabelSecondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(colorScheme == .dark ? 0.2 : 0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if !model.timePricingRules.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(isEn ? "Time & Holiday Discounts" : "时段 / 节假日折扣")
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    ForEach(model.timePricingRules) { rule in
                        let mult = Self.formatMultiplierBps(rule.multiplierBps)
                        Text("\(rule.label.isEmpty ? "" : "\(rule.label) ")\(rule.startTime)-\(rule.endTime) · \(mult)x")
                            .font(NuwaFont.badge(fontScale).monospacedDigit())
                            .foregroundStyle(Color.nuwaBrandText)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.nuwaBrand.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(12)
        .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - More Console Footer

    private var moreConsoleCard: some View {
        Button {
            openURL(rankAIConsoleURL)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isEn ? "More Features" : "更多功能")
                        .font(NuwaFont.bodyMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Text(isEn
                        ? "Open RankAI web console for top-up, invoices & advanced settings"
                        : "前往 RankAI 网页控制台进行充值、发票或高级管理")
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            }
            .padding(14)
            .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.99))
    }

    // MARK: - Helpers & Actions

    private var modeLabel: String {
        guard let w = wallet else {
            return isEn ? "Limited-time free preview" : "限时免费体验中"
        }
        if w.unlimited || w.billingMode == "unlimited" {
            return isEn ? "Limited-time free preview" : "限时免费体验中"
        }
        if SettingsStore.isDailyGrantMode(w.billingMode) {
            return isEn ? "Daily check-in grant mode" : "每日签到赠金模式"
        }
        return isEn ? "Pay-as-you-go mode" : "按量计费模式"
    }

    private func pdfRangeLabel(_ range: RankAIPdfRange) -> String {
        switch range {
        case .days7: return isEn ? "Last 7d" : "近 7 天"
        case .days30: return isEn ? "Last 30d" : "近 30 天"
        case .month: return isEn ? "This Month" : "本月"
        }
    }

    private func journalKindLabel(_ kind: String) -> String {
        switch kind {
        case "grant": return isEn ? "Grant / Top-up" : "赠金/充值"
        case "reserve": return isEn ? "Reserved" : "调用预扣"
        case "settle": return isEn ? "Usage Charge" : "调用扣费"
        case "release": return isEn ? "Released" : "预扣退还"
        case "reversal": return isEn ? "Refund" : "退款冲正"
        case "expire": return isEn ? "Expired" : "赠金过期"
        default: return isEn ? "Adjustment" : "余额调整"
        }
    }

    private func heroMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11 * fontScale))
                .foregroundStyle(Color.white.opacity(0.8))
            Text(value)
                .font(NuwaFont.captionMedium(fontScale).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statTile(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaLabelTertiary)
            Text(value)
                .font(NuwaFont.bodyMedium(fontScale).monospacedDigit())
                .foregroundStyle(Color.nuwaLabelPrimary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func pricePair(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaLabelTertiary)
            Spacer()
            Text(value)
                .font(NuwaFont.badge(fontScale).monospacedDigit())
                .foregroundStyle(Color.nuwaLabelPrimary)
        }
        .frame(maxWidth: .infinity)
    }

    private func sectionCard<Content: View>(
        title: String,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(NuwaFont.bodyMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer()
                if let actionTitle, let onAction {
                    Button(actionTitle, action: onAction)
                        .font(NuwaFont.badge(fontScale))
                        .foregroundStyle(Color.nuwaBrandText)
                }
            }
            content()
        }
        .padding(14)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
            .frame(height: 0.5)
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(NuwaFont.sublabel(fontScale))
            .foregroundStyle(Color.nuwaLabelTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 16)
    }

    private func errorBanner(_ text: String, onRetry: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(isEn ? "Retry" : "重试", action: onRetry)
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaBrandText)
        }
        .padding(12)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Async Loaders

    /// 将万分比倍率（如 `5000` -> `"0.5"`）格式化为去尾零的简洁倍率字符串。
    private static func formatMultiplierBps(_ bps: Int) -> String {
        var s = String(format: "%.2f", Double(bps) / 10000.0)
        while s.hasSuffix("0") {
            s.removeLast()
        }
        if s.hasSuffix(".") {
            s.removeLast()
        }
        return s
    }

    /// 校验异步任务未取消且当前登录的 RankChord 账号代际仍与视图挂载时一致。
    private var canUseAccount: Bool {
        !Task.isCancelled && settings.isRankChordSignedIn && settings.rankChordGeneration == accountGeneration
    }

    /// 拉取 RankAI 钱包总览并在当前处于 RankAI 渠道时联动刷新顶栏可见余额快照。
    private func loadWallet() async {
        guard canUseAccount else { return }
        walletLoading = true
        walletError = nil
        do {
            let loaded = try await RankAIBalanceService.fetchWallet(settings: settings)
            guard canUseAccount else { return }
            wallet = loaded
            if settings.isUsingRankAIFree { await settings.refreshBalance(force: false) }
        } catch {
            walletError = error.localizedDescription
        }
        walletLoading = false
    }

    /// 触发每日签到领赠金流程并刷新钱包额度快照。
    private func triggerCheckin() async {
        guard canUseAccount else { return }
        guard !checkingIn else { return }
        checkingIn = true
        let toast = await RankChordAccountService.runDailyCheckin(settings: settings, force: true)
        checkingIn = false
        guard canUseAccount else { return }
        checkedInToday = true
        if let toast {
            onToast(toast)
            await loadWallet()
        } else {
            onToast(isEn ? "Checked in for today" : "今日已完成签到")
        }
    }

    /// 按选定时间窗口下载官方 PDF 用量明细单并通过 `ExportPresenter` 拉起保存或系统分享面板。
    private func exportPdf(destination: ExportDestination) async {
        guard canUseAccount else { return }
        guard !pdfBusy else { return }
        pdfBusy = true
        defer { pdfBusy = false }
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let fromDate: Date
        switch pdfRange {
        case .days7:
            fromDate = now.addingTimeInterval(-7 * 24 * 3600)
        case .days30:
            fromDate = now.addingTimeInterval(-30 * 24 * 3600)
        case .month:
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
            let comps = cal.dateComponents([.year, .month], from: now)
            fromDate = cal.date(from: comps) ?? now.addingTimeInterval(-30 * 24 * 3600)
        }
        let stamp = RankChordAccountService.beijingDateString(for: now)
        let fileName = "rankai-usage-\(pdfRange.rawValue)-\(stamp).pdf"
        do {
            let url = try await RankAIBalanceService.downloadUsageStatementPdf(
                fromISO: formatter.string(from: fromDate),
                toISO: formatter.string(from: now),
                fileName: fileName,
                settings: settings
            )
            guard canUseAccount else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            ExportPresenter.present(fileURL: url, destination: destination) { completed in
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: url)
                }
                if completed {
                    onToast(isEn ? "PDF usage statement exported" : "已导出 PDF 用量明细单")
                }
            }
        } catch {
            guard canUseAccount else { return }
            onToast(isEn ? "Export failed: \(error.localizedDescription)" : "导出失败：\(error.localizedDescription)")
        }
    }

    /// 拉取当前账号的套餐订阅列表。
    private func loadSubscriptions() async {
        guard canUseAccount else { return }
        subsLoading = true
        subsError = nil
        do {
            subs = try await RankAIBalanceService.fetchSubscriptions(settings: settings)
        } catch {
            subsError = error.localizedDescription
        }
        subsLoading = false
    }

    /// 提交激活码兑换订阅套餐（兼容幂等重放提示）并刷新订阅与钱包状态。
    private func redeemCodeAction() async {
        guard canUseAccount else { return }
        let code = redeemCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !redeeming else { return }
        redeeming = true
        do {
            let res = try await RankAIBalanceService.redeemSubscription(code: code, settings: settings)
            guard canUseAccount else { return }
            redeemCode = ""
            onToast(res.replayed
                ? (isEn ? "This code was already activated" : "该激活码此前已在当前账号生效")
                : (isEn ? "Subscription activated" : "套餐兑换成功"))
            await loadSubscriptions()
            await loadWallet()
        } catch {
            guard canUseAccount else { return }
            onToast(error.localizedDescription)
        }
        redeeming = false
    }

    /// 切换月度套餐额度耗尽后是否自动顺延扣减钱包余额的服务端配置。
    private func toggleOverage(_ next: Bool) async {
        guard canUseAccount else { return }
        guard !togglingOverage else { return }
        togglingOverage = true
        do {
            let confirmed = try await RankAIBalanceService.updateSubscriptionSettings(
                planAllowOverage: next,
                settings: settings
            )
            guard canUseAccount else { return }
            wallet?.planAllowOverage = confirmed
            onToast(isEn ? "Overage setting updated" : "超额顺延设置已更新")
        } catch {
            guard canUseAccount else { return }
            onToast(error.localizedDescription)
        }
        togglingOverage = false
    }

    /// 拉取钱包账单收支流水列表。
    private func loadJournal() async {
        guard canUseAccount else { return }
        journalLoading = true
        journalError = nil
        do {
            journal = try await RankAIBalanceService.fetchJournal(settings: settings)
        } catch {
            journalError = error.localizedDescription
        }
        journalLoading = false
    }

    /// 拉取首屏模型调用汇总与最近 30 条调用记录及分页游标。
    private func loadInvocations() async {
        guard canUseAccount else { return }
        invLoading = true
        invError = nil
        do {
            let page = try await RankAIBalanceService.fetchInvocations(settings: settings, limit: 30)
            invSummary = page.summary
            invItems = page.items
            invNextCursor = page.nextCursor
        } catch {
            invError = error.localizedDescription
        }
        invLoading = false
    }

    /// 基于 `invNextCursor` 游标增量加载下一页模型调用记录。
    private func loadMoreInvocations() async {
        guard canUseAccount else { return }
        guard let cursor = invNextCursor, !invLoadingMore else { return }
        invLoadingMore = true
        do {
            let page = try await RankAIBalanceService.fetchInvocations(settings: settings, limit: 30, cursor: cursor)
            invItems = (invItems ?? []) + page.items
            invNextCursor = page.nextCursor
        } catch {
            guard canUseAccount else { return }
            onToast(error.localizedDescription)
        }
        invLoadingMore = false
    }

    /// 拉取当前账号已授权的模型专属定价列表。
    private func loadPrices() async {
        guard canUseAccount else { return }
        pricesLoading = true
        pricesError = nil
        do {
            prices = try await RankAIBalanceService.fetchModelPrices(settings: settings)
        } catch {
            pricesError = error.localizedDescription
        }
        pricesLoading = false
    }
}
