package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.network.ManagedKeyExchangeResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * 模块职责：RankChord 个人托管 RankAI API Key 的单飞（Single-Flight）兑换与聊天配置注入边界（Personal Managed Key Resolver）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel.warmManagedKey]、[ChatViewModel.uploadDraftAttachment]、[ChatViewModel.launchStreamReply]、角色卡识图导入及手动记忆提炼。
 * - 下游依赖：通过 `exchange` 委托调用 `RankChordAccountService.exchangeManagedRankAIKey`，并经由 [AccountOperations.RankRequest] 校验会话世代后写回 `AppSettings`。
 *
 * 并发与安全核心约束：
 * - 通过协程 `Mutex`（`requests`）合并并发的 Key 兑换请求，避免启动或发送消息时并发击穿服务端兑换接口。
 * - 兑换往返期间账号可能退出或重新登录（即使用户 ID 相同，`RankRequest` 版本号亦会失效），因此兑换返回后必须再次调用 `request.settings()` 与 `request.updateIfActive` 校验归属。
 * - 此边界仅接触用户个人钱包与对话凭证，绝不暴露或混用平台内置摘要压缩专用密钥。
 */
internal class ManagedRankAccess(
    private val exchange: suspend (AccountOperations.RankRequest, Boolean) -> ManagedKeyExchangeResult?,
) {
    private val requests = Mutex()

    /**
     * 解析或向服务端兑换当前登录用户的个人 RankAI API Key。
     *
     * @param request 绑定当前登录会话世代的账号句柄。
     * @param force 为 `true` 时忽略本地已缓存 Key 强制向服务端重新兑换。
     */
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
                throw ManagedKeyUnavailable()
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

    /**
     * 为即将发出的聊天或附件请求注入有效的个人托管 RankAI Key。
     * 若当前模式非 [AuthMode.RANKAI_FREE] 则原样返回快照；若期间用户或聊天渠道已切换则立即抛出 [CancellationException]。
     */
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
