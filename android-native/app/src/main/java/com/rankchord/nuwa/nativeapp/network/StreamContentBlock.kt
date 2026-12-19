package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * 模块职责：Anthropic / DeepSeek 扩展 `content_block` JSON 对象到客户端领域模型 [ReplyBlock] 的统一解析器。
 * 调用链与依赖：被 [AnthropicStreamDecoder]（解析 `content_block_start`）与 [OpenAIStreamDecoder]（解析 `server_tool_event.content_block`）共用。
 * 核心约束：兼容 `text`（含模板标记与行内 `citations`）、`thinking`（记录起始毫秒时间戳与签名）、
 * `server_tool_use`、`web_search_tool_result` 与 `web_fetch_tool_result` 五类标准/扩展块；遇到客户端工具 `tool_use` 等未知类型返回 `null` 由上层决定禁用前缀续写。
 */
internal fun parseAnthropicContentBlock(cb: JSONObject): ReplyBlock? {
    return when (cb.optNullable("type")) {
        "text" -> {
            val citArr = cb.optJSONArray("citations")
            val cits = if (citArr != null) {
                List(citArr.length()) { i ->
                    citArr.optJSONObject(i)?.let { c ->
                        val u = c.optNullable("url")?.trim().orEmpty()
                        if (u.isEmpty()) null else TextCitation(u, c.optNullable("title"), c.optNullable("cited_text"))
                    }
                }.filterNotNull()
            } else emptyList()
            ReplyBlock.Text(
                text = cb.optNullable("text").orEmpty(),
                citations = cits,
                isTemplate = cb.optBoolean("is_template", false),
            )
        }
        "thinking" -> ReplyBlock.Thinking(
            text = cb.optNullable("thinking").orEmpty(),
            signature = cb.optNullable("signature"),
            startedAtMs = System.currentTimeMillis(),
        )
        "server_tool_use" -> {
            val input = cb.optJSONObject("input")
            val qArr = input?.optJSONArray("queries")
            val queries = if (qArr != null) {
                List(qArr.length()) { qArr.optNullableString(it)?.trim().orEmpty() }.filter { it.isNotEmpty() }
            } else emptyList()
            val singleQuery = input?.optNullable("query")?.trim()?.takeIf { it.isNotEmpty() }?.let { listOf(it) }.orEmpty()
            val name = cb.optNullable("name")?.trim()?.takeIf { it.isNotEmpty() } ?: "deepseek_web_search"
            ReplyBlock.ServerToolUse(
                info = ServerToolUseInfo(
                    id = cb.optNullable("id")?.trim()?.takeIf { it.isNotEmpty() } ?: UUID.randomUUID().toString(),
                    name = name,
                    kind = cb.optNullable("kind")?.trim()?.takeIf { it.isNotEmpty() } ?: "search",
                    action = input?.optNullable("action")?.trim()?.takeIf { it.isNotEmpty() }
                        ?: if (name == "deepseek_read_url") "read_link" else "search",
                    queries = if (queries.isNotEmpty()) queries else singleQuery,
                    url = input?.optNullable("url")?.trim()?.takeIf { it.isNotEmpty() },
                    pattern = input?.optNullable("pattern"),
                )
            )
        }
        "web_search_tool_result" -> {
            val toolUseId = cb.optNullable("tool_use_id").orEmpty()
            val kind = cb.optNullable("kind")?.takeIf { it.isNotBlank() } ?: "search"
            var errCode: String? = null
            val items = mutableListOf<WebSearchResultItem>()
            val contentVal = cb.opt("content")
            if (contentVal is JSONObject && contentVal.optNullable("type") == "web_search_tool_result_error") {
                errCode = contentVal.optNullable("error_code")?.takeIf { it.isNotBlank() } ?: "error"
            } else if (contentVal is JSONArray) {
                for (i in 0 until contentVal.length()) {
                    val entry = contentVal.optJSONObject(i) ?: continue
                    if (entry.optNullable("type") == "web_search_tool_result_error") {
                        errCode = entry.optNullable("error_code")?.takeIf { it.isNotBlank() } ?: "error"
                    } else {
                        val u = entry.optNullable("url")?.trim().orEmpty()
                        if (u.isNotEmpty()) {
                            items.add(
                                WebSearchResultItem(
                                    url = u,
                                    title = entry.optNullable("title")?.takeIf { it.isNotBlank() } ?: u,
                                    snippet = entry.optNullable("snippet") ?: entry.optNullable("content"),
                                    siteName = entry.optNullable("site_name") ?: entry.optNullable("siteName"),
                                    siteIcon = entry.optNullable("site_icon") ?: entry.optNullable("favicon") ?: entry.optNullable("icon"),
                                    pageAge = entry.optNullable("page_age") ?: entry.optNullable("published_at") ?: entry.optNullable("date"),
                                )
                            )
                        }
                    }
                }
            }
            ReplyBlock.WebSearchResult(toolUseId = toolUseId, kind = kind, items = items, errorCode = errCode)
        }
        "web_fetch_tool_result" -> {
            val toolUseId = cb.optNullable("tool_use_id").orEmpty()
            val kind = cb.optNullable("kind")?.takeIf { it.isNotBlank() } ?: "open_page"
            val sig = cb.optNullable("signature")
            val cObj = cb.optJSONObject("content")
            val info = if (cObj?.optNullable("type") == "web_fetch_tool_result_error") {
                WebFetchResultInfo(errorCode = cObj.optNullable("error_code")?.takeIf { it.isNotBlank() } ?: "error")
            } else {
                val inner = cObj?.optJSONObject("content")
                val docData = if (kind == "read_link") inner?.optJSONObject("source")?.optNullable("data") else null
                WebFetchResultInfo(
                    url = cObj?.optNullable("url"),
                    title = inner?.optNullable("title") ?: cObj?.optNullable("title"),
                    publishedAt = cObj?.optNullable("published_at"),
                    documentText = docData,
                )
            }
            ReplyBlock.WebFetchResult(toolUseId = toolUseId, kind = kind, result = info, signature = sig)
        }
        else -> null
    }
}
