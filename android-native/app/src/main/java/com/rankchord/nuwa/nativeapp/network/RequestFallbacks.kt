package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.FileAttachment

/**
 * Request-local negotiation shared by chat, planning and synthesis. The only repeatable
 * failures are explicit, actionable input rejections before any model output. In particular,
 * a disconnected socket or HTTP 504 is not evidence that a generation was never billed.
 */
internal class RequestFallbacks(private val client: AiStreamClient, initialLongContext: Boolean) {
    var longContext = initialLongContext
        private set
    private var imageCap = AiStreamClient.MAX_REQUEST_IMAGES
    private var search: OpenAISearchMode? = null
    private val triedSearch = HashSet<OpenAISearchMode>()
    private var thinking: Boolean? = null
    private var style: OpenAIFileStyle? = null
    private var inline = false
    private var refreshCount = 0
    private val rejected = linkedSetOf<String>()

    fun applyTo(params: StreamChatParams) = params.copy(
        omitExtendedFor1M = longContext,
        imageCap = minOf(imageCap, params.imageCap),
        rejectedImageIds = params.rejectedImageIds + rejected,
        openAISearchModeOverride = search ?: params.openAISearchModeOverride,
        openAIIncludeThinkingOverride = thinking ?: params.openAIIncludeThinkingOverride,
        openAIFileStyleOverride = style ?: params.openAIFileStyleOverride,
        openAIForceInlineFallback = inline || params.openAIForceInlineFallback,
    )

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
                val current = search ?: client.openAISearchModeFor(baseUrl, model)
                if (current == OpenAISearchMode.NONE || !triedSearch.add(current)) return false
                val next = client.nextOpenAISearchFallback(baseUrl, current, triedSearch)
                if (next == current || next in triedSearch) return false
                if (next == OpenAISearchMode.NONE) client.cacheOpenAISearchMode(baseUrl, model, next)
                search = next
            }
            AiFailureKind.OpenAIThinkingRejected -> {
                if (thinking == false) return false
                client.markOpenAIThinkingUnsupported(baseUrl)
                thinking = false
            }
            AiFailureKind.OpenAIFileBlockRejected -> {
                val current = style ?: client.openAIFileStyleFor(baseUrl)
                if (inline) return false
                if (current == OpenAIFileStyle.DEEPSEEK_FLAT && !AiStreamClient.isDeepSeekHost(baseUrl)) {
                    style = OpenAIFileStyle.OPENAI_NESTED
                } else {
                    client.cacheOpenAIFileStyle(baseUrl, OpenAIFileStyle.UNSUPPORTED)
                    inline = true
                }
            }
            AiFailureKind.Input32kLimit -> {
                if (longContext) return false
                longContext = true
                onLongContext()
            }
            is AiFailureKind.TooManyImages -> {
                if (kind.reportedCap !in 0 until imageCap) return false
                imageCap = kind.reportedCap
            }
            is AiFailureKind.UnsupportedImage -> {
                val exact = sent?.historicalImage(kind.messageIndex, kind.blockIndex) ?: return false
                if (rejected.size >= 60 || !rejected.add(exact)) return false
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

    companion object {
        const val MAX_ATTEMPTS = 80
    }
}
