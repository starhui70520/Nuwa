package com.rankchord.nuwa.nativeapp.network

/**
 * 模块职责：上游模型网关 HTTP 参数校验拒收（400 / 413 / 422）的纯净判定策略。
 * 调用链与依赖：被 [ProviderErrors]、[StreamChatParams] 与 [StreamContract] 调用。
 * 核心约束：唯有明确的流前参数/体积校验拒收才允许客户端裁剪参数（如剥离 `stream_options.include_usage` 或触发压缩分片）后重发计费请求；
 * 5xx 网关超时或中途断流绝不可误判为输入拒收。
 */
internal object InputRejections {
    private val sizePattern = Regex("context[_ ]length|input too long|too many tokens|maximum context|上下文超限", RegexOption.IGNORE_CASE)

    /** 判断 HTTP 状态码是否属于客户端请求参数校验错误（400 或 422）。 */
    fun isParameterError(status: Int) = status == 400 || status == 422

    /** 判断响应是否为上下文长度或请求体体积超限拒收。 */
    fun rejectsSize(status: Int, detail: String, input32k: Boolean = false): Boolean =
        status == 413 || (isParameterError(status) && (input32k || sizePattern.containsMatchIn(detail)))

    /** 判断第三方 OpenAI 兼容网关是否因不支持 `stream_options.include_usage` 而在流开始前明确拒收请求。 */
    fun rejectsUsage(status: Int, error: String): Boolean {
        if (!isParameterError(status)) return false
        val message = error.take(4096).lowercase()
        return ("stream_options" in message || "include_usage" in message) &&
            listOf("unsupported", "not supported", "unknown parameter", "unrecognized", "extra inputs", "not permitted",
                "not allowed", "unexpected", "不支持", "未知参数").any { it in message }
    }
}
