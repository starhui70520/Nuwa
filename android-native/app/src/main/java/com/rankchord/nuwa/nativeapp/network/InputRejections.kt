package com.rankchord.nuwa.nativeapp.network

/** Only an explicit HTTP input rejection can justify changing and resending the request. */
internal object InputRejections {
    private val sizePattern = Regex("context[_ ]length|input too long|too many tokens|maximum context|上下文超限", RegexOption.IGNORE_CASE)

    fun isParameterError(status: Int) = status == 400 || status == 422

    fun rejectsSize(status: Int, detail: String, input32k: Boolean = false): Boolean =
        status == 413 || (isParameterError(status) && (input32k || sizePattern.containsMatchIn(detail)))

    /** Accept a compatibility retry only for an explicit parameter validation failure before streaming. */
    fun rejectsUsage(status: Int, error: String): Boolean {
        if (!isParameterError(status)) return false
        val message = error.take(4096).lowercase()
        return ("stream_options" in message || "include_usage" in message) &&
            listOf("unsupported", "not supported", "unknown parameter", "unrecognized", "extra inputs", "not permitted",
                "not allowed", "unexpected", "不支持", "未知参数").any { it in message }
    }
}
