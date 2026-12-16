package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import kotlin.math.ln

/** Pure retrieval policy. FTS is optional and can only boost an already-visible candidate. */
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
        var usedTokens = 0
        val pinnedLore = mutableListOf<WorldbookEntry>()
        for (entry in allowedLore.filter { it.activationMode == LoreActivationMode.ALWAYS }.sortedByDescending { it.priority }) {
            val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
            if (usedTokens + tok <= maxTokenBudget) {
                pinnedLore.add(entry)
                usedTokens += tok
            }
        }

        val pinnedMemories = mutableListOf<CharacterMemoryEntry>()
        val activeStateMemories = mutableListOf<CharacterMemoryEntry>()
        if (forCharacter != null) {
            for (mem in forCharacter.memories.filter { it.isPinned && it.slotKey.isBlank() }) {
                val tok = ContextCompaction.estimateTextTokens(mem.content)
                if (usedTokens + tok <= maxTokenBudget) {
                    pinnedMemories.add(mem)
                    usedTokens += tok
                }
            }
            // Active unique-slot mutable states (latest safehouse, cipher, stance, disguise...) injected cleanly as mutable live state
            for (mem in forCharacter.memories.filter { it.slotKey.isNotBlank() }.sortedByDescending { it.updatedAt }.take(8)) {
                val tok = ContextCompaction.estimateTextTokens("${mem.slotKey} ${mem.content}")
                if (usedTokens + tok <= maxTokenBudget) {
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

        if (queryTerms.isNotEmpty() && usedTokens < maxTokenBudget) {
            val remainingLore = allowedLore.filter {
                it.id !in usedLoreIds &&
                    it.activationMode == LoreActivationMode.KEYWORD
            }
            val unpinnedMems = forCharacter?.memories?.filter { it.id !in usedMemIds }.orEmpty()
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
                // Direct keyword trigger first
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

    internal val STOP_WORDS = setOf(
        "什么", "怎么", "为什么", "不是", "没有", "可以", "这个", "那个", "一个", "我们", "你们", "他们", "她们",
        "自己", "知道", "觉得", "现在", "时候", "因为", "所以", "但是", "如果", "就是", "还是", "已经", "一下",
        "一点", "这样", "那样", "这里", "那里", "其实", "应该", "需要", "可能", "一定", "非常", "然后", "继续",
    )
}
