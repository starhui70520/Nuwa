package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import java.util.UUID

data class ParsedCharacterCall(
    val characterName: String,
    val injectedKnowledge: String,
    val promptToCharacter: String,
)

data class CharacterDialogueOutcome(
    val replyText: String,
    val retrieval: KnowledgeRetrievalResult,
    val elapsedMs: Long,
)

/**
 * Character Dialogue API, Character Memory Extractor, and Protocol-Agnostic Creation Director Orchestrator.
 *
 * Works across ALL protocols (DeepSeek Account, RankAI Free, OpenAI, Anthropic, Gemini) and 1M long-context
 * mode without relying on server-restricted `tools` schemas.
 */
object CharacterCreationService {

    private const val OPEN_TAG_PREFIX = "<call_character"
    private const val CLOSE_TAG = "</call_character>"

    private val CALL_BLOCK_REGEX = Regex(
        """<call_character\b([^>]*)>([\s\S]*?)</call_character>""",
        RegexOption.IGNORE_CASE,
    )
    private val NAME_ATTR_REGEX = Regex("""name\s*=\s*["'「]([^"'」]+)["'」]""", RegexOption.IGNORE_CASE)
    private val KNOWLEDGE_TAG_REGEX = Regex("""<knowledge>([\s\S]*?)</knowledge>""", RegexOption.IGNORE_CASE)
    private val PROMPT_TAG_REGEX = Regex("""<prompt>([\s\S]*?)</prompt>""", RegexOption.IGNORE_CASE)

    // MARK: - 1. Direct Character System Prompt & Knowledge Injection

    /**
     * Zone-1 Static System Prompt for a Character (either in 1v1 RP chat or when invoked via Character Dialogue API).
     * Keeps static card + pinned rules at the top for maximum Prefix Cache reuse.
     */
    fun buildCharacterSystemPrompt(
        character: CharacterCard,
        group: CreationGroup?,
        pinnedLore: List<WorldbookEntry>,
        pinnedMemories: List<CharacterMemoryEntry>,
        isSubAgentInvocation: Boolean,
    ): String = buildString {
        append("你将严格扮演角色「${character.name}」")
        if (character.aliases.isNotEmpty()) {
            append("（别名/称呼：${character.aliases.joinToString("、")}）")
        }
        append("。\n\n")

        append("【角色性格与语言风格】\n")
        append(character.personality.trim().ifEmpty { "贴合角色身份自然表达。" })
        append("\n\n")

        append("【角色设定与背景】\n")
        append(character.persona.trim().ifEmpty { "暂无额外设定。" })
        append("\n\n")

        if (group != null) {
            append("【所属世界/企划：${group.name}】\n")
            if (group.description.isNotBlank()) {
                append(group.description.trim()).append("\n")
            }
            append("\n")
        }

        if (pinnedLore.isNotEmpty()) {
            append("【常驻世界观法则（角色已知）】\n")
            for (lore in pinnedLore) {
                append("- 《${lore.title}》：${lore.content.trim()}\n")
            }
            append("\n")
        }

        if (pinnedMemories.isNotEmpty()) {
            append("【角色核心长期记忆】\n")
            for (mem in pinnedMemories) {
                append("- ${mem.content.trim()}\n")
            }
            append("\n")
        }

        append("【演绎铁律】\n")
        append("1. 始终以「${character.name}」的第一视角、性格底色与口癖作出反应，严禁跳出角色解释设定或自称AI。\n")
        append("2. 严守认知边界：你只知道上述设定、你自己的记忆以及当前场景明确告知你的信息，绝不开启上帝视角未卜先知。\n")
        if (isSubAgentInvocation) {
            append("3. 当前你正被创作主会话调用「角色对话接口」：请直接给出「${character.name}」在当下情境中的真实动作神态、心理直觉与原声台词（精炼鲜活，120～360字左右），供主会话采纳成文。")
        } else {
            append("3. 自然承接用户互动，兼具贴合人设的动作神态细节与鲜活台词。")
        }
    }

    /**
     * Zone-4 Dynamic Knowledge Prefix injected only on the active turn when keyword/FTS4 knowledge hits.
     */
    fun buildDynamicCharacterKnowledgePrefix(
        retrieval: KnowledgeRetrievalResult,
        injectedDirectorKnowledge: String = "",
    ): String {
        val dynamicLore = retrieval.triggeredLore + retrieval.ftsRecalledLore
        val dynamicMems = retrieval.recalledMemories
        val cleanInjected = injectedDirectorKnowledge.trim()
        if (dynamicLore.isEmpty() && dynamicMems.isEmpty() && cleanInjected.isEmpty()) return ""

        return buildString {
            append("<character_context_slice>\n")
            if (cleanInjected.isNotEmpty()) {
                append("【当前场景与主会话透传背景】\n")
                append(cleanInjected).append("\n")
            }
            if (dynamicLore.isNotEmpty()) {
                append("【关联世界书设定（角色知情范围）】\n")
                for (entry in dynamicLore) {
                    append("- [").append(entry.category).append("] ").append(entry.title).append("：")
                        .append(entry.content.trim()).append("\n")
                }
            }
            if (dynamicMems.isNotEmpty()) {
                append("【唤醒的角色相关记忆】\n")
                for (mem in dynamicMems) {
                    append("- ").append(mem.content.trim()).append("\n")
                }
            }
            append("</character_context_slice>")
        }
    }

    // MARK: - 2. Isolated Character Dialogue Interface (`invokeCharacterDialogue`)

    /**
     * Executes an isolated, perspective-filtered dialogue request against [character].
     * The character ONLY sees:
     *   - Its own CharacterCard (`name`, `personality`, `persona`)
     *   - Its own `CharacterMemoryEntry` items (pinned + keyword/FTS4 recalled)
     *   - Worldbook entries permitted by `entry.isVisibleToCharacter(character.id)` (strictly blocking `DIRECTOR_ONLY`!)
     *   - The selective [injectedKnowledge] passed by the Main Session Agent
     */
    suspend fun invokeCharacterDialogue(
        aiClient: AiStreamClient,
        knowledgeDb: KnowledgeDatabase,
        settings: AppSettings,
        character: CharacterCard,
        group: CreationGroup?,
        groupWorldbook: List<WorldbookEntry>,
        injectedKnowledge: String,
        promptToCharacter: String,
        onDelta: (String) -> Unit,
    ): CharacterDialogueOutcome {
        val startMs = System.currentTimeMillis()
        val retrieval = knowledgeDb.retrieveKnowledge(
            queryText = "$promptToCharacter\n$injectedKnowledge",
            recentContextText = "",
            groupEntries = groupWorldbook,
            forCharacter = character,
            maxTokenBudget = 2_400,
        )
        val sysPrompt = buildCharacterSystemPrompt(
            character = character,
            group = group,
            pinnedLore = retrieval.pinnedLore,
            pinnedMemories = retrieval.pinnedMemories,
            isSubAgentInvocation = true,
        )
        val contextSlice = buildDynamicCharacterKnowledgePrefix(
            retrieval = retrieval,
            injectedDirectorKnowledge = injectedKnowledge,
        )
        val userContent = buildString {
            if (contextSlice.isNotEmpty()) {
                append(contextSlice).append("\n\n")
            }
            append("【当前情境与对手戏输入】\n")
            append(promptToCharacter.trim())
        }

        val params = StreamChatParams(
            protocol = settings.effectiveProtocol,
            baseUrl = settings.effectiveBaseUrl,
            secret = settings.effectiveSecret,
            useAccount = settings.isUsingDeepSeekAccount,
            model = settings.effectiveModel(thinking = false),
            systemPrompt = sysPrompt,
            history = emptyList(),
            compactions = null,
            question = ChatMessage(role = "user", content = userContent),
            prefixReply = null,
            thinkingEnabled = false,
            searchEnabled = false,
            wantsTitle = false,
            omitExtendedFor1M = true,
            imageCap = 0,
        )

        val buf = StringBuilder()
        aiClient.streamChat(params).collect { ev ->
            when (ev) {
                is StreamEvent.BlockStart -> {
                    if (ev.block is ReplyBlock.Text && ev.block.text.isNotEmpty()) {
                        buf.append(ev.block.text)
                        onDelta(buf.toString())
                    }
                }
                is StreamEvent.TextDelta -> {
                    if (ev.text.isNotEmpty()) {
                        buf.append(ev.text)
                        onDelta(buf.toString())
                    }
                }
                else -> Unit
            }
        }
        val elapsed = (System.currentTimeMillis() - startMs).coerceAtLeast(1L)
        return CharacterDialogueOutcome(
            replyText = buf.toString().trim(),
            retrieval = retrieval,
            elapsedMs = elapsed,
        )
    }

    // MARK: - 3. Creation Main Session (Director Agent) Prompt & `<call_character>` Parser

    fun buildCreationDirectorSystemPrompt(
        baseSystemPrompt: String,
        group: CreationGroup,
        cast: List<CharacterCard>,
        pinnedDirectorLore: List<WorldbookEntry>,
    ): String = buildString {
        if (baseSystemPrompt.isNotBlank()) {
            append(baseSystemPrompt.trim()).append("\n\n")
        }
        append("你当前处于创作分组「${group.name}」的主控创作会话（导演与叙事统筹 Agent）。\n")
        if (group.description.isNotBlank()) {
            append("企划简介：${group.description.trim()}\n")
        }
        append("\n")

        if (pinnedDirectorLore.isNotEmpty()) {
            append("【世界书常驻设定与导演大纲】\n")
            for (lore in pinnedDirectorLore) {
                val scopeTag = when (lore.visibilityScope) {
                    LoreVisibilityScope.DIRECTOR_ONLY -> "（仅导演主会话机密，角色不知情）"
                    LoreVisibilityScope.SPECIFIC_CHARACTERS -> "（仅部分指定角色知情）"
                    LoreVisibilityScope.ALL_CHARACTERS -> "（公开常识）"
                }
                append("- 《${lore.title}》$scopeTag：${lore.content.trim()}\n")
            }
            append("\n")
        }

        if (cast.isNotEmpty()) {
            append("【本创作分组可调用的独立角色对话接口】\n")
            for (c in cast) {
                val aliasNote = if (c.aliases.isNotEmpty()) "（别名：${c.aliases.joinToString("/")}）" else ""
                append("- 角色名：「${c.name}」$aliasNote｜性格摘要：${c.personality.trim().take(90)}｜设定摘要：${c.persona.trim().take(90)}\n")
            }
            append("\n")
            append(
                """
                【角色对话接口调用协议（重要）】
                当剧情推进、场景描写或用户提问涉及到上述某个（或某几个）角色出场发言、做决策或产生心理/动作反应时（尤其是用户点名或 @角色 时），请先调用该角色的对话接口获取其本色反应，不要直接越俎代庖替角色编造台词！
                调用方式：在输出正文前，先严格按以下 XML 格式输出 1～2 个调用块，并在输出完 `</call_character>` 后立即停止本轮输出，等待系统返回 `<character_response>`：
                <call_character name="角色精确名称">
                <knowledge>你选择性透露给该角色的当前环境、前情背景与线索（严禁把该角色不知情的「仅导演机密」透传给角色！）</knowledge>
                <prompt>当前向该角色抛出的具体情境、对手言行或需要TA回应的问题</prompt>
                </call_character>

                收到系统回传的 `<character_response name="...">...</character_response>` 后，请直接利用并融合该角色的真实台词、神态与态度，输出连贯、高质量的最终正文或回复（此时不要再输出 `<call_character>` 标签）。
                若用户仅在进行纯大纲探讨、设定咨询且无需角色出场发言，则无需输出 `<call_character>`，直接正常回复即可。
                """.trimIndent()
            )
        }
    }

    fun buildDirectorTurnKnowledgePrefix(retrieval: KnowledgeRetrievalResult): String {
        val dynamicLore = retrieval.triggeredLore + retrieval.ftsRecalledLore
        if (dynamicLore.isEmpty()) return ""
        return buildString {
            append("<worldbook_recalled_context>\n")
            for (lore in dynamicLore) {
                val scopeNote = when (lore.visibilityScope) {
                    LoreVisibilityScope.DIRECTOR_ONLY -> " [导演隐藏机密·勿直接透传给不知情角色]"
                    LoreVisibilityScope.SPECIFIC_CHARACTERS -> " [仅特定角色知情]"
                    LoreVisibilityScope.ALL_CHARACTERS -> ""
                }
                append("- 《${lore.title}》$scopeNote：${lore.content.trim()}\n")
            }
            append("</worldbook_recalled_context>")
        }
    }

    /**
     * Resolves a character from [cast] by exact name, alias, or substring match.
     */
    fun matchCharacterInCast(rawName: String, cast: List<CharacterCard>): CharacterCard? {
        val clean = rawName.trim().removeSurrounding("「", "」").removeSurrounding("\"", "\"").trim()
        if (clean.isEmpty() || cast.isEmpty()) return null
        val lower = clean.lowercase()
        return cast.firstOrNull { it.name.trim().lowercase() == lower }
            ?: cast.firstOrNull { c -> c.aliases.any { it.trim().lowercase() == lower } }
            ?: cast.firstOrNull { c -> c.name.lowercase().contains(lower) || lower.contains(c.name.lowercase()) }
    }

    /**
     * Extracts all complete `<call_character>...</call_character>` directives from raw director output,
     * plus any clean pre-tag narrative text written before the first `<call_character>`.
     */
    fun extractCharacterCalls(rawText: String): Pair<String, List<ParsedCharacterCall>> {
        val matches = CALL_BLOCK_REGEX.findAll(rawText).toList()
        if (matches.isEmpty()) return rawText to emptyList()

        val preText = rawText.substring(0, matches.first().range.first).trim()
        val calls = mutableListOf<ParsedCharacterCall>()
        for (m in matches) {
            val attrs = m.groupValues[1]
            val inner = m.groupValues[2]
            val attrName = NAME_ATTR_REGEX.find(attrs)?.groupValues?.getOrNull(1)?.trim().orEmpty()
            val knowledge = KNOWLEDGE_TAG_REGEX.find(inner)?.groupValues?.getOrNull(1)?.trim().orEmpty()
            val prompt = PROMPT_TAG_REGEX.find(inner)?.groupValues?.getOrNull(1)?.trim()
                ?: inner.replace(KNOWLEDGE_TAG_REGEX, "").trim()
            if (attrName.isNotEmpty() && prompt.isNotEmpty()) {
                calls.add(
                    ParsedCharacterCall(
                        characterName = attrName,
                        injectedKnowledge = knowledge,
                        promptToCharacter = prompt,
                    )
                )
            }
        }
        return preText to calls.take(3)
    }

    /**
     * Returns the safe visible prefix of a streaming director response while hiding any `<call_character...`
     * tag (including partial `<call_char` prefixes at the streaming tail) and any text after the first `<call_character`.
     */
    fun visibleDirectorStreamPrefix(rawStreamed: String): String {
        val lower = rawStreamed.lowercase()
        val fullTagIdx = lower.indexOf(OPEN_TAG_PREFIX)
        if (fullTagIdx >= 0) {
            return rawStreamed.substring(0, fullTagIdx).trimEnd()
        }
        // Check if the tail ends with a partial prefix of "<call_character"
        val maxCheck = minOf(OPEN_TAG_PREFIX.length - 1, lower.length)
        for (len in maxCheck downTo 1) {
            val tail = lower.substring(lower.length - len)
            if (OPEN_TAG_PREFIX.startsWith(tail)) {
                return rawStreamed.substring(0, rawStreamed.length - len)
            }
        }
        return rawStreamed
    }

    /**
     * Checks whether the director stream has finished emitting at least one complete `</call_character>`
     * AND is not currently inside another unclosed `<call_character` tag (or has drifted into post-tag prose),
     * allowing immediate cutover to Character Dialogue API execution without waiting for hallucinated continuation.
     */
    fun shouldCutoverToCharacterExecution(rawStreamed: String): Boolean {
        val lower = rawStreamed.lowercase()
        val lastClose = lower.lastIndexOf(CLOSE_TAG)
        if (lastClose < 0) return false
        val afterClose = lower.substring(lastClose + CLOSE_TAG.length)
        // If another `<call_character` has started after the last close, wait for it to close too
        if (afterClose.contains("<call_")) return false
        val trimmedAfter = afterClose.trim()
        if (trimmedAfter.startsWith("<")) {
            // Might be starting a second `<call_character`
            if (OPEN_TAG_PREFIX.startsWith(trimmedAfter.take(OPEN_TAG_PREFIX.length))) return false
        }
        // If model started writing > 18 chars of normal narrative after closing `</call_character>`, cut immediately!
        return trimmedAfter.length > 18
    }

    // MARK: - 4. Automated Character Key Memory Organizer ("角色记忆整理能力")

    /**
     * Distills 1..4 high-value, non-redundant key memory entries for [character] from recent dialogue or
     * creation-session interactions. Uses built-in free RankAI first (falling back to user's active model).
     */
    suspend fun extractNewCharacterMemories(
        aiClient: AiStreamClient,
        settings: AppSettings,
        character: CharacterCard,
        dialogueTranscript: String,
        sourceSessionId: String?,
    ): List<CharacterMemoryEntry> {
        if (dialogueTranscript.isBlank()) return emptyList()
        val existingList = if (character.memories.isEmpty()) {
            "（暂无既有记忆）"
        } else {
            character.memories.take(20).joinToString("\n") { "- ${it.content}" }
        }

        val systemPrompt = """
            你是一位精准的角色记忆档案整理员。请从给定的近期互动记录中，为角色「${character.name}」提炼需要长期记住的**新增关键记忆**（如：新发生的重大事件、与对话者的关系/态度变化、做出的承诺约定、新获知的秘密或重要物品变更）。
            严格规则：
            1. 只提取角色「${character.name}」亲身经历或明确知晓的事实，绝不写入角色不知情的场外上帝视角信息。
            2. 若与【既有记忆】重复或无实质新进展，请返回空数组 `[]`。
            3. 单条记忆控制在 18～65 字，客观凝练，附带 2～5 个检索关键词。
            4. 严格只输出合法的 JSON 数组，不要输出 Markdown 代码块或任何额外解释，格式如下：
            [{"content":"记忆内容","keywords":["关键词1","关键词2"],"pinned":false}]
        """.trimIndent()

        val userPrompt = """
            【角色名称】${character.name}
            【角色设定摘要】${character.persona.take(200)}
            
            【既有记忆（切勿重复提取）】
            $existingList
            
            【近期对话/剧情互动片段】
            ${dialogueTranscript.takeLast(8_000)}
        """.trimIndent()

        val rawJson = try {
            val rankSecret = settings.rcRankaiApiKey.trim().ifEmpty { NuwaDefaults.RANKAI_FALLBACK_KEY }
            collectSingleShotText(
                aiClient = aiClient,
                params = StreamChatParams(
                    protocol = ApiProtocol.OPENAI,
                    baseUrl = NuwaDefaults.RANKAI_BASE_URL,
                    secret = rankSecret,
                    useAccount = false,
                    model = NuwaDefaults.RANKAI_MODEL,
                    systemPrompt = systemPrompt,
                    history = emptyList(),
                    compactions = null,
                    question = ChatMessage(role = "user", content = userPrompt),
                    thinkingEnabled = false,
                    searchEnabled = false,
                    wantsTitle = false,
                    omitExtendedFor1M = true,
                    imageCap = 0,
                )
            )
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            if (!settings.hasActiveCredential) return emptyList()
            collectSingleShotText(
                aiClient = aiClient,
                params = StreamChatParams(
                    protocol = settings.effectiveProtocol,
                    baseUrl = settings.effectiveBaseUrl,
                    secret = settings.effectiveSecret,
                    useAccount = settings.isUsingDeepSeekAccount,
                    model = settings.effectiveModel(thinking = false),
                    systemPrompt = systemPrompt,
                    history = emptyList(),
                    compactions = null,
                    question = ChatMessage(role = "user", content = userPrompt),
                    thinkingEnabled = false,
                    searchEnabled = false,
                    wantsTitle = false,
                    omitExtendedFor1M = true,
                    imageCap = 0,
                )
            )
        }

        return parseExtractedMemoriesJson(
            raw = rawJson,
            characterId = character.id,
            existingContents = character.memories.map { it.content.trim() }.toHashSet(),
            sourceSessionId = sourceSessionId,
        )
    }

    private suspend fun collectSingleShotText(aiClient: AiStreamClient, params: StreamChatParams): String {
        val sb = StringBuilder()
        aiClient.streamChat(params).collect { ev ->
            if (ev is StreamEvent.BlockStart && ev.block is ReplyBlock.Text && ev.block.text.isNotEmpty()) {
                sb.append(ev.block.text)
            } else if (ev is StreamEvent.TextDelta) {
                sb.append(ev.text)
            }
        }
        return sb.toString().trim()
    }

    internal fun parseExtractedMemoriesJson(
        raw: String,
        characterId: String,
        existingContents: Set<String>,
        sourceSessionId: String?,
    ): List<CharacterMemoryEntry> {
        val start = raw.indexOf('[')
        val end = raw.lastIndexOf(']')
        if (start < 0 || end <= start) return emptyList()
        val jsonSlice = raw.substring(start, end + 1)
        return runCatching {
            val arr = JSONArray(jsonSlice)
            val now = System.currentTimeMillis()
            val out = mutableListOf<CharacterMemoryEntry>()
            for (i in 0 until minOf(arr.length(), 5)) {
                val obj = arr.optJSONObject(i) ?: continue
                val content = obj.optString("content", "").trim()
                if (content.length < 4 || content in existingContents) continue
                val kwArr = obj.optJSONArray("keywords")
                val kws = if (kwArr != null) {
                    List(kwArr.length()) { kwArr.optString(it, "").trim() }.filter { it.length in 2..20 }.distinct()
                } else emptyList()
                val pinned = obj.optBoolean("pinned", false)
                out.add(
                    CharacterMemoryEntry(
                        id = UUID.randomUUID().toString(),
                        characterId = characterId,
                        content = content,
                        keywords = kws,
                        isPinned = pinned,
                        sourceSessionId = sourceSessionId,
                        createdAt = now + i,
                        updatedAt = now + i,
                    )
                )
            }
            out
        }.getOrDefault(emptyList())
    }
}
