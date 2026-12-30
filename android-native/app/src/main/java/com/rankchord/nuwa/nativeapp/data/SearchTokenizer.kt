package com.rankchord.nuwa.nativeapp.data

import androidx.compose.runtime.Immutable

/**
 * 模块职责：面向中日韩（CJK）与拉丁/符号混排文本的高性能全文检索分词器、FTS4 安全查询编译器、高亮摘要截取器及零全量反序列化的单消息 JSON 定向提取器。
 * 调用链与依赖：被 [SearchIndexDatabase]、[KnowledgeDatabase]、[HistorySearch] 与 [HistoryCatalog] 共用。
 * 核心约束：
 * 1. 采用“CJK 二元语法（Bigram）+ 归一化小写 ASCII 词/字符对 + 私有区符号词（`\uE000`）+ 跨脚本边界词（`\uE001`）”联合编码，解决 SQLite `simple` 分词器不支持中日韩子串、标点检索与 `第1卷` vs `第1 卷` 跨脚本紧邻区分的问题。
 * 2. 单文档词项数封顶 8,192（`MAX_TOKENS_PER_DOC`），超限文档自动追加 `OVERFLOW_TERM` 哨兵词，确保超长小说章节尾部文本在最终兜底轮次仍能被精确核验命中，绝不静默漏搜。
 * 3. `extractMessageTextFromSessionJson` 直接在原始会话 JSON 字符串上按括号深度与转义规则定位目标 `messageId` 的正文与思考块，避免在搜索核验阶段解析整棵多兆字节 JSON DOM 树。
 */

/**
 * [SearchIndexDatabase] 返回并经原文精确核验后的单条会话搜索命中模型（支持侧边栏高亮展示与 O(1) 定位目标轮次）。
 */
@Immutable
data class SearchHit(
    val sessionId: String,
    val messageId: String?,
    val roundNumber: Int,
    val role: String,
    val updatedAt: Long,
    val snippetText: String,
    val highlightStart: Int,
    val highlightEnd: Int,
    val matchedTitle: Boolean,
)

/** 用户搜索词经全半角/大小写归一化后的子句列表与 FTS4 `MATCH` 布尔表达式。 */
data class ParsedSearchQuery(
    val normalizedQuery: String,
    val clauses: List<String>,
    val ftsMatchExpr: String,
)

/** 围绕最早命中子句截取的单行摘要文本及其 `[highlightStart, highlightEnd)` 高亮区间。 */
data class ExtractedSnippet(
    val text: String,
    val highlightStart: Int,
    val highlightEnd: Int,
)

/**
 * 双模式（工坊知识检索 `history=false` / 历史对话精确检索 `history=true`）分词、查询解析与零 DOM 消息文本提取引擎。
 */
object SearchTokenizer {
    private const val MAX_TOKENS_PER_DOC = 8_192
    private const val MAX_BIGRAMS_PER_CLAUSE = 16
    private const val MAX_MATCH_TERMS = 32
    private const val MAX_CLAUSES_FOR_INDEX = 8
    private const val MAX_ASCII_WORD = 48

    // SQLite FTS4's simple tokenizer treats non-ASCII code points as word material.
    // Keep symbol terms outside the ASCII/CJK prefix space, so searching for a single
    // letter does not also retrieve every message containing punctuation.
    private const val SYMBOL_PREFIX = '\uE000'
    private const val BOUNDARY_PREFIX = '\uE001'

    // Existing bigrams stop at a change of script. Without these extra terms,
    // "第1卷" also visits every "第1 卷", and "剧情。" every "剧情继续。".
    // Raw text verification remains mandatory. Space-separated clauses never join.
    private fun crossesBoundary(left: Char, right: Char): Boolean {
        if (left.isWhitespace() || right.isWhitespace() || left.isSurrogate() || right.isSurrogate()) return false
        if (isCjkChar(left) != isCjkChar(right)) return true
        return (isAsciiWordChar(left) && left != '_') != (isAsciiWordChar(right) && right != '_')
    }

    private fun boundaryTerm(left: Char, right: Char) =
        BOUNDARY_PREFIX + ((left.code.toLong() shl 16) or right.code.toLong()).toString(16)

    /** A literal boundary already requires both endpoints. Expanding the same
     * one-character prefix (e.g. every number starting in 1) can cost seconds. */
    internal fun narrowHistoryExpression(expression: String): String {
        if (BOUNDARY_PREFIX !in expression) return expression
        val terms = expression.split(' ')
        val endpoints = HashSet<Char>()
        for (term in terms) {
            if (!term.startsWith(BOUNDARY_PREFIX)) continue
            val pair = term.substring(1).toLongOrNull(16) ?: continue
            endpoints.add((pair ushr 16).toInt().toChar())
            endpoints.add(pair.toInt().toChar())
        }
        return terms.filterNot { it.length == 2 && it[1] == '*' && it[0] in endpoints }.joinToString(" ")
    }

    private fun symbolTerm(ch: Char, input: String, position: Int): String? {
        if (ch.isWhitespace()) return null
        if (ch.isLowSurrogate() && position > 0 && input[position - 1].isHighSurrogate()) return null
        val code = if (ch.isHighSurrogate()) Character.codePointAt(input, position) else ch.code
        return SYMBOL_PREFIX + code.toString(16)
    }

    /** v1/v2 lacked symbol terms. v3 did not encode cross-script adjacency. */
    internal fun withoutSymbolTerms(query: ParsedSearchQuery): ParsedSearchQuery? {
        if (SYMBOL_PREFIX !in query.ftsMatchExpr && BOUNDARY_PREFIX !in query.ftsMatchExpr) return null
        val words = query.ftsMatchExpr.split(' ').filterNot {
            it.startsWith(SYMBOL_PREFIX) || it.startsWith(BOUNDARY_PREFIX)
        }
        return if (words.isEmpty()) null else query.copy(ftsMatchExpr = words.joinToString(" "))
    }

    // Longer than an ordinary ASCII token. Verify these documents in a final
    // pass so a token cap does not silently lose matches in the document tail.
    internal const val OVERFLOW_TERM = "nuwasearchoverflowtextlimitexceededbeyondthispoint"

    /** 判断字符是否属于 CJK 统一表意文字、扩展 A 区、兼容汉字、日文假名或韩文音节区间。 */
    fun isCjkChar(c: Char): Boolean {
        val code = c.code
        return (code in 0x4E00..0x9FFF) ||
            (code in 0x3400..0x4DBF) ||
            (code in 0xF900..0xFAFF) ||
            (code in 0x3040..0x30FF) ||
            (code in 0xAC00..0xD7AF)
    }

    /** 将全角 ASCII 符号/字母折算为半角、全角空格折算为普通空格，并将大写英文字母统一转为小写。 */
    fun normalizeChar(c: Char): Char {
        val code = c.code
        val folded = when {
            code in 0xFF01..0xFF5E -> (code - 0xFEE0).toChar()
            code == 0x3000 -> ' '
            else -> c
        }
        return if (folded in 'A'..'Z') (folded.code + 32).toChar() else folded
    }

    fun isAsciiWordChar(c: Char): Boolean {
        return (c in 'a'..'z') || (c in '0'..'9') || c == '_'
    }

    /** 对输入字符串执行零冗余分配的归一化折叠（若无待折算字符则直接返回原引用）。 */
    fun normalizeForMatch(input: String): String {
        val first = input.indexOfFirst { normalizeChar(it) != it }
        if (first < 0) return input
        return buildString(input.length) {
            append(input, 0, first)
            for (i in first until input.length) append(normalizeChar(input[i]))
        }
    }

    /** 为 [KnowledgeDatabase] 世界书与角色记忆生成兼容既有排序词表的 FTS4 空格分隔词串。 */
    fun tokenizeForIndex(text: String): String = tokenize(text, history = false)

    /** 为 [SearchIndexDatabase] 历史会话生成含跨脚本边界、符号编码、ASCII 双字符对与超长溢出哨兵的增强 FTS4 词串。 */
    internal fun tokenizeForHistory(text: String): String = tokenize(text, history = true)

    /**
     * History also indexes the adjacent pairs and last character of ASCII words.
     * This adds at most 36^2 + 36 unique terms per document, even for long IDs.
     * SQLite's simple tokenizer treats underscore as a separator.
     */
    private fun tokenize(text: String, history: Boolean): String {
        if (text.isBlank()) return ""
        val unique = LinkedHashSet<String>(minOf(256, text.length / 2 + 16))
        val prefix = StringBuilder(MAX_ASCII_WORD)
        var previousCjk: Char? = null
        var previousAscii: Char? = null
        var previous = ' '
        var overflow = false

        fun add(token: String) {
            if (unique.size < MAX_TOKENS_PER_DOC) unique.add(token) else overflow = true
        }

        fun flushCjk() {
            previousCjk?.let { add(it.toString()) }
            previousCjk = null
        }

        fun flushAscii() {
            if (prefix.isEmpty()) return
            add(prefix.toString())
            if (history && prefix.length > 1) previousAscii?.let { add(it.toString()) }
            prefix.setLength(0)
            previousAscii = null
        }

        for (position in text.indices) {
            val raw = text[position]
            if (unique.size >= MAX_TOKENS_PER_DOC) {
                overflow = true
                break
            }
            val ch = normalizeChar(raw)
            if (history && crossesBoundary(previous, ch)) add(boundaryTerm(previous, ch))
            previous = ch
            when {
                isCjkChar(ch) -> {
                    flushAscii()
                    previousCjk?.let { add("$it$ch") }
                    previousCjk = ch
                }
                isAsciiWordChar(ch) && (!history || ch != '_') -> {
                    flushCjk()
                    if (history) previousAscii?.let { add("$it$ch") }
                    previousAscii = ch
                    if (prefix.length < MAX_ASCII_WORD) prefix.append(ch)
                }
                else -> {
                    flushCjk()
                    flushAscii()
                    if (history) symbolTerm(ch, text, position)?.let(::add)
                }
            }
        }
        flushCjk()
        flushAscii()
        if (history && overflow) unique.add(OVERFLOW_TERM)
        return unique.joinToString(" ")
    }

    /** Reuse postings whose vocabulary is unchanged across tokenizer generations. */
    internal fun historyHash(text: String): Long {
        val hash = stableHash64(text)
        val changed = hash xor 0x764E5541574F5244L
        var hasPairs = text.length >= MAX_TOKENS_PER_DOC
        var ascii = false
        var symbol = false
        var previous = ' '
        for (raw in text) {
            val ch = normalizeChar(raw)
            if (crossesBoundary(previous, ch)) return hash xor 0x5041495256495834L
            val current = isAsciiWordChar(ch) && ch != '_'
            if (!current && !isCjkChar(ch) && !ch.isWhitespace()) symbol = true
            if (current && ascii) hasPairs = true
            ascii = current
            previous = ch
        }
        if (symbol) return hash xor 0x53594D424F4C5633L
        return if (hasPairs) changed else hash
    }

    /**
     * Parses a user query into normalized clauses and a safe SQLite FTS4 MATCH expression.
     */
    fun parseQuery(rawQuery: String): ParsedSearchQuery? {
        val norm = normalizeForMatch(rawQuery).trim()
        if (norm.isEmpty()) return null
        val clauses = norm.split(' ', '\t', '\n', '\r')
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .distinct()
        if (clauses.isEmpty()) return null

        val ftsTerms = LinkedHashSet<String>()
        val cjkRun = StringBuilder(16)
        val asciiRun = StringBuilder(32)

        fun flushQueryCjk() {
            val len = cjkRun.length
            if (len == 0) return
            if (len == 1) {
                // Single CJK character matches all bigrams starting with it AND trailing single-char tokens.
                ftsTerms.add("${cjkRun[0]}*")
            } else {
                val limit = minOf(len - 1, MAX_BIGRAMS_PER_CLAUSE)
                for (i in 0 until limit) {
                    ftsTerms.add("${cjkRun[i]}${cjkRun[i + 1]}")
                }
            }
            cjkRun.setLength(0)
        }

        fun flushQueryAscii() {
            val len = asciiRun.length
            if (len == 0) return
            val w = if (len <= 48) asciiRun.toString() else asciiRun.substring(0, 48)
            // Guard against FTS4 reserved operators (AND/OR/NOT/NEAR) in simple tokenizer:
            // lowercase `and`/`or`/`not`/`near` are treated as ordinary tokens in FTS4, and `*` suffix
            // always turns any lowercase token into a safe prefix term.
            ftsTerms.add("$w*")
            asciiRun.setLength(0)
        }

        for (clause in clauses.take(MAX_CLAUSES_FOR_INDEX)) {
            if (ftsTerms.size >= MAX_MATCH_TERMS) break
            for (i in 0 until clause.length) {
                if (ftsTerms.size >= MAX_MATCH_TERMS) break
                val ch = clause[i]
                if (i > 0 && crossesBoundary(clause[i - 1], ch)) ftsTerms.add(boundaryTerm(clause[i - 1], ch))
                when {
                    isCjkChar(ch) -> {
                        flushQueryAscii()
                        cjkRun.append(ch)
                    }
                    isAsciiWordChar(ch) && ch != '_' -> {
                        flushQueryCjk()
                        asciiRun.append(ch)
                    }
                    else -> {
                        flushQueryCjk()
                        flushQueryAscii()
                        symbolTerm(ch, clause, i)?.let(ftsTerms::add)
                    }
                }
            }
            flushQueryCjk()
            flushQueryAscii()
        }

        val expr = ftsTerms.take(MAX_MATCH_TERMS).joinToString(" ")
        return ParsedSearchQuery(
            normalizedQuery = norm,
            clauses = clauses,
            ftsMatchExpr = expr,
        )
    }

    /** Keep the fast word-prefix pass, then use character pairs for infix matches. */
    internal fun infixExpression(parsed: ParsedSearchQuery): String? {
        val terms = LinkedHashSet<String>()
        var hasLongWord = false
        for (term in parsed.ftsMatchExpr.split(' ')) {
            if (terms.size >= MAX_MATCH_TERMS) break
            if (term.length >= 4 && term.endsWith('*') && isAsciiWordChar(term.first())) {
                hasLongWord = true
                for (i in 0 until term.length - 2) {
                    if (terms.size >= MAX_MATCH_TERMS) break
                    terms.add(term.substring(i, i + 2))
                }
            } else {
                terms.add(term)
            }
        }
        return if (hasLongWord) terms.joinToString(" ") else null
    }

    /**
     * Exact post-verification confirming every query clause appears verbatim (case/fullwidth-insensitive)
     * in [text], eliminating 100% of rare bigram false positives.
     */
    fun matchesAllClauses(text: String, clauses: List<String>): Boolean {
        if (clauses.isEmpty()) return false
        if (text.isEmpty()) return false
        val normText = normalizeForMatch(text)
        for (c in clauses) {
            if (!normText.contains(c)) return false
        }
        return true
    }

    /**
     * Extracts a compact single-line excerpt centered around the earliest matched clause,
     * with exact character highlight bounds `[highlightStart, highlightEnd)`.
     */
    fun extractSnippet(
        rawText: String,
        clauses: List<String>,
        radiusBefore: Int = 16,
        radiusAfter: Int = 36,
    ): ExtractedSnippet? {
        if (rawText.isBlank() || clauses.isEmpty()) return null
        val norm = normalizeForMatch(rawText)
        var bestPos = Int.MAX_VALUE
        var bestLen = 0
        for (clause in clauses) {
            val idx = norm.indexOf(clause)
            if (idx < 0) return null
            if (idx < bestPos) {
                bestPos = idx
                bestLen = clause.length
            }
        }
        if (bestPos == Int.MAX_VALUE) return null

        val rawStart = (bestPos - radiusBefore).coerceAtLeast(0)
        val rawEnd = (bestPos + bestLen + radiusAfter).coerceAtMost(rawText.length)
        val sb = StringBuilder((rawEnd - rawStart) + 6)
        if (rawStart > 0) sb.append('…')

        var hlStart = -1
        var hlEnd = -1
        var prevSpace = false
        for (i in rawStart until rawEnd) {
            val ch = rawText[i]
            val collapsed = if (ch == '\n' || ch == '\r' || ch == '\t') ' ' else ch
            if (collapsed == ' ') {
                if (prevSpace) continue
                prevSpace = true
            } else {
                prevSpace = false
            }
            if (i == bestPos) hlStart = sb.length
            sb.append(collapsed)
            if (i == bestPos + bestLen - 1) hlEnd = sb.length
        }
        if (rawEnd < rawText.length) sb.append('…')

        val finalText = sb.toString()
        val safeStart = hlStart.coerceIn(0, finalText.length)
        val safeEnd = hlEnd.coerceIn(safeStart, finalText.length)
        return ExtractedSnippet(
            text = finalText,
            highlightStart = safeStart,
            highlightEnd = safeEnd,
        )
    }

    /**
     * 在不反序列化整份会话 JSON 的前提下，扫描并定位指定 [messageId] 对应的消息对象，提取其可见回答与思考文本。
     */
    fun extractMessageTextFromSessionJson(rawJson: String, messageId: String): String? {
        if (rawJson.isEmpty() || messageId.isEmpty()) return null
        val needle = "\"id\":\"$messageId\""
        var searchFrom = 0
        var legacy = false
        while (searchFrom < rawJson.length) {
            val idPos = rawJson.indexOf(if (legacy) "\"id\"" else needle, startIndex = searchFrom)
            if (idPos < 0) {
                if (legacy || searchFrom != 0) return null
                legacy = true
                continue
            }
            searchFrom = idPos + if (legacy) 4 else needle.length
            if (idPos == 0 || isEscapedQuote(rawJson, idPos)) continue
            if (legacy) {
                var value = idPos + 4
                while (value < rawJson.length && rawJson[value].isWhitespace()) value++
                if (rawJson.getOrNull(value++) != ':') continue
                while (value < rawJson.length && rawJson[value].isWhitespace()) value++
                if (rawJson.getOrNull(value) != '"') continue
                val end = findJsonStringEnd(rawJson, value, rawJson.length) ?: return null
                if (unescapeJsonString(rawJson, value + 1, end) != messageId) continue
            }
            val objStart = findEnclosingObjectStart(rawJson, idPos - 1) ?: continue
            val objEnd = findEnclosingObjectEnd(rawJson, objStart) ?: continue
            val role = extractJsonStringField(rawJson, objStart, objEnd, "role")
            if (role != "user" && role != "assistant") continue
            if (extractJsonStringField(rawJson, objStart, objEnd, "id") != messageId) continue

            val content = extractJsonStringField(rawJson, objStart, objEnd, "content")
            val reasoning = extractJsonStringField(rawJson, objStart, objEnd, "reasoning")
            val (answers, thoughts) = extractMessageBlockTexts(rawJson, objStart, objEnd)

            // Adjacent answer blocks form a single displayed string. Thinking
            // blocks are separated by newlines in ChatMessage.fullThinkingContent.
            val answer = if (role == "assistant" && answers.isNotEmpty()) answers.joinToString("") else content.orEmpty()
            if (role == "assistant" && findTopLevelContainer(rawJson, objStart, objEnd,
                    com.rankchord.nuwa.nativeapp.model.ReplyEdit.ARCHIVE_KEY, '{') != null) return answer
            val thinking = if (role == "assistant" && thoughts.isNotEmpty()) thoughts.joinToString("\n") else reasoning.orEmpty()
            return when {
                answer.isEmpty() -> thinking.takeIf { it.isNotEmpty() }
                thinking.isEmpty() -> answer
                else -> "$answer\n$thinking"
            }
        }
        return null
    }

    /** 原始会话 JSON 消息树中的单节点链接信息（仅用于零 DOM 计算当前可见分支）。 */
    private data class MessageTreeLink(
        val id: String,
        val parentId: String?,
        val selectedChildId: String?,
    )

    /**
     * 在不解码整棵多兆字节 JSON 树的前提下，仅扫描消息树指针并计算当前可见分支的消息 ID 集合
     * （与 [com.rankchord.nuwa.nativeapp.model.ChatSession.visibleMessages] 同语义：`rootMessageId -> selectedChildId`，
     * 缺失时回退到最后一个子节点；旧版线性无链接消息全部可见）。
     *
     * 供 `>1 MiB` 队列态命中核验丢弃已切换隐藏分支的 FTS 命中，避免返回点击无反应的幽灵结果（FL-09）。
     * 返回 `null` 表示原始 JSON 中不存在可解析的非空 `messages` 数组。
     */
    fun visibleMessageIdsFromSessionJson(rawJson: String): Set<String>? {
        if (rawJson.isEmpty()) return null
        var rootStart = 0
        while (rootStart < rawJson.length && rawJson[rootStart].isWhitespace()) rootStart += 1
        if (rootStart >= rawJson.length || rawJson[rootStart] != '{') return null
        val rootEnd = findEnclosingObjectEnd(rawJson, rootStart) ?: return null
        val rootMessageId = extractJsonStringField(rawJson, rootStart, rootEnd, "rootMessageId")
        val arrayStart = findTopLevelArrayStart(rawJson, rootStart, rootEnd, "messages") ?: return null
        val records = ArrayList<MessageTreeLink>()
        var pos = arrayStart + 1
        while (pos < rootEnd) {
            val c = rawJson[pos]
            if (c == ']') break
            if (c == '{') {
                val objEnd = findEnclosingObjectEnd(rawJson, pos) ?: break
                val id = extractJsonStringField(rawJson, pos, objEnd, "id")
                if (!id.isNullOrBlank()) {
                    records.add(
                        MessageTreeLink(
                            id = id,
                            parentId = extractJsonStringField(rawJson, pos, objEnd, "parentId"),
                            selectedChildId = extractJsonStringField(rawJson, pos, objEnd, "selectedChildId"),
                        )
                    )
                }
                pos = objEnd
                continue
            }
            if (c == '"') {
                val sEnd = findJsonStringEnd(rawJson, pos, rootEnd) ?: break
                pos = sEnd + 1
                continue
            }
            pos += 1
        }
        if (records.isEmpty()) return null
        return visibleMessageIds(records, rootMessageId)
    }

    /** 按 `ChatMessage.normalizedTree()` / `ChatSession.visibleMessages()` 的规则从轻量树指针中解析可见分支 ID。 */
    private fun visibleMessageIds(records: List<MessageTreeLink>, rootMessageId: String?): Set<String> {
        val byId = LinkedHashMap<String, MessageTreeLink>(records.size * 2)
        for (r in records) if (r.id !in byId) byId[r.id] = r
        if (byId.isEmpty()) return emptySet()
        val hasAnyLinks = records.any { it.parentId != null || it.selectedChildId != null }
        if (rootMessageId == null && !hasAnyLinks) return byId.keys.toSet()
        val repairedRoot = records.firstOrNull { it.parentId == null || it.parentId !in byId }?.id ?: records.first().id
        val root = rootMessageId?.takeIf { it in byId } ?: repairedRoot
        val lastChildByParent = HashMap<String, String>(byId.size * 2)
        for ((id, msg) in byId) {
            val parent = msg.parentId
            if (parent != null) lastChildByParent[parent] = id
        }
        val out = LinkedHashSet<String>()
        var cursor: String? = root
        while (cursor != null) {
            val msg = byId.remove(cursor) ?: break
            out.add(msg.id)
            val nextId = msg.selectedChildId
            cursor = if (nextId != null && nextId in byId) nextId else lastChildByParent[msg.id]?.takeIf { it in byId }
        }
        return if (out.isEmpty()) records.map { it.id }.toCollection(LinkedHashSet()) else out
    }

    private fun findTopLevelArrayStart(json: String, objStart: Int, objEnd: Int, fieldName: String) =
        findTopLevelContainer(json, objStart, objEnd, fieldName, '[')

    /** Locate a direct child container without mistaking JSON quoted in a chat for metadata. */
    private fun findTopLevelContainer(json: String, objStart: Int, objEnd: Int, fieldName: String, open: Char): Int? {
        var i = objStart + 1
        var depth = 0
        while (i < objEnd) {
            val c = json[i]
            if (c == '"') {
                val keyEnd = findJsonStringEnd(json, i, objEnd) ?: return null
                if (depth == 0) {
                    val keyMatches = (keyEnd - i - 1) == fieldName.length &&
                        json.regionMatches(i + 1, fieldName, 0, fieldName.length)
                    var j = keyEnd + 1
                    while (j < objEnd && json[j].isWhitespace()) j += 1
                    if (j < objEnd && json[j] == ':') {
                        j += 1
                        while (j < objEnd && json[j].isWhitespace()) j += 1
                        if (keyMatches && j < objEnd && json[j] == open) return j
                    }
                }
                i = keyEnd + 1
                continue
            }
            when (c) {
                '{', '[' -> depth += 1
                '}', ']' -> if (depth > 0) depth -= 1
            }
            i += 1
        }
        return null
    }

    /**
     * Extracts `(answerTexts, thinkingTexts)` from a single message's `"blocks":[...]` array
     * without decoding the outer session JSON.
     */
    private fun extractMessageBlockTexts(json: String, objStart: Int, objEnd: Int): Pair<List<String>, List<String>> {
        var i = objStart + 1
        var depth = 0
        var arrayStart = -1
        while (i < objEnd) {
            val c = json[i]
            if (c == '"') {
                val keyEnd = findJsonStringEnd(json, i, objEnd) ?: break
                if (depth == 0 && (keyEnd - i - 1) == 6 && json.regionMatches(i + 1, "blocks", 0, 6)) {
                    var j = keyEnd + 1
                    while (j < objEnd && json[j].isWhitespace()) j += 1
                    if (j < objEnd && json[j] == ':') {
                        j += 1
                        while (j < objEnd && json[j].isWhitespace()) j += 1
                        if (j < objEnd && json[j] == '[') {
                            arrayStart = j
                            break
                        }
                    }
                }
                i = keyEnd + 1
                continue
            }
            when (c) {
                '{', '[' -> depth += 1
                '}', ']' -> if (depth > 0) depth -= 1
            }
            i += 1
        }
        if (arrayStart < 0) return emptyList<String>() to emptyList()

        val answers = ArrayList<String>(2)
        val thinkings = ArrayList<String>(1)
        var pos = arrayStart + 1
        while (pos < objEnd) {
            val ch = json[pos]
            if (ch == ']') break
            if (ch == '{') {
                val blockEnd = findEnclosingObjectEnd(json, pos) ?: break
                val bType = extractJsonStringField(json, pos, blockEnd, "type")
                if (bType == "text" || bType == "thinking") {
                    val bText = extractJsonStringField(json, pos, blockEnd, "text")
                    if (!bText.isNullOrEmpty()) {
                        if (bType == "text") answers.add(bText) else thinkings.add(bText)
                    }
                }
                pos = blockEnd
                continue
            }
            if (ch == '"') {
                val sEnd = findJsonStringEnd(json, pos, objEnd) ?: break
                pos = sEnd + 1
                continue
            }
            pos += 1
        }
        return answers to thinkings
    }

    private fun findEnclosingObjectStart(json: String, pos: Int): Int? {
        var depth = 0
        var inString = false
        var i = pos
        while (i >= 0) {
            val c = json[i]
            if (c == '"' && !isEscapedQuote(json, i)) {
                inString = !inString
            } else if (!inString) {
                when (c) {
                    '}' -> depth += 1
                    '{' -> if (depth == 0) return i else depth -= 1
                }
            }
            i -= 1
        }
        return null
    }

    private fun findEnclosingObjectEnd(json: String, objStart: Int): Int? {
        var depth = 0
        var inString = false
        var i = objStart
        val n = json.length
        while (i < n) {
            val c = json[i]
            if (inString) {
                if (c == '\\') {
                    i += 2
                    continue
                }
                if (c == '"') inString = false
            } else {
                when (c) {
                    '"' -> inString = true
                    '{' -> depth += 1
                    '}' -> {
                        depth -= 1
                        if (depth == 0) return i + 1
                    }
                }
            }
            i += 1
        }
        return null
    }

    private fun isEscapedQuote(s: String, quoteIdx: Int): Boolean {
        var backslashes = 0
        var i = quoteIdx - 1
        while (i >= 0 && s[i] == '\\') {
            backslashes += 1
            i -= 1
        }
        return (backslashes and 1) == 1
    }

    /**
     * Scans only top-level properties of the single message object `[objStart, objEnd)`
     * so nested `"blocks":[...]` fields cannot shadow the message's own `"content"` / `"reasoning"`.
     */
    private fun extractJsonStringField(json: String, objStart: Int, objEnd: Int, fieldName: String): String? {
        var i = objStart + 1
        var depth = 0
        while (i < objEnd) {
            val c = json[i]
            if (c == '"') {
                val keyEnd = findJsonStringEnd(json, i, objEnd) ?: return null
                if (depth == 0) {
                    val keyMatches = (keyEnd - i - 1) == fieldName.length &&
                        json.regionMatches(i + 1, fieldName, 0, fieldName.length)
                    var j = keyEnd + 1
                    while (j < objEnd && json[j].isWhitespace()) j += 1
                    if (j < objEnd && json[j] == ':') {
                        j += 1
                        while (j < objEnd && json[j].isWhitespace()) j += 1
                        if (keyMatches && j < objEnd && json[j] == '"') {
                            val valEnd = findJsonStringEnd(json, j, objEnd) ?: return null
                            return unescapeJsonString(json, j + 1, valEnd)
                        }
                    }
                }
                i = keyEnd + 1
                continue
            }
            when (c) {
                '{', '[' -> depth += 1
                '}', ']' -> if (depth > 0) depth -= 1
            }
            i += 1
        }
        return null
    }

    private fun findJsonStringEnd(json: String, openQuote: Int, limit: Int): Int? {
        var i = openQuote + 1
        while (i < limit) {
            val c = json[i]
            if (c == '\\') {
                i += 2
                continue
            }
            if (c == '"') return i
            i += 1
        }
        return null
    }

    private fun unescapeJsonString(json: String, start: Int, end: Int): String {
        var hasEscape = false
        for (i in start until end) {
            if (json[i] == '\\') {
                hasEscape = true
                break
            }
        }
        if (!hasEscape) return json.substring(start, end)
        val sb = StringBuilder(end - start)
        var i = start
        while (i < end) {
            val c = json[i]
            if (c == '\\' && i + 1 < end) {
                when (val next = json[i + 1]) {
                    '"' -> { sb.append('"'); i += 2 }
                    '\\' -> { sb.append('\\'); i += 2 }
                    '/' -> { sb.append('/'); i += 2 }
                    'n' -> { sb.append('\n'); i += 2 }
                    'r' -> { sb.append('\r'); i += 2 }
                    't' -> { sb.append('\t'); i += 2 }
                    'b' -> { sb.append('\b'); i += 2 }
                    'f' -> { sb.append('\u000C'); i += 2 }
                    'u' -> {
                        if (i + 5 < end) {
                            val hex = json.substring(i + 2, i + 6).toIntOrNull(16)
                            if (hex != null) {
                                sb.append(hex.toChar())
                                i += 6
                                continue
                            }
                        }
                        sb.append(next)
                        i += 2
                    }
                    else -> { sb.append(next); i += 2 }
                }
            } else {
                sb.append(c)
                i += 1
            }
        }
        return sb.toString()
    }

    /**
     * Deterministic FNV-1a 64-bit hash for O(1) incremental message-change detection.
     */
    fun stableHash64(text: String): Long {
        var h = -3750763034362895579L // 0xcbf29ce484222325
        for (i in 0 until text.length) {
            h = h xor text[i].code.toLong()
            h *= 1099511628211L
        }
        return h
    }
}
