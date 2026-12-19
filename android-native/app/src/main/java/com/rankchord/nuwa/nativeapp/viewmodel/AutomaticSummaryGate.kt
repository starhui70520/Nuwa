package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.service.CompactionTarget

/**
 * 模块职责：自动上下文压缩的进程内失败熔断门控（Automatic Summary Retry Brake）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel.runCompactionInternal]、[ChatViewModel.setSessionAutoCompact] 及会话删除清理流程。
 * - 下游依赖：消费 `service.CompactionTarget` 中的回合回复消息 ID，不依赖持久化存储。
 *
 * UI线程与隐私安全约束：
 * - 仅在主线程（Main Dispatcher）读写，无需额外加锁。
 * - 当某段自动摘要失败或被中断时，锁定该 `(session, scope)` 下首个失败回复的 ID，避免后续每一轮聊天发送前都重复触发高成本的摘要请求；
 *   但不含该受阻消息的兄弟分支仍可正常执行自动压缩。
 * - 内存中仅保留消息 UUID，绝不驻留消息正文文本，防止删除或隐私清理后残留敏感语料。
 */
internal class AutomaticSummaryGate {
    private data class Owner(val session: String, val scope: String)
    private val blocked = mutableMapOf<Owner, MutableSet<String>>()

    /** 判断待压缩目标列表 `targets` 中是否包含在当前会话与授权作用域下已被熔断暂停的回复 ID。 */
    fun blocked(session: String, scope: String, targets: List<CompactionTarget>): Boolean {
        val ids = blocked[Owner(session, scope)] ?: return false
        return targets.any { target -> target.rounds.any { it.reply.id in ids } }
    }

    /** 记录在指定会话与授权作用域下发生压缩失败的回复 ID，暂停后续自动压缩对包含该回合目标的重复尝试。 */
    fun pause(session: String, scope: String, replyId: String) {
        blocked.getOrPut(Owner(session, scope)) { mutableSetOf() }.add(replyId)
    }

    /** 当手动或自动压缩成功提交落盘后，解除 `targets` 所覆盖全部回复 ID 的熔断记录。 */
    fun committed(session: String, scope: String, targets: List<CompactionTarget>) {
        val owner = Owner(session, scope)
        val ids = blocked[owner] ?: return
        for (target in targets) for (round in target.rounds) ids.remove(round.reply.id)
        if (ids.isEmpty()) blocked.remove(owner)
    }

    /** 忘记指定会话在所有授权作用域下的熔断状态（用于重新开启自动压缩或删除单个会话时）。 */
    fun forget(session: String) {
        blocked.keys.removeAll { it.session == session }
    }

    /** 清空全部会话的熔断记录（用于清空所有历史记录时）。 */
    fun clear() = blocked.clear()
}
