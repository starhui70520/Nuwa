package com.rankchord.nuwa.nativeapp.network

import org.json.JSONException
import org.json.JSONObject
import org.json.JSONTokener
import java.io.InputStream
import java.io.InputStreamReader
import java.nio.charset.CharacterCodingException

// Cap both a single line and the concatenation of multiline data before building JSON.
internal const val MAX_FRAME_CHARS = 4 * 1024 * 1024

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

/** All protocols use the same wire framing, including a final frame without a blank line.
 * The decoder for each provider still owns the meaning of its completion marker. */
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

internal fun JSONObject.optNullable(key: String): String? =
    if (!has(key) || isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }
