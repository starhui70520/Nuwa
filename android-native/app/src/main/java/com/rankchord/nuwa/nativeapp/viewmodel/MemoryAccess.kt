package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.security.MessageDigest

/**
 * 模块职责：跨渠道上下文摘要与角色记忆提炼的隐私授权指纹、单次授权弹窗状态机及后台长生命周期会话驻留池。
 *
 * 状态流与事件调用链：
 * - [MemoryAccess]：根据当前认证模式、协议、Base URL、非思考基础模型与凭据所有者计算不可逆 SHA-256 作用域指纹。
 * - [MemoryApproval]：驱动 `ui.screens.MemoryPermissionDialog` 单次内存授权确认流。
 * - [BackgroundSessions]：在用户切换侧边栏浏览其他对话时，为仍在后台执行的上下文压缩或角色记忆提炼任务固定（Pin）完整会话快照。
 *
 * 安全与并发核心约束：
 * - 绝不向 `SharedPreferences` 明文拷贝可能含有 Query 密钥的 Base URL、Token 或用户 ID，仅持久化长度前缀编码后的 SHA-256 十六进制摘要。
 * - 渠道、模型或账号一旦变更，[MemoryAccess.scope] 即刻改变，原有压缩/提炼授权自动失效，杜绝对话语料在未经二次确认的情况下发往新第三方中转站。
 */
internal object MemoryAccess {
    /** 计算当前模型路由与账号凭据的唯一 SHA-256 授权作用域哈希值（采用长度前缀拼接杜绝字段分隔符碰撞）。 */
    fun scope(settings: AppSettings): String {
        val owner = when (settings.authMode) {
            AuthMode.RANKAI_FREE -> settings.rcUser?.id.orEmpty()
            AuthMode.DEEPSEEK_ACCOUNT -> settings.dshToken
            AuthMode.API_KEY -> settings.apiKey
            AuthMode.UNSELECTED -> ""
        }
        val route = listOf(
            "nuwa-memory-1", settings.authMode.name, settings.effectiveProtocol.name,
            settings.effectiveBaseUrl, settings.effectiveModel(thinking = false), owner,
        ).joinToString("") { "${it.length}:$it" }
        return MessageDigest.getInstance("SHA-256").digest(route.toByteArray()).joinToString("") {
            (it.toInt() and 255).toString(16).padStart(2, '0')
        }
    }

    /** 判断当前渠道是否允许执行上下文摘要（RankAI 官方免费托管模式默认允许；第三方自定义渠道需匹配已持久化的授权作用域）。 */
    fun allowsSummary(settings: AppSettings): Boolean = settings.isUsingRankAIFree ||
        (settings.hasActiveCredential && settings.sponsoredSummaryScope == scope(settings))

    /** 判断当前渠道是否允许后台或手动执行角色记忆提炼（需具备有效凭据且匹配当前渠道作用域授权）。 */
    fun allowsExtraction(settings: AppSettings): Boolean =
        settings.hasActiveCredential && settings.characterExtractionScope == scope(settings)

    /** 生成开启或关闭当前渠道上下文摘要长期授权的新设置副本。 */
    fun setSummary(settings: AppSettings, enabled: Boolean) =
        settings.copy(sponsoredSummaryScope = if (enabled && settings.hasActiveCredential) scope(settings) else "")

    /** 生成开启或关闭当前渠道角色记忆提炼长期授权的新设置副本。 */
    fun setExtraction(settings: AppSettings, enabled: Boolean) =
        settings.copy(characterExtractionScope = if (enabled && settings.hasActiveCredential) scope(settings) else "")
}

/**
 * 单次记忆操作（摘要压缩或角色记忆提炼）的内存态授权审批器。
 * 核心约束：“仅本次允许”决策只存在于内存闭包中，不写入持久化偏好，且仅当审批通过时当前活跃会话与渠道作用域均未变化才执行。
 */
internal class MemoryApproval {
    /** 需用户确认数据外发授权的记忆操作类别。 */
    enum class Operation { SUMMARY, EXTRACTION }
    /** 待用户响应的单次授权请求快照。 */
    class Request(val operation: Operation, val sessionId: String?, val scope: String, val run: () -> Unit)

    private val waiting = MutableStateFlow<Request?>(null)
    val pending = waiting.asStateFlow()

    /** 发起单次授权弹窗请求；若已有未决请求则通过 CAS 保持原请求不被覆盖。 */
    fun request(operation: Operation, sessionId: String?, settings: AppSettings, run: () -> Unit) {
        waiting.compareAndSet(null, Request(operation, sessionId, MemoryAccess.scope(settings), run))
    }

    /** 处理用户的允许/拒绝决策：CAS 消费该请求，并在会话与渠道作用域未发生漂移时触发回调 `run`。 */
    fun respond(request: Request, approved: Boolean, activeId: String?, settings: AppSettings) {
        if (waiting.compareAndSet(request, null) && approved &&
            activeId == request.sessionId && MemoryAccess.scope(settings) == request.scope
        ) request.run()
    }

    /** 在切换渠道或删除会话时立即重置关闭任何挂起的授权请求弹窗。 */
    fun reset() { waiting.value = null }
}

/**
 * 跨越侧边栏会话切换的后台已加载会话引用计数驻留池（Main-Dispatcher Reference-Counted Session Pin Pool）。
 *
 * 核心约束：同一会话的上下文压缩与角色记忆提炼可能并发运行并以任意顺序结束；
 * 每次 [pin] 分配独立引用令牌 `token`，并在释放时比对 `entries[id] === entry`，确保旧任务延迟收尾绝不会误释放新任务（甚至删除重建同 ID 会话）锁定的快照。
 */
internal class BackgroundSessions {
    private class Entry(var session: ChatSession) {
        val owners = mutableSetOf<Any>()
    }

    private val entries = mutableMapOf<String, Entry>()

    /** 固定一个已完整加载消息树的会话，返回幂等的引用释放闭包。 */
    fun pin(session: ChatSession): () -> Unit {
        require(session.hasLoadedMessages)
        val id = session.id
        val entry = entries.getOrPut(id) { Entry(session) }
        val token = Any()
        entry.session = session
        entry.owners.add(token)
        return {
            if (entry.owners.remove(token) && entry.owners.isEmpty() && entries[id] === entry) {
                entries.remove(id)
            }
        }
    }

    /** 按会话 ID 获取当前仍在后台驻留的最新会话快照。 */
    operator fun get(id: String): ChatSession? = entries[id]?.session

    /**
     * 按会话 ID 获取后台驻留快照并校验时间戳版本：
     * 若存在目录元数据 [meta] 且驻留副本的 `updatedAt` 落后于目录元数据（例如后台合并导入原地扩展了数据库记录），
     * 则立即驱逐该过期条目并返回 `null`，强制调用方从数据库重读最新会话树。
     */
    fun getIfFresh(id: String, meta: SessionSummary?): ChatSession? {
        val cached = entries[id]?.session ?: return null
        if (meta != null && cached.updatedAt < meta.updatedAt) {
            entries.remove(id)
            return null
        }
        return cached
    }

    /** 返回当前所有后台驻留会话 ID 的快照集合。 */
    fun ids(): Set<String> = entries.keys.toHashSet()

    /** 当会话发生增量提交时同步推进驻留池中的会话副本。 */
    fun update(session: ChatSession) {
        if (session.hasLoadedMessages) entries[session.id]?.session = session
    }

    /** 会话被删除或被外部合并导入改写时强制驱逐驻留条目。 */
    fun forget(id: String) { entries.remove(id) }

    /** 批量驱逐已被外部合并导入或删除改写的会话驻留条目。 */
    fun forgetAll(ids: Iterable<String>) {
        for (id in ids) entries.remove(id)
    }

    /** 清空全部历史时释放所有后台驻留条目。 */
    fun clear() = entries.clear()
}

/**
 * 合并导入提交后的后台状态失效协调器：取消受影响会话的在途自动/手动记忆提炼任务，
 * 并同步驱逐 [BackgroundSessions] 中由旧任务固定的导入前会话副本，防止切回会话时读到过期消息树并在后续发消息时整树覆盖新增轮次。
 */
internal fun invalidateBackgroundAfterImport(
    changedIds: Set<String>,
    autoExtractionJobs: MutableMap<String, Job>,
    manualExtractionSource: String?,
    manualExtractionJob: Job?,
    backgroundSessions: BackgroundSessions,
    onInvalidateSession: (String) -> Unit = {},
): Boolean {
    if (changedIds.isEmpty()) return false
    for (id in changedIds) {
        autoExtractionJobs.remove(id)?.cancel()
        if (manualExtractionSource == id) manualExtractionJob?.cancel()
        backgroundSessions.forget(id)
        onInvalidateSession(id)
    }
    return true
}
