package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.TextCitation
import org.json.JSONObject

internal object AnthropicStreamDecoder {
    fun decode(stream: java.io.InputStream, wantsTitle: Boolean, emit: (StreamEvent) -> Unit) {
        var gotStopReason = false
        var lastStopReason: String? = null

        fun receive(event: String, obj: JSONObject?) {
            if (obj == null) {
                stream.expectResponseEnd()
                if (!gotStopReason) emit(StreamEvent.Meta(stopReason = "end_turn"))
                gotStopReason = true
                return
            }
            val type = obj.optString("type", event)
            when (type) {
                "message_start" -> {
                    obj.optJSONObject("message")?.optJSONObject("usage")?.let { u ->
                        val inp = u.optInt("input_tokens", 0) + u.optInt("cache_creation_input_tokens", 0) + u.optInt("cache_read_input_tokens", 0)
                        val cached = if (u.has("cache_read_input_tokens") && !u.isNull("cache_read_input_tokens")) {
                            u.optInt("cache_read_input_tokens", 0).takeIf { it > 0 || inp > 0 }
                        } else null
                        val out = if (u.has("output_tokens") && !u.isNull("output_tokens")) u.optInt("output_tokens") else null
                        emit(StreamEvent.Usage(inp.takeIf { it > 0 }, out, cached))
                    }
                }
                "content_block_start" -> {
                    val idx = obj.optInt("index", 0)
                    val cb = obj.optJSONObject("content_block") ?: return
                    val block = parseAnthropicContentBlock(cb)
                    if (block != null) {
                        emit(StreamEvent.BlockStart(idx, block))
                    } else if (cb.optString("type") == "tool_use") {
                        emit(StreamEvent.DisablePrefix)
                    }
                }
                "content_block_delta" -> {
                    val idx = obj.optInt("index", 0)
                    val delta = obj.optJSONObject("delta") ?: return
                    when (delta.optString("type")) {
                        "text_delta" -> delta.optString("text", "").takeIf { it.isNotEmpty() }?.let {
                            emit(StreamEvent.TextDelta(idx, it))
                        }
                        "thinking_delta" -> delta.optString("thinking", "").takeIf { it.isNotEmpty() }?.let {
                            emit(StreamEvent.ThinkingDelta(idx, it))
                        }
                        "signature_delta" -> delta.optString("signature", "").takeIf { it.isNotEmpty() }?.let {
                            emit(StreamEvent.SignatureDelta(idx, it))
                        }
                        "citations_delta" -> delta.optJSONObject("citation")?.let { c ->
                            val cUrl = c.optString("url", "").trim()
                            if (cUrl.isNotEmpty()) {
                                emit(
                                    StreamEvent.CitationDelta(
                                        idx,
                                        TextCitation(
                                            url = cUrl,
                                            title = c.optNullable("title"),
                                            citedText = c.optNullable("cited_text"),
                                        )
                                    )
                                )
                            }
                        }
                    }
                }
                "content_block_stop" -> {
                    emit(StreamEvent.BlockStop(obj.optInt("index", 0)))
                }
                "message_delta" -> {
                    obj.optJSONObject("usage")?.let { u ->
                        val inp = u.optInt("input_tokens", 0) + u.optInt("cache_creation_input_tokens", 0) + u.optInt("cache_read_input_tokens", 0)
                        val cached = if (u.has("cache_read_input_tokens") && !u.isNull("cache_read_input_tokens")) {
                            u.optInt("cache_read_input_tokens", 0).takeIf { it > 0 || inp > 0 }
                        } else null
                        val out = if (u.has("output_tokens") && !u.isNull("output_tokens")) u.optInt("output_tokens") else null
                        emit(StreamEvent.Usage(inp.takeIf { it > 0 }, out, cached))
                    }
                    obj.optJSONObject("delta")?.let { d ->
                        val stopReason = d.optNullable("stop_reason")
                        if (stopReason != null) {
                            gotStopReason = true
                            lastStopReason = stopReason
                        }
                        val title = d.optNullable("title")?.takeIf {
                            wantsTitle && (lastStopReason == null || lastStopReason == "end_turn" || lastStopReason == "max_tokens")
                        }
                        if (stopReason != null || title != null) {
                            emit(StreamEvent.Meta(stopReason = stopReason, title = title))
                        }
                    }
                }
                "message_stop" -> {
                    stream.expectResponseEnd()
                    if (!gotStopReason) {
                        gotStopReason = true
                        emit(StreamEvent.Meta(stopReason = "end_turn"))
                    }
                }
            }
        }

        readStreamFrames(stream, ::receive)
        if (!gotStopReason) {
            throw AiStreamException("连接意外中断，未能完整接收回复。", kind = AiFailureKind.InterruptedStream)
        }
    }
}
