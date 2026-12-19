package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.TextCitation
import org.json.JSONObject

/**
 * 模块职责：Anthropic Messages API（含官方内置 `web_search_20250305` 与 DeepSeek Anthropic 兼容扩展）SSE 响应流解码器。
 * 调用链与依赖：由 [AiStreamClient.parseAnthropicSse] 调用，依赖 [readStreamFrames]、[parseAnthropicContentBlock] 与 [expectResponseEnd]。
 * 核心约束：
 * 1. 输入 Token 用量需累加 `input_tokens + cache_creation_input_tokens + cache_read_input_tokens` 三部分，以真实反映完整上下文体积。
 * 2. 收到 `message_stop` 或 `[DONE]` 时立即通知 [ResponseEventStream] 启动 500ms 尾部限时排空；若底层流结束时既未收到 `stop_reason` 也未收到结束帧，必须抛出 `AiFailureKind.InterruptedStream` 拒绝把半截断流标记为正常完成。
 * 3. 官方 Anthropic `server_tool_use` 在 `content_block_start` 阶段 `input` 为空对象，通过 `input_json_delta` 流式拼接 `partial_json`，在 `content_block_stop` 解析并回填搜索查询词。
 * 4. 完整保留 `pause_turn`、`stop_sequence` 等服务端 `stop_reason`，且服务端自动生成的会话 `title` 仅在调用方请求了标题（`wantsTitle`）且停止原因为正常完成/暂停/停止序列或达最大 Token 时采纳。
 */
internal object AnthropicStreamDecoder {
    private const val MAX_TOOL_INPUT_JSON_CHARS = 64 * 1024
    private val TITLE_ELIGIBLE_STOP_REASONS = setOf("end_turn", "max_tokens", "pause_turn", "stop_sequence")

    /** 解码 Anthropic SSE 输入流并向 [emit] 顺序推送归一化的 [StreamEvent] 序列。 */
    fun decode(stream: java.io.InputStream, wantsTitle: Boolean, emit: (StreamEvent) -> Unit) {
        var gotStopReason = false
        var lastStopReason: String? = null
        val pendingToolUse = LinkedHashMap<Int, ReplyBlock.ServerToolUse>()
        val pendingToolInputJson = HashMap<Int, StringBuilder>()

        fun flushPendingToolUse(idx: Int) {
            val pending = pendingToolUse.remove(idx) ?: return
            val rawJson = pendingToolInputJson.remove(idx)?.toString()?.trim().orEmpty()
            val inputObj = if (rawJson.isNotEmpty()) runCatching { JSONObject(rawJson) }.getOrNull() else null
            val queries = ArrayList<String>()
            inputObj?.optJSONArray("queries")?.let { qArr ->
                for (i in 0 until qArr.length()) {
                    val q = qArr.optNullableString(i)?.trim().orEmpty()
                    if (q.isNotEmpty() && q !in queries) queries.add(q)
                }
            }
            inputObj?.optNullable("query")?.trim()?.takeIf { it.isNotEmpty() }?.let { q ->
                if (q !in queries) queries.add(q)
            }
            val finalQueries = if (queries.isNotEmpty()) queries else pending.info.queries
            val finalUrl = inputObj?.optNullable("url")?.trim()?.takeIf { it.isNotEmpty() } ?: pending.info.url
            val finalPattern = inputObj?.optNullable("pattern") ?: pending.info.pattern
            val finalAction = inputObj?.optNullable("action")?.trim()?.takeIf { it.isNotEmpty() }
                ?: if (pending.info.name == "deepseek_read_url" || (finalUrl != null && finalQueries.isEmpty())) {
                    "read_link"
                } else {
                    pending.info.action
                }
            val enriched = pending.copy(
                info = pending.info.copy(
                    queries = finalQueries,
                    url = finalUrl,
                    pattern = finalPattern,
                    action = finalAction,
                )
            )
            emit(StreamEvent.BlockStart(idx, enriched))
        }

        fun flushAllPendingToolUses() {
            if (pendingToolUse.isEmpty()) return
            for (idx in pendingToolUse.keys.toList()) {
                flushPendingToolUse(idx)
                emit(StreamEvent.BlockStop(idx))
            }
        }

        fun emitUsageObject(u: JSONObject) {
            val inp = u.optInt("input_tokens", 0) + u.optInt("cache_creation_input_tokens", 0) + u.optInt("cache_read_input_tokens", 0)
            val cached = if (u.has("cache_read_input_tokens") && !u.isNull("cache_read_input_tokens")) {
                u.optInt("cache_read_input_tokens", 0).takeIf { it > 0 || inp > 0 }
            } else null
            val out = if (u.has("output_tokens") && !u.isNull("output_tokens")) u.optInt("output_tokens") else null
            emit(StreamEvent.Usage(inp.takeIf { it > 0 }, out, cached))
        }

        fun receive(event: String, obj: JSONObject?) {
            if (obj == null) {
                flushAllPendingToolUses()
                stream.expectResponseEnd()
                if (!gotStopReason) emit(StreamEvent.Meta(stopReason = "end_turn"))
                gotStopReason = true
                return
            }
            val type = obj.optNullable("type") ?: event
            when (type) {
                "message_start" -> {
                    obj.optJSONObject("message")?.optJSONObject("usage")?.let(::emitUsageObject)
                }
                "content_block_start" -> {
                    val idx = obj.optInt("index", 0)
                    val cb = obj.optJSONObject("content_block") ?: return
                    flushAllPendingToolUses()
                    val block = parseAnthropicContentBlock(cb)
                    if (block is ReplyBlock.ServerToolUse &&
                        block.info.queries.isEmpty() &&
                        block.info.url == null &&
                        block.info.pattern == null
                    ) {
                        pendingToolUse[idx] = block
                        pendingToolInputJson[idx] = StringBuilder()
                    } else if (block != null) {
                        emit(StreamEvent.BlockStart(idx, block))
                    } else if (cb.optNullable("type") == "tool_use") {
                        emit(StreamEvent.DisablePrefix)
                    }
                }
                "content_block_delta" -> {
                    val idx = obj.optInt("index", 0)
                    val delta = obj.optJSONObject("delta") ?: return
                    when (delta.optNullable("type")) {
                        "text_delta" -> delta.optNullable("text")?.let {
                            emit(StreamEvent.TextDelta(idx, it))
                        }
                        "thinking_delta" -> delta.optNullable("thinking")?.let {
                            emit(StreamEvent.ThinkingDelta(idx, it))
                        }
                        "signature_delta" -> delta.optNullable("signature")?.let {
                            emit(StreamEvent.SignatureDelta(idx, it))
                        }
                        "input_json_delta" -> delta.optNullable("partial_json")?.let { part ->
                            pendingToolInputJson[idx]?.let { buf ->
                                if (buf.length < MAX_TOOL_INPUT_JSON_CHARS) {
                                    val takeLen = minOf(part.length, MAX_TOOL_INPUT_JSON_CHARS - buf.length)
                                    buf.append(part, 0, takeLen)
                                }
                            }
                        }
                        "citations_delta" -> delta.optJSONObject("citation")?.let { c ->
                            val cUrl = c.optNullable("url")?.trim().orEmpty()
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
                    val idx = obj.optInt("index", 0)
                    if (idx in pendingToolUse) {
                        flushPendingToolUse(idx)
                    }
                    emit(StreamEvent.BlockStop(idx))
                }
                "message_delta" -> {
                    val d = obj.optJSONObject("delta")
                    (obj.optJSONObject("usage") ?: d?.optJSONObject("usage"))?.let(::emitUsageObject)
                    d?.let {
                        val stopReason = it.optNullable("stop_reason")
                        if (stopReason != null) {
                            gotStopReason = true
                            lastStopReason = stopReason
                        }
                        val title = it.optNullable("title")?.takeIf {
                            wantsTitle && (lastStopReason == null || lastStopReason in TITLE_ELIGIBLE_STOP_REASONS)
                        }
                        if (stopReason != null || title != null) {
                            emit(StreamEvent.Meta(stopReason = stopReason, title = title))
                        }
                    }
                }
                "message_stop" -> {
                    flushAllPendingToolUses()
                    stream.expectResponseEnd()
                    if (!gotStopReason) {
                        gotStopReason = true
                        emit(StreamEvent.Meta(stopReason = "end_turn"))
                    }
                }
            }
        }

        readStreamFrames(stream, ::receive)
        flushAllPendingToolUses()
        if (!gotStopReason) {
            throw AiStreamException("连接意外中断，未能完整接收回复。", kind = AiFailureKind.InterruptedStream)
        }
    }
}
