package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.service.AttachmentStore

/**
 * 模块职责：输入框草稿附件在异步 I/O 读取落盘前的槽位预留器（UI-Thread Draft Attachment Slot Reservation）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel.readDraftFiles]、会话切换草稿恢复、会话删除及媒体垃圾回收门控（`canCleanMedia`）。
 * - 下游依赖：遵循 [AttachmentStore.MAX_COUNT] 单轮最大附件上限，为 [ComposerDraftState.pendingReads] 提供计数。
 *
 * UI线程与并发核心约束：
 * - 所有方法必须在主线程（UI Thread）调用；在 `ContentResolver` 异步拷贝完成前提前扣减可用附件配额，
 *   防止用户连续点击相册/文件选择器突破单条消息附件数量上限。
 * - 若异步读取期间对应会话或角色被删除，`clear(key)` 会移除 Ticket，异步回调通过 [isCurrent] 识别失效后自动清理刚落盘的孤儿原件。
 */
internal class DraftReads {
    /** 单次文件读取任务的槽位预留凭据。 */
    class Ticket(val key: String, val slots: Int)
    private val active = mutableSetOf<Ticket>()

    /** 统计指定草稿键当前正在后台读取中的附件槽位总数。 */
    fun pending(key: String) = active.sumOf { if (it.key == key) it.slots else 0 }

    /**
     * 为指定草稿键预留 `count` 个附件读取槽位。
     * 若已有附件数 + 读取中槽位数 + 本次申请数超过 [AttachmentStore.MAX_COUNT]，则返回 `null` 拒绝。
     */
    fun reserve(key: String, existing: Int, count: Int): Ticket? {
        if (count !in 1..(AttachmentStore.MAX_COUNT - existing - pending(key))) return null
        return Ticket(key, count).also { active.add(it) }
    }

    /** 返回当前仍有在途文件读取的所有草稿键集合（用于阻止媒体清理器误删尚未挂入草稿的新文件）。 */
    fun activeKeys(): Set<String> = active.mapTo(hashSetOf()) { it.key }

    /** 检查预留凭据是否仍然有效（未被会话删除或清空操作撤销）。 */
    fun isCurrent(ticket: Ticket) = ticket in active

    /** 释放已完成或失败的读取预留凭据。 */
    fun finish(ticket: Ticket) { active.remove(ticket) }

    /** 撤销指定草稿键（或 `key == null` 时全部草稿）的在途读取预留。 */
    fun clear(key: String? = null) { active.removeAll { key == null || it.key == key } }

    companion object {
        /**
         * 计算草稿隔离存储键：已持久化会话使用 `sessionId`；未落盘的新普通会话使用 `"__new__"`；
         * 未落盘的新角色单聊或创作主会话按 `mode + groupId长度前缀 + groupId + characterId` 无歧义编码，避免不同角色新草稿互相串台。
         */
        fun key(sessionId: String?, binding: SessionCreationBinding?): String {
            if (sessionId != null) return sessionId
            if (binding == null) return "__new__"
            val group = binding.groupId.orEmpty()
            return "__new__/${binding.mode.key}/${group.length}/$group/${binding.characterId.orEmpty()}"
        }
    }
}
