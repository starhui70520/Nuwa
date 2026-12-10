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

class ReplyBillingTest {

    @After
    fun tearDown() {
        ReplyBilling.setChinaCalendarResolver(null)
    }

    private fun bjTimeMs(year: Int, month1Based: Int, day: Int, hour: Int, minute: Int = 0): Long {
        val cal = GregorianCalendar(TimeZone.getTimeZone("GMT+08:00"), Locale.US)
        cal.clear()
        cal.set(year, month1Based - 1, day, hour, minute, 0)
        return cal.timeInMillis
    }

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
            apiKey = "sk-test",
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

        // Legacy/historical message without billingSource uses current settings support, never marks Free
        val msgLegacy = ChatMessage(
            role = "assistant",
            usage = usage,
            createdAt = bjTimeMs(2026, 4, 8, 10, 0),
        )
        val est2 = ReplyBilling.estimateForMessage(msgLegacy, rankaiSettings)
        assertNotNull(est2)
        assertFalse(est2!!.isFree)

        // Third-party provider without billingSource hides button
        assertNull(ReplyBilling.estimateForMessage(msgLegacy, thirdPartySettings))
    }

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
