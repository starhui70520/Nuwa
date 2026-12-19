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

/**
 * 模块职责：RankAI 官方计费网关（`api.rankai.rankchord.com`）钱包余额、额度流水、调用明细、套餐订阅、兑换码核销、模型阶梯定价及 PDF 用量账单导出客户端。
 * 调用链与依赖：被 `ChatViewModel` 与“余额与套餐”设置页面调用，通过外部注入的 `keyProvider(forceRefresh)` 按需获取或刷新个人托管 RankAI API Key。
 * 核心约束：
 * 1. 所有接口禁用 HTTP 自动重定向与底层连接自动重试（`retryOnConnectionFailure(false)`），避免对核销兑换码等非幂等写请求造成意外重放。
 * 2. 遇到 HTTP 401 时仅执行至多 1 次 `keyProvider(true)` 强制换取新托管密钥后重试；账单时间区间统一以东八区（`GMT+8`）自然日/自然月起算并转换为 UTC ISO-8601 查询参数。
 */

/** RankAI 账户钱包总额度、冻结额度及现金/赠金/套餐分项可用额度快照。 */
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

/** 单条额度变动账本流水条目。 */
data class RankAICreditJournalItem(
    val id: String,
    val kind: String,
    val deltaCredits: String,
    val balanceAfterCredits: String,
    val reason: String,
    val modelSlug: String,
    val createdAt: String,
)

/** 模型调用统计汇总指标。 */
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

/** 单次模型推理调用计费明细记录。 */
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

/** 调用明细游标分页响应模型。 */
data class RankAIInvocationsPage(
    val summary: RankAIInvocationSummary,
    val items: List<RankAIInvocationItem>,
    val nextCursor: String?,
)

/** 用户当前生效或历史订阅套餐详情。 */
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

/** 长上下文输入阶梯计价档位。 */
data class RankAIContextTier(
    val minInputTokens: Long,
    val inputTokenCredits: String,
    val outputTokenCredits: String,
)

/** 分时段折扣计价规则（如闲时倍率）。 */
data class RankAITimePricingRule(
    val label: String,
    val startTime: String,
    val endTime: String,
    val multiplierBps: Int,
    val dayScope: String,
)

/** 单个逻辑模型的公开费率卡片模型。 */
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

/** PDF 用量对账单导出时间范围枚举。 */
enum class StatementRange(val key: String, val zhLabel: String, val enLabel: String) {
    DAYS_7("7d", "近 7 天", "Last 7 Days"),
    DAYS_30("30d", "近 30 天", "Last 30 Days"),
    MONTH("month", "本月", "This Month"),
}

/** RankAI 账单、订阅与钱包 REST 服务客户端。 */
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

    /** 拉取用户钱包余额与赠金批次明细。 */
    suspend fun fetchWallet(keyProvider: suspend (Boolean) -> String): RankAIWallet {
        val raw = requestText("GET", "/v1/user/wallet", null, keyProvider)
        val o = JSONObject(raw)
        val lotsArr = o.optJSONArray("gift_lots") ?: JSONArray()
        val lots = List(lotsArr.length()) { i ->
            lotsArr.optJSONObject(i)?.let { lo ->
                GrantedCreditLot(
                    id = lo.optNullable("id").orEmpty(),
                    remainingBalance = lo.optStrAny("remaining_credits", "remaining_balance"),
                    expiresAt = lo.optNullable("expires_at"),
                    channelScope = lo.optNullable("channel_scope").orEmpty(),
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
            billingMode = o.optNullable("billing_mode")?.takeIf { it.isNotBlank() } ?: "unlimited",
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
                    id = o.optNullable("id") ?: "$i",
                    kind = o.optNullable("kind").orEmpty(),
                    deltaCredits = o.optStrAny("delta_credits"),
                    balanceAfterCredits = o.optStrAny("balance_after_credits"),
                    reason = (facts?.optNullable("reason")?.takeIf { it.isNotBlank() }
                        ?: facts?.optNullable("operation")?.takeIf { it.isNotBlank() }).orEmpty(),
                    modelSlug = (facts?.optNullable("model_slug")?.takeIf { it.isNotBlank() }
                        ?: facts?.optNullable("logical_model")?.takeIf { it.isNotBlank() }).orEmpty(),
                    createdAt = o.optNullable("created_at").orEmpty(),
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
                    id = io.optNullable("id") ?: "$i",
                    logicalModel = io.optNullable("logical_model").orEmpty(),
                    modelDisplayName = io.optNullable("model_display_name")?.takeIf { it.isNotBlank() }
                        ?: io.optNullable("logical_model").orEmpty(),
                    status = io.optNullable("status").orEmpty(),
                    inputTokens = u?.optLong("input_tokens", 0L) ?: 0L,
                    outputTokens = u?.optLong("output_tokens", 0L) ?: 0L,
                    cachedInputTokens = u?.optLong("cached_input_tokens", 0L) ?: 0L,
                    settledCredits = io.optStrAny("settled_credits"),
                    errorCode = io.optNullable("error_code"),
                    startedAt = io.optNullable("started_at").orEmpty(),
                    durationMs = io.optLong("duration_ms", 0L),
                )
            }
        }.filterNotNull()
        val nextCursor = o.optNullable("next_cursor")?.takeIf { it.isNotBlank() }
        return RankAIInvocationsPage(summary, items, nextCursor)
    }

    suspend fun fetchSubscriptions(keyProvider: suspend (Boolean) -> String): List<RankAISubscription> {
        val raw = requestText("GET", "/v1/user/subscriptions", null, keyProvider)
        val arr = extractArray(raw)
        return List(arr.length()) { i ->
            arr.optJSONObject(i)?.let { o ->
                RankAISubscription(
                    id = o.optNullable("id") ?: "$i",
                    name = o.optNullable("name") ?: "订阅套餐",
                    planKind = o.optNullable("plan_kind").orEmpty(),
                    quotaDisplayMode = o.optNullable("quota_display_mode") ?: "explicit",
                    discountBps = o.optInt("discount_bps", 0),
                    status = o.optNullable("status") ?: "active",
                    monthlyCredits = o.optStrAny("monthly_credits"),
                    remainingCredits = o.optStrAny("remaining_credits"),
                    startsAt = o.optNullable("starts_at"),
                    endsAt = o.optNullable("ends_at"),
                    currentCycleEndsAt = o.optNullable("current_cycle_ends_at"),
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
                            label = ro.optNullable("label").orEmpty(),
                            startTime = ro.optNullable("start_time").orEmpty(),
                            endTime = ro.optNullable("end_time").orEmpty(),
                            multiplierBps = ro.optInt("multiplier_bps", 10000),
                            dayScope = ro.optNullable("day_scope").orEmpty(),
                        )
                    }
                }.filterNotNull()
                RankAIModelPrice(
                    slug = o.optNullable("slug").orEmpty(),
                    publicName = o.optNullable("public_name")?.takeIf { it.isNotBlank() } ?: o.optNullable("slug").orEmpty(),
                    kind = o.optNullable("kind").orEmpty(),
                    packageName = o.optNullable("package_name").orEmpty(),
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

    /** 按指定时间跨度 [range] 下载官方 PDF 用量对账单，返回 `(建议文件名, PDF字节数组)`。 */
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
