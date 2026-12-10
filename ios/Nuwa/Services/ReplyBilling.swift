import Foundation

enum BillingPeriod: Equatable {
    case peak
    case offPeak
}

enum BillingTier: Equatable {
    case flash
    case pro
}

struct TierPriceRates: Equatable {
    let cacheHit: Double
    let cacheMiss: Double
    let output: Double
}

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

    private static let resolverLock = NSLock()
    private static var calendarResolver: ((String) -> String?)?

    /// Optional resolver for China statutory holidays / adjusted workdays:
    /// return `"holiday"` (all-day off-peak), `"workday"` (follow weekday peak hours), or `nil` (default Mon–Fri rule).
    static func setChinaCalendarResolver(_ resolver: ((String) -> String?)?) {
        resolverLock.lock()
        calendarResolver = resolver
        resolverLock.unlock()
    }

    private static func currentCalendarResolver() -> ((String) -> String?)? {
        resolverLock.lock()
        let copy = calendarResolver
        resolverLock.unlock()
        return copy
    }

    /// Beijing time (UTC+8):
    /// Mon–Fri (excluding China holidays) 09:00–12:00 and 14:00–18:00 -> `.peak`;
    /// all other times (nights, weekends, China holidays) -> `.offPeak`.
    static func getBillingPeriod(date: Date) -> BillingPeriod {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = beijingTimeZone
        let comps = cal.dateComponents([.year, .month, .day, .weekday, .hour], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let dateKey = String(format: "%04d-%02d-%02d", year, month, day)

        let calendarDay = currentCalendarResolver()?(dateKey)
        if calendarDay == "holiday" {
            return .offPeak
        }

        let weekday = comps.weekday ?? 2 // 1 = Sunday, 7 = Saturday
        let isWeekend = weekday == 1 || weekday == 7
        if isWeekend && calendarDay != "workday" {
            return .offPeak
        }

        let hour = comps.hour ?? 0
        let isPeakHour = (hour >= 9 && hour < 12) || (hour >= 14 && hour < 18)
        return isPeakHour ? .peak : .offPeak
    }

    static func resolveBillingTier(model: String?) -> BillingTier {
        let normalized = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("pro") ? .pro : .flash
    }

    /// Whether current settings route through a DeepSeek-priced channel
    /// (DeepSeek Account / DeepSeek official API / RankAI Free).
    @MainActor
    static func isBillingSupportedSettings(_ settings: SettingsStore) -> Bool {
        if settings.isUsingDeepSeekAccount || settings.isUsingRankAIFree {
            return true
        }
        if settings.apiProtocol == .gemini {
            return false
        }
        let baseUrl = settings.apiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return baseUrl.isEmpty || baseUrl.contains("deepseek.com")
    }

    @MainActor
    static func resolveBillingSource(_ settings: SettingsStore) -> String? {
        if settings.isUsingRankAIFree {
            return sourceRankAI
        }
        if isBillingSupportedSettings(settings) {
            return sourceDeepSeek
        }
        return nil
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

    static func formatTokenCount(_ tokens: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: max(0, tokens))) ?? "\(max(0, tokens))"
    }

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

    @MainActor
    static func estimateForMessage(_ message: ChatMessage, settings: SettingsStore) -> ReplyBillingEstimate? {
        guard let usage = message.usage else { return nil }
        let supported = message.billingSource == sourceRankAI
            || message.billingSource == sourceDeepSeek
            || isBillingSupportedSettings(settings)
        guard supported else { return nil }
        let isFree = message.billingSource == sourceRankAI
        let resolvedModel = message.model ?? settings.effectiveModel(thinkingEnabled: message.thinkingEnabled)
        return calculateReplyBilling(
            usage: usage,
            model: resolvedModel,
            createdAt: message.createdAt,
            isFree: isFree
        )
    }
}
