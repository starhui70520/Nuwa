package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan

internal const val DEFAULT_REQUEST_IMAGE_CAP = 600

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
    // Non-null only for sponsored summaries. Includes the JSON envelope and escaped text.
    val sponsoredByteLimitExclusive: Long? = null,
    val onAttachmentsBuilt: ((RequestAttachments) -> Unit)? = null,
) {
    internal fun attachmentTrace() = RequestAttachments.Builder(question.files, allowedHistoryImages, onAttachmentsBuilt)

    internal fun checkWireSize(bytes: Long) {
        val limit = sponsoredByteLimitExclusive ?: return
        check(bytes in 1 until limit) { "拆分后的请求未变小，已保留原文" }
    }

    internal fun mayRetryWithoutUsage(includeUsage: Boolean, status: Int, error: String) =
        sponsoredByteLimitExclusive == null && includeUsage && InputRejections.rejectsUsage(status, error)
}
