package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.GrantedCreditLot
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.TimeUnit

data class RankAIWallet(
    val balanceCredits: String = "0",
    val reservedCredits: String = "0",
    val availableCredits: String = "0",
    val cashAvailableCredits: String = "0",
    val giftAvailableCredits: String = "0",
    val packageAvailableCredits: String = "0",
    val billingMode: String = "unlimited",
    val unlimited: Boolean = false,
    val planAllowOverage: Boolean = false,
    val giftLots: List<GrantedCreditLot> = emptyList(),
    val todayConsumedCredits: String? = null,
    val monthConsumedCredits: String = "0",
    val lifetimeConsumedCredits: String = "0",
)

data class RankAICreditJournalItem(
    val id: String,
    val kind: String,
    val deltaCredits: String,
    val balanceAfterCredits: String,
    val reason: String,
    val modelSlug: String,
    val createdAt: String,
)

data class RankAIInvocationSummary(
    val invocationCount: Int = 0,
    val succeededCount: Int = 0,
    val failedCount: Int = 0,
    val inputTokens: Long = 0,
    val outputTokens: Long = 0,
    val cachedInputTokens: Long = 0,
    val settledCredits: String = "0",
    val averageDurationMs: Long = 0,
)

data class RankAIInvocationItem(
    val id: String,
    val logicalModel: String,
    val modelDisplayName: String,
    val status: String,
    val inputTokens: Long,
    val outputTokens: Long,
    val cachedInputTokens: Long,
    val settledCredits: String,
    val errorCode: String?,
    val startedAt: String,
    val durationMs: Long,
)

data class RankAIInvocationsPage(
    val summary: RankAIInvocationSummary,
    val items: List<RankAIInvocationItem>,
    val nextCursor: String?,
)

data class RankAISubscription(
    val id: String,
    val name: String,
    val planKind: String,
    val quotaDisplayMode: String,
    val discountBps: Int,
    val status: String,
    val monthlyCredits: String,
    val remainingCredits: String,
    val startsAt: String?,
    val endsAt: String?,
    val currentCycleEndsAt: String?,
)

data class RankAIContextTier(
    val minInputTokens: Long,
    val inputTokenCredits: String,
    val outputTokenCredits: String,
)

data class RankAITimePricingRule(
    val label: String,
    val startTime: String,
    val endTime: String,
    val multiplierBps: Int,
    val dayScope: String,
)

data class RankAIModelPrice(
    val slug: String,
    val publicName: String,
    val kind: String,
    val packageName: String,
    val inputTokenCredits: String,
    val cachedInputTokenCredits: String,
    val outputTokenCredits: String,
    val reasoningTokenCredits: String,
    val requestCredits: String,
    val contextTiers: List<RankAIContextTier>,
    val timePricingRules: List<RankAITimePricingRule>,
)

enum class StatementRange(val key: String, val zhLabel: String, val enLabel: String) {
    DAYS_7("7d", "近 7 天", "Last 7 Days"),
    DAYS_30("30d", "近 30 天", "Last 30 Days"),
    MONTH("month", "本月", "This Month"),
}

class RankAIBalanceService {
    private val client by lazy {
        OkHttpClient.Builder()
            .followRedirects(false)
            .retryOnConnectionFailure(false)
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(25, TimeUnit.SECONDS)
            .writeTimeout(25, TimeUnit.SECONDS)
            .build()
    }

    private val pdfClient by lazy {
        OkHttpClient.Builder()
            .followRedirects(false)
            .retryOnConnectionFailure(false)
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(45, TimeUnit.SECONDS)
            .writeTimeout(25, TimeUnit.SECONDS)
            .build()
    }

    private val jsonType by lazy { "application/json; charset=utf-8".toMediaType() }

    suspend fun fetchWallet(keyProvider: suspend (Boolean) -> String): RankAIWallet {
        val raw = requestText("GET", "/v1/user/wallet", null, keyProvider)
        val o = JSONObject(raw)
        val lotsArr = o.optJSONArray("gift_lots") ?: JSONArray()
        val lots = List(lotsArr.length()) { i ->
            lotsArr.optJSONObject(i)?.let { lo ->
                GrantedCreditLot(
                    id = lo.optString("id", ""),
                    remainingBalance = lo.optStrAny("remaining_credits", "remaining_balance"),
                    expiresAt = if (lo.has("expires_at") && !lo.isNull("expires_at")) lo.optString("expires_at") else null,
                    channelScope = lo.optString("channel_scope", ""),
                )
            }
        }.filterNotNull()
        return RankAIWallet(
            balanceCredits = o.optStrAny("balance_credits"),
            reservedCredits = o.optStrAny("reserved_credits"),
            availableCredits = o.optStrAny("available_credits", "balance_credits"),
            cashAvailableCredits = o.optStrAny("cash_available_credits", "cash_remaining_credits"),
            giftAvailableCredits = o.optStrAny("gift_available_credits", "gift_remaining_credits"),
            packageAvailableCredits = o.optStrAny("package_available_credits"),
            billingMode = o.optString("billing_mode", "unlimited").ifBlank { "unlimited" },
            unlimited = o.optBoolean("unlimited", false),
            planAllowOverage = o.optBoolean("plan_allow_overage", false),
            giftLots = lots,
            todayConsumedCredits = if (o.has("today_consumed_credits") && !o.isNull("today_consumed_credits")) o.opt("today_consumed_credits")?.toString() else null,
            monthConsumedCredits = o.optStrAny("month_consumed_credits"),
            lifetimeConsumedCredits = o.optStrAny("lifetime_consumed_credits"),
        )
    }

    suspend fun fetchJournal(keyProvider: suspend (Boolean) -> String): List<RankAICreditJournalItem> {
        val raw = requestText("GET", "/v1/user/credits/journal", null, keyProvider)
        val arr = extractArray(raw)
        return List(arr.length()) { i ->
            arr.optJSONObject(i)?.let { o ->
                val facts = o.optJSONObject("facts")
                RankAICreditJournalItem(
                    id = o.optString("id", "$i"),
                    kind = o.optString("kind", ""),
                    deltaCredits = o.optStrAny("delta_credits"),
                    balanceAfterCredits = o.optStrAny("balance_after_credits"),
                    reason = facts?.optString("reason", "")?.ifBlank { facts.optString("operation", "") }.orEmpty(),
                    modelSlug = facts?.optString("model_slug", "")?.ifBlank { facts.optString("logical_model", "") }.orEmpty(),
                    createdAt = o.optString("created_at", ""),
                )
            }
        }.filterNotNull()
    }

    suspend fun fetchInvocations(
        cursor: String? = null,
        keyProvider: suspend (Boolean) -> String,
    ): RankAIInvocationsPage {
        val qs = buildString {
            append("?limit=30")
            if (!cursor.isNullOrBlank()) append("&cursor=${URLEncoder.encode(cursor, "UTF-8")}")
        }
        val raw = requestText("GET", "/v1/user/invocations$qs", null, keyProvider)
        val o = JSONObject(raw)
        val s = o.optJSONObject("summary")
        val summary = RankAIInvocationSummary(
            invocationCount = s?.optInt("invocation_count", 0) ?: 0,
            succeededCount = s?.optInt("succeeded_count", 0) ?: 0,
            failedCount = s?.optInt("failed_count", 0) ?: 0,
            inputTokens = s?.optLong("input_tokens", 0L) ?: 0L,
            outputTokens = s?.optLong("output_tokens", 0L) ?: 0L,
            cachedInputTokens = s?.optLong("cached_input_tokens", 0L) ?: 0L,
            settledCredits = s?.optStrAny("settled_credits") ?: "0",
            averageDurationMs = s?.optLong("average_duration_ms", 0L) ?: 0L,
        )
        val arr = o.optJSONArray("items") ?: JSONArray()
        val items = List(arr.length()) { i ->
            arr.optJSONObject(i)?.let { io ->
                val u = io.optJSONObject("usage")
                RankAIInvocationItem(
                    id = io.optString("id", "$i"),
                    logicalModel = io.optString("logical_model", ""),
                    modelDisplayName = io.optString("model_display_name", "").ifBlank { io.optString("logical_model", "") },
                    status = io.optString("status", ""),
                    inputTokens = u?.optLong("input_tokens", 0L) ?: 0L,
                    outputTokens = u?.optLong("output_tokens", 0L) ?: 0L,
                    cachedInputTokens = u?.optLong("cached_input_tokens", 0L) ?: 0L,
                    settledCredits = io.optStrAny("settled_credits"),
                    errorCode = if (io.has("error_code") && !io.isNull("error_code")) io.optString("error_code") else null,
                    startedAt = io.optString("started_at", ""),
                    durationMs = io.optLong("duration_ms", 0L),
                )
            }
        }.filterNotNull()
        val nextCursor = if (o.has("next_cursor") && !o.isNull("next_cursor")) o.optString("next_cursor").takeIf { it.isNotBlank() } else null
        return RankAIInvocationsPage(summary, items, nextCursor)
    }

    suspend fun fetchSubscriptions(keyProvider: suspend (Boolean) -> String): List<RankAISubscription> {
        val raw = requestText("GET", "/v1/user/subscriptions", null, keyProvider)
        val arr = extractArray(raw)
        return List(arr.length()) { i ->
            arr.optJSONObject(i)?.let { o ->
                RankAISubscription(
                    id = o.optString("id", "$i"),
                    name = o.optString("name", "订阅套餐"),
                    planKind = o.optString("plan_kind", ""),
                    quotaDisplayMode = o.optString("quota_display_mode", "explicit"),
                    discountBps = o.optInt("discount_bps", 0),
                    status = o.optString("status", "active"),
                    monthlyCredits = o.optStrAny("monthly_credits"),
                    remainingCredits = o.optStrAny("remaining_credits"),
                    startsAt = if (o.has("starts_at") && !o.isNull("starts_at")) o.optString("starts_at") else null,
                    endsAt = if (o.has("ends_at") && !o.isNull("ends_at")) o.optString("ends_at") else null,
                    currentCycleEndsAt = if (o.has("current_cycle_ends_at") && !o.isNull("current_cycle_ends_at")) o.optString("current_cycle_ends_at") else null,
                )
            }
        }.filterNotNull()
    }

    suspend fun redeemCode(code: String, keyProvider: suspend (Boolean) -> String): String {
        val raw = requestText("POST", "/v1/user/subscriptions/redeem", JSONObject().put("code", code.trim()), keyProvider)
        val o = JSONObject(raw)
        return if (o.optBoolean("replayed", false)) "该激活码已兑换过" else "兑换成功"
    }

    suspend fun setPlanAllowOverage(allow: Boolean, keyProvider: suspend (Boolean) -> String): Boolean {
        val raw = requestText("PATCH", "/v1/user/subscriptions/settings", JSONObject().put("plan_allow_overage", allow), keyProvider)
        return JSONObject(raw).optBoolean("plan_allow_overage", allow)
    }

    suspend fun fetchModelPrices(keyProvider: suspend (Boolean) -> String): List<RankAIModelPrice> {
        val raw = requestText("GET", "/v1/user/model-prices", null, keyProvider)
        val arr = extractArray(raw)
        return List(arr.length()) { i ->
            arr.optJSONObject(i)?.let { o ->
                val tArr = o.optJSONArray("context_tiers") ?: JSONArray()
                val tiers = List(tArr.length()) { ti ->
                    tArr.optJSONObject(ti)?.let { to ->
                        RankAIContextTier(
                            minInputTokens = to.optLong("min_input_tokens", 0L),
                            inputTokenCredits = to.optStrAny("input_token_credits"),
                            outputTokenCredits = to.optStrAny("output_token_credits"),
                        )
                    }
                }.filterNotNull()
                val rArr = o.optJSONArray("time_pricing_rules") ?: JSONArray()
                val rules = List(rArr.length()) { ri ->
                    rArr.optJSONObject(ri)?.let { ro ->
                        RankAITimePricingRule(
                            label = ro.optString("label", ""),
                            startTime = ro.optString("start_time", ""),
                            endTime = ro.optString("end_time", ""),
                            multiplierBps = ro.optInt("multiplier_bps", 10000),
                            dayScope = ro.optString("day_scope", ""),
                        )
                    }
                }.filterNotNull()
                RankAIModelPrice(
                    slug = o.optString("slug", ""),
                    publicName = o.optString("public_name", "").ifBlank { o.optString("slug", "") },
                    kind = o.optString("kind", ""),
                    packageName = o.optString("package_name", ""),
                    inputTokenCredits = o.optStrAny("input_token_credits"),
                    cachedInputTokenCredits = o.optStrAny("cached_input_token_credits"),
                    outputTokenCredits = o.optStrAny("output_token_credits"),
                    reasoningTokenCredits = o.optStrAny("reasoning_token_credits"),
                    requestCredits = o.optStrAny("request_credits"),
                    contextTiers = tiers,
                    timePricingRules = rules,
                )
            }
        }.filterNotNull()
    }

    suspend fun downloadUsageStatementPdf(
        range: StatementRange,
        keyProvider: suspend (Boolean) -> String,
    ): Pair<String, ByteArray> = withContext(Dispatchers.IO) {
        val now = Date()
        val cst = TimeZone.getTimeZone("GMT+8")
        val cal = Calendar.getInstance(cst).apply { time = now }
        when (range) {
            StatementRange.DAYS_7 -> cal.add(Calendar.DAY_OF_YEAR, -7)
            StatementRange.DAYS_30 -> cal.add(Calendar.DAY_OF_YEAR, -30)
            StatementRange.MONTH -> {
                cal.set(Calendar.DAY_OF_MONTH, 1)
                cal.set(Calendar.HOUR_OF_DAY, 0)
                cal.set(Calendar.MINUTE, 0)
                cal.set(Calendar.SECOND, 0)
            }
        }
        val iso = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
        val fromIso = URLEncoder.encode(iso.format(cal.time), "UTF-8")
        val toIso = URLEncoder.encode(iso.format(now), "UTF-8")
        val url = "${NuwaDefaults.RANKAI_ORIGIN}/v1/user/usage-statement.pdf?from=$fromIso&to=$toIso"
        var key = keyProvider(false)
        repeat(2) { attempt ->
            val req = Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $key")
                .header("Accept", "application/pdf")
                .get()
                .build()
            pdfClient.newCall(req).execute().use { res ->
                if (res.code == 401 && attempt == 0) {
                    key = keyProvider(true)
                    return@use
                }
                if (!res.isSuccessful) throw IllegalStateException("导出 PDF 失败（HTTP ${res.code}）")
                val bytes = res.body?.bytes() ?: throw IllegalStateException("PDF 内容为空")
                val day = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(now)
                return@withContext "rankai-usage-${range.key}-$day.pdf" to bytes
            }
        }
        throw IllegalStateException("认证已失效，请重新登录")
    }

    private suspend fun requestText(
        method: String,
        path: String,
        body: JSONObject?,
        keyProvider: suspend (Boolean) -> String,
    ): String = withContext(Dispatchers.IO) {
        var key = keyProvider(false)
        repeat(2) { attempt ->
            val b = Request.Builder()
                .url("${NuwaDefaults.RANKAI_ORIGIN}$path")
                .header("Authorization", "Bearer $key")
                .header("Accept", "application/json")
            if (body != null) {
                b.header("Content-Type", "application/json")
                b.method(method, body.toString().toRequestBody(jsonType))
            } else {
                b.method(method, null)
            }
            client.newCall(b.build()).execute().use { res ->
                val raw = res.body?.string().orEmpty()
                if (res.code == 401 && attempt == 0) {
                    key = keyProvider(true)
                    return@use
                }
                if (!res.isSuccessful) {
                    val msg = runCatching {
                        val o = JSONObject(raw)
                        (o.optJSONObject("error")?.opt("message") as? String)?.takeIf { it.isNotBlank() }
                            ?: o.opt("message") as? String
                    }.getOrNull()?.takeIf { it.isNotBlank() }
                    throw IllegalStateException(msg ?: "请求失败（HTTP ${res.code}）")
                }
                return@withContext raw
            }
        }
        throw IllegalStateException("认证已过期，请刷新重试")
    }

    private fun extractArray(raw: String): JSONArray {
        val trimmed = raw.trim()
        if (trimmed.startsWith("[")) return JSONArray(trimmed)
        return JSONObject(trimmed).optJSONArray("items") ?: JSONArray()
    }

    private fun JSONObject.optStrAny(vararg keys: String): String {
        for (k in keys) {
            if (has(k) && !isNull(k)) {
                val v = opt(k)?.toString()?.trim().orEmpty()
                if (v.isNotEmpty()) return v
            }
        }
        return "0"
    }
}
