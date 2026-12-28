package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.TextCitation

/**
 * 模块职责：三大模型协议（Anthropic / OpenAI / Gemini）统一归一化流式事件契约（[StreamEvent]）、OpenAI 兼容能力协商枚举及流式传输异常模型（[AiStreamException]）。
 * 调用链与依赖：由各协议 `*StreamDecoder` 产出，经 [AiStreamClient] / [TurnTransport] 传递至聊天生成、上下文压缩与角色提炼等上层服务消费。
 * 核心约束：
 * 1. 所有协议差异必须在解码器层收敛为统一的 [StreamEvent] 序列（内容块起止、文本/思考/签名/引用增量、前置工具块、Token 用量与停止原因元数据）。
 * 2. [AiStreamException.gatewayStatus] 专用于区分“HTTP 已返回 200 进入 SSE 流后网关写入的内嵌错误帧”与“流前 HTTP 4xx 拒收”——前者可能已触发计费推理，严禁自动按参数降级重发。
 */

/** 协议无关的归一化大模型流式输出事件。 */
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

/** OpenAI 兼容渠道的 `file_id` 内容块线格式风格（DeepSeek 扁平字段 / OpenAI 嵌套对象 / 不支持需降级内联）。 */
enum class OpenAIFileStyle { DEEPSEEK_FLAT, OPENAI_NESTED, UNSUPPORTED, UNKNOWN }

/** OpenAI 兼容渠道的联网搜索参数风格（DeepSeek 内置工具数组 / OpenAI `web_search_options` / 不支持）。 */
enum class OpenAISearchMode { DEEPSEEK_TOOLS, OPENAI_WEB_SEARCH_OPTIONS, NONE }

/** 结构化流式请求失败原因分类，驱动 [RequestFallbacks] 精确执行单轮能力降级或失效附件重传。 */
sealed class AiFailureKind {
    data object Generic : AiFailureKind()
    data object MissingCurrentAttachments : AiFailureKind()
    data object InterruptedStream : AiFailureKind()
    data object Input32kLimit : AiFailureKind()
    data object OpenAISearchRejected : AiFailureKind()
    data object OpenAIThinkingRejected : AiFailureKind()
    data object OpenAIFileBlockRejected : AiFailureKind()
    data object OpenAIFilesEndpointUnsupported : AiFailureKind()
    data object UnsupportedFileType : AiFailureKind()
    data object ModelUnavailable : AiFailureKind()
    data class TooManyImages(val reportedCap: Int) : AiFailureKind()
    data class UnsupportedImage(val messageIndex: Int, val blockIndex: Int) : AiFailureKind()
    data class InvalidatedFiles(val fileIds: Set<String>) : AiFailureKind()
}

/** 携带 HTTP 状态码、流内网关状态码、结构化失败类别与体积超限标记的模型调用异常。 */
class AiStreamException(
    message: String,
    val httpStatus: Int = 0,
    val kind: AiFailureKind = AiFailureKind.Generic,
    // A gateway can write a status inside an already accepted stream. Never retry it as an HTTP rejection.
    val gatewayStatus: Int? = null,
    val sizeRejected: Boolean = InputRejections.rejectsSize(httpStatus, message, kind == AiFailureKind.Input32kLimit),
    val rejectedBytes: Long? = null,
    val quotaRejected: Boolean = false,
) : Exception(message)

/** Only the wire writer can prove that a failed model request never sent its body. */
internal class StreamNotSent(cause: java.io.IOException) : java.io.IOException(cause.message, cause)
