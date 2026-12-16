package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

internal fun parseAnthropicContentBlock(cb: JSONObject): ReplyBlock? {
    return when (cb.optString("type")) {
        "text" -> {
            val citArr = cb.optJSONArray("citations")
            val cits = if (citArr != null) {
                List(citArr.length()) { i ->
                    citArr.optJSONObject(i)?.let { c ->
                        val u = c.optString("url", "").trim()
                        if (u.isEmpty()) null else TextCitation(u, c.optNullable("title"), c.optNullable("cited_text"))
                    }
                }.filterNotNull()
            } else emptyList()
            ReplyBlock.Text(
                text = cb.optString("text", ""),
                citations = cits,
                isTemplate = cb.optBoolean("is_template", false),
            )
        }
        "thinking" -> ReplyBlock.Thinking(
            text = cb.optString("thinking", ""),
            signature = cb.optNullable("signature"),
            startedAtMs = System.currentTimeMillis(),
        )
        "server_tool_use" -> {
            val input = cb.optJSONObject("input")
            val qArr = input?.optJSONArray("queries")
            val queries = if (qArr != null) List(qArr.length()) { qArr.optString(it) }.filter { it.isNotBlank() } else emptyList()
            val singleQuery = input?.optNullable("query")?.let { listOf(it) }.orEmpty()
            ReplyBlock.ServerToolUse(
                info = ServerToolUseInfo(
                    id = cb.optString("id", UUID.randomUUID().toString()),
                    name = cb.optString("name", "deepseek_web_search"),
                    kind = cb.optString("kind", "search").ifBlank { "search" },
                    action = input?.optString("action", "")?.ifBlank {
                        if (cb.optString("name") == "deepseek_read_url") "read_link" else "search"
                    } ?: "search",
                    queries = if (queries.isNotEmpty()) queries else singleQuery,
                    url = input?.optNullable("url"),
                    pattern = input?.optNullable("pattern"),
                )
            )
        }
        "web_search_tool_result" -> {
            val toolUseId = cb.optString("tool_use_id", "")
            val kind = cb.optString("kind", "search")
            var errCode: String? = null
            val items = mutableListOf<WebSearchResultItem>()
            val contentVal = cb.opt("content")
            if (contentVal is JSONObject && contentVal.optString("type") == "web_search_tool_result_error") {
                errCode = contentVal.optString("error_code", "error")
            } else if (contentVal is JSONArray) {
                for (i in 0 until contentVal.length()) {
                    val entry = contentVal.optJSONObject(i) ?: continue
                    if (entry.optString("type") == "web_search_tool_result_error") {
                        errCode = entry.optString("error_code", "error")
                    } else {
                        val u = entry.optString("url", "").trim()
                        if (u.isNotEmpty()) {
                            items.add(
                                WebSearchResultItem(
                                    url = u,
                                    title = entry.optString("title", u).ifBlank { u },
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
            val toolUseId = cb.optString("tool_use_id", "")
            val kind = cb.optString("kind", "open_page")
            val sig = cb.optNullable("signature")
            val cObj = cb.optJSONObject("content")
            val info = if (cObj?.optString("type") == "web_fetch_tool_result_error") {
                WebFetchResultInfo(errorCode = cObj.optString("error_code", "error"))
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
