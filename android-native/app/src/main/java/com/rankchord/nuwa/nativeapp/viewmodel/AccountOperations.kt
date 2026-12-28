package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.RankChordAuthResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job

/**
 * 模块职责：账号会话、聊天路由、API 验证与余额请求的并发隔离门控（Account & Route Isolation Gate）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel] 中的登录/登出、设置变更、流式对话启动、草稿附件上传、余额刷新及后台个人资料同步。
 * - 下游依赖：通过 `current` 读取 `ChatUiState.settings`，通过 `persist` 回调落盘至加密 `SettingsPrefs` 并更新 `_uiState`。
 *
 * UI线程与并发核心约束：
 * - 所有状态变更与版本号递增均通过 `@Synchronized`（基于 `this@AccountOperations` 监视器锁）串行化；严禁在锁内执行任何网络或阻塞式大文件 I/O。
 * - `session` 版本号隔离 RankChord 账号登录生命周期；`route` 版本号隔离聊天渠道与记忆授权作用域（[MemoryAccess.scope]）。
 * - 一旦发生登出、账号切换或渠道吊销（`revoke == true`），必须同步取消 `usersOfRoute` 中绑定的在途协程 Job，杜绝旧账号请求跨越登录边界泄漏文件或覆盖新账号状态。
 */
internal class AccountOperations(
    private val current: () -> AppSettings,
    private val persist: (AppSettings, AppSettings, Set<AuthMode>) -> Boolean,
) {
    private var session = 0L
    private var route = 0L
    private val usersOfRoute = mutableSetOf<Job>()
    private var replyWithBackup: Job? = null
    private var balanceRequest = 0L
    private var apiVerification = 0L
    private var lastBalanceAt: Long? = null

    /**
     * 原子更新应用设置，并根据变更字段递增会话、路由、API 验证及余额请求世代号。
     *
     * @param replace 被显式替换或退出的认证模式集合（如登出某渠道时传入对应 [AuthMode]）。
     * @param transform 基于旧设置生成新设置的纯函数转换。
     * @return 若加密持久化落盘成功则返回 `true`，否则不推进任何内存版本号并返回 `false`。
     */
    @Synchronized
    fun update(
        replace: Set<AuthMode> = emptySet(),
        transform: (AppSettings) -> AppSettings,
    ): Boolean {
        val old = current()
        val next = transform(old).withPreferredQuota(previous = old.authMode)
        if (!persist(old, next, replace)) return false
        val changedLogin = AuthMode.RANKAI_FREE in replace || old.rcUser?.id != next.rcUser?.id
        if (changedLogin) session++
        val routingChanged = old.autoUseOtherQuotas != next.autoUseOtherQuotas
        // With failover enabled an in-flight turn can use any saved credential. Revoke its
        // snapshot even if only an inactive API key or secondary account has been replaced.
        val backupChanged = old.autoUseOtherQuotas && (
            replace.isNotEmpty() || old.dshToken != next.dshToken ||
                old.apiProtocol != next.apiProtocol || old.apiKey != next.apiKey ||
                old.apiBaseUrl != next.apiBaseUrl || old.apiModel != next.apiModel
            )
        val revoke = routingChanged || backupChanged || next.authMode in replace ||
            MemoryAccess.scope(old) != MemoryAccess.scope(next)
        if (revoke) route++
        val routeChanged = routingChanged || changedLogin || replace.isNotEmpty() ||
            old.authMode != next.authMode || old.apiProtocol != next.apiProtocol ||
            old.apiBaseUrl != next.apiBaseUrl || old.apiKey != next.apiKey || old.dshToken != next.dshToken
        if (routeChanged || old.apiModel != next.apiModel) apiVerification++
        if (routeChanged || old.rcRankaiApiKey != next.rcRankaiApiKey) {
            balanceRequest++
            lastBalanceAt = null
        }
        if (revoke) {
            // Cancel only jobs that used the retired selection. A completion handler may
            // synchronously remove itself from the set, or start work for the new selection.
            val retired = usersOfRoute.toList()
            usersOfRoute.clear()
            retired.forEach { it.cancel() }
        }
        return true
    }

    /** 创建绑定当前路由世代与账号世代的聊天请求凭证，必须在启动后台协程前于调用线程获取。 */
    @Synchronized
    fun beginChatRequest() = ChatRequest(route, current(), beginRankRequest())

    /**
     * 单次聊天或附件上传请求的路由生命周期凭证。
     *
     * 核心约束：必须在启动工作协程前获取；若在登出后（即使重新登录同一账号）才延迟启动，
     * [bind] 会立即抛出 [CancellationException]，确保绝不向已退役渠道发送文件或后续请求。
     */
    inner class ChatRequest internal constructor(
        private val version: Long,
        val settings: AppSettings,
        val rank: RankRequest,
    ) {
        /** 检查当前请求捕获的路由版本号是否仍为最新活跃路由。 */
        fun isCurrent(): Boolean = synchronized(this@AccountOperations) { version == route }

        /**
         * 将当前协程 [Job] 绑定至活跃路由集合 `usersOfRoute`；若路由已变更则立即抛出 [CancellationException]。
         * 协程结束时通过 `invokeOnCompletion` 自动解绑，避免 Job 引用泄漏。
         */
        suspend fun bind(protectBackup: Boolean = false) {
            val context = currentCoroutineContext()
            val job = context.job
            synchronized(this@AccountOperations) {
                if (version != route) throw CancellationException("聊天渠道已更换")
                // Only the foreground reply can defer expiry. Uploads, balance checks and
                // background work must never hold a signed-out account open on their own.
                if (protectBackup && settings.isUsingRankAIFree && settings.chatQuotaOrder().size > 1) {
                    replyWithBackup = job
                }
                if (usersOfRoute.add(job)) {
                    job.invokeOnCompletion {
                        synchronized(this@AccountOperations) {
                            usersOfRoute.remove(job)
                            if (replyWithBackup === job) replyWithBackup = null
                        }
                    }
                }
            }
            context.ensureActive()
        }
    }

    /** 退出 DeepSeek 平台账号并清理令牌与关联余额缓存，同时吊销依赖该渠道的在途任务。 */
    @Synchronized
    fun signOutDeepSeek(): Boolean = update(setOf(AuthMode.DEEPSEEK_ACCOUNT)) { s ->
        s.copy(
            dshToken = "",
            dshAccountLabel = "",
            dshAccountEmail = "",
            cachedBalance = if (s.authMode == AuthMode.DEEPSEEK_ACCOUNT) null else s.cachedBalance,
        )
    }

    /**
     * 退出 RankChord 账号并清空所有访问令牌、刷新令牌及个人托管 Key。
     * 手动模式下保持原选择锁定，只有用户已开启自动切换时才会重新选择首选渠道。
     */
    @Synchronized
    fun signOutRankChord(): Boolean = update(setOf(AuthMode.RANKAI_FREE)) { s ->
        s.copy(
            // Manual mode stays locked. Automatic selection requires the explicit opt-in.
            legacyFreeNoticeDismissed = true,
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

    /** 创建绑定当前 RankChord 登录会话世代与用户快照的账号请求凭证。 */
    @Synchronized
    fun beginRankRequest() = RankRequest(session, current().rcUser)

    /**
     * RankChord 账号级操作（Token 刷新、托管 Key 兑换、用户资料同步、签到）的会话隔离句柄。
     * 确保异步网络响应仅在 `session` 版本号与用户 ID 均未变化时才允许写回设置。
     */
    inner class RankRequest internal constructor(
        private val version: Long,
        private val user: RankChordAccountUser?,
    ) {
        private fun active() = version == session && user?.id == current().rcUser?.id

        /** 读取最新设置快照；若关联的登录会话已失效则抛出 [CancellationException] 中止调用链。 */
        fun settings(): AppSettings = synchronized(this@AccountOperations) {
            if (!active()) throw CancellationException("账号已切换")
            current()
        }

        /** 原子写回 OAuth/Session 刷新后的令牌对；若会话已切换或用户 ID 不匹配则拒绝写入并取消协程。 */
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

        /** 当服务端明确判定凭证失效（如 401 Refresh 失败）且当前仍处于原登录世代时，触发安全登出。 */
        fun invalid() = synchronized(this@AccountOperations) {
            if (active()) {
                val reply = replyWithBackup?.takeIf { it in usersOfRoute && it.isActive }
                if (reply == null) {
                    signOutRankChord()
                } else {
                    // A profile sync can discover the same expiry as the key exchange.
                    // Explicit sign-out and credential replacement still revoke the job immediately.
                    val rejected = current().rcRefreshToken
                    reply.invokeOnCompletion {
                        synchronized(this@AccountOperations) {
                            if (active() && current().rcRefreshToken == rejected) signOutRankChord()
                        }
                    }
                }
            }
            Unit
        }

        /** 仅当原登录会话仍处于活跃状态时才执行设置转换并落盘。 */
        fun updateIfActive(transform: (AppSettings) -> AppSettings): Boolean =
            synchronized(this@AccountOperations) { active() && update(transform = transform) }

        /** 更新用户资料快照；当 `background == true` 时额外校验用户字段未被前台用户操作修改过，防止旧响应覆盖新资料。 */
        fun applyProfile(updated: RankChordAccountUser, background: Boolean = false): Boolean =
            synchronized(this@AccountOperations) {
                if (!active() || updated.id != user?.id || (background && current().rcUser != user)) return false
                update { it.copy(rcUser = updated) }
            }
    }

    /** 开启新一轮自定义 API Key 连通性验证，递增验证版本号以作废此前尚未返回的旧验证任务。 */
    @Synchronized
    fun beginApiVerification() = ApiVerification(++apiVerification)

    /** 自定义 API Key 验证结果提交凭证，确保验证耗时期间若配置已被再次修改则拒绝覆盖。 */
    inner class ApiVerification internal constructor(private val version: Long) {
        /** 验证通过后提交新 API 配置；若版本号已过期则抛出 [CancellationException]。 */
        fun apply(transform: (AppSettings) -> AppSettings): Boolean =
            synchronized(this@AccountOperations) {
                if (version != apiVerification) throw CancellationException("API 配置已变更")
                update(setOf(AuthMode.API_KEY), transform)
            }
    }

    /**
     * 尝试发起余额查询请求。
     * 非强制刷新（`force == false`）在 15 秒冷却窗口内直接返回 `null` 以抑制高频重复请求。
     */
    @Synchronized
    fun beginBalance(now: Long, force: Boolean): BalanceRequest? {
        if (!force && lastBalanceAt?.let { now - it in 0L until 15_000L } == true) return null
        lastBalanceAt = now
        return BalanceRequest(++balanceRequest, beginChatRequest())
    }

    /** 余额查询请求的世代句柄，防止慢速旧渠道余额响应覆盖新渠道或更新一次查询的结果。 */
    inner class BalanceRequest internal constructor(private val version: Long, private val request: ChatRequest) {
        val settings: AppSettings get() = request.settings
        suspend fun bind() = request.bind()

        /** 仅当当前请求仍为最新一次余额请求时才将最新余额写回设置。 */
        fun updateIfLatest(transform: (AppSettings) -> AppSettings): Boolean =
            synchronized(this@AccountOperations) {
                version == balanceRequest && update(transform = transform)
            }
    }
}
