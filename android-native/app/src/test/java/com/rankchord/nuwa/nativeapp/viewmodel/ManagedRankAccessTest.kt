package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.ManagedKeyExchangeResult
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

/**
 * RankChord 托管个人 API Key 单飞置换协调器（`ManagedRankAccess`）单元测试。
 *
 * - 模块职责：验证 `ManagedRankAccess.resolve` 与 `chatSettings` 在按需置换托管 RankAI 密钥时的失败门禁、
 *   跨登录代次防串写、12 路并发请求单飞合并（Single-Flight）、账单来源标识（`SOURCE_RANKAI_BILLED`）追踪以及磁盘落盘失败回滚。
 * - 调用链与依赖：被 `ChatViewModel` 在 `AuthMode.RANKAI_FREE` 登录态下发送聊天、视觉识别或提取记忆前调用，联动 `AccountOperations` 与 `RankChordAccountService`。
 * - 核心约束：
 *   1. 服务端密钥置换返回 `null` 时必须失败且保持 `effectiveSecret` 为空；`force = true` 强制刷新失败同样报错，不静默放行失效旧 Key。
 *   2. 置换网络请求飞行途中若发生退登重登（即使是相同用户 ID），迟到的响应必须以 `CancellationException` 丢弃，绝不污染新会话设置。
 *   3. 多个并发协程同时调用 `resolve` 时只发起 1 次远端置换请求；若底层 `SettingsPrefs` 磁盘写入失败，绝不向内存或调用方暴露未持久化的新密钥。
 */
class ManagedRankAccessTest {
    private var state = AppSettings(
        authMode = AuthMode.RANKAI_FREE,
        rcAccessToken = "test",
        rcUser = RankChordAccountUser("a"),
    )
    private var writable = true
    private val accounts = AccountOperations({ state }) { _, next, _ ->
        if (writable) state = next
        writable
    }
    private val issued = ManagedKeyExchangeResult("user-a", "id", "strict_billing")

    /**
     * 验证密钥置换失败时不授权任何个人操作，强制刷新（`force = true`）失败时严格报错，而无强制刷新且已有缓存 Key 时正常复用。
     */
    @Test fun accountFailureNeverAuthorizesAPersonalOperation() = runBlocking {
        val access = ManagedRankAccess { _, _ -> null }
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest()) }.isFailure)
        assertTrue(state.effectiveSecret.isEmpty())
        state = state.copy(rcRankaiApiKey = "old")
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest(), force = true) }.isFailure)
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest()) }.isSuccess)
    }

    /**
     * 验证置换请求挂起期间发生退登并重新登录（无论同用户 `"a"` 或新用户 `"b"`），旧响应返回时必被取消拦截且不写入托管 Key。
     */
    @Test fun lateResponseAfterNewLoginDoesNotPublishEvenForSameUser() = runBlocking {
        for (id in listOf("a", "b")) {
            val started = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            val access = ManagedRankAccess { _, _ -> started.complete(Unit); gate.await(); issued }
            val pending = async { runCatching { access.resolve(accounts.beginRankRequest()) }.exceptionOrNull() }
            started.await()
            accounts.signOutRankChord()
            accounts.update(setOf(AuthMode.RANKAI_FREE)) {
                it.copy(rcAccessToken = "new", authMode = AuthMode.RANKAI_FREE, rcUser = RankChordAccountUser(id))
            }
            gate.complete(Unit)
            assertTrue(pending.await() is CancellationException)
            assertFalse(state.hasPersonalRankAIKey)
        }
    }

    /**
     * 验证 12 个并发协程共享同一次密钥置换调用，且托管模式与指向官方 RankAI 端点的自定义 `API_KEY` 模式均准确解析为 `SOURCE_RANKAI_BILLED`（后者直接透传无需置换）。
     */
    @Test fun simultaneousReadsUseOneExchangeAndBillingTracksTheSelectedChannel() = runBlocking {
        var calls = 0
        val access = ManagedRankAccess { _, _ -> calls++; yield(); issued }
        List(12) { async { access.resolve(accounts.beginRankRequest()) } }.awaitAll()
        assertEquals(1, calls)
        assertTrue(state.hasPersonalRankAIKey)
        assertEquals(ReplyBilling.SOURCE_RANKAI_BILLED, ReplyBilling.resolveBillingSource(state))
        state = state.copy(authMode = AuthMode.API_KEY, apiKey = "own", apiBaseUrl = "https://api.rankai.rankchord.com/v1")
        assertEquals(ReplyBilling.SOURCE_RANKAI_BILLED, ReplyBilling.resolveBillingSource(state))
        assertSame(state, access.chatSettings(state, accounts.beginRankRequest()))
        assertEquals(1, calls)
    }

    /**
     * 验证本地偏好设置落盘失败（`writable = false`）时 `resolve` 抛出异常且内存 `state` 不泄露未提交的托管密钥。
     */
    @Test fun diskFailureDoesNotAdvanceAccessOrDiscloseAnUncommittedKey() = runBlocking {
        writable = false
        val access = ManagedRankAccess { _, _ -> issued }
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest()) }.isFailure)
        assertTrue(state.effectiveSecret.isEmpty())
        assertFalse(state.hasPersonalRankAIKey)
    }
}
