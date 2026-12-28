package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.FileAttachment

/**
 * 模块职责：单轮对话请求级协议能力与历史附件降级协商状态机（[RequestFallbacks]）。
 * 调用链与依赖：由 [TurnTransport] 持有，在每次流前 HTTP 参数拒收（[AiFailureKind]）后调用 [advance] 推进降级策略，并通过 [applyTo] 生成下一轮尝试的 [StreamChatParams]。
 * 核心约束：
 * 1. **计费零重发铁律**：一旦 `received == true`（即已从上游收到哪怕一个工具或用量 SSE 事件），`advance()` 立即返回 `false` 禁止任何自动重试，杜绝重复计费。
 * 2. 支持单调有界收敛：OpenAI 搜索模式降级、思考开关剥离、`file_id` 扁平 -> 嵌套 -> Base64 内联降级、32K 扩展模式切换 1M 模式、历史图片总量按服务端报告上限裁剪、单张历史坏图精确剔除（且释放出的名额绝不回填更老的未发送图片）以及最多 2 轮过期 `file_id` 重传。
 */
internal class RequestFallbacks(private val client: AiStreamClient, initialLongContext: Boolean) {
    var longContext = initialLongContext
        private set
    private var imageCap = DEFAULT_REQUEST_IMAGE_CAP
    private var search: OpenAISearchMode? = null
    private val triedSearch = HashSet<OpenAISearchMode>()
    private var thinking: Boolean? = null
    private var style: OpenAIFileStyle? = null
    private var inline = false
    private var refreshCount = 0
    private var allowedHistory: Set<RequestAttachments.HistoryImage>? = null

    /** 将当前已协商出的降级覆盖项叠加到原始请求参数 [params] 上。 */
    fun applyTo(params: StreamChatParams) = params.copy(
        omitExtendedFor1M = longContext,
        imageCap = minOf(imageCap, params.imageCap),
        allowedHistoryImages = historyForRetry(params),
        openAISearchModeOverride = search ?: params.openAISearchModeOverride,
        openAIIncludeThinkingOverride = thinking ?: params.openAIIncludeThinkingOverride,
        openAIFileStyleOverride = style ?: params.openAIFileStyleOverride,
        openAIForceInlineFallback = inline || params.openAIForceInlineFallback,
    )

    /** Keep the requested old image ahead of newer incidental ones when a provider reports a smaller cap. */
    private fun historyForRetry(params: StreamChatParams): Set<RequestAttachments.HistoryImage>? {
        val sent = allowedHistory ?: return params.allowedHistoryImages
        val hits = params.imageMemory?.hits.orEmpty()
        val slots = (minOf(imageCap, params.imageCap) - params.question.files.count { it.isImage }).coerceAtLeast(0)
        if (sent.size <= slots || hits.isEmpty()) return sent
        val requested = hits.mapNotNull { hit ->
            sent.firstOrNull { !it.carried && it.ownerId == hit.id && it.fileId == hit.file.id }
        }
        // Only choose from the previous wire snapshot. Never refill from a different history occurrence.
        return (requested + sent.toList().asReversed()).distinct().take(slots).toSet()
    }

    /** 根据流前拒收类型 [kind] 推进下一步降级或触发附件重传回调；返回 `true` 表示可安全发起下一次尝试。 */
    suspend fun advance(
        kind: AiFailureKind,
        received: Boolean,
        baseUrl: String,
        model: String,
        scope: String,
        sent: RequestAttachments?,
        refresh: suspend (Set<FileAttachment>, Int) -> Boolean,
        onLongContext: suspend () -> Unit,
        onOmittedImage: () -> Unit,
    ): Boolean {
        if (received) return false
        when (kind) {
            AiFailureKind.OpenAISearchRejected -> {
                val current = sent?.options?.search ?: return false
                if (current == OpenAISearchMode.NONE || !triedSearch.add(current)) return false
                val next = client.nextOpenAISearchFallback(baseUrl, current, triedSearch)
                if (next == current || next in triedSearch) return false
                if (next == OpenAISearchMode.NONE) client.cacheOpenAISearchMode(baseUrl, model, next)
                search = next
            }
            AiFailureKind.OpenAIThinkingRejected -> {
                if (thinking == false || sent?.options?.thinking != true) return false
                client.markOpenAIThinkingUnsupported(baseUrl)
                thinking = false
            }
            AiFailureKind.OpenAIFileBlockRejected -> {
                if (inline || sent == null || sent.referencedCount == 0) return false
                val current = sent.options.files
                if (current == OpenAIFileStyle.UNSUPPORTED) return false
                if (current == OpenAIFileStyle.DEEPSEEK_FLAT && !ProviderEndpoints.isDeepSeekHost(baseUrl)) {
                    style = OpenAIFileStyle.OPENAI_NESTED
                } else {
                    client.cacheOpenAIFileStyle(baseUrl, OpenAIFileStyle.UNSUPPORTED)
                    inline = true
                }
            }
            AiFailureKind.Input32kLimit -> {
                if (longContext || sent?.options?.extended != true) return false
                longContext = true
                onLongContext()
            }
            is AiFailureKind.TooManyImages -> {
                if (sent == null || kind.reportedCap !in sent.currentImages until minOf(imageCap, sent.imageCount)) {
                    return false
                }
                allowedHistory = remaining(sent, allowedHistory)
                imageCap = kind.reportedCap
            }
            is AiFailureKind.UnsupportedImage -> {
                val exact = sent?.rejectedSource(kind.messageIndex, kind.blockIndex) ?: return false
                if (allowedHistory?.contains(exact) == false) return false
                // Do not use the freed slot to introduce an older, previously unsent image.
                allowedHistory = remaining(sent, allowedHistory) - exact
                onOmittedImage()
            }
            is AiFailureKind.InvalidatedFiles -> {
                if (refreshCount >= 2) return false
                val expired = sent?.expiredFiles(kind.fileIds, scope).orEmpty()
                if (expired.isEmpty() || !refresh(expired, ++refreshCount)) return false
            }
            else -> return false
        }
        return true
    }

    private fun remaining(
        sent: RequestAttachments, allowed: Set<RequestAttachments.HistoryImage>?,
    ) = sent.includedHistory().apply { if (allowed != null) retainAll(allowed) }

    companion object {
        const val MAX_ATTEMPTS = 80
    }
}
