package com.rankchord.nuwa.nativeapp.network

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import org.json.JSONTokener
import java.io.InputStream
import java.io.InputStreamReader
import java.nio.charset.CharacterCodingException

/**
 * 模块职责：三大流式协议共享的底层 SSE（Server-Sent Events）行帧解析器、单帧内存防护上限与流内网关错误脱敏拦截器。
 * 调用链与依赖：被 [AnthropicStreamDecoder]、[OpenAIStreamDecoder] 与 [GeminiStreamDecoder] 统一调用。
 * 核心约束：
 * 1. 单行及多行拼接 `data:` 帧总长度严格封顶 4M 字符（`MAX_FRAME_CHARS`），且使用 `CodingErrorAction.REPORT` 的严格 UTF-8 解码器，遇到超长畸形帧或非法字节序列立即抛出 `InterruptedStream` 防止 OOM。
 * 2. 兼容 `\r\n`、`\r`、`\n` 换行、首行 UTF-8 BOM、无空行紧邻尾随的 `data: [DONE]` 以及无尾部空行的最末帧。
 * 3. 若帧 `event: error` 或 JSON 顶层含 `type=="error"` / 非假 `error` 字段，一律拦截并转换为不含代理回显原文的 `gatewayError`（设置 `gatewayStatus`，严禁回显可能夹带密钥或隐私的原始代理报错，且禁止触发计费重发）。
 */
// Cap both a single line and the concatenation of multiline data before building JSON.
internal const val MAX_FRAME_CHARS = 4 * 1024 * 1024

/** 按 8KB 字符缓冲块流式切分 UTF-8 行，严格执行单行 `MAX_FRAME_CHARS` 上界检查。 */
private inline fun InputStream.forEachStreamLine(consume: (String) -> Unit) {
    InputStreamReader(this, Charsets.UTF_8.newDecoder()).use { reader ->
        val chars = CharArray(8192)
        val line = StringBuilder()
        var cr = false
        while (true) {
            val count = reader.read(chars)
            if (count == -1) break
            var start = 0
            for (i in 0 until count) {
                val c = chars[i]
                if (c == '\n' || c == '\r') {
                    if (line.length + i - start > MAX_FRAME_CHARS) throw damagedFrame()
                    if (c != '\n' || !cr) consume(line.append(chars, start, i - start).toString())
                    line.setLength(0)
                    start = i + 1
                }
                cr = c == '\r'
            }
            if (line.length + count - start > MAX_FRAME_CHARS) throw damagedFrame()
            line.append(chars, start, count - start)
        }
        if (line.isNotEmpty()) consume(line.toString())
    }
}

/**
 * 读取并拼装 SSE 事件流，跳过心跳帧（`ping` / `keep-alive`），遇到 `[DONE]` 向回调传递 `data = null`，其余帧严格校验为单一完整 [JSONObject]。
 */
internal fun readStreamFrames(stream: InputStream, accept: (event: String, data: JSONObject?) -> Unit) {
    var event = ""
    val data = StringBuilder()
    fun flush() {
        val name = event
        val raw = data.toString().trim()
        event = ""
        data.setLength(0)
        if (name == "error") throw gatewayError(raw)
        when {
            raw.isEmpty() || raw.equals("ping", true) || raw.equals("keep-alive", true) -> return
            raw == "[DONE]" -> accept(name, null)
            else -> {
                val obj = parseStreamFrame(raw)
                if (obj.optString("type") == "error" || !obj.isNull("error") && obj.opt("error") != false) {
                    // A proxy can echo user input, credentials or internal request diagnostics.
                    // Do not display or persist its raw response. This is not a retryable HTTP rejection.
                    throw gatewayError("")
                }
                accept(name, obj)
            }
        }
    }
    try {
        var first = true
        stream.forEachStreamLine { rawLine ->
            val line = if (first) rawLine.removePrefix("\uFEFF") else rawLine
            first = false
            when {
                line.isEmpty() -> flush()
                line.startsWith("event:") -> event = line.substring(6).trim()
                line.startsWith("data:") -> {
                    val payload = line.substring(5).removePrefix(" ")
                    if (payload.trim() == "[DONE]") {
                        // Some gateways append this line to the last JSON without a separator.
                        flush()
                        accept("", null)
                    } else {
                        if (data.isNotEmpty()) data.append('\n')
                        if (data.length + payload.length > MAX_FRAME_CHARS) throw damagedFrame()
                        data.append(payload)
                    }
                }
            }
        }
        flush()
    } catch (_: CharacterCodingException) {
        throw damagedFrame()
    }
}

private fun parseStreamFrame(raw: String): JSONObject = try {
    val parser = JSONTokener(raw)
    val obj = parser.nextValue() as? JSONObject ?: throw damagedFrame()
    if (parser.nextClean() != '\u0000') throw damagedFrame()
    obj
} catch (_: JSONException) {
    throw damagedFrame()
}

/** Gateways occasionally send plain status lines as an SSE error. Never echo a raw proxy response. */
private fun gatewayError(raw: String): AiStreamException {
    val status = Regex("""^(?:HTTP/\d(?:\.\d)?\s+)?([45]\d{2})\b""", RegexOption.IGNORE_CASE)
        .find(raw)?.groupValues?.get(1)
    val message = if (status != null) "流式请求失败（HTTP $status）" else "流式服务返回错误，请稍后重试。"
    return AiStreamException(message, gatewayStatus = status?.toIntOrNull())
}

private fun damagedFrame() =
    AiStreamException("回复中有无法读取的片段，请重试。", kind = AiFailureKind.InterruptedStream)

/** 安全读取 JSON 可空非空串字段：不存在、`null`、嵌套对象/数组或空字符串时返回 `null`。 */
internal fun JSONObject.optNullable(key: String): String? {
    if (!has(key) || isNull(key)) return null
    val raw = opt(key)
    if (raw is JSONObject || raw is JSONArray) return null
    return raw?.toString()?.takeIf { it.isNotEmpty() }
}

/** 安全读取 JSON 数组指定下标的非空字符串元素：越界、`null`、嵌套对象/数组或空字符串时返回 `null`。 */
internal fun JSONArray.optNullableString(index: Int): String? {
    if (index < 0 || index >= length() || isNull(index)) return null
    val raw = opt(index)
    if (raw is JSONObject || raw is JSONArray) return null
    return raw?.toString()?.takeIf { it.isNotEmpty() }
}
