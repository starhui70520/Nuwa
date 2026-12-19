import Foundation

/// 模块职责：封装 RankAI 钱包余额、赠金批次、额度流水、调用明细分页、套餐订阅、兑换码核销、模型阶梯/分时定价查询及 PDF 用量账单下载服务。
/// 调用链与依赖：上游由 `RankAIBalanceView`、`SettingsStore.refreshBalance` 等调用；下游依赖 `RankChordAccountService`（托管密钥交换、底层 HTTP 请求与错误解析）及 `SettingsStore` 账号代数校验。
/// 核心约束：
/// 1. 托管密钥鉴权与自愈：所有请求统一经由 `managedRequest` 携带设备托管 `rcRankaiApiKey`；遇到 HTTP 401 时自动强制重新交换一次托管密钥并重放请求。
/// 2. 跨账号并发隔离：每次 `await` 前后均通过 `settings.requireAccount(expected)` 校验 `rankChordGeneration`，防止用户中途退出或切换账号导致旧响应污染新账号状态。
/// 3. 日期格式化线程安全：共享北京时间 `ISO8601DateFormatter` / `DateFormatter` 实例全部由 `dateFormatLock`（`NSLock`）互斥保护。

/// RankAI 赠金批次明细模型（含剩余额度、过期时间与渠道作用域）。
struct RankAIGiftLot: Identifiable {
    let id: String
    let remainingCredits: String
    let expiresAt: String?
    let channelScope: String
    let createdAt: String?
}

/// RankAI 账户钱包汇总模型（总余额、冻结额度、现金/赠金/历史可用额度、计费模式及周期消耗统计）。
struct RankAIWallet {
    let balanceCredits: String
    let reservedCredits: String
    let availableCredits: String
    let cashAvailableCredits: String
    let giftAvailableCredits: String
    let legacyAvailableCredits: String
    let billingMode: String
    let unlimited: Bool
    var planAllowOverage: Bool
    let giftLots: [RankAIGiftLot]
    let todayConsumedCredits: String?
    let monthConsumedCredits: String
    let lifetimeConsumedCredits: String
}

/// RankAI 额度变动流水记录。
struct RankAIJournalEntry: Identifiable {
    let id: String
    let kind: String
    let deltaCredits: String
    let balanceAfterCredits: String
    let reason: String
    let operation: String
    let modelSlug: String
    let createdAt: String
}

/// 单次模型调用的 Token 分类用量（输入、输出、缓存命中输入、推理思考）。
struct RankAIInvocationUsage {
    let inputTokens: Int
    let outputTokens: Int
    let cachedInputTokens: Int
    let reasoningTokens: Int
}

/// 调用记录时间窗口内的聚合统计摘要。
struct RankAIInvocationSummary {
    let invocationCount: Int
    let succeededCount: Int
    let failedCount: Int
    let inputTokens: Int
    let outputTokens: Int
    let cachedInputTokens: Int
    let settledCredits: String
    let averageDurationMs: Double
}

/// 单条模型 API 调用记录明细。
struct RankAIInvocationItem: Identifiable {
    let id: String
    let logicalModel: String
    let modelDisplayName: String
    let modelKind: String
    let status: String
    let usage: RankAIInvocationUsage
    let settledCredits: String
    let errorCode: String?
    let startedAt: String
    let durationMs: Double?
}

/// 模型调用记录游标分页结果。
struct RankAIInvocationPage {
    let from: String
    let to: String
    let summary: RankAIInvocationSummary
    let items: [RankAIInvocationItem]
    let nextCursor: String?
}

/// RankAI 订阅套餐信息模型。
struct RankAISubscription: Identifiable {
    let id: String
    let name: String
    let planKind: String
    let quotaDisplayMode: String
    let discountBps: Int
    let status: String
    let monthlyCredits: String
    let remainingCredits: String
    let startsAt: String
    let endsAt: String
    let currentCycleEndsAt: String
}

/// 订阅兑换码核销结果。
struct RankAIRedeemResult {
    let subscriptionId: String
    let replayed: Bool
    let endsAt: String
    let currentCycleEndsAt: String
}

/// 模型按输入上下文长度划分的阶梯单价项。
struct RankAIContextTier: Identifiable {
    let id: Int
    let minInputTokens: Int
    let inputTokenCredits: String
    let cachedInputTokenCredits: String
    let outputTokenCredits: String
    let reasoningTokenCredits: String
}

/// 模型分时段折扣/倍率计价规则。
struct RankAITimePricingRule: Identifiable {
    let id: Int
    let label: String
    let startTime: String
    let endTime: String
    let multiplierBps: Int
    let dayScope: String
}

/// 单个逻辑模型的完整公开报价配置（含多模态单价、上下文阶梯与分时规则）。
struct RankAIModelPrice: Identifiable {
    let id: String
    let slug: String
    let publicName: String
    let kind: String
    let packageName: String
    let inputTokenCredits: String
    let cachedInputTokenCredits: String
    let outputTokenCredits: String
    let reasoningTokenCredits: String
    let imageUnitCredits: String
    let audioSecondCredits: String
    let videoSecondCredits: String
    let requestCredits: String
    let contextTiers: [RankAIContextTier]
    let timePricingRules: [RankAITimePricingRule]
}

/// RankAI 钱包、账单、订阅与模型报价网络服务及数值/时间格式化工具集。
enum RankAIBalanceService {
    private static func strValue(_ raw: Any?, fallback: String = "") -> String {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return fallback
    }

    private static func intValue(_ raw: Any?, fallback: Int = 0) -> Int {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String, let parsed = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }
        return fallback
    }

    private static func doubleValue(_ raw: Any?, fallback: Double = 0) -> Double {
        if let d = raw as? Double { return d }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String, let parsed = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }
        return fallback
    }

    /// 格式化额度金额字符串：常规数值保留 2 位小数，绝对值小于 0.01 的非零微量金额保留最多 4 位有效小数并去除尾随零。
    static func formatCredits(_ raw: String?) -> String {
        guard let raw, let val = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), val.isFinite else {
            return "0.00"
        }
        if val != 0 && abs(val) < 0.01 {
            var s = String(format: "%.4f", val)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return s
        }
        return String(format: "%.2f", val)
    }

    /// 格式化模型单价字符串：零值显示 `"0"`，低于 0.01 显示最多 6 位有效小数，常规单价保留 2~4 位小数。
    static func formatPrice(_ raw: String?) -> String {
        guard let raw, let val = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), val.isFinite else {
            return "0.00"
        }
        if val == 0 { return "0" }
        if abs(val) < 0.01 {
            var s = String(format: "%.6f", val)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return s
        }
        var s = String(format: "%.4f", val)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 1 { return "\(parts[0]).00" }
        if parts[1].count == 1 { return "\(parts[0]).\(parts[1])0" }
        return s
    }

    /// 将整型 Token 数缩写为带 `K` / `M` 单位的紧凑展示文本。
    static func formatCompactTokens(_ count: Int) -> String {
        if count <= 0 { return "0" }
        if count >= 1_000_000 {
            var s = String(format: "%.2f", Double(count) / 1_000_000.0)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return "\(s)M"
        }
        if count >= 1_000 {
            var s = String(format: "%.1f", Double(count) / 1_000.0)
            if s.hasSuffix(".0") { s.removeLast(2) }
            return "\(s)K"
        }
        return String(count)
    }

    private static let dateFormatLock = NSLock()
    private static let beijingTimeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
    private static let beijingCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = beijingTimeZone
        return cal
    }()
    private static let isoFractionalParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoStandardParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let shortCurrentYearFormatter: DateFormatter = {
        let df = DateFormatter()
        df.calendar = beijingCalendar
        df.timeZone = beijingTimeZone
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "MM-dd HH:mm"
        return df
    }()
    private static let shortFullYearFormatter: DateFormatter = {
        let df = DateFormatter()
        df.calendar = beijingCalendar
        df.timeZone = beijingTimeZone
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    /// 将 ISO-8601 时间戳转换为北京时间（UTC+8）短日期字符串（当年省略年份显示 `MM-dd HH:mm`，跨年显示 `yyyy-MM-dd HH:mm`）。
    static func formatDateShort(_ iso: String?) -> String {
        guard let iso, !iso.isEmpty else { return "" }
        dateFormatLock.lock()
        defer { dateFormatLock.unlock() }
        guard let date = isoFractionalParser.date(from: iso) ?? isoStandardParser.date(from: iso) else {
            return iso
        }
        let curYear = beijingCalendar.component(.year, from: Date())
        let year = beijingCalendar.component(.year, from: date)
        return (year == curYear ? shortCurrentYearFormatter : shortFullYearFormatter).string(from: date)
    }

    // MARK: - Managed Key Authenticated Helper

    /// 确保当前已登录的 RankChord 账号持有可用的设备托管 RankAI API Key；缺失或强制刷新时自动向服务端交换获取。
    @MainActor
    private static func ensureManagedKey(settings: SettingsStore, forceExchange: Bool = false) async throws -> String {
        let expected = settings.rankChordGeneration
        try settings.requireAccount(expected)
        if !forceExchange, settings.hasPersonalRankAIKey { return settings.rcRankaiApiKey }
        let ok = await RankChordAccountService.exchangeManagedRankAIKey(settings: settings, force: true)
        try settings.requireAccount(expected)
        if ok, settings.hasPersonalRankAIKey { return settings.rcRankaiApiKey }
        throw RankChordApiError(
            status: 401,
            code: "managed_key_unavailable",
            message: "暂未获取到当前设备的托管密钥，请检查网络或重新登录 RankChord 账号"
        )
    }

    /// 发起携带托管 RankAI 密钥的鉴权请求；若首次返回 401 则强制刷新托管密钥并自动重试一次，全程校验账号代数未变更。
    @MainActor
    private static func managedRequest(
        path: String,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 25,
        settings: SettingsStore
    ) async throws -> Data {
        let expected = settings.rankChordGeneration
        var key = try await ensureManagedKey(settings: settings, forceExchange: false)
        try settings.requireAccount(expected)
        let urlString = "\(RankChordAccountService.rankAIOrigin)\(path)"
        var merged = headers
        merged["Authorization"] = "Bearer \(key)"
        var (status, data) = try await RankChordAccountService.rawRequest(
            urlString: urlString,
            method: method,
            headers: merged,
            body: body,
            timeout: timeout
        )
        try settings.requireAccount(expected)
        if status == 401 {
            key = try await ensureManagedKey(settings: settings, forceExchange: true)
            try settings.requireAccount(expected)
            merged["Authorization"] = "Bearer \(key)"
            (status, data) = try await RankChordAccountService.rawRequest(
                urlString: urlString,
                method: method,
                headers: merged,
                body: body,
                timeout: timeout
            )
        }
        try settings.requireAccount(expected)
        guard (200...299).contains(status) else {
            throw RankChordAccountService.parseApiError(status: status, data: data)
        }
        return data
    }

    // MARK: - Endpoints

    /// 拉取当前用户的 RankAI 钱包汇总与赠金批次，并同步更新 `SettingsStore` 的每日额度计费模式。
    @MainActor
    static func fetchWallet(settings: SettingsStore) async throws -> RankAIWallet {
        let expected = settings.rankChordGeneration
        let data = try await managedRequest(path: "/v1/user/wallet", settings: settings)
        try settings.requireAccount(expected)
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let mode = strValue(obj["billing_mode"], fallback: "unlimited").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMode = mode.isEmpty ? "unlimited" : mode
        settings.updateRankChordDailyQuotaMode(resolvedMode)

        var lots: [RankAIGiftLot] = []
        if let rawLots = obj["gift_lots"] as? [[String: Any]] {
            for (idx, item) in rawLots.enumerated() {
                lots.append(RankAIGiftLot(
                    id: strValue(item["id"], fallback: "\(idx)"),
                    remainingCredits: strValue(item["remaining_credits"] ?? item["remaining_balance"], fallback: "0"),
                    expiresAt: item["expires_at"] as? String,
                    channelScope: strValue(item["channel_scope"], fallback: "global"),
                    createdAt: item["created_at"] as? String
                ))
            }
        }
        let todayRaw = obj["today_consumed_credits"]
        let todayConsumed: String? = (todayRaw != nil && !(todayRaw is NSNull)) ? strValue(todayRaw, fallback: "0") : nil

        return RankAIWallet(
            balanceCredits: strValue(obj["balance_credits"], fallback: "0"),
            reservedCredits: strValue(obj["reserved_credits"], fallback: "0"),
            availableCredits: strValue(obj["available_credits"], fallback: "0"),
            cashAvailableCredits: strValue(obj["cash_available_credits"] ?? obj["cash_remaining_credits"], fallback: "0"),
            giftAvailableCredits: strValue(obj["gift_available_credits"] ?? obj["gift_remaining_credits"], fallback: "0"),
            legacyAvailableCredits: strValue(obj["legacy_available_credits"] ?? obj["legacy_remaining_credits"], fallback: "0"),
            billingMode: resolvedMode,
            unlimited: (obj["unlimited"] as? Bool) ?? false,
            planAllowOverage: (obj["plan_allow_overage"] as? Bool) ?? false,
            giftLots: lots,
            todayConsumedCredits: todayConsumed,
            monthConsumedCredits: strValue(obj["month_consumed_credits"], fallback: "0"),
            lifetimeConsumedCredits: strValue(obj["lifetime_consumed_credits"], fallback: "0")
        )
    }

    /// 拉取当前用户的额度收支流水记录列表。
    @MainActor
    static func fetchJournal(settings: SettingsStore) async throws -> [RankAIJournalEntry] {
        let data = try await managedRequest(path: "/v1/user/credits/journal", settings: settings)
        let rawList: [[String: Any]]
        if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            rawList = arr
        } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = obj["items"] as? [[String: Any]] {
            rawList = arr
        } else {
            rawList = []
        }

        return rawList.enumerated().map { idx, item in
            let facts = item["facts"] as? [String: Any]
            return RankAIJournalEntry(
                id: strValue(item["id"], fallback: "\(idx)"),
                kind: strValue(item["kind"], fallback: "adjustment"),
                deltaCredits: strValue(item["delta_credits"], fallback: "0"),
                balanceAfterCredits: strValue(item["balance_after_credits"], fallback: "0"),
                reason: strValue(facts?["reason"], fallback: ""),
                operation: strValue(facts?["operation"], fallback: ""),
                modelSlug: strValue(facts?["model_slug"] ?? facts?["logical_model"], fallback: ""),
                createdAt: strValue(item["created_at"], fallback: "")
            )
        }
    }

    /// 按游标分页拉取模型调用记录及窗口汇总统计。
    @MainActor
    static func fetchInvocations(
        settings: SettingsStore,
        limit: Int = 30,
        cursor: String? = nil
    ) async throws -> RankAIInvocationPage {
        var comps = URLComponents()
        var queryItems = [URLQueryItem(name: "limit", value: "\(limit)")]
        if let cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        comps.queryItems = queryItems
        let query = comps.percentEncodedQuery ?? "limit=\(limit)"
        let data = try await managedRequest(path: "/v1/user/invocations?\(query)", settings: settings)
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let sum = (obj["summary"] as? [String: Any]) ?? [:]
        let rawItems = (obj["items"] as? [[String: Any]]) ?? []

        let items: [RankAIInvocationItem] = rawItems.enumerated().map { idx, entry in
            let usage = (entry["usage"] as? [String: Any]) ?? [:]
            let errCode = entry["error_code"] as? String
            let durVal: Double? = (entry["duration_ms"] != nil && !(entry["duration_ms"] is NSNull))
                ? doubleValue(entry["duration_ms"])
                : nil
            return RankAIInvocationItem(
                id: strValue(entry["id"], fallback: "\(idx)"),
                logicalModel: strValue(entry["logical_model"], fallback: ""),
                modelDisplayName: strValue(entry["model_display_name"] ?? entry["logical_model"], fallback: ""),
                modelKind: strValue(entry["model_kind"], fallback: "chat"),
                status: strValue(entry["status"], fallback: "unknown"),
                usage: RankAIInvocationUsage(
                    inputTokens: intValue(usage["input_tokens"]),
                    outputTokens: intValue(usage["output_tokens"]),
                    cachedInputTokens: intValue(usage["cached_input_tokens"]),
                    reasoningTokens: intValue(usage["reasoning_tokens"])
                ),
                settledCredits: strValue(entry["settled_credits"], fallback: "0"),
                errorCode: (errCode?.isEmpty == false) ? errCode : nil,
                startedAt: strValue(entry["started_at"], fallback: ""),
                durationMs: durVal
            )
        }

        let nextCursor = obj["next_cursor"] as? String
        return RankAIInvocationPage(
            from: strValue(obj["from"], fallback: ""),
            to: strValue(obj["to"], fallback: ""),
            summary: RankAIInvocationSummary(
                invocationCount: intValue(sum["invocation_count"]),
                succeededCount: intValue(sum["succeeded_count"]),
                failedCount: intValue(sum["failed_count"]),
                inputTokens: intValue(sum["input_tokens"]),
                outputTokens: intValue(sum["output_tokens"]),
                cachedInputTokens: intValue(sum["cached_input_tokens"]),
                settledCredits: strValue(sum["settled_credits"], fallback: "0"),
                averageDurationMs: doubleValue(sum["average_duration_ms"])
            ),
            items: items,
            nextCursor: (nextCursor?.isEmpty == false) ? nextCursor : nil
        )
    }

    /// 拉取当前用户的订阅套餐列表。
    @MainActor
    static func fetchSubscriptions(settings: SettingsStore) async throws -> [RankAISubscription] {
        let data = try await managedRequest(path: "/v1/user/subscriptions", settings: settings)
        let rawList: [[String: Any]]
        if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            rawList = arr
        } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = obj["items"] as? [[String: Any]] {
            rawList = arr
        } else {
            rawList = []
        }

        return rawList.enumerated().map { idx, item in
            RankAISubscription(
                id: strValue(item["id"], fallback: "\(idx)"),
                name: strValue(item["name"], fallback: "RankAI Plan"),
                planKind: strValue(item["plan_kind"], fallback: "quota"),
                quotaDisplayMode: strValue(item["quota_display_mode"], fallback: "explicit"),
                discountBps: intValue(item["discount_bps"]),
                status: strValue(item["status"], fallback: "active"),
                monthlyCredits: strValue(item["monthly_credits"], fallback: "0"),
                remainingCredits: strValue(item["remaining_credits"], fallback: "0"),
                startsAt: strValue(item["starts_at"], fallback: ""),
                endsAt: strValue(item["ends_at"], fallback: ""),
                currentCycleEndsAt: strValue(item["current_cycle_ends_at"], fallback: "")
            )
        }
    }

    /// 提交套餐兑换码进行核销；若当前正使用 RankAI 免费通道则在成功后强制刷新顶栏/设置余额。
    @MainActor
    static func redeemSubscription(code: String, settings: SettingsStore) async throws -> RankAIRedeemResult {
        let expected = settings.rankChordGeneration
        let body = try JSONSerialization.data(withJSONObject: [
            "code": code.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        let data = try await managedRequest(
            path: "/v1/user/subscriptions/redeem",
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: body,
            settings: settings
        )
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        try settings.requireAccount(expected)
        if settings.isUsingRankAIFree { await settings.refreshBalance(force: true) }
        try settings.requireAccount(expected)
        return RankAIRedeemResult(
            subscriptionId: strValue(obj["subscription_id"], fallback: ""),
            replayed: (obj["replayed"] as? Bool) ?? false,
            endsAt: strValue(obj["ends_at"], fallback: ""),
            currentCycleEndsAt: strValue(obj["current_cycle_ends_at"], fallback: "")
        )
    }

    /// 更新套餐超额按量扣费开关（`plan_allow_overage`）。
    @MainActor
    static func updateSubscriptionSettings(
        planAllowOverage: Bool,
        settings: SettingsStore
    ) async throws -> Bool {
        let body = try JSONSerialization.data(withJSONObject: [
            "plan_allow_overage": planAllowOverage,
        ])
        let data = try await managedRequest(
            path: "/v1/user/subscriptions/settings",
            method: "PATCH",
            headers: ["Content-Type": "application/json"],
            body: body,
            settings: settings
        )
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (obj["plan_allow_overage"] as? Bool) ?? planAllowOverage
    }

    /// 拉取平台公开的模型阶梯与分时计费单价目录。
    @MainActor
    static func fetchModelPrices(settings: SettingsStore) async throws -> [RankAIModelPrice] {
        let data = try await managedRequest(path: "/v1/user/model-prices", settings: settings)
        let rawList: [[String: Any]]
        if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            rawList = arr
        } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = obj["items"] as? [[String: Any]] {
            rawList = arr
        } else {
            rawList = []
        }

        return rawList.enumerated().map { idx, item in
            let rawTiers = (item["context_tiers"] as? [[String: Any]]) ?? []
            let tiers = rawTiers.enumerated().map { tIdx, tier in
                RankAIContextTier(
                    id: tIdx,
                    minInputTokens: intValue(tier["min_input_tokens"]),
                    inputTokenCredits: strValue(tier["input_token_credits"], fallback: "0"),
                    cachedInputTokenCredits: strValue(tier["cached_input_token_credits"], fallback: "0"),
                    outputTokenCredits: strValue(tier["output_token_credits"], fallback: "0"),
                    reasoningTokenCredits: strValue(tier["reasoning_token_credits"], fallback: "0")
                )
            }
            let rawRules = (item["time_pricing_rules"] as? [[String: Any]]) ?? []
            let rules = rawRules.enumerated().map { rIdx, rule in
                RankAITimePricingRule(
                    id: rIdx,
                    label: strValue(rule["label"], fallback: ""),
                    startTime: strValue(rule["start_time"], fallback: ""),
                    endTime: strValue(rule["end_time"], fallback: ""),
                    multiplierBps: intValue(rule["multiplier_bps"], fallback: 10000),
                    dayScope: strValue(rule["day_scope"], fallback: "all")
                )
            }
            let slug = strValue(item["slug"], fallback: "")
            return RankAIModelPrice(
                id: "\(strValue(item["logical_model_id"], fallback: "\(idx)"))-\(slug)",
                slug: slug,
                publicName: strValue(item["public_name"] ?? item["slug"], fallback: slug),
                kind: strValue(item["kind"], fallback: "chat"),
                packageName: strValue(item["package_name"], fallback: ""),
                inputTokenCredits: strValue(item["input_token_credits"], fallback: "0"),
                cachedInputTokenCredits: strValue(item["cached_input_token_credits"], fallback: "0"),
                outputTokenCredits: strValue(item["output_token_credits"], fallback: "0"),
                reasoningTokenCredits: strValue(item["reasoning_token_credits"], fallback: "0"),
                imageUnitCredits: strValue(item["image_unit_credits"], fallback: "0"),
                audioSecondCredits: strValue(item["audio_second_credits"], fallback: "0"),
                videoSecondCredits: strValue(item["video_second_credits"], fallback: "0"),
                requestCredits: strValue(item["request_credits"], fallback: "0"),
                contextTiers: tiers,
                timePricingRules: rules
            )
        }
    }

    /// 下载指定起止时间区间的 PDF 用量对账单并原子写入临时隔离目录，返回本地文件 `URL` 供分享或保存。
    @MainActor
    static func downloadUsageStatementPdf(
        fromISO: String,
        toISO: String,
        fileName: String,
        settings: SettingsStore
    ) async throws -> URL {
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "from", value: fromISO),
            URLQueryItem(name: "to", value: toISO),
        ]
        let query = comps.percentEncodedQuery ?? ""
        let path = query.isEmpty ? "/v1/user/usage-statement.pdf" : "/v1/user/usage-statement.pdf?\(query)"
        let data = try await managedRequest(
            path: path,
            method: "GET",
            headers: ["Accept": "application/pdf"],
            timeout: 45,
            settings: settings
        )
        guard !data.isEmpty else {
            throw RankChordApiError(status: 500, code: "empty_pdf", message: "未获取到有效的 PDF 用量明细单")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rankai-statements", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.removeItem(at: target)
        }
        try data.write(to: target, options: .atomic)
        return target
    }
}
