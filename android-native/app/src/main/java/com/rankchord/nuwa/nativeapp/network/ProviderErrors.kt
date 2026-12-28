package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import okhttp3.Response
import org.json.JSONObject

/**
 * 模块职责：上游模型网关 HTTP 错误响应的安全定界读取（[rejectionBody]）与结构化错误分类映射器（[classifyHttpError]）。
 * 调用链与依赖：被 [AiStreamClient] 在验证密钥、上传文件与三协议流式请求遇到非 2xx 响应时调用，产出携带精确 [AiFailureKind] 的 [AiStreamException]，供 [RequestFallbacks] 决定是否降级协商重试。
 * 核心约束：
 * 1. 拒收报文最多窥探 64 KiB（`ERROR_BYTES`）；超过 64 KiB 的畸形响应直接视为空报文而非截断解析前一半，防止把不完整报文误判为可重试参数指令。
 * 2. 严禁将网关回显的原始响应体直接拼入面向用户展示或落盘进历史会话的异常文本（网关可能回显用户隐私输入或代理内部凭据），仅本地正则提取安全失败类别与限额数字。
 */
private const val ERROR_BYTES = 64 * 1024

/** 安全窥探最多 64 KiB 的 HTTP 错误响应体；超限时直接返回空字符串以拒绝截断歧义。 */
internal fun Response.rejectionBody(): String {
    val body = peekBody(ERROR_BYTES + 1L)
    return body.use { if (it.contentLength() > ERROR_BYTES) "" else it.string() }
}

private val imagePosition = Regex("""\bmessages\.(\d+)\.content\.(\d+)(?=[:.\s]|$)""", RegexOption.IGNORE_CASE)
private val imageFailure = Regex(
    """unsupported image|invalid image|image is too large|image too large|too large to process""",
    RegexOption.IGNORE_CASE,
)

private val unsupportedFileCodes = setOf(
    "unsupported_file_type",
    "invalid_file_type",
    "unsupported_media_type",
    "empty_file",
)
private val unsupportedFilePattern = Regex(
    """unsupported_file_type|unsupported file format|you have uploaded an (?:unsupported|invalid) file|failed to recognize the file|password-protected|empty_file|uploaded file is empty""",
    RegexOption.IGNORE_CASE,
)
private val openAIFilesEndpointUnsupportedPattern = Regex(
    """(?:files?\s+endpoint|/v\d+/files|file\s+upload|multipart).*(?:not\s+supported|unsupported|not\s+implemented|not\s+found|disabled)|unsupported\s+(?:endpoint|path|route).*/files""",
    RegexOption.IGNORE_CASE,
)
private val quotaCodes = setOf(
    "insufficient_quota", "insufficient_balance", "insufficient_credits", "balance_insufficient",
    "quota_exceeded", "daily_quota_exceeded", "credit_balance_too_low", "billing_hard_limit_reached",
)
private val quotaMessage = Regex(
    """insufficient (?:account )?(?:balance|credits|quota)|credit balance is too low|daily quota (?:is )?(?:exhausted|exceeded)|余额不足|(?:今日|每日|账户|剩余)(?:赠金|额度|配额)(?:不足|已用完|已耗尽)""",
    RegexOption.IGNORE_CASE,
)
private val modelUnavailableCodes = setOf(
    "model_not_available",
    "model_not_found",
)
private val modelUnavailablePattern = Regex(
    """model_not_available|model_not_found|not included in an active package|model\s+(?:is\s+)?not\s+(?:available|found|supported|allowed|enabled)|unknown\s+model|invalid\s+model|does not exist.*model|model.*does not exist""",
    RegexOption.IGNORE_CASE,
)

/**
 * 解析 HTTP 状态码与上游错误 JSON，识别 32K 限制、图片超数、特定位置坏图、失效 `file_id`、单文件格式拒收及 OpenAI 工具/思考/文件块不支持等可协商类型，并映射为安全的中文提示。
 */
internal fun classifyHttpError(status: Int, rawBody: String, protocol: ApiProtocol): AiStreamException {
    val safeRaw = if (rawBody.length > ERROR_BYTES) "" else rawBody
    val rawMsg = extractRawErrorMessage(safeRaw)
    val rawCode = extractRawErrorCode(safeRaw).lowercase()
    val inputRejected = InputRejections.isParameterError(status)
    if (inputRejected && Regex("""user input too long.*exceeds max 32768 tokens""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
        return AiStreamException("当前输入超出 32K 上下文限制", status, AiFailureKind.Input32kLimit)
    }
    if (inputRejected) Regex("""Too many images:\s*max\s+(\d+)\s+images""", RegexOption.IGNORE_CASE).find(rawMsg)?.let { m ->
        val cap = m.groupValues[1].toIntOrNull()
        if (cap != null && cap >= 0) return AiStreamException("本次请求的图片数量超过渠道上限", status, AiFailureKind.TooManyImages(cap))
    }
    if (inputRejected && imageFailure.containsMatchIn(rawMsg)) {
        val point = imagePosition.findAll(rawMsg).singleOrNull()
            ?.takeUnless { imagePosition.findAll(safeRaw).drop(1).any() }
        val mi = point?.groupValues?.get(1)?.toIntOrNull()
        val bi = point?.groupValues?.get(2)?.toIntOrNull()
        if (mi != null && bi != null) {
            return AiStreamException("当前渠道无法识别其中一张图片", status, AiFailureKind.UnsupportedImage(mi, bi))
        }
        return AiStreamException("渠道未明确指出异常图片，请检查本轮附件", status)
    }
    if (status == 415 || (inputRejected && (rawCode in unsupportedFileCodes || unsupportedFilePattern.containsMatchIn(rawMsg)))) {
        return AiStreamException(
            "当前渠道不支持该文件格式或无法解析，请确认文件编码与类型后重试",
            status,
            AiFailureKind.UnsupportedFileType,
        )
    }
    if (status in setOf(400, 403, 404, 422) && (rawCode in modelUnavailableCodes || modelUnavailablePattern.containsMatchIn(rawMsg))) {
        return AiStreamException(
            "当前渠道暂未开通所选模型（HTTP $status）",
            status,
            AiFailureKind.ModelUnavailable,
        )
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
            if (openAIFilesEndpointUnsupportedPattern.containsMatchIn(rawMsg)) {
                return AiStreamException("当前渠道不支持远程文件上传接口", status, AiFailureKind.OpenAIFilesEndpointUnsupported)
            }
        }
    }

    val quotaRejected = status == 402 || (status in setOf(400, 403, 409, 422) &&
        (rawCode in quotaCodes || quotaMessage.containsMatchIn(rawMsg)))
    val friendly = when {
        status == 401 -> "API Key 无效或已过期，请检查后重试"
        quotaRejected -> "账户余额不足，请充值后重试"
        status == 413 || rawCode == "file_too_large" -> "文件体积超过服务端限制（HTTP $status），请压缩或精简后重试"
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
        InputRejections.rejectsSize(status, rawMsg) -> "当前输入超出上下文上限，请缩短输入或压缩后再试"
        status == 403 -> "当前账户未获得请求权限（HTTP 403）"
        status == 404 -> "未找到请求的接口或模型（HTTP 404）"
        inputRejected -> "服务端拒绝了请求参数，请检查模型和附件（HTTP $status）"
        else -> "请求失败（HTTP $status）"
    }
    return AiStreamException(friendly, status, sizeRejected = InputRejections.rejectsSize(status, rawMsg),
        quotaRejected = quotaRejected)
}

private fun extractRawErrorMessage(raw: String): String {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return ""
    return runCatching {
        val obj = JSONObject(trimmed)
        val errObj = obj.optJSONObject("error")
        errObj?.optNullable("message")?.takeIf { it.isNotBlank() }
            ?: obj.optNullable("message")?.takeIf { it.isNotBlank() }
            ?: obj.optNullable("error")?.takeIf { it.isNotBlank() }
            ?: trimmed
    }.getOrDefault(if (trimmed.startsWith("{") || trimmed.startsWith("[")) "" else trimmed)
}

private fun extractRawErrorCode(raw: String): String {
    val trimmed = raw.trim()
    if (trimmed.isEmpty() || !trimmed.startsWith("{")) return ""
    return runCatching {
        val obj = JSONObject(trimmed)
        val errObj = obj.optJSONObject("error")
        errObj?.optNullable("code")?.takeIf { it.isNotBlank() }
            ?: obj.optNullable("code")?.takeIf { it.isNotBlank() }
            ?: errObj?.optNullable("type")?.takeIf { it.isNotBlank() }
            ?: ""
    }.getOrDefault("")
}
