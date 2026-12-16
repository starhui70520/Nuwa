package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.network.ManagedKeyExchangeResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Wallet and chat credentials are personal. This boundary never sees the platform's compression key. */
internal class ManagedRankAccess(
    private val exchange: suspend (AccountOperations.RankRequest, Boolean) -> ManagedKeyExchangeResult?,
) {
    private val requests = Mutex()

    suspend fun resolve(request: AccountOperations.RankRequest, force: Boolean = false): String =
        requests.withLock {
            val initial = request.settings()
            check(initial.isRankChordSignedIn) { "请先登录 RankChord 账号" }
            if (!force && initial.hasPersonalRankAIKey) return@withLock initial.rcRankaiApiKey.trim()
            val issued = exchange(request, force)
            // The owning login can change while the server is responding, even for the same user id.
            val current = request.settings()
            if (issued == null || issued.apiKey.isBlank()) {
                if (!force && current.hasPersonalRankAIKey) return@withLock current.rcRankaiApiKey.trim()
                error("暂时无法获取个人账户授权，请稍后重试")
            }
            if (!request.updateIfActive {
                    it.copy(
                        rcRankaiApiKey = issued.apiKey.trim(),
                        rcRankaiKeyId = issued.keyId,
                        rcDailyQuotaMode = issued.dailyQuotaMode,
                    )
                }) {
                request.settings()
                error("个人账户授权未能保存，请重试")
            }
            request.settings().rcRankaiApiKey.trim().also { check(it.isNotEmpty()) { "个人授权不可用" } }
        }

    suspend fun chatSettings(snapshot: AppSettings, request: AccountOperations.RankRequest): AppSettings {
        if (snapshot.authMode != AuthMode.RANKAI_FREE) return snapshot
        val current = request.settings()
        if (current.rcUser?.id != snapshot.rcUser?.id || !current.isUsingRankAIFree) {
            throw CancellationException("当前登录或聊天渠道已更换")
        }
        val secret = resolve(request)
        val issued = request.settings()
        if (!issued.isUsingRankAIFree) throw CancellationException("聊天渠道已更换")
        return snapshot.copy(
            rcRankaiApiKey = secret,
            rcRankaiKeyId = issued.rcRankaiKeyId,
            rcDailyQuotaMode = issued.rcDailyQuotaMode,
        )
    }
}
