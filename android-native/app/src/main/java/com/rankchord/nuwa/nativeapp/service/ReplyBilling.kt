package com.rankchord.nuwa.nativeapp.service

import androidx.compose.runtime.Immutable
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import java.math.BigDecimal
import java.math.RoundingMode
import java.text.NumberFormat
import java.util.Calendar
import java.util.GregorianCalendar
import java.util.Locale
import java.util.TimeZone
import kotlin.math.roundToInt

/**
 * 模块职责：DeepSeek / RankAI 渠道单条助手回复的北京时间峰谷时段（Peak / Off-Peak）判定、模型档位（Flash / Pro）识别及缓存命中/未命中/输出 Token 人民币费用精确测算器。
 * 调用链与依赖：1:1 对齐前端 `chat-demo/src/services/chat/billing.ts`；由消息气泡计费详情徽章与发送记录流程调用，依赖 [AiStreamClient] 识别官方域名。
 * 核心约束与容错边界：
 * 1. 时区与法定节假日解耦：固定以 `GMT+08:00`（北京时间）计算周一至周五 09:00-12:00 与 14:00-18:00 为高峰时段（[BillingPeriod.PEAK]），其余时段及周末为半价低谷时段（[BillingPeriod.OFF_PEAK]）；支持通过 `@Volatile` [setChinaCalendarResolver] 注入中国法定节假日与调休工作日覆盖规则。
 * 2. 缓存扣减防负值：`usage.inputTokens` 代表总输入 Token（含缓存命中），先将 `totalInputTokens` 取 `max(inputTokens, cacheHitTokens)` 再做减法，确保异常统计帧下 `cacheMissTokens >= 0`。
 * 3. 金额格式化采用 [BigDecimal] 四舍五入至小数点后 8 位并剥离尾随零，杜绝二进制浮点数科学计数法展示噪音。
 */
enum class BillingPeriod {
    PEAK,
    OFF_PEAK,
}

/** 计费模型档位：模型名含 `pro` 归入 [PRO]，其余默认归入 [FLASH]。 */
enum class BillingTier {
    FLASH,
    PRO,
}

/** 每百万 Token（1M tokens）的人民币单价表（缓存命中输入、缓存未命中输入、模型输出）。 */
@Immutable
data class TierPriceRates(
    val cacheHit: Double,
    val cacheMiss: Double,
    val output: Double,
)

/** 单条消息的完整计费明细快照与 1M 上下文窗口占用百分比。 */
@Immutable
data class ReplyBillingEstimate(
    val tier: BillingTier,
    val period: BillingPeriod,
    val isFree: Boolean,
    val rates: TierPriceRates,
    val cacheHitTokens: Int,
    val cacheMissTokens: Int,
    val outputTokens: Int,
    val cacheHitCost: Double,
    val cacheMissCost: Double,
    val outputCost: Double,
    val totalCost: Double,
    val totalContextTokens: Int,
    val contextPercent: Int,
)

/**
 * 1:1 port of chat-demo/src/services/chat/billing.ts.
 *
 * DeepSeek official CNY pricing (CNY / 1M tokens):
 * - FLASH: deepseek-flash / deepseek-v4.1-flash (and default tier)
 * - PRO:   deepseek-v4-pro (any model containing "pro")
 * Off-peak rates are 50% of peak rates.
 */
object ReplyBilling {
    const val SOURCE_RANKAI = "rankai"
    const val SOURCE_RANKAI_BILLED = "rankai-billed"
    const val SOURCE_DEEPSEEK = "deepseek"

    private const val CONTEXT_WINDOW_TOKENS = 1_000_000
    // 与 Web billing.ts、iOS ReplyBilling.swift、Harmony NativeReplyBilling.ets 对齐。
    private val MORNING_PEAK_HOURS = 9 until 12
    private val AFTERNOON_PEAK_HOURS = 14 until 18
    private val BEIJING_TZ: TimeZone = TimeZone.getTimeZone("GMT+08:00")

    private val PEAK_RATES: Map<BillingTier, TierPriceRates> = mapOf(
        BillingTier.FLASH to TierPriceRates(cacheHit = 0.04, cacheMiss = 2.0, output = 8.0),
        BillingTier.PRO to TierPriceRates(cacheHit = 0.3, cacheMiss = 9.0, output = 27.0),
    )

    private val OFF_PEAK_RATES: Map<BillingTier, TierPriceRates> = mapOf(
        BillingTier.FLASH to TierPriceRates(cacheHit = 0.02, cacheMiss = 1.0, output = 4.0),
        BillingTier.PRO to TierPriceRates(cacheHit = 0.15, cacheMiss = 4.5, output = 13.5),
    )

    /**
     * Optional resolver for China statutory holidays / adjusted workdays:
     * return `"holiday"` (all-day off-peak), `"workday"` (follow weekday peak hours), or `null` (default Mon-Fri rule).
     */
    @Volatile
    private var calendarResolver: ((beijingDateKey: String) -> String?)? = null

    /** 注入可选的中国法定节假日与调休工作日查询回调（传入 `YYYY-MM-DD` 北京日期，返回 `"holiday"` / `"workday"` / `null`）。 */
    fun setChinaCalendarResolver(resolver: ((beijingDateKey: String) -> String?)?) {
        calendarResolver = resolver
    }

    /**
     * Beijing time (UTC+8):
     * Mon-Fri (excluding China holidays) 09:00-12:00 and 14:00-18:00 -> PEAK;
     * all other times (nights, weekends, China holidays) -> OFF_PEAK.
     */
    fun getBillingPeriod(timestampMs: Long): BillingPeriod {
        val cal = GregorianCalendar(BEIJING_TZ, Locale.US)
        cal.timeInMillis = timestampMs
        val year = cal.get(Calendar.YEAR)
        val month = cal.get(Calendar.MONTH) + 1
        val dayOfMonth = cal.get(Calendar.DAY_OF_MONTH)
        val dateKey = String.format(Locale.US, "%04d-%02d-%02d", year, month, dayOfMonth)

        val calendarDay = calendarResolver?.invoke(dateKey)
        if (calendarDay == "holiday") {
            return BillingPeriod.OFF_PEAK
        }

        val dayOfWeek = cal.get(Calendar.DAY_OF_WEEK)
        val isWeekend = dayOfWeek == Calendar.SUNDAY || dayOfWeek == Calendar.SATURDAY
        if (isWeekend && calendarDay != "workday") {
            return BillingPeriod.OFF_PEAK
        }

        val hour = cal.get(Calendar.HOUR_OF_DAY)
        val isPeakHour = hour in MORNING_PEAK_HOURS || hour in AFTERNOON_PEAK_HOURS
        return if (isPeakHour) BillingPeriod.PEAK else BillingPeriod.OFF_PEAK
    }

    /** 根据模型标识符识别对应的计费价格档位（含 `pro` 为 [BillingTier.PRO]，否则为 [BillingTier.FLASH]）。 */
    fun resolveBillingTier(model: String?): BillingTier {
        val normalized = model?.trim()?.lowercase(Locale.ROOT).orEmpty()
        return if (normalized.contains("pro")) BillingTier.PRO else BillingTier.FLASH
    }

    /**
     * Whether current settings route through a DeepSeek-priced channel
     * (DeepSeek Account / DeepSeek official API / RankAI Free).
     */
    fun isBillingSupportedSettings(settings: AppSettings): Boolean {
        if (settings.isUsingDeepSeekAccount || settings.isUsingRankAIFree) {
            return true
        }
        if (settings.effectiveProtocol == ApiProtocol.GEMINI) {
            return false
        }
        val baseUrl = settings.effectiveBaseUrl
        return AiStreamClient.isDeepSeekHost(baseUrl) || AiStreamClient.isRankAIHost(baseUrl)
    }

    /** 解析当前设置发送消息时应持久化写入消息记录的 `billingSource` 渠道标识；非受支持计费渠道返回 `null`。 */
    fun resolveBillingSource(settings: AppSettings): String? = when {
        settings.isUsingRankAIFree -> if (settings.rcDailyQuotaMode == "strict_billing") SOURCE_RANKAI_BILLED else SOURCE_RANKAI
        settings.effectiveProtocol != ApiProtocol.GEMINI && AiStreamClient.isRankAIHost(settings.effectiveBaseUrl) -> SOURCE_RANKAI_BILLED
        isBillingSupportedSettings(settings) -> SOURCE_DEEPSEEK
        else -> null
    }

    /** Use the authorized route, including any quota mode learned during key exchange.
     * A continuation aggregates usage. No single rate describes a mixed or unknown prefix. */
    internal fun forAttempt(draft: ChatMessage, settings: AppSettings, continuing: Boolean): ChatMessage {
        val model = settings.effectiveModel()
        val source = resolveBillingSource(settings)
        val mixed = continuing && (draft.billingSource != source || draft.model != model)
        return draft.copy(model = model, billingSource = if (mixed) null else source)
    }

    /** Format CNY amount trimming trailing zeros, up to 8 decimal places (e.g. 0.01247408 / 0.000778 / 0). */
    fun formatCny(amount: Double): String {
        if (!amount.isFinite() || amount <= 0.0) {
            return "0"
        }
        val scaled = BigDecimal.valueOf(amount).setScale(8, RoundingMode.HALF_UP)
        if (scaled.compareTo(BigDecimal.ZERO) == 0) {
            return "0"
        }
        return scaled.stripTrailingZeros().toPlainString()
    }

    /** Format unit price cleanly (e.g. 0.02 / 0.3 / 1 / 4.5 / 27). */
    fun formatUnitPrice(price: Double): String {
        if (!price.isFinite()) return "0"
        val bd = BigDecimal.valueOf(price)
        if (bd.compareTo(BigDecimal.ZERO) == 0) return "0"
        return bd.stripTrailingZeros().toPlainString()
    }

    /** 将整数 Token 计数按千分位逗号格式化（负值安全归零）。 */
    fun formatTokenCount(tokens: Int): String =
        NumberFormat.getIntegerInstance(Locale.US).format(tokens.coerceAtLeast(0))

    /** 根据单条消息的 [MessageTokenUsage]、模型名、消息创建时间戳及是否免费额度通道计算完整人民币费用估算结果。 */
    fun calculateReplyBilling(
        usage: MessageTokenUsage,
        model: String?,
        timestampMs: Long,
        isFree: Boolean,
    ): ReplyBillingEstimate {
        val tier = resolveBillingTier(model)
        val period = getBillingPeriod(timestampMs)
        val rates = if (period == BillingPeriod.PEAK) PEAK_RATES.getValue(tier) else OFF_PEAK_RATES.getValue(tier)

        // In android-native, `usage.inputTokens` stores TOTAL input tokens (cacheHit + cacheMiss),
        // while `usage.cachedInputTokens` stores cache hit tokens (`cache_read_input_tokens` / `cached_tokens`).
        val cacheHitTokens = (usage.cachedInputTokens ?: 0).coerceAtLeast(0)
        val totalInputTokens = maxOf(usage.inputTokens ?: 0, cacheHitTokens).coerceAtLeast(0)
        val cacheMissTokens = (totalInputTokens - cacheHitTokens).coerceAtLeast(0)
        val outputTokens = (usage.outputTokens ?: 0).coerceAtLeast(0)

        val cacheHitCost = (cacheHitTokens / 1_000_000.0) * rates.cacheHit
        val cacheMissCost = (cacheMissTokens / 1_000_000.0) * rates.cacheMiss
        val outputCost = (outputTokens / 1_000_000.0) * rates.output
        val totalCost = cacheHitCost + cacheMissCost + outputCost

        // 续写 / 二段式导演的 `inputTokens` 是多次请求累计计费输入，不能代表上下文窗口占用；
        // 优先使用最后一次请求的实际输入量 `contextInputTokens`（缺省回退累计输入，兼容旧消息与单段请求）。
        val contextInputTokens = usage.contextInputTokens?.takeIf { it >= 0 } ?: totalInputTokens
        val totalContextTokens = contextInputTokens + outputTokens
        val contextPercent = ((totalContextTokens.toDouble() / CONTEXT_WINDOW_TOKENS.toDouble()) * 100.0)
            .roundToInt()
            .coerceIn(0, 100)

        return ReplyBillingEstimate(
            tier = tier,
            period = period,
            isFree = isFree,
            rates = rates,
            cacheHitTokens = cacheHitTokens,
            cacheMissTokens = cacheMissTokens,
            outputTokens = outputTokens,
            cacheHitCost = cacheHitCost,
            cacheMissCost = cacheMissCost,
            outputCost = outputCost,
            totalCost = totalCost,
            totalContextTokens = totalContextTokens,
            contextPercent = contextPercent,
        )
    }

    /** 若消息包含用量统计且持久化记录了受支持的 DeepSeek / RankAI `billingSource`，计算并返回其费用估算快照；未记录 `billingSource` 的历史或第三方消息绝不按当前渠道回溯计费。 */
    fun estimateForMessage(message: ChatMessage, settings: AppSettings): ReplyBillingEstimate? {
        val usage = message.usage ?: return null
        val supported = message.billingSource == SOURCE_RANKAI ||
            message.billingSource == SOURCE_RANKAI_BILLED ||
            message.billingSource == SOURCE_DEEPSEEK
        if (!supported) return null
        val isFree = message.billingSource == SOURCE_RANKAI
        val resolvedModel = message.model ?: settings.effectiveModel(message.thinkingEnabled)
        return calculateReplyBilling(
            usage = usage,
            model = resolvedModel,
            timestampMs = message.createdAt,
            isFree = isFree,
        )
    }
}
