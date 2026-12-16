package com.rankchord.nuwa.nativeapp.network

import org.json.JSONException
import org.json.JSONObject
import org.json.JSONTokener
import java.io.BufferedReader
import java.io.InputStream
import java.io.InputStreamReader
import java.nio.charset.CharacterCodingException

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
        if (name == "error") throw ProviderRequests.gatewayError(raw)
        when {
            raw.isEmpty() || raw.equals("ping", true) || raw.equals("keep-alive", true) -> return
            raw == "[DONE]" -> accept(name, null)
            else -> {
                val obj = parseStreamFrame(raw)
                if (obj.optString("type") == "error" || !obj.isNull("error") && obj.opt("error") != false) {
                    // A proxy can echo user input, credentials or internal request diagnostics.
                    // Do not display or persist its raw response. This is not a retryable HTTP rejection.
                    throw ProviderRequests.gatewayError("")
                }
                accept(name, obj)
            }
        }
    }
    try {
        BufferedReader(InputStreamReader(stream, Charsets.UTF_8.newDecoder())).use { reader ->
            var first = true
            while (true) {
                val rawLine = reader.readLine() ?: break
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
                            data.append(payload)
                        }
                    }
                }
            }
            flush()
        }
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

private fun damagedFrame() =
    AiStreamException("回复中有无法读取的片段，请重试。", kind = AiFailureKind.InterruptedStream)

internal fun JSONObject.optNullable(key: String): String? =
    if (!has(key) || isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }
