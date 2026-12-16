package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import okhttp3.Response
import org.json.JSONObject

private const val ERROR_BYTES = 64 * 1024

/** Never treat the first half of an oversized rejection as an unambiguous instruction to retry. */
internal fun Response.rejectionBody(): String {
    val body = peekBody(ERROR_BYTES + 1L)
    return body.use { if (it.contentLength() > ERROR_BYTES) "" else it.string() }
}

private val sizePattern = Regex("context[_ ]length|input too long|too many tokens|maximum context|上下文超限", RegexOption.IGNORE_CASE)

private val imagePosition = Regex("""\bmessages\.(\d+)\.content\.(\d+)(?=[:.\s]|$)""", RegexOption.IGNORE_CASE)
private val imageFailure = Regex(
    """unsupported image|invalid image|image is too large|image too large|too large to process""",
    RegexOption.IGNORE_CASE,
)

internal fun sizeRejection(status: Int, kind: AiFailureKind, detail: String): Boolean =
    status == 413 || ((status == 400 || status == 422) && (kind == AiFailureKind.Input32kLimit || sizePattern.containsMatchIn(detail)))

/** Only explicit input rejections can renegotiate a paid request. Parse provider diagnostics
 * locally and return safe categories. Never commit a reflected request body to history. */
internal fun classifyHttpError(status: Int, rawBody: String, protocol: ApiProtocol): AiStreamException {
    val rawMsg = if (rawBody.length > ERROR_BYTES) "" else extractRawErrorMessage(rawBody)
    val inputRejected = status == 400 || status == 422
    if (inputRejected && Regex("""user input too long.*exceeds max 32768 tokens""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
        return AiStreamException("当前输入超出 32K 上下文限制", status, AiFailureKind.Input32kLimit)
    }
    if (inputRejected) Regex("""Too many images:\s*max\s+(\d+)\s+images""", RegexOption.IGNORE_CASE).find(rawMsg)?.let { m ->
        val cap = m.groupValues[1].toIntOrNull()
        if (cap != null && cap >= 0) return AiStreamException("本次请求的图片数量超过渠道上限", status, AiFailureKind.TooManyImages(cap))
    }
    if (inputRejected && imageFailure.containsMatchIn(rawMsg)) {
        val point = imagePosition.findAll(rawMsg).singleOrNull()
            ?.takeUnless { imagePosition.findAll(rawBody).drop(1).any() }
        val mi = point?.groupValues?.get(1)?.toIntOrNull()
        val bi = point?.groupValues?.get(2)?.toIntOrNull()
        if (mi != null && bi != null) {
            return AiStreamException("当前渠道无法识别其中一张图片", status, AiFailureKind.UnsupportedImage(mi, bi))
        }
        return AiStreamException("渠道未明确指出异常图片，请检查本轮附件", status)
    }
    if (inputRejected) {
        if (Regex("""file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id""", RegexOption.IGNORE_CASE)
                .containsMatchIn(rawMsg)
        ) {
            val ids = Regex("""file-(?:api|rk)-[\w-]+|\bfile-[a-zA-Z0-9_-]{12,}\b""")
                .findAll(rawMsg).map { it.value }.toSet()
            return AiStreamException("附件引用已失效，请检查本地原件后重试", status, AiFailureKind.InvalidatedFiles(ids))
        }
        if (protocol == ApiProtocol.OPENAI) {
            if (Regex("""web_search_options|deepseek_web_search|deepseek_read_url|unknown.*tool|tools.*not supported""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
                return AiStreamException("当前渠道不支持请求的搜索工具", status, AiFailureKind.OpenAISearchRejected)
            }
            if (Regex("""unknown.*thinking|unrecognized.*thinking|thinking.*not supported""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
                return AiStreamException("当前渠道不支持所选思考模式", status, AiFailureKind.OpenAIThinkingRejected)
            }
            if (Regex("""type.*file.*not supported|invalid.*file_id|file_id.*required""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
                return AiStreamException("当前渠道不支持附件引用", status, AiFailureKind.OpenAIFileBlockRejected)
            }
        }
    }

    val friendly = when {
        status == 401 -> "API Key 无效或已过期，请检查后重试"
        status == 402 -> "账户余额不足，请充值后重试"
        status == 413 -> "文件体积超过服务端限制（HTTP 413），请压缩或精简后重试"
        status == 429 -> "请求过于频繁（HTTP 429），请稍后再试"
        status >= 500 -> "服务器繁忙（HTTP $status），请稍后再试"
        Regex("""User file count limit exceeded.*?limit (\d+)""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg) -> {
            val lim = Regex("""limit (\d+)""", RegexOption.IGNORE_CASE).find(rawMsg)?.groupValues?.get(1) ?: ""
            "服务端文件数量已达上限（最多 $lim 个），请清理旧文件后重试"
        }
        Regex("""User storage quota exceeded.*?limit ([\d.]+) GB""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg) -> {
            val lim = Regex("""limit ([\d.]+) GB""", RegexOption.IGNORE_CASE).find(rawMsg)?.groupValues?.get(1) ?: ""
            "服务端文件存储空间已满（上限 $lim GB）"
        }
        Regex("""You have uploaded an (?:unsupported|invalid) (?:file|image)|The image is too large to process|password-protected|Failed to recognize the file""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg) -> {
            "文件格式不受支持或无法解析（可能已加密或图片过大）"
        }
        sizeRejection(status, AiFailureKind.Generic, rawMsg) -> "当前输入超出上下文上限，请缩短输入或压缩后再试"
        status == 403 -> "当前账户未获得请求权限（HTTP 403）"
        status == 404 -> "未找到请求的接口或模型（HTTP 404）"
        status == 400 || status == 422 -> "服务端拒绝了请求参数，请检查模型和附件（HTTP $status）"
        else -> "请求失败（HTTP $status）"
    }
    return AiStreamException(friendly, status, sizeRejected = sizeRejection(status, AiFailureKind.Generic, rawMsg))
}

private fun extractRawErrorMessage(raw: String): String {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return ""
    return runCatching {
        val obj = JSONObject(trimmed)
        val errObj = obj.optJSONObject("error")
        errObj?.optString("message")?.takeIf { it.isNotBlank() }
            ?: obj.optString("message").takeIf { it.isNotBlank() }
            ?: obj.optString("error").takeIf { it.isNotBlank() }
            ?: trimmed
    }.getOrDefault(if (trimmed.startsWith("{") || trimmed.startsWith("[")) "" else trimmed)
}
