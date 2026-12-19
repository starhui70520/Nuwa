package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.RankChordAuthResult
import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 账号并发操作代次隔离与持久化事务守卫（`AccountOperations`）单元测试。
 *
 * - 模块职责：验证 `AccountOperations` 在 RankChord 令牌刷新、个人资料编辑、密钥置换、退出登录、余额轮询节流以及 API 连通性验证并发交错时的请求代次栅栏与磁盘写入一致性。
 * - 调用链与依赖：作为 `ChatViewModel` 管理 `AppSettings` 认证与渠道状态的核心协调器，为 `ManagedRankAccess`、`RankAIBalanceService` 与 `ApiVerification` 提供作用域令牌。
 * - 核心约束：
 *   1. 重新登录（即便是同一用户 ID）立即推进认证代次，使所有先前在途的刷新、资料更新、密钥写回或失效通知全部作废（抛出 `CancellationException` 或返回 `false`）。
 *   2. 后台令牌刷新不得用旧昵称覆盖用户刚在前端保存的新资料，且若刷新响应的 `user.id` 与当前活跃账号不符必须立即拒绝取消。
 *   3. 底层 `SettingsPrefs` 磁盘持久化失败（`writable = false`）时，内存状态与活跃代次保持原状不提前发布；余额查询实行单调节流且仅最新请求可写回，API 验证新请求与退登自动作废旧验证回调。
 */
class AccountOperationsTest {
    private val first = RankChordAccountUser(id = "user-a", nickname = "First")
    private val other = RankChordAccountUser(id = "user-b")
    private var state = AppSettings(
        authMode = AuthMode.RANKAI_FREE, rcUser = first, rcAccessToken = "access",
        rcSessionId = "original", rcRefreshToken = "refresh", rcRankaiApiKey = "managed",
    )
    private var writable = true
    private val operations = AccountOperations({ state }) { prev, next, _ ->
        assertEquals(state, prev)
        if (writable) state = next
        writable
    }

    /** 构造指定所属用户的模拟 `RankChordAuthResult` 令牌轮换结果。 */
    private fun auth(user: RankChordAccountUser = first) =
        RankChordAuthResult("rotated", "second", 123L, "", false, user)

    /**
     * 验证发生跨会话重新登录（含同账号重登与切换新账号）后，此前挂起的请求无法读取设置、提交刷新令牌、写回托管 Key 或将新登录态标为失效。
     */
    @Test
    fun lateRefreshProfileExchangeAndInvalidationCannotCrossSignIn() {
        for (user in listOf(first, other)) {
            val pending = operations.beginRankRequest()
            assertTrue(operations.update(setOf(AuthMode.RANKAI_FREE)) {
                it.copy(rcUser = user, rcAccessToken = "new-login")
            })
            val next = state
            assertThrows(CancellationException::class.java) { pending.settings() }
            assertThrows(CancellationException::class.java) { pending.refreshed(auth()) }
            assertFalse(pending.applyProfile(first))
            assertFalse(pending.updateIfActive { it.copy(rcRankaiApiKey = "late") })
            pending.invalid()
            assertEquals(next, state)
        }
    }

    /**
     * 验证令牌刷新保留用户刚手动编辑的昵称与原 `rcSessionId`，拒绝跨用户串号响应，且不让迟到的后台旧资料回写覆盖最新昵称。
     */
    @Test
    fun refreshPreservesAnEditedProfileAndRejectsWrongOwner() {
        val request = operations.beginRankRequest()
        val edited = first.copy(nickname = "New")
        assertTrue(request.applyProfile(edited))
        assertThrows(CancellationException::class.java) { request.refreshed(auth(other)) }
        assertFalse(request.applyProfile(other))
        request.refreshed(auth())
        assertFalse(request.applyProfile(first, background = true))
        assertEquals(edited, state.rcUser)
        assertEquals("rotated", state.rcAccessToken)
        assertEquals("second", state.rcRefreshToken)
        assertEquals("original", state.rcSessionId)
        assertEquals(123L, state.rcAccessExpiresAtSec)
    }

    /**
     * 验证持久化回调失败时退登与令牌轮换均不篡改当前内存活跃状态；恢复可写后退登立即清空所有令牌与托管密钥并使旧请求失效。
     */
    @Test
    fun failedWriteDoesNotPublishOrInvalidateTheActiveAccount() {
        val request = operations.beginRankRequest()
        val old = state
        writable = false
        assertFalse(operations.signOutRankChord())
        assertThrows(CancellationException::class.java) { request.refreshed(auth()) }
        assertEquals(old, request.settings())
        writable = true
        assertTrue(operations.signOutRankChord())
        assertNull(state.rcUser)
        assertEquals("", state.rcRankaiApiKey)
        assertEquals("", state.rcRefreshToken)
        assertThrows(CancellationException::class.java) { request.settings() }
    }

    /**
     * 验证余额查询非强制调用受时间窗口节流，强制刷新使前序慢请求失去写回权，且渠道端点变更后自动重置节流窗口并阻止旧响应落盘。
     */
    @Test
    fun latestBalanceWinsAndAccountChangeResetsThrottle() {
        val old = operations.beginBalance(10L, false)!!
        assertNull(operations.beginBalance(11L, false))
        val latest = operations.beginBalance(12L, true)!!
        assertFalse(old.updateIfLatest { it.copy(rcDailyQuotaMode = "old") })
        assertTrue(latest.updateIfLatest { it.copy(rcDailyQuotaMode = "new") })
        assertEquals("new", state.rcDailyQuotaMode)
        operations.update { it.copy(apiBaseUrl = "https://different.invalid") }
        assertFalse(latest.updateIfLatest { it })
        assertTrue(operations.beginBalance(13L, false) != null)
    }

    /**
     * 验证发起新一轮 API 配置验证或执行账号退出登录时，先前尚未完成的验证请求在调用 `apply` 时立即抛出 `CancellationException`。
     */
    @Test
    fun newVerificationAndSignOutInvalidateInFlightConfiguration() {
        val old = operations.beginApiVerification()
        val current = operations.beginApiVerification()
        assertThrows(CancellationException::class.java) { old.apply { it } }
        assertTrue(current.apply { it.copy(apiKey = "new") })
        assertEquals("new", state.apiKey)
        val abandoned = operations.beginApiVerification()
        operations.signOutRankChord()
        assertThrows(CancellationException::class.java) { abandoned.apply { it.copy(apiKey = "late") } }
        assertEquals("new", state.apiKey)
    }
}
