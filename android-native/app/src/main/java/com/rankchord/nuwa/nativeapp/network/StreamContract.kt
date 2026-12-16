package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.TextCitation

sealed class StreamEvent {
    data class BlockStart(val index: Int, val block: ReplyBlock) : StreamEvent()
    data class TextDelta(val index: Int, val text: String) : StreamEvent()
    data class ThinkingDelta(val index: Int, val text: String) : StreamEvent()
    data class SignatureDelta(val index: Int, val signature: String) : StreamEvent()
    data class CitationDelta(val index: Int, val citation: TextCitation) : StreamEvent()
    data class BlockStop(val index: Int) : StreamEvent()
    data class PrependToolBlocks(val blocks: List<ReplyBlock>) : StreamEvent()
    data class Usage(val inputTokens: Int?, val outputTokens: Int?, val cachedInputTokens: Int? = null) : StreamEvent()
    data class Meta(val stopReason: String? = null, val title: String? = null) : StreamEvent()
    data object DisablePrefix : StreamEvent()
}

enum class OpenAIFileStyle { DEEPSEEK_FLAT, OPENAI_NESTED, UNSUPPORTED, UNKNOWN }
enum class OpenAISearchMode { DEEPSEEK_TOOLS, OPENAI_WEB_SEARCH_OPTIONS, NONE }

sealed class AiFailureKind {
    data object Generic : AiFailureKind()
    data object MissingCurrentAttachments : AiFailureKind()
    data object InterruptedStream : AiFailureKind()
    data object Input32kLimit : AiFailureKind()
    data object OpenAISearchRejected : AiFailureKind()
    data object OpenAIThinkingRejected : AiFailureKind()
    data object OpenAIFileBlockRejected : AiFailureKind()
    data class TooManyImages(val reportedCap: Int) : AiFailureKind()
    data class UnsupportedImage(val messageIndex: Int, val blockIndex: Int) : AiFailureKind()
    data class InvalidatedFiles(val fileIds: Set<String>) : AiFailureKind()
}

class AiStreamException(
    message: String,
    val httpStatus: Int = 0,
    val kind: AiFailureKind = AiFailureKind.Generic,
    // A gateway can write a status inside an already accepted stream. Never retry it as an HTTP rejection.
    val gatewayStatus: Int? = null,
    val sizeRejected: Boolean = InputRejections.rejectsSize(httpStatus, message, kind == AiFailureKind.Input32kLimit),
    val rejectedBytes: Long? = null,
) : Exception(message)
