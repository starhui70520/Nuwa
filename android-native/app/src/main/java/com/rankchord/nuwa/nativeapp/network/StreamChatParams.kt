package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.service.ImageMemoryPlan

/**
 * 模块职责：单次流式对话推理请求的完整不可变输入参数契约（[StreamChatParams]）。
 * 调用链与依赖：由聊天生成、上下文压缩、标题生成与角色卡识图等业务构造，经 [TurnTransport] / [RequestFallbacks] 叠加降级覆盖项后交由 [AiStreamClient.streamChat] 执行。
 * 核心约束：
 * 1. `sponsoredByteLimitExclusive` 仅对平台全额补贴的自动记忆压缩请求非空，用于在发送前严格校验包含 JSON 信封与转义字符在内的实际线字节数必须小于上限。
 * 2. 补贴压缩请求严禁走 `mayRetryWithoutUsage` 隐式重发，确保平台赞助通道的字节与计费边界严格受控。
 */
internal const val DEFAULT_REQUEST_IMAGE_CAP = 600

/** 流式模型调用完整参数包，聚合协议路由、历史上下文、压缩摘要、前缀续写、能力开关与单轮降级覆盖参数。 */
data class StreamChatParams(
    val protocol: ApiProtocol,
    val baseUrl: String,
    val secret: String,
    val useAccount: Boolean,
    val model: String,
    val systemPrompt: String,
    val history: List<ChatMessage>,
    val compactions: List<CompactionSpan>?,
    val question: ChatMessage,
    val prefixReply: ChatMessage? = null,
    val thinkingEnabled: Boolean = false,
    val searchEnabled: Boolean = false,
    val wantsTitle: Boolean = false,
    val latestReminder: String? = null,
    val omitExtendedFor1M: Boolean = false,
    val imageCap: Int = DEFAULT_REQUEST_IMAGE_CAP,
    val allowedHistoryImages: Set<RequestAttachments.HistoryImage>? = null,
    val openAISearchModeOverride: OpenAISearchMode? = null,
    val openAIIncludeThinkingOverride: Boolean? = null,
    val openAIFileStyleOverride: OpenAIFileStyle? = null,
    val openAIForceInlineFallback: Boolean = false,
    /** Optional OpenAI-compatible sampling temperature for deterministic callers. */
    val samplingTemperature: Double? = null,
    /** 用户可选的模型最大输出 Token 上限（`null` 表示不覆盖模型/协议默认上限）。 */
    val maxOutputTokens: Int? = null,
    // Non-null only for sponsored summaries. Includes the JSON envelope and escaped text.
    val sponsoredByteLimitExclusive: Long? = null,
    val onAttachmentsBuilt: ((RequestAttachments) -> Unit)? = null,
    val imageMemory: ImageMemoryPlan? = null,
    /** Raw user turn, before appending memories or role instructions. */
    val documentQuery: String = question.content,
    /** Ephemeral user-level text. Never used for routing, recall, indexing or storage. */
    val fixedMemoryText: String = "",
    /** Already fetched for this turn. Excluded from history, recall and native tool selection. */
    val independentSearchText: String = "",
    /** Keep automatic link reading restricted to the current channel in non-private chats. */
    val allowNativeLinkReading: Boolean = true,
    /** Only compacted originals fully covered by an exact conditional rule this turn. */
    val focusedRuleSources: Set<String> = emptySet(),
) {
    /** 创建当次请求附件位置与去重追踪构建器。 */
    internal fun attachmentTrace() = RequestAttachments.Builder(question.files, allowedHistoryImages, onAttachmentsBuilt)

    /** 校验赞助压缩请求的实际 UTF-8 线字节数是否严格处于 `(0, sponsoredByteLimitExclusive)` 区间内。 */
    internal fun checkWireSize(bytes: Long) {
        val limit = sponsoredByteLimitExclusive ?: return
        check(bytes in 1 until limit) { "拆分后的请求未变小，已保留原文" }
    }

    /** 判断当网关拒收 `stream_options.include_usage` 时是否允许剥离该参数自动重发。 */
    internal fun mayRetryWithoutUsage(includeUsage: Boolean, status: Int, error: String) =
        sponsoredByteLimitExclusive == null && includeUsage && InputRejections.rejectsUsage(status, error)
}
