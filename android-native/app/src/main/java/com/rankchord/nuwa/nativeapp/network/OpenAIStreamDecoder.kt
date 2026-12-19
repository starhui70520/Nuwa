package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONArray
import org.json.JSONObject

/**
 * 模块职责：OpenAI Chat Completions（兼容官方 OpenAI、DeepSeek OpenAI 协议、RankAI 及各类中转网关）SSE 响应流解码器。
 * 调用链与依赖：由 [AiStreamClient.parseOpenAISse] 调用，依赖 [readStreamFrames]、[parseAnthropicContentBlock] 与 [expectResponseEnd]。
 * 核心约束：
 * 1. 自动识别并切换 `delta.reasoning_content` / `delta.reasoning` 思考块与 `delta.content` 正文块的开闭生命周期，确保与 Anthropic 多内容块模型 1:1 对齐。
 * 2. 兼容多种联网搜索扩展格式：`server_tool_event`（含内嵌 Anthropic `content_block` 或 `call` 结构）、`delta.server_tool_calls`、OpenAI `delta.annotations.url_citation` 以及顶层 `search_results`/`citations`；若工具或兜底信源在正文开始输出之后才到达，统一通过 [StreamEvent.PrependToolBlocks] 前置插入以保持 UI 披露顺序稳定。
 * 3. 收到 `finish_reason` 时开启 1,500ms 宽限排空（等待随后可能独立到达的 `include_usage` 帧），收到 `[DONE]` 时收紧为 500ms；无任何完成标记即 EOF 时抛出 `InterruptedStream`。
 */
internal object OpenAIStreamDecoder {
    private fun openAIUsage(usage: JSONObject): StreamEvent.Usage {
        val cached = usage.optJSONObject("prompt_tokens_details")?.count("cached_tokens")
            ?: usage.count("prompt_cache_hit_tokens")
        return StreamEvent.Usage(usage.count("prompt_tokens"), usage.count("completion_tokens"), cached)
    }

    private fun JSONObject.count(name: String): Int? {
        val value = opt(name)
        if (value !is Number && value !is String) return null
        return value.toString().toIntOrNull()?.takeIf { it >= 0 }
    }

    /** 解码 OpenAI 兼容 SSE 流并实时发射思考、正文、工具调用、引用角标、用量与结束原因事件。 */
    fun decode(stream: java.io.InputStream, emit: (StreamEvent) -> Unit) {
        var nextBlockIdx = 0
        var activeThinkingIdx: Int? = null
        var activeTextIdx: Int? = null
        var sawDoneOrFinish = false
        var emittedFinish = false
        var syntheticToolSeq = 0
        val pendingUrlCitations = mutableListOf<WebSearchResultItem>()
        val fallbackSearchResults = mutableListOf<WebSearchResultItem>()
        val fallbackIndexByUrl = HashMap<String, Int>()
        val seenToolUseIds = HashSet<String>()
        val emittedToolResultIds = HashSet<String>()
        var emittedAnyText = false
        val deferredToolBlocks = mutableListOf<ReplyBlock>()

        fun recordFallbackSources(items: List<WebSearchResultItem>) {
            for (item in items) {
                val existingIdx = fallbackIndexByUrl[item.url]
                if (existingIdx != null) {
                    val prev = fallbackSearchResults[existingIdx]
                    fallbackSearchResults[existingIdx] = WebSearchResultItem(
                        url = prev.url,
                        title = if (prev.title == prev.url && item.title.isNotBlank()) item.title else prev.title,
                        snippet = prev.snippet?.takeIf { it.isNotBlank() } ?: item.snippet,
                        siteName = prev.siteName?.takeIf { it.isNotBlank() } ?: item.siteName,
                        siteIcon = prev.siteIcon?.takeIf { it.isNotBlank() } ?: item.siteIcon,
                        pageAge = prev.pageAge?.takeIf { it.isNotBlank() } ?: item.pageAge,
                    )
                } else {
                    fallbackIndexByUrl[item.url] = fallbackSearchResults.size
                    fallbackSearchResults.add(item)
                }
            }
        }

        fun closeThinking() {
            activeThinkingIdx?.let {
                emit(StreamEvent.BlockStop(it))
                activeThinkingIdx = null
            }
        }

        fun closeText() {
            activeTextIdx?.let {
                emit(StreamEvent.BlockStop(it))
                activeTextIdx = null
            }
        }

        fun emitOrDeferToolBlock(block: ReplyBlock) {
            if (emittedAnyText) {
                deferredToolBlocks.add(block)
            } else {
                closeThinking(); closeText()
                val idx = nextBlockIdx++
                emit(StreamEvent.BlockStart(idx, block))
                emit(StreamEvent.BlockStop(idx))
            }
        }

        fun emitToolEventObject(ev: JSONObject, forceComplete: Boolean = false) {
            // Anthropic-style content_block inside server_tool_event
            ev.optJSONObject("content_block")?.let { cb ->
                val block = parseAnthropicContentBlock(cb) ?: return
                when (block) {
                    is ReplyBlock.ServerToolUse -> if (seenToolUseIds.add(block.info.id)) {
                        emitOrDeferToolBlock(block)
                    }
                    is ReplyBlock.WebSearchResult -> if (emittedToolResultIds.add(block.toolUseId)) {
                        emitOrDeferToolBlock(block)
                    }
                    is ReplyBlock.WebFetchResult -> if (emittedToolResultIds.add(block.toolUseId)) {
                        emitOrDeferToolBlock(block)
                    }
                    else -> emitOrDeferToolBlock(block)
                }
                return
            }
            val call = ev.optJSONObject("call") ?: ev
            val callIndex = if (call.has("index") && !call.isNull("index")) {
                call.optInt("index", -1).takeIf { it >= 0 }
            } else null
            val id = call.optNullable("id")?.trim().orEmpty().ifEmpty {
                if (callIndex != null) "srvtoolu_oai_$callIndex" else "srvtoolu_oai_${syntheticToolSeq++}"
            }
            val name = call.optNullable("name")?.takeIf { it.isNotBlank() }
                ?: call.optNullable("type")?.takeIf { it.isNotBlank() }
                ?: "deepseek_web_search"
            val actionObj = call.optJSONObject("action")
            val rawAction = (actionObj?.optNullable("action")?.takeIf { it.isNotBlank() }
                ?: actionObj?.optNullable("type")?.takeIf { it.isNotBlank() }
                ?: call.optNullable("action").orEmpty()).lowercase()
            val isReadUrl = name == "deepseek_read_url" || call.optNullable("type") == "deepseek_read_url" || rawAction == "read_link"
            val validKinds = setOf("search", "deep_search", "image_search", "deep_image_search", "read_link")
            val rawKind = call.optNullable("kind")?.takeIf { it.isNotBlank() } ?: ev.optNullable("kind").orEmpty()
            val kind = if (rawKind in validKinds) rawKind else if (isReadUrl) "read_link" else "search"
            val action = when {
                isReadUrl || rawAction == "read_link" -> "read_link"
                rawAction == "open_page" -> "open_page"
                rawAction == "find_in_page" -> "find_in_page"
                else -> "search"
            }
            val queries = mutableListOf<String>()
            (actionObj?.optJSONArray("queries") ?: call.optJSONArray("queries"))?.let { qa ->
                for (i in 0 until qa.length()) {
                    qa.optNullableString(i)?.trim()?.takeIf { it.isNotEmpty() }?.let { if (it !in queries) queries.add(it) }
                }
            }
            (actionObj?.optNullable("query") ?: call.optNullable("query"))?.trim()?.takeIf { it.isNotEmpty() }?.let {
                if (it !in queries) queries.add(it)
            }
            val actionUrl = actionObj?.optNullable("url") ?: call.optNullable("url")
            val actionPattern = actionObj?.optNullable("pattern") ?: call.optNullable("pattern")
            val evType = ev.optNullable("type").orEmpty().lowercase()
            val effectiveComplete = forceComplete || evType == "call_completed"
            val rawStatus = (call.optNullable("status")?.takeIf { it.isNotBlank() } ?: ev.optNullable("status").orEmpty()).lowercase()
            val status = if (rawStatus.isEmpty() && effectiveComplete) "completed" else rawStatus

            if (seenToolUseIds.add(id)) {
                emitOrDeferToolBlock(
                    ReplyBlock.ServerToolUse(
                        info = ServerToolUseInfo(
                            id = id,
                            name = if (isReadUrl) "deepseek_read_url" else "deepseek_web_search",
                            kind = kind,
                            action = action,
                            queries = queries,
                            url = actionUrl,
                            pattern = actionPattern,
                        )
                    )
                )
            }

            if (action == "search") {
                val searchKind = if (kind == "read_link") "search" else kind
                val sourcesArr = call.optJSONArray("sources")
                    ?: call.optJSONArray("results")
                    ?: ev.optJSONArray("sources")
                    ?: ev.optJSONArray("results")
                if (status == "failed") {
                    if (emittedToolResultIds.add(id)) {
                        emitOrDeferToolBlock(ReplyBlock.WebSearchResult(toolUseId = id, kind = searchKind, items = emptyList(), errorCode = "unavailable"))
                    }
                } else if (sourcesArr != null || status == "completed") {
                    val items = sourcesArr?.let { parseSearchItemsArray(it) }.orEmpty()
                    if ((items.isNotEmpty() || status == "completed") && emittedToolResultIds.add(id)) {
                        emitOrDeferToolBlock(ReplyBlock.WebSearchResult(toolUseId = id, kind = searchKind, items = items))
                    }
                }
            } else {
                val resObj = call.optJSONObject("result") ?: ev.optJSONObject("result")
                if ((status == "completed" || status == "failed" || resObj != null) && emittedToolResultIds.add(id)) {
                    val fetchKind = if (kind == "read_link") "read_link" else "deep_search"
                    val errCode = resObj?.optNullable("error_code") ?: if (status == "failed") "unavailable" else null
                    val info = if (errCode != null) {
                        WebFetchResultInfo(errorCode = errCode)
                    } else {
                        WebFetchResultInfo(
                            url = resObj?.optNullable("url") ?: actionUrl,
                            title = resObj?.optNullable("title"),
                            publishedAt = resObj?.optNullable("published_at"),
                        )
                    }
                    emitOrDeferToolBlock(ReplyBlock.WebFetchResult(toolUseId = id, kind = fetchKind, result = info))
                }
            }
        }

        fun receive(obj: JSONObject?) {
            if (obj == null) {
                stream.expectResponseEnd()
                sawDoneOrFinish = true
                return
            }
            obj.optJSONObject("usage")?.let { u ->
                emit(openAIUsage(u))
            }
            obj.optJSONObject("server_tool_event")?.let {
                emitToolEventObject(it, forceComplete = it.optNullable("type").equals("call_completed", ignoreCase = true))
            }
            // Accumulate top-level search_results / citations across all chunks (synthesized at stream end if no tool results)
            obj.optJSONArray("search_results")?.let { recordFallbackSources(parseSearchItemsArray(it)) }
            obj.optJSONArray("citations")?.let { recordFallbackSources(parseSearchItemsArray(it)) }

            val choice = obj.optJSONArray("choices")?.optJSONObject(0) ?: return
            choice.optJSONObject("server_tool_event")?.let {
                emitToolEventObject(it, forceComplete = it.optNullable("type").equals("call_completed", ignoreCase = true))
            }
            val delta = choice.optJSONObject("delta")
            if (delta != null) {
                delta.optJSONArray("server_tool_calls")?.let { arr ->
                    for (i in 0 until arr.length()) arr.optJSONObject(i)?.let { emitToolEventObject(it, forceComplete = true) }
                }
                val reasoning = delta.optNullable("reasoning_content") ?: delta.optNullable("reasoning")
                if (!reasoning.isNullOrEmpty()) {
                    closeText()
                    if (activeThinkingIdx == null) {
                        activeThinkingIdx = nextBlockIdx++
                        emit(StreamEvent.BlockStart(activeThinkingIdx!!, ReplyBlock.Thinking(startedAtMs = System.currentTimeMillis())))
                    }
                    emit(StreamEvent.ThinkingDelta(activeThinkingIdx!!, reasoning))
                }
                val content = delta.optNullable("content")
                if (!content.isNullOrEmpty()) {
                    emittedAnyText = true
                    closeThinking()
                    if (activeTextIdx == null) {
                        activeTextIdx = nextBlockIdx++
                        emit(StreamEvent.BlockStart(activeTextIdx!!, ReplyBlock.Text()))
                    }
                    emit(StreamEvent.TextDelta(activeTextIdx!!, content))
                }
                delta.optJSONArray("annotations")?.let { anns ->
                    for (i in 0 until anns.length()) {
                        val item = anns.optJSONObject(i) ?: continue
                        val cit = item.optJSONObject("url_citation") ?: item
                        val cUrl = cit.optNullable("url")?.trim().orEmpty()
                        if (cUrl.isNotEmpty()) {
                            val title = cit.optNullable("title")
                            if (activeTextIdx == null) {
                                activeTextIdx = nextBlockIdx++
                                emit(StreamEvent.BlockStart(activeTextIdx!!, ReplyBlock.Text()))
                            }
                            emit(StreamEvent.CitationDelta(activeTextIdx!!, TextCitation(url = cUrl, title = title)))
                            pendingUrlCitations.add(WebSearchResultItem(url = cUrl, title = title ?: cUrl))
                        }
                    }
                }
            }
            val finish = choice.optNullable("finish_reason")
            if (finish != null) {
                stream.expectResponseEnd(definitive = false)
                sawDoneOrFinish = true
                emittedFinish = true
                val mapped = when (finish) {
                    "length" -> "max_tokens"
                    "content_filter" -> "refusal"
                    "stop", "end_turn" -> "end_turn"
                    "tool_calls", "function_call" -> "tool_use"
                    else -> finish
                }
                emit(StreamEvent.Meta(stopReason = mapped))
            }
        }

        readStreamFrames(stream) { _, data -> receive(data) }
        closeThinking()
        closeText()
        if (emittedToolResultIds.isEmpty()) {
            if (fallbackSearchResults.isEmpty() && pendingUrlCitations.isNotEmpty()) {
                recordFallbackSources(pendingUrlCitations)
            }
            if (fallbackSearchResults.isNotEmpty()) {
                val tid = "srvtoolu_oai_synth_${syntheticToolSeq++}"
                deferredToolBlocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "search", "search")))
                deferredToolBlocks.add(ReplyBlock.WebSearchResult(toolUseId = tid, kind = "search", items = fallbackSearchResults.toList()))
            }
        }
        if (deferredToolBlocks.isNotEmpty()) {
            emit(StreamEvent.PrependToolBlocks(deferredToolBlocks.toList()))
        }
        if (!sawDoneOrFinish) {
            throw AiStreamException("连接意外中断，未能完整接收回复。", kind = AiFailureKind.InterruptedStream)
        }
        if (!emittedFinish) emit(StreamEvent.Meta(stopReason = "end_turn"))
    }

    private fun parseSearchItemsArray(arr: JSONArray): List<WebSearchResultItem> {
        val out = mutableListOf<WebSearchResultItem>()
        for (i in 0 until arr.length()) {
            val raw = arr.opt(i) ?: continue
            if (raw is String && raw.startsWith("http")) {
                out.add(WebSearchResultItem(url = raw, title = raw))
            } else if (raw is JSONObject) {
                val u = raw.optNullable("url")?.trim().orEmpty()
                if (u.isNotEmpty()) {
                    out.add(
                        WebSearchResultItem(
                            url = u,
                            title = raw.optNullable("title")?.takeIf { it.isNotBlank() } ?: u,
                            snippet = raw.optNullable("snippet") ?: raw.optNullable("content"),
                            siteName = raw.optNullable("site_name") ?: raw.optNullable("siteName"),
                            siteIcon = raw.optNullable("site_icon") ?: raw.optNullable("favicon") ?: raw.optNullable("icon"),
                            pageAge = raw.optNullable("page_age") ?: raw.optNullable("published_at") ?: raw.optNullable("date"),
                        )
                    )
                }
            }
        }
        return out
    }
}
