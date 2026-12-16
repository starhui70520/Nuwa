package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONObject

internal object GeminiStreamDecoder {
    fun decode(stream: java.io.InputStream, emit: (StreamEvent) -> Unit) {
        var finished = false
        var nextBlockIdx = 0
        var activeThinkingIdx: Int? = null
        var activeTextIdx: Int? = null
        val queries = LinkedHashSet<String>()
        val results = LinkedHashMap<String, WebSearchResultItem>()

        fun closeThinking() {
            activeThinkingIdx?.let { emit(StreamEvent.BlockStop(it)); activeThinkingIdx = null }
        }
        fun closeText() {
            activeTextIdx?.let { emit(StreamEvent.BlockStop(it)); activeTextIdx = null }
        }

        fun receive(obj: JSONObject) {
            obj.optJSONObject("usageMetadata")?.let { u ->
                val inp = u.optInt("promptTokenCount", 0).takeIf { it > 0 }
                val cached = u.optInt("cachedContentTokenCount", 0).takeIf { it > 0 }
                val out = (u.optInt("candidatesTokenCount", 0) + u.optInt("thoughtsTokenCount", 0)).takeIf { it > 0 }
                emit(StreamEvent.Usage(inp, out, cached))
            }
            val blockReason = obj.optJSONObject("promptFeedback")?.optNullable("blockReason")
            if (blockReason != null) {
                finished = true
                emit(StreamEvent.Meta(stopReason = "refusal"))
                return
            }
            val cand = obj.optJSONArray("candidates")?.optJSONObject(0) ?: return
            cand.optJSONObject("groundingMetadata")?.let { gm ->
                gm.optJSONArray("webSearchQueries")?.let { qa ->
                    for (i in 0 until qa.length()) qa.optString(i).trim().takeIf { it.isNotEmpty() }?.let { queries.add(it) }
                }
                gm.optJSONArray("groundingChunks")?.let { ca ->
                    for (i in 0 until ca.length()) {
                        val web = ca.optJSONObject(i)?.optJSONObject("web") ?: continue
                        val u = web.optString("uri", "").trim()
                        if (u.isNotEmpty()) {
                            results.putIfAbsent(u, WebSearchResultItem(url = u, title = web.optString("title", u).ifBlank { u }))
                        }
                    }
                }
            }
            cand.optJSONObject("content")?.optJSONArray("parts")?.let { parts ->
                for (i in 0 until parts.length()) {
                    val p = parts.optJSONObject(i) ?: continue
                    val text = p.optString("text", "")
                    if (text.isEmpty()) continue
                    if (p.optBoolean("thought", false)) {
                        closeText()
                        if (activeThinkingIdx == null) {
                            activeThinkingIdx = nextBlockIdx++
                            emit(StreamEvent.BlockStart(activeThinkingIdx!!, ReplyBlock.Thinking(startedAtMs = System.currentTimeMillis())))
                        }
                        emit(StreamEvent.ThinkingDelta(activeThinkingIdx!!, text))
                    } else {
                        closeThinking()
                        if (activeTextIdx == null) {
                            activeTextIdx = nextBlockIdx++
                            emit(StreamEvent.BlockStart(activeTextIdx!!, ReplyBlock.Text()))
                        }
                        emit(StreamEvent.TextDelta(activeTextIdx!!, text))
                    }
                }
            }
            val fin = cand.optNullable("finishReason")
            if (fin != null) {
                stream.expectResponseEnd(definitive = false)
                finished = true
                val mapped = when (fin) {
                    "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY" -> "refusal"
                    "MAX_TOKENS" -> "max_tokens"
                    "STOP" -> "end_turn"
                    else -> throw AiStreamException("模型未能正常完成回复", kind = AiFailureKind.InterruptedStream)
                }
                emit(StreamEvent.Meta(stopReason = mapped))
            }
        }

        readStreamFrames(stream) { _, data -> if (data != null) receive(data) }
        closeThinking()
        closeText()
        if (!finished) throw AiStreamException("连接意外中断，未能完整接收回复。", kind = AiFailureKind.InterruptedStream)
        if (queries.isNotEmpty() || results.isNotEmpty()) {
            val tid = "srvtoolu_gemini_search_0"
            emit(
                StreamEvent.PrependToolBlocks(
                    listOf(
                        ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "search", "search", queries.toList())),
                        ReplyBlock.WebSearchResult(toolUseId = tid, kind = "search", items = results.values.toList()),
                    )
                )
            )
        }
    }
}
