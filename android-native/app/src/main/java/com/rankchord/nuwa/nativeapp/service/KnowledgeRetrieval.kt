package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import kotlin.math.ln

/**
 * 模块职责：角色工作坊世界书（Worldbook Lore）与角色长期记忆（Character Memory）的三层渐进式混合检索引擎与信息迷雾（Information Fog）权限隔离器。
 * 调用链与依赖：由 [CharacterCreationService] 在角色对话与导演主会话上下文装配时调用；依赖 [ContextCompaction.estimateTextTokens] 控制 Token 预算，可选接入 SQLite FTS4 倒排候选集回调 `lookup`。
 * 核心约束与容错边界：
 * 1. 视角信息迷雾隔离：当 `forCharacter != null`（子角色视角）时，严格剔除 `DIRECTOR_ONLY` 导演机密与其他角色专属私有设定，并将本可命中触发词但被权限拦截的条目记入 `blockedSecretTitles` 供可观测性追踪；当 `forCharacter == null`（导演视角）时可见全部启用设定。
 * 2. 三层严格 Token 预算分配（默认 2800 Token）：
 *    - Tier 1（常驻核心）：按优先级注入 `ALWAYS` 世界书、角色置顶记忆及最多 8 个最新唯一状态槽记忆（`activeStateMemories`）；
 *      其中常驻世界书与置顶记忆合计受 62% 子预算上限约束，并为实时状态槽与动态召回保留保底预算，避免长篇置顶内容静默饿死状态槽/FTS 召回（FL-48）；
 *    - Tier 2（确定性关键词 + 1-hop 关联扩散）：扫描提问+近期上下文精确触发 `KEYWORD` 条目，并对已触发条目正文再做一跳关键词级联激活；
 *    - Tier 3（FTS4 助推 + 单趟 TF-IDF 隐式召回）：对未精确触发的候选集执行单趟词频/逆文档频率打分（FTS 命中仅提供 1.2x 排序加权，绝不越权绕过可见性过滤或否决高分文本匹配）。
 */
internal object KnowledgeRetrieval {
    /**
     * Retrieves structured Worldbook & Character Memory context for either:
     * - **Character perspective** (`forCharacter != null`): strictly filters out `DIRECTOR_ONLY` secrets and
     *   other characters' private lore (`Information Fog`), plus retrieves the character's own memories!
     * - **Director Main Session perspective** (`forCharacter == null`): sees all enabled Worldbook entries
     *   (including `DIRECTOR_ONLY` plot twists) so the Main Session Agent can decide what background slice to pass!
     */
    fun retrieveKnowledge(
        queryText: String,
        recentContextText: String = "",
        groupEntries: List<WorldbookEntry> = emptyList(),
        forCharacter: CharacterCard? = null,
        maxTokenBudget: Int = 2_800,
        lookup: (String, Set<String>, String?) -> Pair<Set<String>, Set<String>> = { _, _, _ ->
            emptySet<String>() to emptySet()
        },
    ): KnowledgeRetrievalResult {
        val combinedScanLower = "$queryText\n$recentContextText".lowercase()
        val enabledEntries = groupEntries.filter { it.enabled && it.activationMode != LoreActivationMode.MANUAL_ONLY }

        val blockedSecrets = mutableListOf<String>()
        val allowedLore = if (forCharacter != null) {
            enabledEntries.filter { entry ->
                val allowed = entry.isVisibleToCharacter(forCharacter.id)
                if (!allowed && matchesLoreTriggers(entry, combinedScanLower)) {
                    blockedSecrets.add(entry.title)
                }
                allowed
            }
        } else {
            enabledEntries
        }

        // Tier 1: Pinned Core (Always-active Worldbook rules + Pinned Character Memories)
        // 常驻世界书与置顶记忆共享受限子预算，剩余预算留给实时状态槽与动态（关键词/FTS）召回，防止长篇常驻内容饿死实时状态。
        val tier1Budget = (maxTokenBudget * TIER1_MAX_PERCENT / 100).coerceAtLeast(minOf(400, maxTokenBudget))
            .coerceAtMost(maxTokenBudget)
        val dynamicReserve = (maxTokenBudget * DYNAMIC_RESERVE_PERCENT / 100).coerceAtLeast(minOf(80, maxTokenBudget / 4))
            .coerceAtMost(maxTokenBudget)
        val activeStateLimit = (maxTokenBudget - dynamicReserve).coerceAtLeast(0)
        var usedTokens = 0
        val pinnedLore = mutableListOf<WorldbookEntry>()
        for (entry in allowedLore.filter { it.activationMode == LoreActivationMode.ALWAYS }.sortedByDescending { it.priority }) {
            val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
            if (usedTokens + tok <= tier1Budget) {
                pinnedLore.add(entry)
                usedTokens += tok
            }
        }

        val pinnedMemories = mutableListOf<CharacterMemoryEntry>()
        val activeStateMemories = mutableListOf<CharacterMemoryEntry>()
        if (forCharacter != null) {
            for (mem in forCharacter.memories.filter { it.isPinned && it.slotKey.isBlank() }) {
                val tok = ContextCompaction.estimateTextTokens(mem.content)
                if (usedTokens + tok <= tier1Budget) {
                    pinnedMemories.add(mem)
                    usedTokens += tok
                }
            }
            // Active unique-slot mutable states (latest safehouse, cipher, stance, disguise...) injected cleanly as mutable live state;
            // 受 activeStateLimit 约束，为动态召回保留至少 dynamicReserve 的保底预算。
            for (mem in forCharacter.memories.filter { it.slotKey.isNotBlank() }.sortedByDescending { it.updatedAt }.take(8)) {
                val tok = ContextCompaction.estimateTextTokens("${mem.slotKey} ${mem.content}")
                if (usedTokens + tok <= activeStateLimit) {
                    activeStateMemories.add(mem)
                    usedTokens += tok
                }
            }
        }

        val usedLoreIds = pinnedLore.map { it.id }.toHashSet()
        val usedMemIds = (pinnedMemories.map { it.id } + activeStateMemories.map { it.id }).toHashSet()

        // Tier 2: Deterministic Lorebook Trigger Matcher + 1-hop Associative Expansion
        val triggeredLore = mutableListOf<WorldbookEntry>()
        val keywordCandidates = allowedLore
            .filter { it.id !in usedLoreIds && it.activationMode == LoreActivationMode.KEYWORD }
            .sortedByDescending { it.priority }

        for (entry in keywordCandidates) {
            if (usedTokens >= maxTokenBudget - 32) break
            if (matchesLoreTriggers(entry, combinedScanLower)) {
                val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
                if (usedTokens + tok <= maxTokenBudget) {
                    triggeredLore.add(entry)
                    usedLoreIds.add(entry.id)
                    usedTokens += tok
                }
            }
        }
        // 1-hop associative expansion: if triggered entry mentions another entry's keyword/title
        if (triggeredLore.isNotEmpty() && usedTokens < maxTokenBudget - 32) {
            val firstHopLower = triggeredLore.joinToString("\n") { it.content }.lowercase()
            for (entry in keywordCandidates) {
                if (usedTokens >= maxTokenBudget - 32) break
                if (entry.id in usedLoreIds) continue
                if (matchesLoreTriggers(entry, firstHopLower)) {
                    val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
                    if (usedTokens + tok <= maxTokenBudget) {
                        triggeredLore.add(entry)
                        usedLoreIds.add(entry.id)
                        usedTokens += tok
                    }
                }
            }
        }

        // Tier 3: SQLite FTS4 Inverted Index + IDF Hybrid Retrieval (catches implicit recall without exact trigger word)
        val ftsRecalledLore = mutableListOf<WorldbookEntry>()
        val recalledMemories = mutableListOf<CharacterMemoryEntry>()
        val queryTerms = extractKnowledgeTerms(queryText)
        val unpinnedMems = forCharacter?.memories?.filter { it.id !in usedMemIds }.orEmpty()

        // 非置顶角色记忆的关键词直击唤醒不依赖 queryTerms：短追问/停用词（"嗯？""继续""为什么？"）时
        // queryTerms 为空，仍需扫描提问与最近 4 轮对话命中角色记忆关键词（FL-48）。
        if (forCharacter != null && unpinnedMems.isNotEmpty()) {
            for (mem in unpinnedMems) {
                if (mem.keywords.any { kw -> val c = kw.trim().lowercase(); c.length >= 2 && combinedScanLower.contains(c) }) {
                    val tok = ContextCompaction.estimateTextTokens(mem.content)
                    if (usedTokens + tok <= maxTokenBudget) {
                        recalledMemories.add(mem)
                        usedMemIds.add(mem.id)
                        usedTokens += tok
                    }
                }
            }
        }

        if (queryTerms.isNotEmpty() && usedTokens < maxTokenBudget) {
            val remainingLore = allowedLore.filter {
                it.id !in usedLoreIds &&
                    it.activationMode == LoreActivationMode.KEYWORD
            }
            val ftsCandidateIds = if (remainingLore.isNotEmpty() || unpinnedMems.isNotEmpty()) {
                lookup(
                    queryText,
                    remainingLore.mapTo(linkedSetOf()) { it.groupId },
                    if (unpinnedMems.isNotEmpty()) forCharacter?.id else null,
                )
            } else {
                emptySet<String>() to emptySet()
            }

            // Rank remaining lore entries via IDF + FTS4 boost
            if (remainingLore.isNotEmpty()) {
                val rankedLore = scoreDocumentsByIdf(
                    docs = remainingLore,
                    terms = queryTerms,
                    ftsBoostIds = ftsCandidateIds.first,
                    textOf = { "${it.title} ${it.keywords.joinToString(" ")}\n${it.content}" },
                    keywordsOf = { it.keywords + it.title },
                    idOf = { it.id },
                )
                for ((entry, _) in rankedLore.take(3)) {
                    val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
                    if (usedTokens + tok <= maxTokenBudget) {
                        ftsRecalledLore.add(entry)
                        usedLoreIds.add(entry.id)
                        usedTokens += tok
                    }
                }
            }

            // Rank character's non-pinned memories via keyword match + FTS4 + IDF
            if (forCharacter != null && unpinnedMems.isNotEmpty()) {
                // 关键词直击已在门控外完成；此处仅对尚未命中的记忆做 FTS4 + IDF 隐式召回
                val leftForIdf = unpinnedMems.filter { it.id !in usedMemIds }
                if (leftForIdf.isNotEmpty()) {
                    val rankedMems = scoreDocumentsByIdf(
                        docs = leftForIdf,
                        terms = queryTerms,
                        ftsBoostIds = ftsCandidateIds.second,
                        textOf = { "${it.keywords.joinToString(" ")}\n${it.content}" },
                        keywordsOf = { it.keywords },
                        idOf = { it.id },
                    )
                    for ((mem, _) in rankedMems.take(4)) {
                        val tok = ContextCompaction.estimateTextTokens(mem.content)
                        if (usedTokens + tok <= maxTokenBudget) {
                            recalledMemories.add(mem)
                            usedMemIds.add(mem.id)
                            usedTokens += tok
                        }
                    }
                }
            }
        }

        return KnowledgeRetrievalResult(
            pinnedLore = pinnedLore,
            triggeredLore = triggeredLore,
            ftsRecalledLore = ftsRecalledLore,
            pinnedMemories = pinnedMemories,
            activeStateMemories = activeStateMemories,
            recalledMemories = recalledMemories,
            blockedSecretTitles = blockedSecrets.distinct(),
        )
    }

    /** 判断世界书条目 [entry] 的去括号短标题（2..16 字符无空格）或任一关键词是否在扫描文本 [scanLower] 中精确出现。 */
    private fun matchesLoreTriggers(entry: WorldbookEntry, scanLower: String): Boolean {
        val rawTitle = entry.title
        val titleClean = if (rawTitle.indexOfAny(TITLE_BRACKET_CHARS) >= 0) {
            TITLE_STRIP_REGEX.replace(rawTitle, " ").trim().lowercase()
        } else {
            rawTitle.trim().lowercase()
        }
        if (titleClean.length in 2..16 && !titleClean.contains(' ') && scanLower.contains(titleClean)) {
            return true
        }
        val kws = entry.keywords
        for (i in kws.indices) {
            val clean = kws[i].trim().lowercase()
            if (clean.length >= 2 && scanLower.contains(clean)) {
                return true
            }
        }
        return false
    }

    /**
     * 单趟 O(M * K) 逆文档频率（IDF）+ 关键词命中加权 + FTS4 候选助推文档排序器（仅扫描已通过可见性与归属校验的文档池）。
     */
    private fun <T> scoreDocumentsByIdf(
        docs: List<T>,
        terms: List<String>,
        ftsBoostIds: Set<String>,
        textOf: (T) -> String,
        keywordsOf: (T) -> List<String>,
        idOf: (T) -> String,
    ): List<Pair<T, Double>> {
        if (docs.isEmpty() || terms.isEmpty()) return emptyList()
        val totalN = docs.size
        // All documents have already passed visibility and ownership checks. A truncated
        // or stale FTS page can improve rank but cannot veto a stronger text match.
        val pool = docs
        val m = pool.size
        val lowerTexts = Array(m) { idx -> textOf(pool[idx]).lowercase() }
        val scores = DoubleArray(m)
        val hitDocIndices = IntArray(m)
        var anyHit = false

        // Single-pass DF + TF-IDF accumulation (scans each (doc, term) pair at most ONCE!)
        for (term in terms) {
            var df = 0
            for (idx in 0 until m) {
                if (lowerTexts[idx].contains(term)) {
                    hitDocIndices[df++] = idx
                }
            }
            if (df > 0) {
                anyHit = true
                val idf = ln((totalN + 1.5) / (df + 0.5)) + 0.6
                val lenMul = if (term.length >= 3) 1.6 else 1.0
                val weight = idf * lenMul
                for (h in 0 until df) {
                    val idx = hitDocIndices[h]
                    val kws = keywordsOf(pool[idx])
                    var kwHit = false
                    for (k in kws.indices) {
                        if (kws[k].lowercase().contains(term)) {
                            kwHit = true
                            break
                        }
                    }
                    scores[idx] += if (kwHit) weight * 1.65 else weight
                }
            }
        }
        if (!anyHit) return emptyList()

        val minScore = if (totalN <= 6) 1.3 else 1.75
        val scored = mutableListOf<Pair<T, Double>>()
        for (idx in 0 until m) {
            var s = scores[idx]
            if (s <= 0.0) continue
            val doc = pool[idx]
            if (idOf(doc) in ftsBoostIds) {
                s *= 1.2
            }
            if (s >= minScore) {
                scored.add(doc to s)
            }
        }
        return scored.sortedByDescending { it.second }
    }

    /** 从用户查询（超 600 字符时采样前 360 + 后 240 字符）中提取最多 36 个检索词（引号专名优先 -> ASCII 标识符 -> 汉字 3-gram 优先于 2-gram）。 */
    private fun extractKnowledgeTerms(rawQuery: String): List<String> {
        val sample = if (rawQuery.length > 600) rawQuery.take(360) + "\n" + rawQuery.takeLast(240) else rawQuery
        val out = LinkedHashSet<String>()
        for (m in QUOTED_REGEX.findAll(sample)) {
            val inner = m.groupValues[1].trim().lowercase()
            if (inner.length in 2..16 && inner !in STOP_WORDS) out.add(inner)
        }
        for (m in ASCII_REGEX.findAll(sample)) {
            if (out.size >= 36) break
            out.add(m.value.lowercase())
        }
        for (m in CJK_REGEX.findAll(sample)) {
            if (out.size >= 36) break
            val run = m.value
            for (len in 3 downTo 2) {
                if (run.length < len) continue
                for (i in 0..(run.length - len)) {
                    if (out.size >= 36) break
                    val sub = run.substring(i, i + len)
                    if (sub !in STOP_WORDS) out.add(sub)
                }
            }
        }
        return out.toList()
    }

    private val TITLE_BRACKET_CHARS = charArrayOf('【', '】', '[', ']', '《', '》', '(', ')', '（', '）')
    private val TITLE_STRIP_REGEX = Regex("""[【】\[\]《》()（）]""")
    private val QUOTED_REGEX = Regex("""[「『“"]([^「『“"」』”]{2,16})[」』”"]""")
    private val ASCII_REGEX = Regex("""[A-Za-z0-9][A-Za-z0-9._-]{1,}""")
    private val CJK_REGEX = Regex("""[\u4e00-\u9fff]{2,}""")

    /** Tier-1 常驻世界书 + 置顶记忆合计最多可占用的总预算百分比（60–65% 区间取 62%）。 */
    private const val TIER1_MAX_PERCENT = 62
    /** 为关键词/1-hop/FTS/IDF 等动态召回保留的最低总预算百分比。 */
    private const val DYNAMIC_RESERVE_PERCENT = 12

    internal val STOP_WORDS = setOf(
        "什么", "怎么", "为什么", "不是", "没有", "可以", "这个", "那个", "一个", "我们", "你们", "他们", "她们",
        "自己", "知道", "觉得", "现在", "时候", "因为", "所以", "但是", "如果", "就是", "还是", "已经", "一下",
        "一点", "这样", "那样", "这里", "那里", "其实", "应该", "需要", "可能", "一定", "非常", "然后", "继续",
    )
}
