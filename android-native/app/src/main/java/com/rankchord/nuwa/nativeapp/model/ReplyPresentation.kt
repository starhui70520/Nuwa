package com.rankchord.nuwa.nativeapp.model

import androidx.compose.runtime.Immutable

/**
 * 模块职责：助手回复块（[ReplyBlock]）到 UI 展示视图模型（[ReplyPresentation]）的纯函数投影器与行内角标转换器。
 * 调用链与依赖：被 `TimelineProjection` 与聊天消息气泡组件调用，输入 [ChatMessage]，产出合并后的思考步骤、
 * 搜索/网页阅读卡片序列、去重信源注册表、带 `[citation:N]` 徽章的 Markdown 文本及纯文本复制稿。
 * 核心约束：
 * 1. 纯函数无副作用，不修改底层持久化 [ChatMessage]；角标编号严格按工具调用出现顺序在 `SourceRegistry` 中稳定分配（1-based）。
 * 2. 行内 `[N]` 角标转换必须跳过围栏代码块（``` / ~~~）、行内反引号代码、标识符下标及 Markdown 链接语法 `[N](...)` / `[N]:`。
 */

/** 工具调用步骤（联网搜索或网页抓取）的执行状态。 */
enum class ToolStepStatus { ACTIVE, DONE, FAILED }

/** 网页工具动作分类：打开网页、页内查找关键词或深度阅读链接。 */
enum class PageAction(val key: String) {
    OPEN("open_page"),
    FIND("find_in_page"),
    READ("read_link");
}

/** 单个网页操作步骤条目视图模型。 */
@Immutable
data class PageStepItem(
    val id: String,
    val label: String,
    val url: String?,
    val status: ToolStepStatus,
)

/**
 * 思考与工具折叠面板中的有序披露步骤（思考段落、前置引导语、聚合搜索卡片、连续网页阅读列表）。
 */
@Immutable
sealed class ReplyStep {
    abstract val id: String

    @Immutable
    data class Thought(
        override val id: String,
        val text: String,
    ) : ReplyStep()

    @Immutable
    data class Preamble(
        override val id: String,
        val text: String,
    ) : ReplyStep()

    @Immutable
    data class Search(
        override val id: String,
        val kind: String, // search | deep_search | image_search | deep_image_search
        val queries: List<String>,
        val results: List<WebSearchResultItem>,
        val status: ToolStepStatus,
    ) : ReplyStep() {
        val isDeep: Boolean get() = kind == "deep_search" || kind == "deep_image_search"
        val isImage: Boolean get() = kind == "image_search" || kind == "deep_image_search"
    }

    @Immutable
    data class Pages(
        override val id: String,
        val action: PageAction,
        val items: List<PageStepItem>,
    ) : ReplyStep()
}

/**
 * 单条助手消息经信源对齐、工具合并与引用角标转义后的只读展示模型。
 *
 * @property answer 供 Markdown 渲染器消费的正文（含 `[citation:N]` 内联引用标签）。
 * @property copyAnswer 供复制与 TTS 朗读消费的纯净正文（已剥离所有 `[citation:N]` 引用角标）。
 */
@Immutable
data class ReplyPresentation(
    val answer: String,
    val citations: List<TextCitation>,
    val steps: List<ReplyStep>,
    val results: List<WebSearchResultItem>,
    val hasDisclosure: Boolean,
    val hasThinking: Boolean,
    val processing: Boolean,
    val totalThinkingSeconds: Double?,
    val refused: Boolean,
    val sources: List<WebSearchResultItem> = results,
    val copyAnswer: String = answer,
) {
    /**
     * 消息内网页信源去重与 1-based 编号注册表；同一 URL 多次出现时自动合并补充缺失的标题、摘要与站点元数据。
     */
    private class SourceRegistry {
        val list = mutableListOf<WebSearchResultItem>()
        private val indexByUrl = HashMap<String, Int>()

        fun add(item: WebSearchResultItem): Int {
            val trimmedUrl = item.url.trim()
            if (trimmedUrl.isEmpty()) return 0
            val existingIdx = indexByUrl[trimmedUrl]
            if (existingIdx != null) {
                val prev = list[existingIdx]
                list[existingIdx] = WebSearchResultItem(
                    url = prev.url,
                    title = if (prev.title == prev.url && item.title.isNotBlank() && item.title != trimmedUrl) item.title else prev.title,
                    snippet = prev.snippet?.takeIf { it.isNotBlank() } ?: item.snippet?.takeIf { it.isNotBlank() },
                    siteName = prev.siteName?.takeIf { it.isNotBlank() } ?: item.siteName?.takeIf { it.isNotBlank() },
                    siteIcon = prev.siteIcon?.takeIf { it.isNotBlank() } ?: item.siteIcon?.takeIf { it.isNotBlank() },
                    pageAge = prev.pageAge?.takeIf { it.isNotBlank() } ?: item.pageAge?.takeIf { it.isNotBlank() },
                )
                return existingIdx + 1
            }
            val normalized = WebSearchResultItem(
                url = trimmedUrl,
                title = item.title.trim().ifEmpty { trimmedUrl },
                snippet = item.snippet?.takeIf { it.isNotBlank() },
                siteName = item.siteName?.takeIf { it.isNotBlank() },
                siteIcon = item.siteIcon?.takeIf { it.isNotBlank() },
                pageAge = item.pageAge?.takeIf { it.isNotBlank() },
            )
            list.add(normalized)
            indexByUrl[trimmedUrl] = list.lastIndex
            return list.size
        }
    }

    private data class PendingTextChunk(
        val id: String,
        val text: String,
        val citations: List<TextCitation>,
    )

    companion object {
        private val CITATION_TAG_REGEX = Regex("""\[citation:\d+\]""")

        private fun stripCitationTags(input: String): String =
            if (input.contains("[citation:")) CITATION_TAG_REGEX.replace(input, "") else input

        /**
         * Mirrors `chat-demo/src/services/chat/view.ts#convertInlineNumericCitations`:
         * Converts bare `[N]` (`1 <= N <= maxIndex`) outside code fences, inline code, identifiers,
         * and Markdown links into `[citation:N]` badges, and removes them from plain copy/TTS text.
         */
        fun convertInlineNumericCitations(input: String, maxIndex: Int): Pair<String, String> {
            if (maxIndex <= 0 || !input.contains('[')) return input to input
            val len = input.length
            val mdOut = StringBuilder(len + 32)
            val txtOut = StringBuilder(len)
            var i = 0
            var inFence = false
            var fenceChar = '`'
            var fenceLen = 0
            var inlineTicks = 0

            fun isIdentChar(ch: Char): Boolean =
                ch in 'a'..'z' || ch in 'A'..'Z' || ch in '0'..'9' || ch == '_' || ch == '$'

            while (i < len) {
                val atLineStart = i == 0 || input[i - 1] == '\n'
                if (inlineTicks == 0 && atLineStart) {
                    var j = i
                    while (j < len && input[j] == ' ') j += 1
                    if (j < len && (input[j] == '`' || input[j] == '~')) {
                        val ch = input[j]
                        var k = j
                        while (k < len && input[k] == ch) k += 1
                        val run = k - j
                        if (!inFence && run >= 3) {
                            inFence = true
                            fenceChar = ch
                            fenceLen = run
                            var eol = input.indexOf('\n', k)
                            eol = if (eol == -1) len else eol + 1
                            val line = input.substring(i, eol)
                            mdOut.append(line)
                            txtOut.append(line)
                            i = eol
                            continue
                        }
                        if (inFence && ch == fenceChar && run >= fenceLen) {
                            var rest = k
                            while (rest < len && (input[rest] == ' ' || input[rest] == '\r')) rest += 1
                            if (rest == len || input[rest] == '\n') {
                                inFence = false
                                val end = if (rest < len) rest + 1 else len
                                val line = input.substring(i, end)
                                mdOut.append(line)
                                txtOut.append(line)
                                i = end
                                continue
                            }
                        }
                    }
                }
                if (inFence) {
                    var eol = input.indexOf('\n', i)
                    eol = if (eol == -1) len else eol + 1
                    val line = input.substring(i, eol)
                    mdOut.append(line)
                    txtOut.append(line)
                    i = eol
                    continue
                }
                if (input[i] == '`') {
                    var k = i
                    while (k < len && input[k] == '`') k += 1
                    val run = k - i
                    if (inlineTicks == 0) {
                        inlineTicks = run
                    } else if (inlineTicks == run) {
                        inlineTicks = 0
                    }
                    val chunk = input.substring(i, k)
                    mdOut.append(chunk)
                    txtOut.append(chunk)
                    i = k
                    continue
                }
                if (inlineTicks == 0) {
                    val prevChar = if (i > 0) input[i - 1] else '\u0000'
                    var scan = i
                    while (scan < len && (input[scan] == ' ' || input[scan] == '\t')) scan += 1
                    if (scan < len && input[scan] == '[' && (scan > i || prevChar == '\u0000' || !isIdentChar(prevChar))) {
                        var cursor = scan
                        val nums = ArrayList<Int>(4)
                        while (cursor < len && input[cursor] == '[') {
                            val numStart = cursor + 1
                            var numEnd = numStart
                            while (numEnd < len && input[numEnd] in '0'..'9') numEnd += 1
                            if (numEnd == numStart || numEnd - numStart > 3 || numEnd >= len || input[numEnd] != ']') {
                                break
                            }
                            val nextAfter = if (numEnd + 1 < len) input[numEnd + 1] else '\u0000'
                            if (nextAfter == '(' || nextAfter == ':') break
                            val value = input.substring(numStart, numEnd).toIntOrNull() ?: break
                            if (value !in 1..maxIndex) break
                            nums.add(value)
                            cursor = numEnd + 1
                            var ws = cursor
                            while (ws < len && input[ws] == ' ') ws += 1
                            if (ws < len && input[ws] == '[') {
                                var p = ws + 1
                                while (p < len && input[p] in '0'..'9') p += 1
                                if (p > ws + 1 && p - (ws + 1) <= 3 && p < len && input[p] == ']') {
                                    val pNext = if (p + 1 < len) input[p + 1] else '\u0000'
                                    if (pNext != '(' && pNext != ':') {
                                        val nextVal = input.substring(ws + 1, p).toIntOrNull()
                                        if (nextVal != null && nextVal in 1..maxIndex) {
                                            cursor = ws
                                        }
                                    }
                                }
                            }
                        }
                        if (nums.isNotEmpty() && (!atLineStart || scan > i)) {
                            for (n in nums) {
                                mdOut.append("[citation:").append(n).append(']')
                            }
                            i = cursor
                            continue
                        }
                    }
                }
                mdOut.append(input[i])
                txtOut.append(input[i])
                i += 1
            }
            return mdOut.toString() to txtOut.toString()
        }

        /**
         * 将单条 [ChatMessage] 的结构化 `blocks`（或旧版平面 `content`/`reasoning`）编译为 [ReplyPresentation]。
         * 遇到 `stopReason == "refusal"` 时短路返回无信源与无思考折叠的拒答视图。
         */
        fun build(message: ChatMessage): ReplyPresentation {
            val refused = message.stopReason == "refusal"
            if (refused) {
                val full = message.fullTextContent
                return ReplyPresentation(
                    answer = full,
                    citations = emptyList(),
                    steps = emptyList(),
                    results = emptyList(),
                    hasDisclosure = false,
                    hasThinking = false,
                    processing = false,
                    totalThinkingSeconds = null,
                    refused = true,
                    sources = emptyList(),
                    copyAnswer = full,
                )
            }

            val searchResultsByToolId = HashMap<String, ReplyBlock.WebSearchResult>()
            val fetchResultsByToolId = HashMap<String, ReplyBlock.WebFetchResult>()

            for (block in message.blocks) {
                when (block) {
                    is ReplyBlock.WebSearchResult -> searchResultsByToolId[block.toolUseId] = block
                    is ReplyBlock.WebFetchResult -> fetchResultsByToolId[block.toolUseId] = block
                    else -> Unit
                }
            }

            val registry = SourceRegistry()
            val orderedSearchResults = mutableListOf<WebSearchResultItem>()
            val seenSearchUrls = LinkedHashSet<String>()

            // Register sources in tool-call order first (matching chat-demo SourceRegistry)
            for (block in message.blocks) {
                if (block !is ReplyBlock.ServerToolUse) continue
                val searchRes = searchResultsByToolId[block.info.id]
                if (searchRes != null) {
                    for (item in searchRes.items) {
                        val idx = registry.add(item)
                        if (idx > 0 && seenSearchUrls.add(item.url.trim())) {
                            orderedSearchResults.add(registry.list[idx - 1])
                        }
                    }
                } else {
                    val fetchRes = fetchResultsByToolId[block.info.id]
                    val fetchedUrl = fetchRes?.result?.url?.trim()
                    if (fetchRes != null && block.info.kind == "deep_search" &&
                        fetchRes.result.errorCode == null && !fetchedUrl.isNullOrEmpty()
                    ) {
                        registry.add(
                            WebSearchResultItem(
                                url = fetchedUrl,
                                title = fetchRes.result.title ?: fetchedUrl,
                                pageAge = fetchRes.result.publishedAt,
                            )
                        )
                    }
                }
            }
            // Include any orphan WebSearchResult blocks not paired with ServerToolUse
            for (block in message.blocks) {
                if (block is ReplyBlock.WebSearchResult) {
                    for (item in block.items) {
                        val idx = registry.add(item)
                        if (idx > 0 && seenSearchUrls.add(item.url.trim())) {
                            orderedSearchResults.add(registry.list[idx - 1])
                        }
                    }
                }
            }

            val steps = mutableListOf<ReplyStep>()
            val ordinarySearches = HashMap<String, Int>()
            val pendingText = mutableListOf<PendingTextChunk>()
            var hasThinking = false
            var totalThinkingSec = 0.0
            var hasAnyThinkingSec = false
            var hasAnyTextBlock = false

            fun joinChunks(chunks: List<PendingTextChunk>): Triple<String, String, List<TextCitation>> {
                val hasStructuredCitations = chunks.any { it.citations.isNotEmpty() }
                val mdBuf = StringBuilder()
                val plainBuf = StringBuilder()
                val flatCitations = mutableListOf<TextCitation>()
                val seenCiteUrls = LinkedHashSet<String>()

                for (chunk in chunks) {
                    plainBuf.append(chunk.text)
                    val indices = mutableListOf<Int>()
                    val seenIdx = LinkedHashSet<Int>()
                    for (c in chunk.citations) {
                        if (c.url.isNotBlank() && seenCiteUrls.add(c.url)) {
                            flatCitations.add(c)
                        }
                        val idx = registry.add(WebSearchResultItem(url = c.url, title = c.title ?: c.url))
                        if (idx > 0 && seenIdx.add(idx)) {
                            indices.add(idx)
                        }
                    }
                    if (indices.isEmpty()) {
                        mdBuf.append(chunk.text)
                    } else {
                        var bodyEnd = chunk.text.length
                        while (bodyEnd > 0 && chunk.text[bodyEnd - 1].isWhitespace()) {
                            bodyEnd -= 1
                        }
                        mdBuf.append(chunk.text, 0, bodyEnd)
                        for (idx in indices) {
                            mdBuf.append("[citation:").append(idx).append(']')
                        }
                        mdBuf.append(chunk.text, bodyEnd, chunk.text.length)
                    }
                }
                val rawMd = mdBuf.toString()
                val rawPlain = plainBuf.toString()
                if (!hasStructuredCitations && registry.list.isNotEmpty()) {
                    val (convertedMd, convertedPlain) = convertInlineNumericCitations(rawMd, registry.list.size)
                    return Triple(convertedMd, stripCitationTags(convertedPlain), flatCitations)
                }
                val cleanPlain = if (registry.list.isEmpty()) rawPlain else stripCitationTags(rawPlain)
                return Triple(rawMd, cleanPlain, flatCitations)
            }

            fun flushPreamble() {
                if (pendingText.isEmpty()) return
                val firstId = pendingText.first().id
                val (joinedMd, _, _) = joinChunks(pendingText)
                val trimmed = joinedMd.trim()
                if (trimmed.isNotEmpty()) {
                    steps.add(ReplyStep.Preamble(id = firstId, text = trimmed))
                }
                pendingText.clear()
            }

            for (block in message.blocks) {
                when (block) {
                    is ReplyBlock.Text -> {
                        if (block.isTemplate) continue
                        hasAnyTextBlock = true
                        pendingText.add(PendingTextChunk(block.id, block.text, block.citations))
                    }

                    is ReplyBlock.Thinking -> {
                        hasThinking = true
                        val dur = block.elapsedSeconds ?: if (block.startedAtMs != null && block.endedAtMs != null) {
                            ((block.endedAtMs - block.startedAtMs) / 1000.0).coerceAtLeast(0.0)
                        } else null
                        if (dur != null) {
                            totalThinkingSec += dur
                            hasAnyThinkingSec = true
                        }
                        if (block.text.isNotEmpty()) {
                            // 续写会产出 [Thinking_1, Text_1, Thinking_2, Text_2]：Thinking_2 只是续写段的思考，
                            // 不能把已落定的 Text_1 回退成思考前置步骤（否则 answer/复制/TTS 丢失前半篇正文）。
                            // 只有真正位于工具调用之前的过渡文本才在 ServerToolUse 分支里由 flushPreamble() 收编。
                            val last = steps.lastOrNull()
                            if (last is ReplyStep.Thought) {
                                steps[steps.lastIndex] = last.copy(text = "${last.text}\n${block.text}")
                            } else {
                                steps.add(ReplyStep.Thought(id = block.id, text = block.text))
                            }
                        }
                    }

                    is ReplyBlock.ServerToolUse -> {
                        val info = block.info
                        if (info.action == "search") {
                            flushPreamble()
                            val resBlock = searchResultsByToolId[info.id]
                            val status = when {
                                resBlock == null -> if (message.isStreaming) ToolStepStatus.ACTIVE else ToolStepStatus.FAILED
                                resBlock.errorCode != null -> ToolStepStatus.FAILED
                                else -> ToolStepStatus.DONE
                            }
                            val items = resBlock?.items.orEmpty()
                            val isDeep = info.kind == "deep_search" || info.kind == "deep_image_search"
                            val existingIdx = if (isDeep) {
                                val lastIdx = steps.lastIndex
                                val last = steps.getOrNull(lastIdx)
                                if (last is ReplyStep.Search && last.kind == info.kind) lastIdx else null
                            } else {
                                ordinarySearches[info.kind]
                            }

                            if (existingIdx != null && steps[existingIdx] is ReplyStep.Search) {
                                val prev = steps[existingIdx] as ReplyStep.Search
                                val mergedQueries = (prev.queries + info.queries).distinct()
                                val mergedResults = LinkedHashMap<String, WebSearchResultItem>()
                                for (r in prev.results) mergedResults[r.url] = r
                                for (r in items) mergedResults.putIfAbsent(r.url, r)
                                val mergedStatus = when {
                                    prev.status == ToolStepStatus.ACTIVE || status == ToolStepStatus.ACTIVE -> ToolStepStatus.ACTIVE
                                    prev.status == ToolStepStatus.DONE || status == ToolStepStatus.DONE -> ToolStepStatus.DONE
                                    else -> ToolStepStatus.FAILED
                                }
                                steps[existingIdx] = prev.copy(
                                    queries = mergedQueries,
                                    results = mergedResults.values.toList(),
                                    status = mergedStatus,
                                )
                            } else {
                                val step = ReplyStep.Search(
                                    id = block.id,
                                    kind = info.kind,
                                    queries = info.queries.distinct(),
                                    results = items.distinctBy { it.url },
                                    status = status,
                                )
                                steps.add(step)
                                if (!isDeep) {
                                    ordinarySearches[info.kind] = steps.lastIndex
                                }
                            }
                        } else if (info.action in setOf("open_page", "find_in_page", "read_link")) {
                            val resBlock = fetchResultsByToolId[info.id]
                            val status = when {
                                resBlock == null -> if (message.isStreaming) ToolStepStatus.ACTIVE else ToolStepStatus.FAILED
                                resBlock.result.errorCode != null -> ToolStepStatus.FAILED
                                else -> ToolStepStatus.DONE
                            }
                            val url = resBlock?.result?.url?.takeIf { it.isNotBlank() } ?: info.url?.takeIf { it.isNotBlank() }
                            if (info.action == "read_link" && (url.isNullOrBlank() || status != ToolStepStatus.ACTIVE)) {
                                continue
                            }
                            flushPreamble()
                            val pageAction = when (info.action) {
                                "find_in_page" -> PageAction.FIND
                                "read_link" -> PageAction.READ
                                else -> PageAction.OPEN
                            }
                            val label = when (pageAction) {
                                PageAction.FIND -> info.pattern?.takeIf { it.isNotBlank() } ?: url ?: ""
                                else -> resBlock?.result?.title?.takeIf { it.isNotBlank() } ?: url ?: ""
                            }
                            val item = PageStepItem(
                                id = block.id,
                                label = label,
                                url = url,
                                status = status,
                            )
                            val last = steps.lastOrNull()
                            if (last is ReplyStep.Pages && last.action == pageAction) {
                                steps[steps.lastIndex] = last.copy(items = last.items + item)
                            } else {
                                steps.add(ReplyStep.Pages(id = block.id, action = pageAction, items = listOf(item)))
                            }
                        }
                    }

                    else -> Unit
                }
            }

            val finalAnswer: String
            val finalCopyAnswer: String
            val finalCitations: List<TextCitation>
            if (hasAnyTextBlock) {
                val (md, plain, cites) = joinChunks(pendingText)
                finalAnswer = md
                finalCopyAnswer = plain
                finalCitations = cites
            } else {
                finalCitations = emptyList()
                if (registry.list.isNotEmpty()) {
                    val (md, plain) = convertInlineNumericCitations(message.content, registry.list.size)
                    finalAnswer = md
                    finalCopyAnswer = stripCitationTags(plain)
                } else {
                    finalAnswer = message.content
                    finalCopyAnswer = message.content
                }
            }

            if (!hasThinking && message.reasoning.isNotBlank()) {
                hasThinking = true
                steps.add(0, ReplyStep.Thought(id = "legacy-reasoning", text = message.reasoning))
            }
            val thinkingDuration = if (hasAnyThinkingSec) totalThinkingSec else message.thinkingSeconds
            val processing = message.isStreaming && finalAnswer.isEmpty()
            val hasDisclosure = (hasThinking || (message.thinkingEnabled && processing)) && (steps.isNotEmpty() || processing)
            val finalSources = registry.list.toList()
            val finalResults = if (orderedSearchResults.isNotEmpty()) orderedSearchResults else finalSources

            return ReplyPresentation(
                answer = finalAnswer,
                citations = finalCitations,
                steps = steps,
                results = finalResults,
                hasDisclosure = hasDisclosure,
                hasThinking = hasThinking,
                processing = processing,
                totalThinkingSeconds = thinkingDuration,
                refused = false,
                sources = finalSources,
                copyAnswer = finalCopyAnswer,
            )
        }
    }
}
