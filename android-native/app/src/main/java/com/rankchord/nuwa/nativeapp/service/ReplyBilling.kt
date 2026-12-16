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

enum class BillingPeriod {
    PEAK,
    OFF_PEAK,
}

enum class BillingTier {
    FLASH,
    PRO,
}

@Immutable
data class TierPriceRates(
    val cacheHit: Double,
    val cacheMiss: Double,
    val output: Double,
)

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
        val isPeakHour = (hour in 9 until 12) || (hour in 14 until 18)
        return if (isPeakHour) BillingPeriod.PEAK else BillingPeriod.OFF_PEAK
    }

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
        if (settings.apiProtocol == ApiProtocol.GEMINI) {
            return false
        }
        val baseUrl = settings.effectiveBaseUrl
        return AiStreamClient.isDeepSeekHost(baseUrl) || AiStreamClient.isRankAIHost(baseUrl)
    }

    fun resolveBillingSource(settings: AppSettings): String? = when {
        settings.isUsingRankAIFree -> if (settings.rcDailyQuotaMode == "strict_billing") SOURCE_RANKAI_BILLED else SOURCE_RANKAI
        settings.apiProtocol != ApiProtocol.GEMINI && AiStreamClient.isRankAIHost(settings.effectiveBaseUrl) -> SOURCE_RANKAI_BILLED
        isBillingSupportedSettings(settings) -> SOURCE_DEEPSEEK
        else -> null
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

    fun formatTokenCount(tokens: Int): String =
        NumberFormat.getIntegerInstance(Locale.US).format(tokens.coerceAtLeast(0))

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

        val totalContextTokens = cacheHitTokens + cacheMissTokens + outputTokens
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

    fun estimateForMessage(message: ChatMessage, settings: AppSettings): ReplyBillingEstimate? {
        val usage = message.usage ?: return null
        val supported = message.billingSource == SOURCE_RANKAI ||
            message.billingSource == SOURCE_RANKAI_BILLED ||
            message.billingSource == SOURCE_DEEPSEEK ||
            isBillingSupportedSettings(settings)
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
