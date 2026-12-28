import Foundation

/// 模块职责：实现与 Web 端 `billing.ts` 及 Android 端 `ReplyBilling.kt` 1:1 对齐的单轮回复人民币（CNY）额度估算、峰谷时段判定与 1M 上下文占用比例计算。
/// 调用链与依赖：上游由 `ChatTimeline`、`ReplyBillingSheetView` 及流式回复完成结算流程调用；依赖 `SettingsStore`、`MessageTokenUsage`、`ChatMessage` 与 `LockedState`。
/// 核心约束：
/// 1. 计费时段基准：严格固定按北京时间（UTC+8）计算，周一至周五（法定节假日除外，含调休补班日）09:00-12:00 与 14:00-18:00 为高峰原价（`.peak`），其余时段及周末/节假日享受 5 折优惠价（`.offPeak`）。
/// 2. 输入 Token 拆分不变量：`usage.inputTokens` 表示总输入（命中缓存 + 未命中缓存），计算 `cacheMissTokens` 时必须用 `max(inputTokens, cacheHitTokens) - cacheHitTokens` 防止服务端字段异常导致负数。

/// DeepSeek 官方计费峰谷时段枚举。
enum BillingPeriod: Equatable {
    case peak
    case offPeak
}

/// 模型计费档位：`.pro`（模型名含 `"pro"`）与 `.flash`（默认轻量档）。
enum BillingTier: Equatable {
    case flash
    case pro
}

/// 每百万（1M）Token 的人民币单价三元组（缓存命中输入、缓存未命中输入、模型输出）。
struct TierPriceRates: Equatable {
    let cacheHit: Double
    let cacheMiss: Double
    let output: Double
}

/// 单条助手回复的完整费用明细与 1M 上下文窗口占用估算结果。
struct ReplyBillingEstimate: Identifiable, Equatable {
    let tier: BillingTier
    let period: BillingPeriod
    let isFree: Bool
    let rates: TierPriceRates
    let cacheHitTokens: Int
    let cacheMissTokens: Int
    let outputTokens: Int
    let cacheHitCost: Double
    let cacheMissCost: Double
    let outputCost: Double
    let totalCost: Double
    let totalContextTokens: Int
    let contextPercent: Int

    var id: String {
        "\(tier)-\(period)-\(isFree)-\(cacheHitTokens)-\(cacheMissTokens)-\(outputTokens)-\(totalContextTokens)"
    }
}

/// 1:1 Swift port of `chat-demo/src/services/chat/billing.ts` & Android `ReplyBilling.kt`.
///
/// DeepSeek official CNY pricing (CNY / 1M tokens):
/// - FLASH: deepseek-flash / deepseek-v4.1-flash (and default tier)
/// - PRO:   deepseek-v4-pro (any model containing "pro")
/// Off-peak rates are 50% of peak rates.
enum ReplyBilling {
    static let sourceRankAI = "rankai"
    static let sourceRankAIFree = "rankai-free"
    static let sourceRankAIBilled = "rankai-billed"
    static let sourceDeepSeek = "deepseek"

    private static let contextWindowTokens = 1_000_000
    private static let beijingTimeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? TimeZone.current

    private static let peakRates: [BillingTier: TierPriceRates] = [
        .flash: TierPriceRates(cacheHit: 0.04, cacheMiss: 2.0, output: 8.0),
        .pro: TierPriceRates(cacheHit: 0.3, cacheMiss: 9.0, output: 27.0),
    ]

    private static let offPeakRates: [BillingTier: TierPriceRates] = [
        .flash: TierPriceRates(cacheHit: 0.02, cacheMiss: 1.0, output: 4.0),
        .pro: TierPriceRates(cacheHit: 0.15, cacheMiss: 4.5, output: 13.5),
    ]

    private static let peakHours = [9..<12, 14..<18]
    private typealias CalendarResolver = @Sendable (String) -> String?
    private static let calendarResolver = LockedState<CalendarResolver?> { nil }

    /// Optional holiday overrides, exercised by billing calendar tests. Defaults to weekdays.
    /// return `"holiday"` (all-day off-peak), `"workday"` (follow weekday peak hours), or `nil` (default Mon–Fri rule).
    static func setChinaCalendarResolver(_ resolver: (@Sendable (String) -> String?)?) {
        calendarResolver.withLock { $0 = resolver }
    }

    private static func currentCalendarResolver() -> CalendarResolver? {
        calendarResolver.withLock { $0 }
    }

    /// Beijing time (UTC+8):
    /// Mon–Fri (excluding China holidays) 09:00–12:00 and 14:00–18:00 -> `.peak`;
    /// all other times (nights, weekends, China holidays) -> `.offPeak`.
    static func getBillingPeriod(date: Date) -> BillingPeriod {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = beijingTimeZone
        let comps = cal.dateComponents([.weekday, .hour], from: date)
        let calendarDay = currentCalendarResolver().flatMap { resolver -> String? in
            let day = cal.dateComponents([.year, .month, .day], from: date)
            return resolver(String(format: "%04d-%02d-%02d", day.year ?? 1970, day.month ?? 1, day.day ?? 1))
        }
        if calendarDay == "holiday" {
            return .offPeak
        }

        let weekday = comps.weekday ?? 2 // 1 = Sunday, 7 = Saturday
        let isWeekend = weekday == 1 || weekday == 7
        if isWeekend && calendarDay != "workday" {
            return .offPeak
        }

        let hour = comps.hour ?? 0
        let isPeakHour = peakHours.contains { $0.contains(hour) }
        return isPeakHour ? .peak : .offPeak
    }

    /// 根据模型名称识别计费档位（不区分大小写包含 `"pro"` 归为 `.pro`，其余归为 `.flash`）。
    static func resolveBillingTier(model: String?) -> BillingTier {
        let normalized = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("pro") ? .pro : .flash
    }

    /// Whether current settings route through a DeepSeek-priced channel
    /// (DeepSeek Account / DeepSeek official API / RankAI).
    @MainActor
    static func isBillingSupportedSettings(_ settings: SettingsStore) -> Bool {
        if settings.isUsingDeepSeekAccount || settings.isUsingRankAIFree {
            return true
        }
        guard settings.authMode == .apiKey, settings.effectiveProtocol != .gemini else {
            return false
        }
        let baseUrl = settings.effectiveBaseUrl
        return AIClient.isDeepSeekHost(baseUrl) || AIClient.isRankAIHost(baseUrl)
    }

    /// 解析当前发送消息应写入的计费来源标签（`"rankai"` / `"rankai-billed"` / `"deepseek"` / 不支持计费返回 `nil`）。
    @MainActor
    static func resolveBillingSource(_ settings: SettingsStore) -> String? {
        source(mode: settings.authMode, api: settings.effectiveProtocol, baseURL: settings.effectiveBaseUrl,
               dailyMode: settings.rcDailyQuotaMode)
    }

    static func source(mode: AuthMode, api: ApiProtocol, baseURL: String, dailyMode: String) -> String? {
        if mode == .rankaiFree { return dailyMode == "strict_billing" ? sourceRankAIBilled : sourceRankAI }
        if mode == .deepseekAccount { return sourceDeepSeek }
        guard mode == .apiKey, api != .gemini else { return nil }
        if AIClient.isRankAIHost(baseURL) { return sourceRankAIBilled }
        return AIClient.isDeepSeekHost(baseURL) ? sourceDeepSeek : nil
    }

    /// Format CNY amount trimming trailing zeros, up to 8 decimal places (e.g. `0.01247408` / `0.000778` / `0`).
    static func formatCny(_ amount: Double) -> String {
        guard amount.isFinite, amount > 0 else { return "0" }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 8
        formatter.roundingMode = .halfUp
        let formatted = formatter.string(from: NSNumber(value: amount)) ?? "0"
        return (formatted.isEmpty || formatted == "-0") ? "0" : formatted
    }

    /// Format unit price cleanly (e.g. `0.02` / `0.3` / `1` / `4.5` / `27`).
    static func formatUnitPrice(_ price: Double) -> String {
        guard price.isFinite else { return "0" }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 6
        formatter.roundingMode = .halfUp
        let formatted = formatter.string(from: NSNumber(value: price)) ?? "0"
        return (formatted.isEmpty || formatted == "-0") ? "0" : formatted
    }

    /// 将整型非负 Token 数格式化为带千分位逗号的十进制文本。
    static func formatTokenCount(_ tokens: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: max(0, tokens))) ?? "\(max(0, tokens))"
    }

    /// 根据单轮 Token 用量、模型名、消息创建时间与是否免费通道计算完整的人民币费用拆分与 1M 上下文百分比。
    static func calculateReplyBilling(
        usage: MessageTokenUsage,
        model: String?,
        createdAt: Date,
        isFree: Bool
    ) -> ReplyBillingEstimate {
        let tier = resolveBillingTier(model: model)
        let period = getBillingPeriod(date: createdAt)
        let rates = (period == .peak ? peakRates[tier] : offPeakRates[tier])
            ?? TierPriceRates(cacheHit: 0.04, cacheMiss: 2.0, output: 8.0)

        // `usage.inputTokens` stores TOTAL input tokens (cacheHit + cacheMiss),
        // while `usage.cachedInputTokens` stores cache hit tokens (`cache_read_input_tokens` / `cached_tokens`).
        let cacheHitTokens = max(0, usage.cachedInputTokens ?? 0)
        let totalInputTokens = max(0, max(usage.inputTokens ?? 0, cacheHitTokens))
        let cacheMissTokens = max(0, totalInputTokens - cacheHitTokens)
        let outputTokens = max(0, usage.outputTokens ?? 0)

        let cacheHitCost = (Double(cacheHitTokens) / 1_000_000.0) * rates.cacheHit
        let cacheMissCost = (Double(cacheMissTokens) / 1_000_000.0) * rates.cacheMiss
        let outputCost = (Double(outputTokens) / 1_000_000.0) * rates.output
        let totalCost = cacheHitCost + cacheMissCost + outputCost

        let totalContextTokens = cacheHitTokens + cacheMissTokens + outputTokens
        let rawPercent = Int(((Double(totalContextTokens) / Double(contextWindowTokens)) * 100.0).rounded())
        let contextPercent = min(100, max(0, rawPercent))

        return ReplyBillingEstimate(
            tier: tier,
            period: period,
            isFree: isFree,
            rates: rates,
            cacheHitTokens: cacheHitTokens,
            cacheMissTokens: cacheMissTokens,
            outputTokens: outputTokens,
            cacheHitCost: cacheHitCost,
            cacheMissCost: cacheMissCost,
            outputCost: outputCost,
            totalCost: totalCost,
            totalContextTokens: totalContextTokens,
            contextPercent: contextPercent
        )
    }

    /// 为历史或当前助手消息生成费用估算模型；严格依据消息生成时持久化的 `message.billingSource` 判定，绝不根据当前设置追溯计费历史第三方回复。
    @MainActor
    static func estimateForMessage(_ message: ChatMessage, settings: SettingsStore) -> ReplyBillingEstimate? {
        guard let usage = message.usage, let source = message.billingSource else { return nil }
        let isFree = source == sourceRankAI || source == sourceRankAIFree
        let supported = isFree || source == sourceRankAIBilled || source == sourceDeepSeek
        guard supported else { return nil }
        let resolvedModel = message.model ?? settings.effectiveModel(thinkingEnabled: message.thinkingEnabled)
        return calculateReplyBilling(
            usage: usage,
            model: resolvedModel,
            createdAt: message.createdAt,
            isFree: isFree
        )
    }
}
