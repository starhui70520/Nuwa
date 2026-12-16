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
    private var allowedHistory: Set<RequestAttachments.HistoryImage>? = null

    fun applyTo(params: StreamChatParams) = params.copy(
        omitExtendedFor1M = longContext,
        imageCap = minOf(imageCap, params.imageCap),
        allowedHistoryImages = allowedHistory ?: params.allowedHistoryImages,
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
                if (current == OpenAIFileStyle.DEEPSEEK_FLAT && !AiStreamClient.isDeepSeekHost(baseUrl)) {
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
