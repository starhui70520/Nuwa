package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/**
 * 模块职责：单次或跨阶段（续写 / 导演规划+合成）流式请求的 Token 用量去重覆盖、安全累加与上下文压缩版本戳绑定器。
 * 调用链与依赖：被 [LiveReply]、[DirectorReply] 持有以聚合 `StreamEvent.Usage`；[contextVersion] 被 [ContextDiagnostics] 与 [MemoryAttachments] 共用。
 * 核心约束与容错边界：
 * 1. 同阶段幂等覆盖、跨阶段安全求和：部分协议在同一流中分帧发送输入与输出 Token 或重复发送累计值，因此本阶段内 `input`/`output`/`cached` 取最新非负值覆盖，而与前一阶段 `previous` 之间通过 `Long` 防溢出加法累加。
 * 2. 精确分离计费总输入与当前上下文窗口实测值：`inputTokens` 记录跨阶段累计计费总输入，而 `contextInputTokens` 仅保留最后一跳请求的实际输入体积并打上 `contextVersion`（压缩摘要最后修改时间戳），供 [ContextCompaction.inspectContextStats] 判断实测值是否因后续压缩变更而过期。
 */
internal class RequestUsage(session: ChatSession?, private val previous: MessageTokenUsage? = null) {
    private val version = contextVersion(session)

    companion object {
        /** 计算会话当前压缩记忆集合的单调版本时间戳（未启用压缩时为 0）。 */
        fun contextVersion(session: ChatSession?): Long = maxOf(
            session?.fixedMemoriesUpdatedAt ?: 0L,
            session?.compactionsUpdatedAt ?: 0L,
            session?.compactions?.maxOfOrNull { it.updatedAt } ?: 0L,
        )
    }
    private var input: Int? = null
    private var output: Int? = null
    private var cached: Int? = null

    /** 吸收一帧新的 [StreamEvent.Usage] 并返回最新的不可变 [MessageTokenUsage] 快照。 */
    fun accept(event: StreamEvent.Usage): MessageTokenUsage {
        input = event.inputTokens?.takeIf { it >= 0 } ?: input
        output = event.outputTokens?.takeIf { it >= 0 } ?: output
        cached = event.cachedInputTokens?.takeIf { it >= 0 } ?: cached
        return snapshot()
    }

    /** 生成融合了前置阶段累计用量与当前请求上下文测量值的 [MessageTokenUsage] 快照。 */
    fun snapshot(): MessageTokenUsage = MessageTokenUsage(
        inputTokens = sum(previous?.inputTokens, input),
        outputTokens = sum(previous?.outputTokens, output),
        cachedInputTokens = sum(previous?.cachedInputTokens, cached),
        contextInputTokens = input,
        contextVersion = version,
    )

    private fun sum(a: Int?, b: Int?): Int? = when {
        a == null -> b
        b == null -> a
        else -> (a.toLong() + b).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
    }
}
