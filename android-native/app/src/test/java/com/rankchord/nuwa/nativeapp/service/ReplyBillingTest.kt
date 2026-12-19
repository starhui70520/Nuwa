package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Calendar
import java.util.GregorianCalendar
import java.util.Locale
import java.util.TimeZone

/**
 * 回复成本精算、北京时间峰谷时段判定与渠道账单可见性测试套件（`ReplyBillingTest`）。
 *
 * - 模块职责：验证 `ReplyBilling` 按北京时间（`GMT+08:00`）工作日峰谷时段及中国法定节假日调休覆盖计算 `BillingPeriod`、
 *   Flash/Pro 模型档位缓存命中与未命中费用拆分、历史消息与跨渠道切换下的免费标识及展示策略，以及人民币金额格式化边界。
 * - 调用链与依赖：被 `ReplyBillingSheet` 与消息底部账单胶囊调用，消费 `ChatMessage.usage`、`billingSource` 与当前 `AppSettings`。
 * - 核心约束：
 *   1. 北京时间工作日 `09:00-11:59` 与 `14:00-17:59` 为高峰（`PEAK`），午休 `12:00-13:59`、晚间及周末全天为错峰（`OFF_PEAK`），法定节假日/调休表拥有最高覆盖权。
 *   2. 显式标记 `SOURCE_RANKAI` 的消息即使后续用户切换到第三方 API 渠道仍继续展示并保留 `Free` 徽章；缺少 `billingSource` 的旧消息绝不虚标为 `Free`，且在非支持第三方渠道下自动隐藏账单入口。
 *   3. `formatCny` 对 `0`、负数、`NaN` 统一输出 `"0"`，对高精度小数剥离尾随零且不产生科学计数法。
 */
class ReplyBillingTest {

    /** 每次测试结束后重置自定义中国节假日日历解析器，防止跨用例状态污染。 */
    @After
    fun tearDown() {
        ReplyBilling.setChinaCalendarResolver(null)
    }

    /** 构造固定 `GMT+08:00` 北京时间指定年月日时分对应的 Epoch 毫秒时间戳。 */
    private fun bjTimeMs(year: Int, month1Based: Int, day: Int, hour: Int, minute: Int = 0): Long {
        val cal = GregorianCalendar(TimeZone.getTimeZone("GMT+08:00"), Locale.US)
        cal.clear()
        cal.set(year, month1Based - 1, day, hour, minute, 0)
        return cal.timeInMillis
    }

    /**
     * 验证工作日早晚高峰与午休错峰分钟级边界、周六全天错峰，以及节假日（`holiday`）与周末调休上班（`workday`）日历覆盖规则。
     */
    @Test
    fun peakAndOffPeakBeijingTimeRules() {
        // 2026-04-08 is Wednesday
        assertEquals(BillingPeriod.OFF_PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 8, 59)))
        assertEquals(BillingPeriod.PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 9, 0)))
        assertEquals(BillingPeriod.PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 11, 59)))
        assertEquals(BillingPeriod.OFF_PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 12, 0)))
        assertEquals(BillingPeriod.OFF_PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 13, 59)))
        assertEquals(BillingPeriod.PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 14, 0)))
        assertEquals(BillingPeriod.PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 17, 59)))
        assertEquals(BillingPeriod.OFF_PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 18, 0)))

        // 2026-04-11 is Saturday (weekend -> off-peak all day)
        assertEquals(BillingPeriod.OFF_PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 11, 10, 0)))
        assertEquals(BillingPeriod.OFF_PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 11, 15, 0)))

        // China calendar holiday & adjusted workday overrides
        ReplyBilling.setChinaCalendarResolver { dateKey ->
            when (dateKey) {
                "2026-04-08" -> "holiday"
                "2026-04-11" -> "workday"
                else -> null
            }
        }
        assertEquals(BillingPeriod.OFF_PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 8, 10, 0)))
        assertEquals(BillingPeriod.PEAK, ReplyBilling.getBillingPeriod(bjTimeMs(2026, 4, 11, 10, 0)))
    }

    /**
     * 验证 `deepseek-v4.1-flash` 在高峰期的缓存命中、缓存未命中与输出单价拆分、人民币总价以及 1M 上下文占用百分比与 Web 端基准完全一致。
     */
    @Test
    fun flashPeakCostAndTokenSplitMatchChatDemo() {
        // Total input 10,000 = 8,000 cached + 2,000 cache miss; output = 500
        val usage = MessageTokenUsage(inputTokens = 10_000, outputTokens = 500, cachedInputTokens = 8_000)
        val est = ReplyBilling.calculateReplyBilling(
            usage = usage,
            model = "deepseek-v4.1-flash",
            timestampMs = bjTimeMs(2026, 4, 8, 10, 0), // Peak
            isFree = true,
        )
        assertEquals(BillingTier.FLASH, est.tier)
        assertEquals(BillingPeriod.PEAK, est.period)
        assertTrue(est.isFree)
        assertEquals(8_000, est.cacheHitTokens)
        assertEquals(2_000, est.cacheMissTokens)
        assertEquals(500, est.outputTokens)
        // cacheHit: 8000 / 1M * 0.04 = 0.00032
        // cacheMiss: 2000 / 1M * 2 = 0.004
        // output: 500 / 1M * 8 = 0.004
        // total = 0.00832
        assertEquals("0.00032", ReplyBilling.formatCny(est.cacheHitCost))
        assertEquals("0.004", ReplyBilling.formatCny(est.cacheMissCost))
        assertEquals("0.004", ReplyBilling.formatCny(est.outputCost))
        assertEquals("0.00832", ReplyBilling.formatCny(est.totalCost))
        assertEquals(10_500, est.totalContextTokens)
        assertEquals(1, est.contextPercent)
    }

    /**
     * 验证续写/多阶段请求的上下文窗口占比改用最后一次请求的 `contextInputTokens`（FL-15），而费用仍按累计计费输入统计，绝不虚报 Nx。
     */
    @Test
    fun multiStageContextPercentUsesLastRequestInputWhileCostKeepsCumulativeTokens() {
        // 两段续写：首段 990k 输入 + 第二段 210k 输入 = 累计 1.2M 计费输入；最后一段实际上下文仅 210k。
        val usage = MessageTokenUsage(
            inputTokens = 1_200_000,
            outputTokens = 9_000,
            cachedInputTokens = 900_000,
            contextInputTokens = 210_000,
        )
        val est = ReplyBilling.calculateReplyBilling(
            usage = usage,
            model = "deepseek-v4.1-flash",
            timestampMs = bjTimeMs(2026, 4, 8, 10, 0), // Peak
            isFree = false,
        )
        // 计费拆分仍基于累计 inputTokens：900k 命中 + 300k 未命中 + 9k 输出
        assertEquals(900_000, est.cacheHitTokens)
        assertEquals(300_000, est.cacheMissTokens)
        assertEquals(9_000, est.outputTokens)
        // cacheHit 900k*0.04/1M=0.036; cacheMiss 300k*2/1M=0.6; output 9k*8/1M=0.072; total=0.708
        assertEquals("0.708", ReplyBilling.formatCny(est.totalCost))
        // 上下文占比仅按最后一段输入 + 输出：210k + 9k = 219k -> 21.9% -> 22%（旧实现会按 1.209M 直接钳到 100%）
        assertEquals(219_000, est.totalContextTokens)
        assertEquals(22, est.contextPercent)
    }

    /**
     * 验证 `deepseek-v4-pro` 在夜间错峰折扣时段的费率单价、分项成本与上下文百分比计算准确性。
     */
    @Test
    fun proOffPeakCostMatchesChatDemo() {
        val usage = MessageTokenUsage(inputTokens = 50_000, outputTokens = 2_000, cachedInputTokens = 40_000)
        val est = ReplyBilling.calculateReplyBilling(
            usage = usage,
            model = "deepseek-v4-pro",
            timestampMs = bjTimeMs(2026, 4, 8, 22, 0), // Off-peak
            isFree = false,
        )
        assertEquals(BillingTier.PRO, est.tier)
        assertEquals(BillingPeriod.OFF_PEAK, est.period)
        assertFalse(est.isFree)
        assertEquals("0.15", ReplyBilling.formatUnitPrice(est.rates.cacheHit))
        assertEquals("4.5", ReplyBilling.formatUnitPrice(est.rates.cacheMiss))
        assertEquals("13.5", ReplyBilling.formatUnitPrice(est.rates.output))
        // cacheHit: 40000 / 1M * 0.15 = 0.006
        // cacheMiss: 10000 / 1M * 4.5 = 0.045
        // output: 2000 / 1M * 13.5 = 0.027
        // total = 0.078
        assertEquals("0.078", ReplyBilling.formatCny(est.totalCost))
        assertEquals(5, est.contextPercent)
    }

    /**
     * 验证 `estimateForMessage` 严格依据消息生成时持久化的 `billingSource` 决定计费展示与免费徽章，
     * 绝不因后续切换至 RankAI/DeepSeek 渠道而把无 `billingSource` 的第三方历史消息回溯误标为受支持账单。
     */
    @Test
    fun estimateForMessageRespectsChannelAndFreeFlag() {
        val usage = MessageTokenUsage(inputTokens = 1_000, outputTokens = 200, cachedInputTokens = 0)
        val rankaiSettings = AppSettings(
            authMode = AuthMode.RANKAI_FREE,
            rcAccessToken = "tok",
            rcUser = RankChordAccountUser(id = "u1"),
        )
        val thirdPartySettings = AppSettings(
            authMode = AuthMode.API_KEY,
            apiProtocol = ApiProtocol.OPENAI,
            apiBaseUrl = "https://api.openai.com/v1",
            apiKey = "test-openai-key",
        )
        val msgRankai = ChatMessage(
            role = "assistant",
            usage = usage,
            model = "deepseek-v4.1-flash",
            billingSource = ReplyBilling.SOURCE_RANKAI,
            createdAt = bjTimeMs(2026, 4, 8, 10, 0),
        )
        // Explicit rankai message remains visible with Free badge even after switching provider
        val est1 = ReplyBilling.estimateForMessage(msgRankai, thirdPartySettings)
        assertNotNull(est1)
        assertTrue(est1!!.isFree)

        // Explicit rankai-billed / deepseek message remains visible without Free badge after switching provider
        val msgBilled = ChatMessage(
            role = "assistant",
            usage = usage,
            model = "deepseek-chat",
            billingSource = ReplyBilling.SOURCE_RANKAI_BILLED,
            createdAt = bjTimeMs(2026, 4, 8, 10, 0),
        )
        val estBilled = ReplyBilling.estimateForMessage(msgBilled, thirdPartySettings)
        assertNotNull(estBilled)
        assertFalse(estBilled!!.isFree)

        // Historical/third-party message without billingSource MUST NOT retroactively fall back to current settings
        val msgUnstamped = ChatMessage(
            role = "assistant",
            usage = usage,
            createdAt = bjTimeMs(2026, 4, 8, 10, 0),
        )
        assertNull(ReplyBilling.estimateForMessage(msgUnstamped, rankaiSettings))
        assertNull(ReplyBilling.estimateForMessage(msgUnstamped, thirdPartySettings))

        // Effective protocol check: Gemini API Key channel pointing at custom proxy is not DeepSeek-billed,
        // whereas DeepSeek Account mode overrides raw apiProtocol=GEMINI via effectiveProtocol=OPENAI.
        val geminiApiKeyOnRankHost = AppSettings(
            authMode = AuthMode.API_KEY,
            apiProtocol = ApiProtocol.GEMINI,
            apiBaseUrl = "https://api.rankai.top/v1beta",
            apiKey = "test-gemini-key",
        )
        assertNull(ReplyBilling.resolveBillingSource(geminiApiKeyOnRankHost))
        val deepSeekAccountWithStaleGeminiProto = AppSettings(
            authMode = AuthMode.DEEPSEEK_ACCOUNT,
            apiProtocol = ApiProtocol.GEMINI,
            dshToken = "dsh-tok",
        )
        assertEquals(ReplyBilling.SOURCE_DEEPSEEK, ReplyBilling.resolveBillingSource(deepSeekAccountWithStaleGeminiProto))
    }

    /**
     * 验证 `formatCny` 与 `formatUnitPrice` 在零值、负值、`NaN`、8 位微额小数与整数金额下的无尾零格式化表现。
     */
    @Test
    fun formatCnyAndUnitPriceEdgeCases() {
        assertEquals("0", ReplyBilling.formatCny(0.0))
        assertEquals("0", ReplyBilling.formatCny(-1.0))
        assertEquals("0", ReplyBilling.formatCny(Double.NaN))
        assertEquals("0.01247408", ReplyBilling.formatCny(0.01247408))
        assertEquals("0.000778", ReplyBilling.formatCny(0.00077800))
        assertEquals("1", ReplyBilling.formatCny(1.0))
        assertEquals("0.04", ReplyBilling.formatUnitPrice(0.04))
        assertEquals("2", ReplyBilling.formatUnitPrice(2.0))
        assertEquals("27", ReplyBilling.formatUnitPrice(27.0))
        assertEquals("4.5", ReplyBilling.formatUnitPrice(4.5))
    }
}
