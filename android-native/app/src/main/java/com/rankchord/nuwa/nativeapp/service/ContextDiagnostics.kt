package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.network.RequestAttachments

/**
 * 模块职责：上下文压缩批次与后续对话请求之间的匿名关联诊断追踪器。
 * 调用链与依赖：压缩完成时由压缩调度器调用 [noteBatch] 登记匿名批次号 `run`，对话请求发送/结束时调用 [describe] 生成脱敏诊断日志；依赖 [RequestUsage.contextVersion]。
 * 核心约束与容错边界：
 * 1. 线程安全与有界内存：所有公开方法均由 `@Synchronized` 保护，内部采用访问序 `LinkedHashMap`（容量硬上限 64 个会话），会话删除时支持通过 [forget] 立即抹除。
 * 2. 精确版本匹配与隐私保护：仅当会话当前的 `contextVersion` 与批次登记时完全一致才输出 `run=<id>`，且日志只包含整数计数（估算/实测 Token、附件引用/内联/省略计数）与协议标识，绝不记录任何会话标题、文件名或对话正文。
 */
internal class ContextDiagnostics {
    private data class Batch(val run: String, val revision: Long)
    private val recent = object : LinkedHashMap<String, Batch>(16, .75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Batch>?) = size > 64
    }

    /** 记录会话 [session] 最近一次压缩运行标识 [run] 及其对应的上下文版本号。 */
    @Synchronized
    fun noteBatch(session: ChatSession, run: String) {
        recent[session.id] = Batch(run, RequestUsage.contextVersion(session))
    }

    /** 返回当前内存中留存诊断关联的会话 ID 集合。 */
    @Synchronized
    fun sessionIds(): Set<String> = recent.keys.toSet()

    /** 清除指定会话集合 [ids]（传入 `null` 时清空全部）的诊断关联缓存。 */
    @Synchronized
    fun forget(ids: Set<String>? = null) {
        if (ids == null) recent.clear() else ids.forEach { recent.remove(it) }
    }

    /** 若当前请求涉及压缩记忆或附件投影裁剪，生成单行脱敏键值诊断串；纯文本无压缩普通对话返回 `null`。 */
    @Synchronized
    fun describe(
        session: ChatSession?, estimate: Int, usage: MessageTokenUsage?,
        wire: RequestAttachments, protocol: ApiProtocol, stage: String,
    ): String? {
        val batch = session?.let { recent[it.id] }?.takeIf { it.revision == RequestUsage.contextVersion(session) }
        if (batch == null && session?.compactions.isNullOrEmpty() && wire.omittedHistoryCount == 0 &&
            wire.duplicateHistoryCount == 0 && wire.inlineTextCount == 0 && wire.inlineBinaryCount == 0 && wire.referencedCount == 0
        ) return null
        return buildString {
            if (batch != null) append("run=${batch.run} ")
            append("stage=$stage historyText=$estimate measured=${usage?.measuredInput} ")
            append("refs=${wire.referencedCount} binary=${wire.inlineBinaryCount} text=${wire.inlineTextCount} ")
            append("omitted=${wire.omittedHistoryCount} duplicate=${wire.duplicateHistoryCount} protocol=${protocol.key}")
        }
    }
}
