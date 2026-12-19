package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONObject
import java.util.Locale

/**
 * 模块职责：Google Gemini `:streamGenerateContent?alt=sse` 流式响应解码器。
 * 调用链与依赖：由 [AiStreamClient.parseGeminiSse] 调用，依赖 [readStreamFrames] 与 [expectResponseEnd]。
 * 核心约束：
 * 1. 按 `candidates[0].content.parts[*]` 中的布尔标志 `thought == true` 动态切分思考块与正文块；输出 Token 数需合并 `candidatesTokenCount + thoughtsTokenCount`。
 * 2. 跨帧去重收集 `groundingMetadata` 中的 `webSearchQueries` 与 `groundingChunks.web`，在流正常结束时合成为统一的 [StreamEvent.PrependToolBlocks] 搜索结果块，使 UI 搜索卡片与 DeepSeek/OpenAI 体验一致。
 * 3. `promptFeedback.blockReason` 或安全类 `finishReason`（`SAFETY`、`RECITATION` 等）统一映射为 `stopReason = "refusal"`；未收到合法完成标记即断开时抛出 `InterruptedStream`。
 */
internal object GeminiStreamDecoder {
    /** 解码 Gemini SSE 输入流并向 [emit] 输出归一化 [StreamEvent]。 */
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
                    for (i in 0 until qa.length()) {
                        qa.optNullableString(i)?.trim()?.takeIf { it.isNotEmpty() }?.let { queries.add(it) }
                    }
                }
                gm.optJSONArray("groundingChunks")?.let { ca ->
                    for (i in 0 until ca.length()) {
                        val web = ca.optJSONObject(i)?.optJSONObject("web") ?: continue
                        val u = web.optNullable("uri")?.trim().orEmpty()
                        if (u.isNotEmpty()) {
                            val title = web.optNullable("title")?.takeIf { it.isNotBlank() } ?: u
                            results.putIfAbsent(u, WebSearchResultItem(url = u, title = title))
                        }
                    }
                }
            }
            cand.optJSONObject("content")?.optJSONArray("parts")?.let { parts ->
                for (i in 0 until parts.length()) {
                    val p = parts.optJSONObject(i) ?: continue
                    val text = p.optNullable("text").orEmpty()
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
                ?.trim()
                ?.takeUnless { it.isEmpty() || it.equals("FINISH_REASON_UNSPECIFIED", ignoreCase = true) }
            if (fin != null) {
                val mapped = when (fin.uppercase(Locale.ROOT)) {
                    "STOP",
                    "OTHER",
                    "LANGUAGE",
                    -> "end_turn"
                    "MAX_TOKENS" -> "max_tokens"
                    "SAFETY",
                    "RECITATION",
                    "BLOCKLIST",
                    "PROHIBITED_CONTENT",
                    "SPII",
                    "IMAGE_SAFETY",
                    "IMAGE_PROHIBITED_CONTENT",
                    "IMAGE_RECITATION",
                    -> "refusal"
                    else -> {
                        closeThinking()
                        closeText()
                        throw AiStreamException(
                            "模型响应异常终止，未能完整接收回复。",
                            kind = AiFailureKind.InterruptedStream,
                        )
                    }
                }
                stream.expectResponseEnd(definitive = false)
                finished = true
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
