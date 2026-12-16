package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.RankChordAuthResult
import kotlinx.coroutines.CancellationException

/**
 * Background token refresh, user actions and delayed balance results all publish through
 * this lock. Network work happens outside it. No response may cross a login or logout.
 */
internal class AccountOperations(
    private val current: () -> AppSettings,
    private val persist: (AppSettings, AppSettings, Set<AuthMode>) -> Boolean,
) {
    private var session = 0L
    private var balanceRequest = 0L
    private var apiVerification = 0L
    private var lastBalanceAt: Long? = null

    @Synchronized
    fun update(
        replace: Set<AuthMode> = emptySet(),
        transform: (AppSettings) -> AppSettings,
    ): Boolean {
        val old = current()
        val next = transform(old)
        if (!persist(old, next, replace)) return false
        val changedLogin = AuthMode.RANKAI_FREE in replace || old.rcUser?.id != next.rcUser?.id
        if (changedLogin) session++
        val routeChanged = changedLogin || replace.isNotEmpty() ||
            old.authMode != next.authMode || old.apiProtocol != next.apiProtocol ||
            old.apiBaseUrl != next.apiBaseUrl || old.apiKey != next.apiKey || old.dshToken != next.dshToken
        if (routeChanged || old.apiModel != next.apiModel) apiVerification++
        if (routeChanged || old.rcRankaiApiKey != next.rcRankaiApiKey) {
            balanceRequest++
            lastBalanceAt = null
        }
        return true
    }

    @Synchronized
    fun signOutRankChord(): Boolean = update(setOf(AuthMode.RANKAI_FREE)) { s ->
        s.copy(
            authMode = if (s.authMode != AuthMode.RANKAI_FREE) s.authMode
                else if (s.dshToken.isNotBlank()) AuthMode.DEEPSEEK_ACCOUNT else AuthMode.API_KEY,
            rcAccessToken = "",
            rcRefreshToken = "",
            rcAccessExpiresAtSec = 0L,
            rcSessionId = "",
            rcUser = null,
            rcRankaiApiKey = "",
            rcRankaiKeyId = "",
            rcDailyQuotaMode = "unlimited",
            cachedBalance = if (s.authMode == AuthMode.RANKAI_FREE) null else s.cachedBalance,
        )
    }

    @Synchronized
    fun beginRankRequest() = RankRequest(session, current().rcUser)

    inner class RankRequest internal constructor(
        private val version: Long,
        private val user: RankChordAccountUser?,
    ) {
        private fun active() = version == session && user?.id == current().rcUser?.id

        fun settings(): AppSettings = synchronized(this@AccountOperations) {
            if (!active()) throw CancellationException("账号已切换")
            current()
        }

        fun refreshed(auth: RankChordAuthResult) = synchronized(this@AccountOperations) {
            if (!active() || auth.user.id != user?.id) throw CancellationException("账号已切换")
            val saved = update {
                it.copy(
                    rcAccessToken = auth.accessToken,
                    rcRefreshToken = auth.refreshToken,
                    rcAccessExpiresAtSec = auth.expiresAtSec,
                    rcSessionId = auth.sessionId.ifBlank { it.rcSessionId },
                    rcUser = if (it.rcUser == user) auth.user else it.rcUser,
                )
            }
            if (!saved) throw CancellationException("未能保存账号刷新结果")
        }

        fun invalid() = synchronized(this@AccountOperations) {
            if (active()) signOutRankChord()
            Unit
        }

        fun updateIfActive(transform: (AppSettings) -> AppSettings): Boolean =
            synchronized(this@AccountOperations) { active() && update(transform = transform) }

        fun applyProfile(updated: RankChordAccountUser, background: Boolean = false): Boolean =
            synchronized(this@AccountOperations) {
                if (!active() || updated.id != user?.id || (background && current().rcUser != user)) return false
                update { it.copy(rcUser = updated) }
            }
    }

    @Synchronized
    fun beginApiVerification() = ApiVerification(++apiVerification)

    inner class ApiVerification internal constructor(private val version: Long) {
        fun apply(transform: (AppSettings) -> AppSettings): Boolean =
            synchronized(this@AccountOperations) {
                if (version != apiVerification) throw CancellationException("API 配置已变更")
                update(setOf(AuthMode.API_KEY), transform)
            }
    }

    @Synchronized
    fun beginBalance(now: Long, force: Boolean): BalanceRequest? {
        if (!force && lastBalanceAt?.let { now - it in 0L until 15_000L } == true) return null
        lastBalanceAt = now
        return BalanceRequest(++balanceRequest, current())
    }

    inner class BalanceRequest internal constructor(private val version: Long, val settings: AppSettings) {
        fun updateIfLatest(transform: (AppSettings) -> AppSettings): Boolean =
            synchronized(this@AccountOperations) {
                version == balanceRequest && update(transform = transform)
            }
    }
}
