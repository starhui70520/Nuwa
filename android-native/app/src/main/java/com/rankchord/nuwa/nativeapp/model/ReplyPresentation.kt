package com.rankchord.nuwa.nativeapp.model

enum class ToolStepStatus { ACTIVE, DONE, FAILED }

enum class PageAction(val key: String) {
    OPEN("open_page"),
    FIND("find_in_page"),
    READ("read_link");
}

data class PageStepItem(
    val id: String,
    val label: String,
    val url: String?,
    val status: ToolStepStatus,
)

sealed class ReplyStep {
    abstract val id: String

    data class Thought(
        override val id: String,
        val text: String,
    ) : ReplyStep()

    data class Preamble(
        override val id: String,
        val text: String,
    ) : ReplyStep()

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

    data class Pages(
        override val id: String,
        val action: PageAction,
        val items: List<PageStepItem>,
    ) : ReplyStep()
}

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
) {
    companion object {
        fun build(message: ChatMessage): ReplyPresentation {
            val refused = message.stopReason == "refusal"
            if (refused) {
                return ReplyPresentation(
                    answer = message.fullTextContent,
                    citations = emptyList(),
                    steps = emptyList(),
                    results = emptyList(),
                    hasDisclosure = false,
                    hasThinking = false,
                    processing = false,
                    totalThinkingSeconds = null,
                    refused = true,
                )
            }

            val searchResultsByToolId = HashMap<String, ReplyBlock.WebSearchResult>()
            val fetchResultsByToolId = HashMap<String, ReplyBlock.WebFetchResult>()
            val allResults = mutableListOf<WebSearchResultItem>()
            val seenResultUrls = LinkedHashSet<String>()

            for (block in message.blocks) {
                when (block) {
                    is ReplyBlock.WebSearchResult -> {
                        searchResultsByToolId[block.toolUseId] = block
                        for (item in block.items) {
                            if (item.url.isNotBlank() && seenResultUrls.add(item.url)) {
                                allResults.add(item)
                            }
                        }
                    }
                    is ReplyBlock.WebFetchResult -> {
                        fetchResultsByToolId[block.toolUseId] = block
                    }
                    else -> Unit
                }
            }

            val steps = mutableListOf<ReplyStep>()
            val ordinarySearches = HashMap<String, Int>()
            val answerBuf = StringBuilder()
            val citations = mutableListOf<TextCitation>()
            val seenCitationUrls = LinkedHashSet<String>()
            var firstTextId: String? = null
            var hasThinking = false
            var totalThinkingSec = 0.0
            var hasAnyThinkingSec = false
            var hasAnyTextBlock = false

            fun flushPreamble() {
                val trimmed = answerBuf.toString().trim()
                if (trimmed.isNotEmpty()) {
                    steps.add(ReplyStep.Preamble(id = firstTextId ?: "preamble-${steps.size}", text = trimmed))
                }
                answerBuf.clear()
                citations.clear()
                seenCitationUrls.clear()
                firstTextId = null
            }

            for (block in message.blocks) {
                when (block) {
                    is ReplyBlock.Text -> {
                        if (block.isTemplate) continue
                        hasAnyTextBlock = true
                        if (firstTextId == null) firstTextId = block.id
                        answerBuf.append(block.text)
                        for (c in block.citations) {
                            if (c.url.isNotBlank() && seenCitationUrls.add(c.url)) {
                                citations.add(c)
                            }
                        }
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
                            flushPreamble()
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

            val finalAnswer = if (hasAnyTextBlock) answerBuf.toString() else message.content
            if (!hasThinking && message.reasoning.isNotBlank()) {
                hasThinking = true
                steps.add(0, ReplyStep.Thought(id = "legacy-reasoning", text = message.reasoning))
            }
            val thinkingDuration = if (hasAnyThinkingSec) totalThinkingSec else message.thinkingSeconds
            val processing = message.isStreaming && finalAnswer.isEmpty()
            val hasDisclosure = (message.thinkingEnabled || hasThinking) && (steps.isNotEmpty() || processing)

            return ReplyPresentation(
                answer = finalAnswer,
                citations = citations,
                steps = steps,
                results = allResults,
                hasDisclosure = hasDisclosure,
                hasThinking = hasThinking,
                processing = processing,
                totalThinkingSeconds = thinkingDuration,
                refused = false,
            )
        }
    }
}
