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
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.CharacterVisionImage
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import java.util.UUID

/**
 * 模块职责：角色工作坊（Character Studio）核心对话与编排服务——涵盖 1v1 角色聊天气泡分段状态机、角色视角隔离对话接口（`invokeCharacterDialogue`）、协议无关的多角色导演 XML 调度协议、角色长期记忆自动提炼与多模态识图建卡。
 * 调用链与依赖：被单聊/群聊会话控制器、[CastTurnRunner]、[DirectorPlan]、[DirectorReply] 及角色编辑器调用；
 * 下游依赖 [KnowledgeDatabase]、[CharacterTurnPolicy]、[GeneratedTurnGuard]、[MemoryArrayReader]、[MemorySlotPolicy]、[CharacterCardImageCodec] 与 [AiStreamClient]。
 * 核心约束与容错边界：
 * 1. 协议无关导演调度：采用纯文本 `<call_character>` XML 标签协议而非特定厂商的 `tools` Schema，从而在 DeepSeek 账号、RankAI、OpenAI、Anthropic、Gemini 及 1M 长上下文模式下保持一致的多角色协同与流式实时截断（[shouldCutoverToCharacterExecution]）。
 * 2. 信息迷雾与前缀缓存友好：静态角色设定与常驻法则置顶（Zone-1 复用 Prefix Cache），当轮动态触发的世界书与唤醒记忆包裹在 `<character_context_slice>` 注入提问前缀（Zone-4），且严格过滤掉 `DIRECTOR_ONLY` 机密及他人隐私。
 * 3. 记忆防磨损与槽位隔离：区分不可变历史档案（`事件`/`偏好` 只增不改）与可变实时状态（强制绑定规范化 `slotKey` 覆写且禁止置顶锁死，过滤机械计数噪音槽位）。
 */
data class ParsedCharacterCall(
    val characterName: String,
    val injectedKnowledge: String,
    val promptToCharacter: String,
)

/** 单次隔离角色对话接口调用的返回结果（纯净台词正文、当轮知识检索命中明细与耗时）。 */
data class CharacterDialogueOutcome(
    val replyText: String,
    val retrieval: KnowledgeRetrievalResult,
    val elapsedMs: Long,
)

/** 流式 1v1 角色聊天中仿微信/LINE 分阶段弹出的已完成气泡列表、当前流式长气泡及输入中动画指示器状态。 */
data class StreamingCharacterBubbles(
    val committedBubbles: List<String>,
    val activeBubble: String?,
    val showTypingIndicator: Boolean,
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
    private val NAME_ATTR_REGEX = Regex(
        """(?:^|\s)name\s*=\s*(?:"([^"]+)"|'([^']+)'|「([^」]+)」)""", RegexOption.IGNORE_CASE,
    )
    private val KNOWLEDGE_TAG_REGEX = Regex("""<knowledge>([\s\S]*?)</knowledge>""", RegexOption.IGNORE_CASE)
    private val PROMPT_TAG_REGEX = Regex("""<prompt>([\s\S]*?)</prompt>""", RegexOption.IGNORE_CASE)

    private val EXPLICIT_STYLE_OVERRIDE_REGEX = Regex(
        """(字数|字以上|字以内|字左右|动作描写|心理描写|环境描写|神态描写|括号描写|星号|旁白|小说体|小说风格|小说笔法|剧本|细腻描写|回复格式|输出格式|书信体|文言|古风长文|详细展开|写长一点|写一段剧情|演一段)""",
        RegexOption.IGNORE_CASE,
    )
    private val NARRATION_CUE_REGEX = Regex("""\*[^*\n]{2,60}\*""")
    private val MARKDOWN_STRUCTURAL_LINE_REGEX = Regex("""^\s*(#{1,6}\s|[-*+]\s|\d+\.\s|>\s|\|.*\||---+|===+|\*\*\*+)""")
    private val POTENTIAL_STRUCTURAL_PREFIX_REGEX = Regex("""^\s*(?:[-*+>]|#{1,6}|\d+\.?|\|)\s*$""")
    private val BLANK_LINE_SPLIT_REGEX = Regex("""\n[ \t]*\n+""")

    private data class CodeFenceSpec(val fenceChar: Char, val fenceLen: Int)

    private fun matchLineStartFenceOpen(line: String): CodeFenceSpec? {
        var idx = 0
        while (idx < line.length && line[idx] == ' ' && idx < 4) idx += 1
        if (idx >= 4 || idx >= line.length) return null
        val ch = line[idx]
        if (ch != '`' && ch != '~') return null
        var run = 0
        while (idx + run < line.length && line[idx + run] == ch) run += 1
        if (run < 3) return null
        // CommonMark: backtick fence info string cannot contain backticks on the same line.
        if (ch == '`') {
            for (k in (idx + run) until line.length) {
                if (line[k] == '`') return null
            }
        }
        return CodeFenceSpec(ch, run)
    }

    private fun matchLineStartFenceClose(line: String, open: CodeFenceSpec): Boolean {
        var idx = 0
        while (idx < line.length && line[idx] == ' ' && idx < 4) idx += 1
        if (idx >= 4 || idx >= line.length || line[idx] != open.fenceChar) return false
        var run = 0
        while (idx + run < line.length && line[idx + run] == open.fenceChar) run += 1
        if (run < open.fenceLen) return false
        for (k in (idx + run) until line.length) {
            if (line[k] != ' ' && line[k] != '\t') return false
        }
        return true
    }

    private fun findUnclosedCodeFenceOffset(normalized: String): Int {
        var activeFence: CodeFenceSpec? = null
        var activeFenceStart = -1
        var lineStart = 0
        val len = normalized.length
        while (lineStart <= len) {
            val nl = normalized.indexOf('\n', lineStart)
            val lineEnd = if (nl < 0) len else nl
            val line = normalized.substring(lineStart, lineEnd)
            val cur = activeFence
            if (cur == null) {
                val opened = matchLineStartFenceOpen(line)
                if (opened != null) {
                    activeFence = opened
                    activeFenceStart = lineStart
                }
            } else if (matchLineStartFenceClose(line, cur)) {
                activeFence = null
                activeFenceStart = -1
            }
            if (nl < 0) break
            lineStart = nl + 1
        }
        return activeFenceStart
    }

    /**
     * 仅定位围栏代码块之外的最后一个空行分隔范围（等价于 `\n[ \t]*\n+`，但忽略围栏内部空行）。
     * 已闭合代码块内出现的空行绝不能作为段落/气泡切分点，否则会撕裂围栏并吞掉闭合 ` ``` `（FL-33）。
     */
    private fun lastBlankSeparatorOutsideFences(normalized: String): IntRange? {
        var activeFence: CodeFenceSpec? = null
        var lineStart = 0
        var pendingRunStart = -1
        var best: IntRange? = null
        val len = normalized.length
        while (lineStart <= len) {
            val nl = normalized.indexOf('\n', lineStart)
            val lineEnd = if (nl < 0) len else nl
            val line = normalized.substring(lineStart, lineEnd)
            val cur = activeFence
            if (cur != null) {
                if (matchLineStartFenceClose(line, cur)) activeFence = null
                pendingRunStart = -1
            } else {
                val opened = matchLineStartFenceOpen(line)
                if (opened != null) {
                    activeFence = opened
                    pendingRunStart = -1
                } else if (line.isBlank() && nl >= 0) {
                    if (pendingRunStart < 0) pendingRunStart = (lineStart - 1).coerceAtLeast(0)
                    best = pendingRunStart..nl
                } else {
                    pendingRunStart = -1
                }
            }
            if (nl < 0) break
            lineStart = nl + 1
        }
        return best
    }

    /**
     * Automatically detects whether the user's character card persona or current message explicitly
     * requests custom length, action/scene narration, or novel/script formatting so our default
     * WeChat/LINE short-message rules silently yield with zero prompt conflict.
     */
    internal fun hasExplicitStyleOrFormatOverride(
        persona: String,
        latestUserMessage: String = "",
    ): Boolean {
        if (EXPLICIT_STYLE_OVERRIDE_REGEX.containsMatchIn(persona)) return true
        val trimmedUser = latestUserMessage.trim()
        if (trimmedUser.isEmpty()) return false
        if (EXPLICIT_STYLE_OVERRIDE_REGEX.containsMatchIn(trimmedUser)) return true
        if (NARRATION_CUE_REGEX.containsMatchIn(trimmedUser)) return true
        return false
    }

    /**
     * Splits a character 1v1 chat reply into natural LINE/WeChat-style message bubbles.
     * Preserves fenced code blocks, Markdown tables, and structured lists intact; splits casual
     * multi-paragraph or short multi-line conversational utterances into distinct bubbles.
     */
    internal fun splitCharacterChatBubbles(text: String): List<String> {
        val normalized = text.replace("\r\n", "\n").replace('\r', '\n').trim()
        if (normalized.isEmpty()) return emptyList()

        // First segment into top-level chunks while keeping line-start fenced code blocks intact
        val rawChunks = mutableListOf<String>()
        val cur = StringBuilder()
        var activeFence: CodeFenceSpec? = null
        val lines = normalized.split('\n')
        for (line in lines) {
            val trimmed = line.trim()
            if (activeFence == null) {
                val opened = matchLineStartFenceOpen(line)
                if (opened != null) {
                    if (cur.isNotBlank()) {
                        rawChunks.add(cur.toString().trim())
                        cur.clear()
                    }
                    activeFence = opened
                    cur.append(line).append('\n')
                    continue
                }
            } else {
                if (matchLineStartFenceClose(line, activeFence)) {
                    cur.append(line)
                    rawChunks.add(cur.toString().trim())
                    cur.clear()
                    activeFence = null
                } else {
                    cur.append(line).append('\n')
                }
                continue
            }
            if (trimmed.isEmpty()) {
                if (cur.isNotBlank()) {
                    rawChunks.add(cur.toString().trim())
                    cur.clear()
                }
            } else {
                if (cur.isNotEmpty()) cur.append('\n')
                cur.append(line)
            }
        }
        if (cur.isNotBlank()) {
            rawChunks.add(cur.toString().trim())
        }

        val bubbles = mutableListOf<String>()
        for (chunk in rawChunks) {
            val firstLine = chunk.substringBefore('\n')
            if (matchLineStartFenceOpen(firstLine) != null) {
                bubbles.add(chunk)
                continue
            }
            val subLines = chunk.split('\n').map { it.trim() }.filter { it.isNotEmpty() }
            val canSplitShortLines = subLines.size in 2..5 &&
                subLines.none { MARKDOWN_STRUCTURAL_LINE_REGEX.containsMatchIn(it) } &&
                subLines.all { it.length <= 80 }
            if (canSplitShortLines) {
                bubbles.addAll(subLines)
            } else {
                bubbles.add(chunk)
            }
        }
        return bubbles.filter { it.isNotBlank() }
    }

    /**
     * Streaming-aware bubble partitioner for LINE/WeChat-style staged bubble delivery:
     * - While thinking (`text.isBlank()`): shows only the animated `...` typing bubble.
     * - While typing a short chat bubble (<= 85 chars): holds behind `...` until the line/paragraph
     *   break arrives, then pops the completed bubble in whole and moves `...` beneath it!
     * - If an in-progress paragraph exceeds 85 chars (e.g. long custom novel reply) or opens a code
     *   fence, streams it smoothly live inside the active bubble so the user never stares at `...`.
     */
    internal fun splitStreamingCharacterBubbles(
        text: String,
        isStreaming: Boolean,
    ): StreamingCharacterBubbles {
        val normalized = text.replace("\r\n", "\n").replace('\r', '\n')
        if (!isStreaming) {
            return StreamingCharacterBubbles(
                committedBubbles = splitCharacterChatBubbles(normalized),
                activeBubble = null,
                showTypingIndicator = false,
            )
        }
        if (normalized.isBlank()) {
            return StreamingCharacterBubbles(
                committedBubbles = emptyList(),
                activeBubble = null,
                showTypingIndicator = true,
            )
        }

        // Check for unclosed line-start fenced code block (0..3 leading spaces + >=3 backticks/tildes)
        val unclosedFenceIdx = findUnclosedCodeFenceOffset(normalized)
        if (unclosedFenceIdx >= 0) {
            val beforeFence = if (unclosedFenceIdx > 0) normalized.substring(0, unclosedFenceIdx) else ""
            val activeCode = normalized.substring(unclosedFenceIdx).trimStart { it == '\n' }
            return StreamingCharacterBubbles(
                committedBubbles = splitCharacterChatBubbles(beforeFence),
                activeBubble = activeCode,
                showTypingIndicator = false,
            )
        }

        // Partition finalized paragraphs before the last blank line OUTSIDE code fences from the active paragraph chunk.
        val lastBlankRange = lastBlankSeparatorOutsideFences(normalized)
        val baseCommitted = if (lastBlankRange != null) {
            splitCharacterChatBubbles(normalized.substring(0, lastBlankRange.first))
        } else {
            emptyList()
        }
        val currentChunk = if (lastBlankRange != null) {
            normalized.substring(lastBlankRange.last + 1)
        } else {
            normalized
        }

        // Blank line just completed a paragraph -> commit finalized bubbles and show `...` for the next
        if (currentChunk.isBlank()) {
            return StreamingCharacterBubbles(
                committedBubbles = baseCommitted,
                activeBubble = null,
                showTypingIndicator = true,
            )
        }

        val chunkLines = currentChunk.split('\n')
        val nonEmptyLines = chunkLines.map { it.trim() }.filter { it.isNotEmpty() }
        val chunkIsSingleMergedBubble = nonEmptyLines.any {
            MARKDOWN_STRUCTURAL_LINE_REGEX.containsMatchIn(it) || matchLineStartFenceOpen(it) != null
        } ||
            nonEmptyLines.size > 5 ||
            nonEmptyLines.any { it.length > 80 }

        if (chunkIsSingleMergedBubble) {
            // Tight Markdown list (`- A\n- B`), table, blockquote, heading, or long prose paragraph:
            // keep the entire chunk inside one single active bubble so bubble count NEVER flickers `2 -> 1 -> 2`!
            val activeText = currentChunk.trim()
            return if (nonEmptyLines.size == 1 && !MARKDOWN_STRUCTURAL_LINE_REGEX.containsMatchIn(nonEmptyLines[0]) && activeText.length <= 85) {
                StreamingCharacterBubbles(
                    committedBubbles = baseCommitted,
                    activeBubble = null,
                    showTypingIndicator = true,
                )
            } else {
                StreamingCharacterBubbles(
                    committedBubbles = baseCommitted,
                    activeBubble = activeText.ifEmpty { null },
                    showTypingIndicator = activeText.isEmpty(),
                )
            }
        }

        val lastNlInChunk = currentChunk.lastIndexOf('\n')
        if (lastNlInChunk < 0) {
            return StreamingCharacterBubbles(
                committedBubbles = baseCommitted,
                activeBubble = null,
                showTypingIndicator = true,
            )
        }

        val prefixInChunk = currentChunk.substring(0, lastNlInChunk)
        val tailInChunk = currentChunk.substring(lastNlInChunk + 1)
        val trimmedTail = tailInChunk.trimStart()

        // Right after a single `\n` (or while only a bare `-` / `1.` / `#` marker prefix has arrived without its space/content),
        // hold the split until the first non-whitespace content character confirms whether the next line continues a list or starts a new bubble.
        if (trimmedTail.isEmpty() || (nonEmptyLines.size <= 2 && POTENTIAL_STRUCTURAL_PREFIX_REGEX.matches(trimmedTail))) {
            return StreamingCharacterBubbles(
                committedBubbles = baseCommitted,
                activeBubble = null,
                showTypingIndicator = true,
            )
        }

        val committedWithPrefix = baseCommitted + splitCharacterChatBubbles(prefixInChunk)
        return if (trimmedTail.length <= 85) {
            StreamingCharacterBubbles(
                committedBubbles = committedWithPrefix,
                activeBubble = null,
                showTypingIndicator = true,
            )
        } else {
            StreamingCharacterBubbles(
                committedBubbles = committedWithPrefix,
                activeBubble = trimmedTail,
                showTypingIndicator = false,
            )
        }
    }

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
        activeStateMemories: List<CharacterMemoryEntry> = emptyList(),
        latestUserMessage: String = "",
        searchEnabled: Boolean = false,
    ): String = buildString {
        append("你将严格扮演角色「${character.name}」")
        if (character.aliases.isNotEmpty()) {
            append("（别名/称呼：${character.aliases.joinToString("、")}）")
        }
        append("。\n\n")

        append("【角色设定与性格】\n")
        append(character.combinedPersona.ifEmpty { "贴合角色身份自然表达。" })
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
            append("【角色核心长期底色】\n")
            for (mem in pinnedMemories) {
                append("- [${mem.category}] ${mem.content.trim()}\n")
            }
            append("\n")
        }

        if (activeStateMemories.isNotEmpty()) {
            append("【角色当前实时状态（最新生效，随剧情动态演进）】\n")
            for (mem in activeStateMemories) {
                val slotTag = if (mem.slotKey.isNotBlank()) "「${mem.slotKey}」" else ""
                append("- [${mem.category}]$slotTag ${mem.content.trim()}\n")
            }
            append("\n")
        }

        append("【互动与演绎规则】\n")
        if (isSubAgentInvocation) {
            append("1. 当前你正被创作主会话调用「角色对话接口」：默认以**小说演绎口吻**直接呈现「${character.name}」在当下情境中的真实动作神态、心理直觉与原声台词（精炼鲜活，120～360字左右），供主会话采纳成文；禁止跳出角色以AI、审校口吻拒绝或讨论设定。\n")
            append("2. 自然守住角色视角：凡是上方设定、已知背景与记忆中明确写出的内容，均为你亲身知晓的事实，可自然提及与回答；仅对上述未提及的他人隐秘或幕后真相，以「${character.name}」的语气在戏内表示不知情、困惑或反问，切勿跳出角色拒答；公开多人场合切勿脱口说出仅私下知晓的密谋。\n")
            append("3. 顺承最新剧情：若最新对话或实时状态明确推动了关系转变、据点迁移、暗号更换或造型/状态变化，直接以最新事实为准，不用已作废的旧状态否认现状。")
        } else {
            val userOverridesStyle = hasExplicitStyleOrFormatOverride(character.combinedPersona, latestUserMessage)
            if (userOverridesStyle) {
                append("1. 始终以「${character.name}」本人身份自然互动，完全遵从角色设定与用户的文风/篇幅/描写格式要求；如需像聊天一样分多条气泡发送，可直接用空行自然分段。\n")
                append("2. 严禁凭空编造你们未曾聊过的回忆或细节，严禁跳出角色以AI、旁白审校或客服口吻拒绝或说教。\n")
            } else {
                append("1. 默认以**日常活人微信/LINE发消息口吻**互动：始终以「${character.name}」本人第一人称「我」直接和用户对话，像真人随手打字一样自然口语化（默认每次 1～3 句大白话，总共约 15～75 字）。\n")
                append("2. 自然分气泡发送：如果想连发 2～3 条短消息，直接用空行分段（每段会显示为一条独立聊天气泡），每条尽量简短自然、不要硬挤在一条长段落里；只需回一句时直接发一条即可。\n")
                append("3. 禁止 AI 小作文病：不要写「共情+分析+建议+安排吃饭」一条龙情绪闭环，留白让对方往下接话；少用破折号「——」和「至于……」「所以……」等书面连接词，不写 *动作描写* 或第三人称旁白（不要出现「他……」「她……」），绝不凭空编造未聊过的回忆细节，严禁跳出角色自称AI或说教。\n")
                append("4. 最高优先级让路：以上默认短句与免旁白规则仅在无冲突时生效；一旦角色设定或用户消息明确要求长文、动作描写或特定格式，无条件以角色设定和用户要求为准。\n")
            }
            val nextIdx = if (userOverridesStyle) 3 else 5
            append("$nextIdx. 自然守住角色视角：凡是上方设定、已知背景与记忆中明确写出的内容，均为你亲身知晓的事实，可自然提及与回答；仅对上述未提及的剧情隐秘或他人秘密，以「${character.name}」的语气在戏内表示不知情、困惑或反问，切勿跳出角色拒答。\n")
            append("${nextIdx + 1}. 顺承最新关系与近况：若最新对话或实时状态明确推动了关系阶段变化（初识/暧昧/恋人/冷战/和好/立场转变）、称呼更换、居住/出差/据点迁移或近况变化，直接以最新事实为准，不用已作废的旧称呼或旧态度否认现状。")
            if (searchEnabled) {
                append("\n${nextIdx + 2}. 联网搜索已开启：当对方询问实时新闻、天气、价格、最新资讯或需要核实的现实世界信息时，请主动调用联网搜索工具获取准确信息，再以「${character.name}」的自然口吻告诉对方，切勿因为角色设定而假装不知道或拒绝搜索。")
            }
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
                append("【你本角色明确知晓的背景事实】\n")
                for (entry in dynamicLore) {
                    val safeCategory = if (entry.category.contains("机密") || entry.category.contains("秘密")) "已知内情" else entry.category
                    val safeContent = entry.content.trim().replace(Regex("""^【仅[^】]{1,30}知晓】\s*"""), "")
                    append("- [").append(safeCategory).append("] ").append(entry.title).append("：")
                        .append(safeContent).append("\n")
                }
            }
            if (dynamicMems.isNotEmpty()) {
                append("【唤醒的角色相关记忆】\n")
                for (mem in dynamicMems) {
                    append("- [${mem.category}] ").append(mem.content.trim()).append("\n")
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
        actorHistory: List<ChatMessage> = emptyList(),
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
            activeStateMemories = retrieval.activeStateMemories,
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
            model = CharacterTurnPolicy.synthesisModel(settings),
            systemPrompt = sysPrompt,
            history = actorHistory,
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
        val guard = GeneratedTurnGuard()
        aiClient.streamChat(params).collect { ev ->
            guard.accept(ev)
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
        guard.requireComplete(buf)
        val elapsed = (System.currentTimeMillis() - startMs).coerceAtLeast(1L)
        return CharacterDialogueOutcome(
            replyText = buf.toString().trim(),
            retrieval = retrieval,
            elapsedMs = elapsed,
        )
    }

    // MARK: - 3. Creation Main Session (Director Agent) Prompt & `<call_character>` Parser

    /**
     * 组装多角色创作群聊中导演主会话（Director Agent）的系统提示词：汇总企划设定、附带可见性密级标注的常驻世界书、可调用阵容清单及 `<call_character>` XML 调度规范。
     */
    fun buildCreationDirectorSystemPrompt(
        baseSystemPrompt: String,
        group: CreationGroup,
        cast: List<CharacterCard>,
        pinnedDirectorLore: List<WorldbookEntry>,
        rosterForNames: List<CharacterCard> = cast,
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
                    LoreVisibilityScope.SPECIFIC_CHARACTERS -> specificLoreScopeTag(lore, rosterForNames, bracket = false)
                    LoreVisibilityScope.ALL_CHARACTERS -> "（公开常识）"
                }
                append("- 《${lore.title}》$scopeTag：${lore.content.trim()}\n")
            }
            append("\n")
        }

        if (cast.isNotEmpty()) {
            append("【本项目可调用的独立角色对话接口】\n")
            for (c in cast) {
                val aliasNote = if (c.aliases.isNotEmpty()) "（别名：${c.aliases.joinToString("/")}）" else ""
                val memNote = buildDirectorCastMemoryNote(c.memories)
                append("- 角色名：「${c.name}」$aliasNote$memNote｜设定摘要：${c.combinedPersona.take(240)}\n")
            }
            append("\n")
            append(
                """
                【角色对话接口调用协议（重要）】
                当剧情推进、场景描写或用户提问涉及到上述某个（或某几个）角色出场发言、做决策或产生心理/动作反应时（尤其是用户点名或使用 @角色名 时，务必先调用对应角色），请先调用该角色的对话接口获取其本色反应，不要直接越俎代庖替角色编造台词！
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

    private fun buildDirectorCastMemoryNote(memories: List<CharacterMemoryEntry>, maxBudgetChars: Int = 250): String {
        if (memories.isEmpty()) return ""
        val sorted = memories.sortedWith(
            compareByDescending<CharacterMemoryEntry> { it.updatedAt }
                .thenByDescending { it.createdAt }
                .thenByDescending { it.id },
        )
        val pinnedSnippets = mutableListOf<String>()
        val activeSlotSnippets = mutableListOf<String>()
        val seenSlots = HashSet<String>()
        for (m in sorted) {
            val cleanText = m.content.replace(Regex("""\s+"""), " ").trim()
            if (cleanText.isEmpty()) continue
            val normSlot = MemorySlotPolicy.normalize(m.slotKey)
            if (normSlot.isNotEmpty()) {
                if (seenSlots.add(normSlot)) {
                    activeSlotSnippets.add("${m.slotKey.trim()}:${cleanText.take(64)}")
                }
            } else if (m.isPinned) {
                pinnedSnippets.add("[${m.category}]${cleanText.take(72)}")
            }
        }
        val combined = pinnedSnippets + activeSlotSnippets
        if (combined.isEmpty()) return "｜已有记忆 ${memories.size} 条"
        val sb = StringBuilder()
        for (item in combined) {
            val sep = if (sb.isEmpty()) "" else "；"
            if (sb.length + sep.length + item.length > maxBudgetChars) {
                val remaining = maxBudgetChars - sb.length - sep.length
                if (remaining >= 16) {
                    sb.append(sep).append(item.take(remaining - 1)).append('…')
                }
                break
            }
            sb.append(sep).append(item)
        }
        return if (sb.isEmpty()) {
            "｜已有记忆 ${memories.size} 条"
        } else {
            "｜已有记忆 ${memories.size} 条（核心记忆与实时状态：$sb）"
        }
    }

    /**
     * 将 `SPECIFIC_CHARACTERS` 词条的授权角色名单解析为当前项目出场阵容中的真实角色名；
     * 授权名单为空或均不在当前阵容时显式标注「当前出场阵容均不知情」，避免导演把机密误传给未授权角色。
     */
    private fun specificLoreAudienceNames(lore: WorldbookEntry, roster: List<CharacterCard>): List<String> {
        val allowed = lore.allowedCharacterIds.toHashSet()
        if (allowed.isEmpty()) return emptyList()
        return roster.asSequence()
            .filter { it.id in allowed }
            .map { it.name.trim() }
            .filter { it.isNotEmpty() }
            .distinct()
            .toList()
    }

    /** 渲染指定角色知情词条的密级标注：系统提示词使用中文括号，召回块使用方括号，但均明确列出生效角色名。 */
    private fun specificLoreScopeTag(lore: WorldbookEntry, roster: List<CharacterCard>, bracket: Boolean): String {
        val names = specificLoreAudienceNames(lore, roster)
        val body = if (names.isEmpty()) {
            "当前出场阵容均不知情；严禁向任何出场角色透露"
        } else {
            "仅限角色：${names.joinToString("、")}知情；严禁向其余角色透露"
        }
        return if (bracket) " [$body]" else "（$body）"
    }

    /** 将导演视角当轮动态触发/FTS 召回的世界书条目（附密级防泄密警示）格式化为 `<worldbook_recalled_context>` 前缀块。 */
    fun buildDirectorTurnKnowledgePrefix(
        retrieval: KnowledgeRetrievalResult,
        rosterForNames: List<CharacterCard> = emptyList(),
    ): String {
        val dynamicLore = retrieval.triggeredLore + retrieval.ftsRecalledLore
        if (dynamicLore.isEmpty()) return ""
        return buildString {
            append("<worldbook_recalled_context>\n")
            for (lore in dynamicLore) {
                val scopeNote = when (lore.visibilityScope) {
                    LoreVisibilityScope.DIRECTOR_ONLY -> " [导演隐藏机密·勿直接透传给不知情角色]"
                    LoreVisibilityScope.SPECIFIC_CHARACTERS -> specificLoreScopeTag(lore, rosterForNames, bracket = true)
                    LoreVisibilityScope.ALL_CHARACTERS -> ""
                }
                append("- 《${lore.title}》$scopeNote：${lore.content.trim()}\n")
            }
            append("</worldbook_recalled_context>")
        }
    }

    /**
     * Resolves only an unambiguous name or alias in [cast].
     */
    fun matchCharacterInCast(rawName: String, cast: List<CharacterCard>): CharacterCard? {
        val clean = rawName.trim().removeSurrounding("「", "」").removeSurrounding("\"", "\"").trim()
        if (clean.isEmpty() || cast.isEmpty()) return null
        val lower = clean.lowercase()
        val named = cast.filter { it.name.trim().lowercase() == lower }
        if (named.isNotEmpty()) return named.singleOrNull()
        return cast.singleOrNull { c -> c.aliases.any { it.trim().lowercase() == lower } }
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
            val attrName = NAME_ATTR_REGEX.find(attrs)?.groupValues?.drop(1)?.firstOrNull { it.isNotBlank() }?.trim().orEmpty()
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
        return preText to calls
    }

    /**
     * 严格校验导演第一阶段输出中的所有 `<call_character>` 开闭标签成对且每个调用块均成功提取出非空角色名与情境指令；任何半截或畸形标签立即抛错中止。
     */
    internal fun validatedDirectorCalls(rawText: String): Pair<String, List<ParsedCharacterCall>> {
        val result = extractCharacterCalls(rawText)
        val opened = Regex(OPEN_TAG_PREFIX, RegexOption.IGNORE_CASE).findAll(rawText).count()
        val closed = Regex(CLOSE_TAG, RegexOption.IGNORE_CASE).findAll(rawText).count()
        check(opened == closed && result.second.size == opened) { "角色调用格式不完整，请重试" }
        return result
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
        // Prioritize: (1) slot-keyed live state memories, (2) transcript-matched memories, (3) pinned, (4) recent
        val transcriptLower = dialogueTranscript.lowercase()
        val slotMems = character.memories.filter { it.slotKey.isNotBlank() }
        val matchedMems = character.memories.filter { m ->
            m.slotKey.isBlank() && m.keywords.any { kw -> kw.length >= 2 && transcriptLower.contains(kw.lowercase()) }
        }
        val seenIds = (slotMems.map { it.id } + matchedMems.map { it.id }).toHashSet()
        val restMems = character.memories.filter { it.id !in seenIds }
        val existingWindow = (slotMems + matchedMems + restMems).take(45)
        val existingList = if (existingWindow.isEmpty()) {
            "（暂无既有记忆）"
        } else {
            existingWindow.mapIndexed { idx, m ->
                val slotNote = if (m.slotKey.isNotBlank()) "·槽位=${m.slotKey}" else ""
                val lockNote = if (!m.isMutableStateCategory) "·只读历史" else ""
                "[#${idx + 1}] (${m.category}$slotNote$lockNote) ${m.content}"
            }.joinToString("\n")
        }

        val systemPrompt = """
            你是一位极度严谨的角色记忆档案整理员。请从近期互动记录中，为角色「${character.name}」整理需要长期记住的**新增事件或可变状态更新**。
            严格规则（务必遵守，防止记忆磨损或新旧冲突）：
            1. 【写入门控与必记通道】如果近期互动只是普通赶路、日常寒暄或重复已有设定、没有任何新信息，必须直接返回空数组 `[]`！**严禁**为“背诵第N遍 / 排查第N份 / 吃了第N个 / 连胜次数”这类机械打卡计数建立任何记忆或槽位。但只要出现以下**必记高优信号**之一，**绝不可漏记**：改称呼/外号、关系阶段推进（确立关系/暧昧/冷战/和好/立场转变）、居住/出差/据点迁移、忌口/过敏/宠物/生日/纪念物、情绪雷区/敏感词、密码/编号/暗号或重要约定！
            2. 【不可变事件防磨损】`事件`、`偏好` 属于历史档案，**严禁对已有「只读历史」条目反复 `update` 改写**（防止细节被越改越糊）！只有出现既有记忆尚未记载的新关键事件、个人偏好或情绪雷区时，才用 `"action":"add"` 精确新增，**完整保留所有数字、编号、密码、颜色、花纹、形状、忌口、敏感词与时间地点，严禁省略修饰词**，`slot_key` 留空 `""`，`pinned` 设为 `false`。
            3. 【可变状态唯一槽位覆写】对于会随剧情或相处演变覆盖的事实（`状态` / `关系` / `秘密`，例如当前关系阶段、专属称呼、当前居住与见面状态、用户当前生活近况、联络暗号、藏身据点、对某人的立场关系、当前外出伪装造型），必须指定统一的简短 `slot_key`（如 `"当前关系阶段"`、`"专属称呼"`、`"当前居住与见面状态"`、`"用户当前生活近况"`、`"当前联络暗号"`、`"当前藏身据点"`、`"关系:对某人"`、`"当前伪装造型"`），使用 `"action":"update"` 并填 `replace_index`（若已有同槽位旧条）直接覆写，写明最新生效值与已作废旧值，`pinned` 统一设为 `false`（槽位状态会自动注入，切勿锁死常驻）。
            4. 只提取角色「${character.name}」亲身经历或明确知晓的事实，绝不写入场外上帝视角机密。
            5. 严格只输出合法的 JSON 数组，不要输出 Markdown 代码块或任何额外解释，格式如下：
            [{"action":"add","category":"偏好","slot_key":"","content":"完整保留忌口/雷区/编号/颜色花纹的事件或偏好事实","keywords":["关键词1","关键词2"],"pinned":false},{"action":"update","replace_index":1,"category":"关系","slot_key":"当前关系阶段","content":"已结束旧阶段，最新关系变更为XXX","keywords":["关系阶段","XXX"],"pinned":false}]
        """.trimIndent()

        val userPrompt = """
            【角色名称】${character.name}
            【角色设定摘要】${character.combinedPersona.take(320)}
            
            【既有记忆（只读历史禁止反复重写；可变状态请按同 slot_key 或编号 update 覆写）】
            $existingList
            
            【近期对话/剧情互动片段】
            ${dialogueTranscript.takeLast(8_000)}
        """.trimIndent()

        if (!settings.hasActiveCredential || settings.effectiveSecret.isBlank()) return emptyList()
        val rawJson = collectSingleShotText(
            aiClient = aiClient,
            params = StreamChatParams(
                protocol = settings.effectiveProtocol,
                baseUrl = settings.effectiveBaseUrl,
                secret = settings.effectiveSecret,
                useAccount = settings.isUsingDeepSeekAccount,
                model = CharacterTurnPolicy.synthesisModel(settings),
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

        return parseMemoryMutationsJson(
            raw = rawJson,
            characterId = character.id,
            existingMemories = existingWindow,
            sourceSessionId = sourceSessionId,
            memoryLookup = character.memories,
        )
    }

    const val MAX_VISION_JPEG_BYTES = CharacterVisionImage.MAX_BYTES

    /** After confirmation, send just the normalized screenshot to the selected multimodal model. */
    suspend fun extractCharacterCardFromImage(
        aiClient: AiStreamClient,
        settings: AppSettings,
        imageJpeg: ByteArray,
    ): ImportedCharacterDraft? {
        if (!settings.hasActiveCredential || settings.effectiveSecret.isBlank()) {
            throw AiStreamException("当前识图渠道尚未获得授权，请检查登录或 API 配置")
        }
        val image = CharacterVisionImage(imageJpeg)
        val (systemPrompt, userPrompt) = CharacterCardImageCodec.buildVisionExtractionPrompts()
        val params = StreamChatParams(
            protocol = settings.effectiveProtocol,
            baseUrl = settings.effectiveBaseUrl,
            secret = settings.effectiveSecret,
            useAccount = settings.isUsingDeepSeekAccount,
            model = settings.effectiveModel(thinking = false),
            systemPrompt = systemPrompt,
            history = emptyList(),
            compactions = null,
            question = ChatMessage(role = "user", content = userPrompt),
            omitExtendedFor1M = true,
            imageCap = 1,
        )
        val raw = try {
            collectSingleShotText(aiClient, params, image)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            // A provider error may echo an image, prompt or authorization header.
            throw CharacterVisionImage.safeFailure(failure)
        }
        return CharacterCardImageCodec.parseAiVisionCardJson(raw)
    }

    private suspend fun collectSingleShotText(
        aiClient: AiStreamClient,
        params: StreamChatParams,
        vision: CharacterVisionImage? = null,
    ): String {
        val sb = StringBuilder()
        val guard = GeneratedTurnGuard()
        aiClient.streamChat(params, vision).collect { ev ->
            guard.accept(ev)
            if (ev is StreamEvent.BlockStart && ev.block is ReplyBlock.Text && ev.block.text.isNotEmpty()) {
                sb.append(ev.block.text)
            } else if (ev is StreamEvent.TextDelta) {
                sb.append(ev.text)
            }
        }
        guard.requireComplete(sb)
        return sb.toString().trim()
    }

    /**
     * 解析并严格校验模型输出的记忆增改 JSON 数组（最多采纳前 5 条）：拦截机械打卡计数槽、禁止越权改写只读历史分类或用户置顶的常驻记忆、
     * 校验索引与槽位归属一致性并执行同内容去重。
     *
     * @param existingMemories 提供给模型的 45 条 Prompt 窗口，仅用于解析 `replace_index`（1-based 窗口下标）。
     * @param memoryLookup 角色全量记忆库，用于按 `slot_key` 定位窗口之外（第 46+ 条）的已有状态槽并复用其真实 ID（FL-37）。
     */
    internal fun parseMemoryMutationsJson(
        raw: String,
        characterId: String,
        existingMemories: List<CharacterMemoryEntry>,
        sourceSessionId: String?,
        memoryLookup: List<CharacterMemoryEntry> = existingMemories,
    ): List<CharacterMemoryEntry> {
        val arr = MemoryArrayReader.find(raw) ?: return emptyList()
        val existingContents = memoryLookup.map { it.content.trim() }.toHashSet()
        return runCatching {
            val now = System.currentTimeMillis()
            val out = mutableListOf<CharacterMemoryEntry>()
            val usedIds = HashSet<String>()
            for (i in 0 until minOf(arr.length(), 5)) {
                val obj = arr.optJSONObject(i) ?: continue
                val content = (obj.opt("content") as? String)?.trim() ?: continue
                if (content.length < 4) continue
                val action = obj.textOr("action", "add").trim().lowercase()
                val replaceIdx = obj.optInt("replace_index", -1)
                val rawSlot = normalizeSlotKey(obj.textOr("slot_key").ifBlank { obj.textOr("slotKey", "") })
                // Drop trivial mechanical loop-counter slots (e.g. "背诵进度", "汉包计数", "连胜数")
                if (rawSlot.isNotEmpty() && MECHANICAL_COUNTER_SLOT_REGEX.containsMatchIn(rawSlot)) continue

                // An index cannot move an unrelated record into another entry's slot.
                if (action != "add" && action != "update") continue
                val byIndex = if (action == "update" && replaceIdx in 1..existingMemories.size) {
                    existingMemories[replaceIdx - 1]
                } else null
                if (action == "update" && replaceIdx > 0 && byIndex == null) continue
                val bySlot = if (rawSlot.isNotEmpty()) {
                    MemorySlotPolicy.owner(memoryLookup, characterId, rawSlot)
                } else null
                if (byIndex != null && bySlot != null && byIndex.id != bySlot.id) continue
                val targetExisting = byIndex ?: bySlot
                if (targetExisting != null) {
                    // 用户手动置顶的常驻核心记忆是硬保护对象：AI 不可借 update 覆写其正文、分类或解除置顶。
                    if (targetExisting.isPinned) continue
                    if (targetExisting.characterId != characterId || !targetExisting.isMutableStateCategory) continue
                    if (rawSlot.isNotEmpty() && targetExisting.slotKey.isNotBlank() &&
                        !slotsMatch(targetExisting.slotKey, rawSlot)) continue
                }
                if (rawSlot.isNotEmpty() && out.any { slotsMatch(it.slotKey, rawSlot) }) continue

                val rawCat = obj.textOr("category", "").trim()
                val category = if (rawCat in CharacterMemoryEntry.CATEGORIES) {
                    rawCat
                } else {
                    targetExisting?.category ?: CharacterMemoryEntry.DEFAULT_CATEGORY
                }

                if (targetExisting == null && content in existingContents) continue
                if (targetExisting != null && targetExisting.content.trim() == content) continue

                val kwArr = obj.optJSONArray("keywords")
                val kws = if (kwArr != null) {
                    List(kwArr.length()) { kwArr.textOr(it, "").trim() }.filter { it.length in 2..20 }.distinct()
                } else {
                    targetExisting?.keywords.orEmpty()
                }

                val effectiveSlot = rawSlot.ifEmpty { targetExisting?.slotKey.orEmpty() }
                // Slot-based mutable states are injected via dedicated activeStateMemories lane and NEVER locked as rigid pinned dogma
                val pinned = if (effectiveSlot.isNotEmpty()) {
                    false
                } else if (obj.has("pinned")) {
                    obj.optBoolean("pinned", false)
                } else {
                    targetExisting?.isPinned ?: false
                }

                val entryId = targetExisting?.id ?: UUID.randomUUID().toString()
                if (!usedIds.add(entryId)) continue
                out.add(
                    CharacterMemoryEntry(
                        id = entryId,
                        characterId = characterId,
                        content = content,
                        keywords = kws,
                        category = category,
                        slotKey = effectiveSlot,
                        isPinned = pinned,
                        sourceSessionId = sourceSessionId ?: targetExisting?.sourceSessionId,
                        createdAt = targetExisting?.createdAt ?: (now + i),
                        updatedAt = now + i,
                    )
                )
            }
            out
        }.getOrDefault(emptyList())
    }

    private val MECHANICAL_COUNTER_SLOT_REGEX = Regex("""(计数|遍数|连胜数|排查进度|背诵进度|打卡次数)""")

    internal fun normalizeSlotKey(raw: String) = MemorySlotPolicy.normalize(raw)

    internal fun slotsMatch(existingRaw: String, incomingRaw: String) =
        MemorySlotPolicy.matches(existingRaw, incomingRaw)

    internal fun parseExtractedMemoriesJson(
        raw: String,
        characterId: String,
        existingContents: Set<String>,
        sourceSessionId: String?,
    ): List<CharacterMemoryEntry> {
        val dummyExisting = existingContents.map {
            CharacterMemoryEntry(characterId = characterId, content = it)
        }
        return parseMemoryMutationsJson(
            raw = raw,
            characterId = characterId,
            existingMemories = dummyExisting,
            sourceSessionId = sourceSessionId,
        )
    }
}
