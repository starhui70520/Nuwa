/// 模块职责：角色创作与群像剧场核心编排服务（`CharacterCreationService`），涵盖 1v1 角色系统提示词与 IM 多气泡切分、隔离知识视野的子角色对话接口（`invokeCharacterDialogue`）、主控导演 `<call_character>` 协议解析与流式前缀遮罩、以及防记忆磨损的双轨角色记忆提炼器。
/// 调用链与依赖：1:1 对齐 Android 端角色创作引擎，被 `ChatStore`、`CharacterStudioStore`、`CharacterCardImporter` 调用；底层依赖 `KnowledgeDatabase` 执行权限隔离的 FTS/关键词检索，依赖 `AIClient.streamChat` 与 `DirectorAttempt` 执行大模型流式推理。
/// 核心约束与不变量：子角色调用严禁传入主会话完整历史或 `.directorOnly` 导演机密设定，仅能注入经 `KnowledgeDatabase` 过滤的该角色可见世界书、专属记忆及导演显式透传的 `<knowledge>`；记忆提炼必须严格保护不可变历史类目（`事件` / `偏好`）不被 `update` 反复改写磨损，可变状态类目通过归一化 `slotKey` 单槽位覆写，关系槽按规范化后的完整目标名精确匹配；导演名册注入置顶记忆与最新状态槽正文；所有工坊后台生成与导演回合必须开启 `requiresStudioFinish = true` 确保仅在流正常结束时才落盘或解析调用标签。

import Foundation

/// 从导演模型首轮输出中解析出的单次 `<call_character>` 子角色调用指令。
struct ParsedCharacterCall: Equatable, Sendable {
    let characterName: String
    let injectedKnowledge: String
    let promptToCharacter: String
}

/// 单次隔离角色对话子调用的完整产出（角色回复正文、知识检索命中详情及耗时毫秒数）。
struct CharacterDialogueOutcome: Sendable {
    let replyText: String
    let retrieval: KnowledgeRetrievalResult
    let elapsedMs: Int64
}

/// 1v1 角色聊天流式生成期间的多气泡分段投影状态（已封口历史气泡、当前活跃长气泡及“对方正在输入…”指示器开关）。
struct StreamingCharacterBubbles: Equatable, Sendable {
    let committedBubbles: [String]
    let activeBubble: String?
    let showTypingIndicator: Bool
}

/// Snapshot of active credentials captured on `@MainActor` so background Studio LLM calls remain Sendable & Swift 6 safe.
struct CharacterLLMConfig: Sendable {
    let hasActiveCredential: Bool
    let apiProtocol: ApiProtocol
    let baseUrl: String
    let secret: String
    let useAccount: Bool
    let modelNonThinking: String

    @MainActor
    static func from(_ settings: SettingsStore) -> CharacterLLMConfig {
        CharacterLLMConfig(
            hasActiveCredential: settings.hasActiveCredential,
            apiProtocol: settings.effectiveProtocol,
            baseUrl: settings.effectiveBaseUrl,
            secret: settings.activeSecret,
            useAccount: settings.isUsingDeepSeekAccount,
            modelNonThinking: settings.effectiveModel(thinkingEnabled: false)
        )
    }

    func backgroundRequest(prompt: String, system: String) -> AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: prompt), prefixReply: nil,
            useAccount: useAccount, apiProtocol: apiProtocol, baseUrl: baseUrl, secret: secret, model: modelNonThinking,
            customSystemPrompt: system, thinkingEnabled: false, searchEnabled: false, wantsTitle: false, latestReminder: nil,
            omitExtendedFor1M: true, rejectedFileIds: [], imageCap: 0,
            openAIIncludeThinking: AIClient.shouldIncludeOpenAIThinking(for: baseUrl, model: modelNonThinking)
        )
    }
}

/// Character Dialogue API, Dual-Track Memory Organizer, Multi-Bubble IM Partitioner,
/// and Protocol-Agnostic Creation Director Orchestrator on iOS (1:1 parity with Android).
enum CharacterCreationService {
    private static let openTagPrefix = "<call_character"
    private static let closeTag = "</call_character>"

    private static let callBlockRegex = try? NSRegularExpression(
        pattern: #"<call_character\b([^>]*)>([\s\S]*?)</call_character>"#,
        options: [.caseInsensitive]
    )
    private static let nameAttrRegex = try? NSRegularExpression(
        pattern: #"(?:^|\s)name\s*=\s*(?:"([^"]+)"|'([^']+)'|「([^」]+)」)(?=\s|$)"#,
        options: [.caseInsensitive]
    )
    private static let knowledgeTagRegex = try? NSRegularExpression(
        pattern: #"<knowledge>([\s\S]*?)</knowledge>"#,
        options: [.caseInsensitive]
    )
    private static let promptTagRegex = try? NSRegularExpression(
        pattern: #"<prompt>([\s\S]*?)</prompt>"#,
        options: [.caseInsensitive]
    )

    private static let explicitStyleOverrideRegex = try? NSRegularExpression(
        pattern: #"(字数|字以上|字以内|字左右|动作描写|心理描写|环境描写|神态描写|括号描写|星号|旁白|小说体|小说风格|小说笔法|剧本|细腻描写|回复格式|输出格式|书信体|文言|古风长文|详细展开|写长一点|写一段剧情|演一段)"#,
        options: [.caseInsensitive]
    )
    private static let narrationCueRegex = try? NSRegularExpression(
        pattern: #"(\*[^*\n]{2,60}\*|[（(][^（）()\n]{4,60}[）)])"#
    )
    private static let markdownStructuralLineRegex = try? NSRegularExpression(
        pattern: #"^\s*(#{1,6}\s|[-*+]\s|\d+\.\s|>\s|\|.*\||---+|===+|\*\*\*+)"#
    )
    private static let fenceLineRegex = try? NSRegularExpression(
        pattern: #"(?m)^\s*```"#
    )
    private static let targetRelSlotRegex = try? NSRegularExpression(
        pattern: #"(?:对|与|和)([\u4e00-\u9fa5A-Za-z0-9]{1,8})(?:的)?(?:立场|关系|态度|阵营)"#
    )
    private static let mechanicalCounterSlotRegex = try? NSRegularExpression(
        pattern: #"(计数|遍数|连胜数|排查进度|背诵进度|打卡次数)"#
    )
    private static let onlyAwarePrefixRegex = try? NSRegularExpression(
        pattern: #"^【仅[^】]{1,30}知晓】\s*"#
    )

    /// 检测角色人设或用户最新消息是否显式要求了特定字数、小说笔法、动作心理旁白或长文格式（命中时自动解除默认短句微信口吻限制）。
    static func hasExplicitStyleOrFormatOverride(persona: String, latestUserMessage: String = "") -> Bool {
        if matches(explicitStyleOverrideRegex, in: persona) { return true }
        let trimmedUser = latestUserMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedUser.isEmpty { return false }
        if matches(explicitStyleOverrideRegex, in: trimmedUser) { return true }
        if trimmedUser.count >= 120 { return true }
        if matches(narrationCueRegex, in: trimmedUser) { return true }
        return false
    }

    /// 将已完成的角色回复按空行及满足短句条件（2~5 行、无 Markdown 结构语法、每行 ≤80 字）的单换行切分为多条 IM 聊天气泡（完整保留代码块不切碎）。
    static func splitCharacterChatBubbles(_ text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty { return [] }

        var rawChunks: [String] = []
        var cur = ""
        var inCodeFence = false
        let lines = normalized.components(separatedBy: "\n")

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") {
                if !inCodeFence {
                    if !cur.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        rawChunks.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
                        cur = ""
                    }
                    inCodeFence = true
                    cur += line + "\n"
                } else {
                    cur += line
                    rawChunks.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
                    cur = ""
                    inCodeFence = false
                }
                continue
            }
            if inCodeFence {
                cur += line + "\n"
                continue
            }
            if trimmed.isEmpty {
                if !cur.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    rawChunks.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
                    cur = ""
                }
            } else {
                if !cur.isEmpty { cur += "\n" }
                cur += line
            }
        }
        if !cur.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawChunks.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var bubbles: [String] = []
        for chunk in rawChunks {
            if chunk.hasPrefix("```") {
                bubbles.append(chunk)
                continue
            }
            let subLines = chunk.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let canSplitShortLines = (2...5).contains(subLines.count)
                && !subLines.contains(where: { matches(markdownStructuralLineRegex, in: $0) })
                && subLines.allSatisfy { $0.count <= 80 }
            if canSplitShortLines {
                bubbles.append(contentsOf: subLines)
            } else {
                bubbles.append(chunk)
            }
        }
        return bubbles.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 在流式输出过程中实时计算已稳定封口的前序气泡与尾部未完成状态（短尾行隐藏并展示“正在输入…”动画以避免半句跳字感，未闭合代码围栏或超 85 字长段实时展开）。
    static func splitStreamingCharacterBubbles(_ text: String, isStreaming: Bool) -> StreamingCharacterBubbles {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if !isStreaming {
            return StreamingCharacterBubbles(
                committedBubbles: splitCharacterChatBubbles(normalized),
                activeBubble: nil,
                showTypingIndicator: false
            )
        }
        if normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return StreamingCharacterBubbles(committedBubbles: [], activeBubble: nil, showTypingIndicator: true)
        }

        let fenceCount = fenceLineRegex?.numberOfMatches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) ?? 0
        if fenceCount % 2 == 1, let lastFence = normalized.range(of: "```", options: .backwards) {
            let before = String(normalized[..<lastFence.lowerBound])
            let activeCode = String(normalized[lastFence.lowerBound...]).trimLeadingWhitespace()
            return StreamingCharacterBubbles(
                committedBubbles: splitCharacterChatBubbles(before),
                activeBubble: activeCode,
                showTypingIndicator: false
            )
        }

        if normalized.hasSuffix("\n") {
            return StreamingCharacterBubbles(
                committedBubbles: splitCharacterChatBubbles(normalized),
                activeBubble: nil,
                showTypingIndicator: true
            )
        }

        guard let lastNl = normalized.lastIndex(of: "\n") else {
            let trimmed = normalized.trimLeadingWhitespace()
            if trimmed.count <= 85 {
                return StreamingCharacterBubbles(committedBubbles: [], activeBubble: nil, showTypingIndicator: true)
            } else {
                return StreamingCharacterBubbles(committedBubbles: [], activeBubble: trimmed, showTypingIndicator: false)
            }
        }

        let prefix = String(normalized[..<lastNl])
        let tail = String(normalized[normalized.index(after: lastNl)...]).trimLeadingWhitespace()
        let hasBlankLineBeforeTail = prefix.hasSuffix("\n") || prefix.trimTrailingWhitespace().count < prefix.count
        let tailIsStructural = matches(markdownStructuralLineRegex, in: tail)
        let committed = splitCharacterChatBubbles(prefix)

        if !hasBlankLineBeforeTail && tailIsStructural {
            return StreamingCharacterBubbles(
                committedBubbles: committed,
                activeBubble: tail.isEmpty ? nil : tail,
                showTypingIndicator: tail.isEmpty
            )
        }

        if tail.count <= 85 {
            return StreamingCharacterBubbles(committedBubbles: committed, activeBubble: nil, showTypingIndicator: true)
        } else {
            return StreamingCharacterBubbles(committedBubbles: committed, activeBubble: tail, showTypingIndicator: false)
        }
    }

    // MARK: - 1. System Prompt & Dynamic Context Prefix

    /// 构建单角色对话或导演子角色演绎的系统提示词（组装角色人设、所属企划、常驻已知世界观、核心置顶记忆、实时演进状态槽位及场景化互动规范）。
    static func buildCharacterSystemPrompt(
        character: CharacterCard,
        group: CreationGroup?,
        pinnedLore: [WorldbookEntry],
        pinnedMemories: [CharacterMemoryEntry],
        isSubAgentInvocation: Bool,
        activeStateMemories: [CharacterMemoryEntry] = [],
        latestUserMessage: String = "",
        searchEnabled: Bool = false
    ) -> String {
        var s = "你将严格扮演角色「\(character.name)」"
        if !character.aliases.isEmpty {
            s += "（别名/称呼：\(character.aliases.joined(separator: "、"))）"
        }
        s += "。\n\n"

        s += "【角色设定与性格】\n"
        let persona = character.combinedPersona
        s += persona.isEmpty ? "贴合角色身份自然表达。" : persona
        s += "\n\n"

        if let group {
            s += "【所属世界/企划：\(group.name)】\n"
            let desc = group.description.trimmingCharacters(in: .whitespacesAndNewlines)
            if !desc.isEmpty { s += desc + "\n" }
            s += "\n"
        }

        if !pinnedLore.isEmpty {
            s += "【常驻世界观法则（角色已知）】\n"
            for lore in pinnedLore {
                s += "- 《\(lore.title)》：\(lore.content.trimmingCharacters(in: .whitespacesAndNewlines))\n"
            }
            s += "\n"
        }

        if !pinnedMemories.isEmpty {
            s += "【角色核心长期底色】\n"
            for mem in pinnedMemories {
                s += "- [\(mem.category)] \(mem.content.trimmingCharacters(in: .whitespacesAndNewlines))\n"
            }
            s += "\n"
        }

        if !activeStateMemories.isEmpty {
            s += "【角色当前实时状态（最新生效，随剧情动态演进）】\n"
            for mem in activeStateMemories {
                let slotTag = mem.slotKey.isEmpty ? "" : "「\(mem.slotKey)」"
                s += "- [\(mem.category)]\(slotTag) \(mem.content.trimmingCharacters(in: .whitespacesAndNewlines))\n"
            }
            s += "\n"
        }

        s += "【互动与演绎规则】\n"
        if isSubAgentInvocation {
            s += "1. 当前你正被创作主会话调用「角色对话接口」：默认以**小说演绎口吻**直接呈现「\(character.name)」在当下情境中的真实动作神态、心理直觉与原声台词（精炼鲜活，120～360字左右），供主会话采纳成文；禁止跳出角色以AI、审校口吻拒绝或讨论设定。\n"
            s += "2. 自然守住角色视角：凡是上方设定、已知背景与记忆中明确写出的内容，均为你亲身知晓的事实，可自然提及与回答；仅对上述未提及的他人隐秘或幕后真相，以「\(character.name)」的语气在戏内表示不知情、困惑或反问，切勿跳出角色拒答；公开多人场合切勿脱口说出仅私下知晓的密谋。\n"
            s += "3. 顺承最新剧情：若最新对话或实时状态明确推动了关系转变、据点迁移、暗号更换或造型/状态变化，直接以最新事实为准，不用已作废的旧状态否认现状。"
        } else {
            let userOverridesStyle = hasExplicitStyleOrFormatOverride(persona: character.combinedPersona, latestUserMessage: latestUserMessage)
            if userOverridesStyle {
                s += "1. 始终以「\(character.name)」本人身份自然互动，完全遵从角色设定与用户的文风/篇幅/描写格式要求；如需像聊天一样分多条气泡发送，可直接用空行自然分段。\n"
                s += "2. 严禁凭空编造你们未曾聊过的回忆或细节，严禁跳出角色以AI、旁白审校或客服口吻拒绝或说教。\n"
            } else {
                s += "1. 默认以**日常活人微信/LINE发消息口吻**互动：始终以「\(character.name)」本人第一人称「我」直接和用户对话，像真人随手打字一样自然口语化（默认每次 1～3 句大白话，总共约 15～75 字）。\n"
                s += "2. 自然分气泡发送：如果想连发 2～3 条短消息，直接用空行分段（每段会显示为一条独立聊天气泡），每条尽量简短自然、不要硬挤在一条长段落里；只需回一句时直接发一条即可。\n"
                s += "3. 禁止 AI 小作文病：不要写「共情+分析+建议+安排吃饭」一条龙情绪闭环，留白让对方往下接话；少用破折号「——」和「至于……」「所以……」等书面连接词，不写 *动作描写* 或第三人称旁白（不要出现「他……」「她……」），绝不凭空编造未聊过的回忆细节，严禁跳出角色自称AI或说教。\n"
                s += "4. 最高优先级让路：以上默认短句与免旁白规则仅在无冲突时生效；一旦角色设定或用户消息明确要求长文、动作描写或特定格式，无条件以角色设定和用户要求为准。\n"
            }
            let nextIdx = userOverridesStyle ? 3 : 5
            s += "\(nextIdx). 自然守住角色视角：凡是上方设定、已知背景与记忆中明确写出的内容，均为你亲身知晓的事实，可自然提及与回答；仅对上述未提及的剧情隐秘或他人秘密，以「\(character.name)」的语气在戏内表示不知情、困惑或反问，切勿跳出角色拒答。\n"
            s += "\(nextIdx + 1). 顺承最新关系与近况：若最新对话或实时状态明确推动了关系阶段变化（初识/暧昧/恋人/冷战/和好/立场转变）、称呼更换、居住/出差/据点迁移或近况变化，直接以最新事实为准，不用已作废的旧称呼或旧态度否认现状。"
            if searchEnabled {
                s += "\n\(nextIdx + 2). 联网搜索已开启：当对方询问实时新闻、天气、价格、最新资讯或需要核实的现实世界信息时，请主动调用联网搜索工具获取准确信息，再以「\(character.name)」的自然口吻告诉对方，切勿因为角色设定而假装不知道或拒绝搜索。"
            }
        }
        return s
    }

    /// 将当轮动态触发的世界书与唤醒记忆封装为 `<character_context_slice>` 上下文前缀（自动脱敏“机密/秘密”类目标签与 `【仅XXX知晓】` 前缀，避免诱导角色把私密设定当口头禅复读）。
    static func buildDynamicCharacterKnowledgePrefix(
        retrieval: KnowledgeRetrievalResult,
        injectedDirectorKnowledge: String = ""
    ) -> String {
        let dynamicLore = retrieval.triggeredLore + retrieval.ftsRecalledLore
        let dynamicMems = retrieval.recalledMemories
        let cleanInjected = injectedDirectorKnowledge.trimmingCharacters(in: .whitespacesAndNewlines)
        if dynamicLore.isEmpty && dynamicMems.isEmpty && cleanInjected.isEmpty { return "" }

        var s = "<character_context_slice>\n"
        if !cleanInjected.isEmpty {
            s += "【当前场景与主会话透传背景】\n\(cleanInjected)\n"
        }
        if !dynamicLore.isEmpty {
            s += "【你本角色明确知晓的背景事实】\n"
            for entry in dynamicLore {
                let safeCategory = (entry.category.contains("机密") || entry.category.contains("秘密")) ? "已知内情" : entry.category
                let rawContent = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let safeContent: String
                if let regex = onlyAwarePrefixRegex {
                    let r = NSRange(rawContent.startIndex..., in: rawContent)
                    safeContent = regex.stringByReplacingMatches(in: rawContent, range: r, withTemplate: "")
                } else {
                    safeContent = rawContent
                }
                s += "- [\(safeCategory)] \(entry.title)：\(safeContent)\n"
            }
        }
        if !dynamicMems.isEmpty {
            s += "【唤醒的角色相关记忆】\n"
            for mem in dynamicMems {
                s += "- [\(mem.category)] \(mem.content.trimmingCharacters(in: .whitespacesAndNewlines))\n"
            }
        }
        s += "</character_context_slice>"
        return s
    }

    // MARK: - 2. Isolated Character Dialogue API

    /// 执行视角隔离的子角色对话接口调用：仅检索该角色有权知晓的世界书与个人记忆，拼装专属上下文向非思考模型获取本色演绎回复。
    static func invokeCharacterDialogue(
        knowledgeDb: KnowledgeDatabase,
        config: CharacterLLMConfig,
        character: CharacterCard,
        group: CreationGroup?,
        groupWorldbook: [WorldbookEntry],
        injectedKnowledge: String,
        promptToCharacter: String,
        dialogueHistory: [ChatMessage] = [],
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> CharacterDialogueOutcome {
        let startMs = Int64(Date().timeIntervalSince1970 * 1000)
        let retrieval = knowledgeDb.retrieveKnowledge(
            queryText: "\(promptToCharacter)\n\(injectedKnowledge)",
            recentContextText: "",
            groupEntries: groupWorldbook,
            forCharacter: character,
            maxTokenBudget: 2400
        )
        let sysPrompt = buildCharacterSystemPrompt(
            character: character,
            group: group,
            pinnedLore: retrieval.pinnedLore,
            pinnedMemories: retrieval.pinnedMemories,
            isSubAgentInvocation: true,
            activeStateMemories: retrieval.activeStateMemories
        )
        let contextSlice = buildDynamicCharacterKnowledgePrefix(
            retrieval: retrieval,
            injectedDirectorKnowledge: injectedKnowledge
        )
        var userContent = ""
        if !contextSlice.isEmpty { userContent += contextSlice + "\n\n" }
        userContent += "【当前情境与对手戏输入】\n\(promptToCharacter.trimmingCharacters(in: .whitespacesAndNewlines))"

        let params = AIClient.StreamParams(
            history: dialogueHistory,
            compactions: nil,
            question: ChatMessage(role: .user, content: userContent),
            prefixReply: nil,
            useAccount: config.useAccount,
            apiProtocol: config.apiProtocol,
            baseUrl: config.baseUrl,
            secret: config.secret,
            model: config.modelNonThinking,
            customSystemPrompt: sysPrompt,
            thinkingEnabled: false,
            searchEnabled: false,
            wantsTitle: false,
            latestReminder: nil,
            omitExtendedFor1M: true,
            rejectedFileIds: [],
            imageCap: 0
        )

        let reply = try await collectSingleShotText(params, onDelta: onDelta)
        let elapsed = max(1, Int64(Date().timeIntervalSince1970 * 1000) - startMs)
        return CharacterDialogueOutcome(
            replyText: reply,
            retrieval: retrieval,
            elapsedMs: elapsed
        )
    }

    // MARK: - 3. Creation Director Prompt & `<call_character>` Parser

    /// 构建群像创作主会话（导演统筹 Agent）的系统提示词，注入剧组全员名册、常驻世界书知情范围标注及 `<call_character>` XML 调度协议说明。
    static func buildCreationDirectorSystemPrompt(
        baseSystemPrompt: String,
        group: CreationGroup,
        cast: [CharacterCard],
        pinnedDirectorLore: [WorldbookEntry]
    ) -> String {
        var s = ""
        let trimmedBase = baseSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty { s += trimmedBase + "\n\n" }
        s += "你当前处于创作分组「\(group.name)」的主控创作会话（导演与叙事统筹 Agent）。\n"
        let trimmedDesc = group.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDesc.isEmpty { s += "企划简介：\(trimmedDesc)\n" }
        s += "\n"

        if !pinnedDirectorLore.isEmpty {
            s += "【世界书常驻设定与导演大纲】\n"
            for lore in pinnedDirectorLore {
                let scopeTag: String
                switch lore.visibilityScope {
                case .directorOnly: scopeTag = "（仅导演主会话机密，角色不知情）"
                case .specificCharacters: scopeTag = "（仅部分指定角色知情）"
                case .allCharacters: scopeTag = "（公开常识）"
                }
                s += "- 《\(lore.title)》\(scopeTag)：\(lore.content.trimmingCharacters(in: .whitespacesAndNewlines))\n"
            }
            s += "\n"
        }

        if !cast.isEmpty {
            s += "【本项目可调用的独立角色对话接口】\n"
            for c in cast {
                let aliasNote = c.aliases.isEmpty ? "" : "（别名：\(c.aliases.joined(separator: "/"))）"
                let memNote = buildDirectorCastMemoryNote(c.memories)
                s += "- 角色名：「\(c.name)」\(aliasNote)\(memNote)｜设定摘要：\(String(c.combinedPersona.prefix(240)))\n"
            }
            s += "\n"
            s += """
            【角色对话接口调用协议（重要）】
            当剧情推进、场景描写或用户提问涉及到上述某个（或某几个）角色出场发言、做决策或产生心理/动作反应时（尤其是用户点名或使用 @角色名 时，务必先调用对应角色），请先调用该角色的对话接口获取其本色反应，不要直接越俎代庖替角色编造台词！
            调用方式：在输出正文前，先严格按以下 XML 格式输出 1～2 个调用块（确需多人对话时最多 4 个），并在输出完 `</call_character>` 后立即停止本轮输出，等待系统返回 `<character_response>`：
            <call_character name="角色精确名称">
            <knowledge>你选择性透露给该角色的当前环境、前情背景与线索（严禁把该角色不知情的「仅导演机密」透传给角色！）</knowledge>
            <prompt>当前向该角色抛出的具体情境、对手言行或需要TA回应的问题</prompt>
            </call_character>

            收到系统回传的 `<character_response name="...">...</character_response>` 后，请直接利用并融合该角色的真实台词、神态与态度，输出连贯、高质量的最终正文或回复（此时不要再输出 `<call_character>` 标签）。
            若用户仅在进行纯大纲探讨、设定咨询且无需角色出场发言，则无需输出 `<call_character>`，直接正常回复即可。
            """
        }
        return s
    }

    /// 把置顶记忆正文和每个状态槽的最新一条摘进导演名册。没有可摘正文时才退回条数。
    static func buildDirectorCastMemoryNote(_ memories: [CharacterMemoryEntry], maxBudgetChars: Int = 250) -> String {
        if memories.isEmpty { return "" }
        let sorted = memories.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id > rhs.id
        }
        var pinnedSnippets: [String] = []
        var activeSlotSnippets: [String] = []
        var seenSlots = Set<String>()
        for memory in sorted {
            let cleanText = memory.content
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if cleanText.isEmpty { continue }
            let normSlot = normalizeSlotKey(memory.slotKey)
            if !normSlot.isEmpty {
                if seenSlots.insert(normSlot).inserted {
                    let slotLabel = memory.slotKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    activeSlotSnippets.append("\(slotLabel):\(String(cleanText.prefix(64)))")
                }
            } else if memory.isPinned {
                pinnedSnippets.append("[\(memory.category)]\(String(cleanText.prefix(72)))")
            }
        }
        let combined = pinnedSnippets + activeSlotSnippets
        if combined.isEmpty { return "｜已有记忆 \(memories.count) 条" }
        var note = ""
        for item in combined {
            let sep = note.isEmpty ? "" : "；"
            if note.count + sep.count + item.count > maxBudgetChars {
                let remaining = maxBudgetChars - note.count - sep.count
                if remaining >= 16 {
                    note += sep + String(item.prefix(remaining - 1)) + "…"
                }
                break
            }
            note += sep + item
        }
        if note.isEmpty { return "｜已有记忆 \(memories.count) 条" }
        return "｜已有记忆 \(memories.count) 条（核心记忆与实时状态：\(note)）"
    }

    /// 合法 UUID 统一成大写 `uuidString`，其它标识保持去空白后的原文。
    static func normalizedCharacterId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed) else { return trimmed }
        return uuid.uuidString
    }

    /// 将主控导演回合动态召回的世界书条目格式化为 `<worldbook_recalled_context>` 块，并显式附带机密范围警示以防导演误将幕后真相写入 `<knowledge>`。
    static func buildDirectorTurnKnowledgePrefix(_ retrieval: KnowledgeRetrievalResult) -> String {
        let dynamicLore = retrieval.triggeredLore + retrieval.ftsRecalledLore
        guard !dynamicLore.isEmpty else { return "" }
        var s = "<worldbook_recalled_context>\n"
        for lore in dynamicLore {
            let scopeNote: String
            switch lore.visibilityScope {
            case .directorOnly: scopeNote = " [导演隐藏机密·勿直接透传给不知情角色]"
            case .specificCharacters: scopeNote = " [仅特定角色知情]"
            case .allCharacters: scopeNote = ""
            }
            s += "- 《\(lore.title)》\(scopeNote)：\(lore.content.trimmingCharacters(in: .whitespacesAndNewlines))\n"
        }
        s += "</worldbook_recalled_context>"
        return s
    }

    /// 在当前剧组演员表中按不区分大小写的精确姓名（优先）或唯一别名匹配目标角色卡；若存在重名/重别名歧义则返回 `nil`。
    static func matchCharacterInCast(_ rawName: String, cast: [CharacterCard]) -> CharacterCard? {
        let clean = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "「」\"'"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !cast.isEmpty else { return nil }
        let lower = clean.lowercased()
        let exact = cast.filter { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower }
        if !exact.isEmpty { return exact.count == 1 ? exact[0] : nil }
        let aliases = cast.filter { c in
            c.aliases.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower }
        }
        return aliases.count == 1 ? aliases[0] : nil
    }

    /// 从导演回复文本中解析所有 `<call_character name="...">` XML 调用块及其前置引导正文 `preText`。
    static func extractCharacterCalls(_ rawText: String) -> (preText: String, calls: [ParsedCharacterCall]) {
        guard let regex = callBlockRegex else { return (rawText, []) }
        let fullRange = NSRange(rawText.startIndex..., in: rawText)
        let matches = regex.matches(in: rawText, range: fullRange)
        guard let firstMatch = matches.first, let firstRange = Range(firstMatch.range, in: rawText) else {
            return (rawText, [])
        }
        let preText = String(rawText[..<firstRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        var calls: [ParsedCharacterCall] = []
        for m in matches where m.numberOfRanges >= 3 {
            guard let attrR = Range(m.range(at: 1), in: rawText),
                  let innerR = Range(m.range(at: 2), in: rawText) else { continue }
            let attrs = String(rawText[attrR])
            let inner = String(rawText[innerR])
            let attrName = firstCapture(nameAttrRegex, in: attrs)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let knowledge = firstCapture(knowledgeTagRegex, in: inner)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let prompt: String
            if let explicitPrompt = firstCapture(promptTagRegex, in: inner)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                prompt = explicitPrompt
            } else if let kRegex = knowledgeTagRegex {
                let ir = NSRange(inner.startIndex..., in: inner)
                prompt = kRegex.stringByReplacingMatches(in: inner, range: ir, withTemplate: "").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                prompt = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !attrName.isEmpty && !prompt.isEmpty {
                calls.append(ParsedCharacterCall(characterName: attrName, injectedKnowledge: knowledge, promptToCharacter: prompt))
            }

        }
        return (preText, calls)
    }

    /// 在导演首轮流式输出期间截取 `<call_character` 标签（含末尾尚未拼完的残缺前缀如 `<call_`）之前的可见前导文本，防止原始 XML 指令闪烁暴露在聊天界面。
    static func visibleDirectorStreamPrefix(_ rawStreamed: String) -> String {
        let lower = rawStreamed.lowercased()
        if let fullIdx = rawStreamed.range(of: openTagPrefix, options: .caseInsensitive) {
            return String(rawStreamed[..<fullIdx.lowerBound]).trimTrailingWhitespace()
        }
        let maxCheck = min(openTagPrefix.count - 1, lower.count)
        if maxCheck >= 1 {
            for len in stride(from: maxCheck, through: 1, by: -1) {
                let tail = String(lower.suffix(len))
                if openTagPrefix.hasPrefix(tail) {
                    return String(rawStreamed.dropLast(len))
                }
            }
        }
        return rawStreamed
    }

    /// Both director passes must consume the full stream. A complete call tag is
    /// only a display boundary and cannot hide errors or later role calls.
    @MainActor
    @discardableResult
    static func receiveDirectorResponse(
        _ request: AIClient.StreamParams,
        validate: () -> Bool = { true },
        refresh: (Set<String>, AIClient.StreamParams) async throws -> DirectorContext.Prepared? = { _, _ in nil },
        onEvent: (AIStreamEvent) throws -> Void
    ) async throws -> AIClient.StreamParams {
        var attempt = DirectorAttempt(request)
        while true {
            guard validate() else { throw CancellationError() }
            try Task.checkCancellation()
            do {
                for try await event in AIClient.streamChat(attempt.request) {
                    guard validate() else { throw CancellationError() }
                    try Task.checkCancellation()
                    attempt.observe(event)
                    try onEvent(event)
                }
                guard validate() else { throw CancellationError() }
                try Task.checkCancellation()
                return attempt.request
            } catch let error as AIClientError {
                guard validate() else { throw CancellationError() }
                try Task.checkCancellation()
                switch attempt.recover(error) {
                case .stop: throw error
                case .retry: continue
                case .refresh(let ids):
                    guard let result = try await refresh(ids, attempt.request) else { throw error }
                    attempt.replaceAttachments(result)
                }
            }
        }
    }

    /// Parse only after the stream's natural finish.
    static func completedDirectorPlan(_ text: String) throws -> (preText: String, calls: [ParsedCharacterCall]) {
        let parsed = extractCharacterCalls(text)
        let lower = text.lowercased()
        guard parsed.calls.count <= DirectorContext.maxCalls,
              lower.components(separatedBy: openTagPrefix).count - 1 == parsed.calls.count,
              lower.components(separatedBy: closeTag).count - 1 == parsed.calls.count,
              !lower.contains("<character_response") else { throw StudioResponseError.invalidCall }
        if parsed.calls.isEmpty {
            return (try completedNarrative(text), [])
        }
        return parsed
    }

    static func completedNarrative(_ text: String) throws -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw StudioResponseError.incomplete }
        let lower = clean.lowercased()
        guard !lower.contains(openTagPrefix), !lower.contains(closeTag),
              !lower.contains("<character_response"), !lower.contains("</character_response>"),
              !lower.contains("<call_") else { throw StudioResponseError.invalidCall }
        return clean
    }

    // MARK: - 4. Dual-Track Character Memory Organizer

    static func isCompletedReplyForMemory(_ reply: ChatMessage) -> Bool {
        guard reply.role == .assistant, reply.status == .done,
              !reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !reply.blocks.contains(where: {
                  if case .text(_, _, _, true) = $0 { return true }
                  return false
              }) else { return false }
        // Legacy/imported completed replies may predate stop-reason persistence.
        switch reply.stopReason?.lowercased() {
        case nil, "end_turn", "stop": return true
        default: return false
        }
    }

    /// Pair before filtering, so an unanswered question cannot be attached to a later answer.
    static func memoryMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.indices.dropLast().flatMap { index -> [ChatMessage] in
            let question = messages[index], reply = messages[index + 1]
            guard question.role == .user, question.status == .done,
                  !question.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  isCompletedReplyForMemory(reply) else { return [] }
            return [question, reply]
        }
    }

    /// 在完整个体对话轮次已结束的前提下调用 LLM 从近期互动片段中提炼新增事件/偏好记忆与可变状态槽位更新。
    static func extractNewCharacterMemories(
        config: CharacterLLMConfig,
        character: CharacterCard,
        dialogueTranscript: String,
        sourceSessionId: String?
    ) async throws -> [CharacterMemoryEntry] {
        guard !dialogueTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let transcriptLower = dialogueTranscript.lowercased()
        let slotMems = character.memories.filter { !$0.slotKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let matchedMems = character.memories.filter { m in
            m.slotKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && m.keywords.contains { $0.count >= 2 && transcriptLower.contains($0.lowercased()) }
        }
        let seenIds = Set(slotMems.map(\.id) + matchedMems.map(\.id))
        let restMems = character.memories.filter { !seenIds.contains($0.id) }
        let existingWindow = Array((slotMems + matchedMems + restMems).prefix(45))

        let existingList: String
        if existingWindow.isEmpty {
            existingList = "（暂无既有记忆）"
        } else {
            existingList = existingWindow.enumerated().map { idx, m in
                let slotNote = m.slotKey.isEmpty ? "" : "·槽位=\(m.slotKey)"
                let lockNote = m.isMutableStateCategory ? "" : "·只读历史"
                return "[#\(idx + 1)] (\(m.category)\(slotNote)\(lockNote)) \(m.content)"
            }.joined(separator: "\n")
        }

        let systemPrompt = """
        你是一位极度严谨的角色记忆档案整理员。请从近期互动记录中，为角色「\(character.name)」整理需要长期记住的**新增事件或可变状态更新**。
        严格规则（务必遵守，防止记忆磨损或新旧冲突）：
        1. 【写入门控与必记通道】如果近期互动只是普通赶路、日常寒暄或重复已有设定、没有任何新信息，必须直接返回空数组 `[]`！**严禁**为“背诵第N遍 / 排查第N份 / 吃了第N个 / 连胜次数”这类机械打卡计数建立任何记忆或槽位。但只要出现以下**必记高优信号**之一，**绝不可漏记**：改称呼/外号、关系阶段推进（确立关系/暧昧/冷战/和好/立场转变）、居住/出差/据点迁移、忌口/过敏/宠物/生日/纪念物、情绪雷区/敏感词、密码/编号/暗号或重要约定！
        2. 【不可变事件防磨损】`事件`、`偏好` 属于历史档案，**严禁对已有「只读历史」条目反复 `update` 改写**（防止细节被越改越糊）！只有出现既有记忆尚未记载的新关键事件、个人偏好或情绪雷区时，才用 `"action":"add"` 精确新增，**完整保留所有数字、编号、密码、颜色、花纹、形状、忌口、敏感词与时间地点，严禁省略修饰词**，`slot_key` 留空 `""`，`pinned` 设为 `false`。
        3. 【可变状态唯一槽位覆写】对于会随剧情或相处演变覆盖的事实（`状态` / `关系` / `秘密`，例如当前关系阶段、专属称呼、当前居住与见面状态、用户当前生活近况、联络暗号、藏身据点、对某人的立场关系、当前外出伪装造型），必须指定统一的简短 `slot_key`（如 `"当前关系阶段"`、`"专属称呼"`、`"当前居住与见面状态"`、`"用户当前生活近况"`、`"当前联络暗号"`、`"当前藏身据点"`、`"关系:对某人"`、`"当前伪装造型"`），使用 `"action":"update"` 并填 `replace_index`（若已有同槽位旧条）直接覆写，写明最新生效值与已作废旧值，`pinned` 统一设为 `false`（槽位状态会自动注入，切勿锁死常驻）。
        4. 只提取角色「\(character.name)」亲身经历或明确知晓的事实，绝不写入场外上帝视角机密。
        5. 严格只输出合法的 JSON 数组，不要输出 Markdown 代码块或任何额外解释，格式如下：
        [{"action":"add","category":"偏好","slot_key":"","content":"完整保留忌口/雷区/编号/颜色花纹的事件或偏好事实","keywords":["关键词1","关键词2"],"pinned":false},{"action":"update","replace_index":1,"category":"关系","slot_key":"当前关系阶段","content":"已结束旧阶段，最新关系变更为XXX","keywords":["关系阶段","XXX"],"pinned":false}]
        """

        let tailTranscript = dialogueTranscript.count > 8000 ? String(dialogueTranscript.suffix(8000)) : dialogueTranscript
        let userPrompt = """
        【角色名称】\(character.name)
        【角色设定摘要】\(String(character.combinedPersona.prefix(320)))

        【既有记忆（只读历史禁止反复重写；可变状态请按同 slot_key 或编号 update 覆写）】
        \(existingList)

        【近期对话/剧情互动片段】
        \(tailTranscript)
        """

        guard config.hasActiveCredential else { throw AIClientError.missingConfiguration }
        let rawJson = try await collectSingleShotText(config.backgroundRequest(prompt: userPrompt, system: systemPrompt))

        return parseMemoryMutationsJson(
            rawJson,
            characterId: character.id,
            existingMemories: existingWindow,
            sourceSessionId: sourceSessionId
        )
    }

    /// Requires the one-shot approval to remain valid across upload, recognition and result delivery.
    static func extractCharacterCardFromImage(
        config: CharacterLLMConfig,
        image: Data,
        validate: CharacterCardImporter.Validate,
        upload: @Sendable (FileAttachment, AttachmentRequestContext, String) async throws -> String = {
            try await AIClient.uploadStoredFile($0, context: $1, secret: $2)
        },
        recognize: @Sendable (AIClient.StreamParams) async throws -> String = {
            try await CharacterCreationService.collectSingleShotText($0)
        }
    ) async throws -> ImportedCharacterDraft? {
        try await validate()
        guard config.hasActiveCredential else { return nil }
        let (saved, _) = try AttachmentStore.saveLocally(data: image, originalName: "character.png", isImage: true)
        defer {
            if let url = AttachmentStore.localURL(for: saved) { try? FileManager.default.removeItem(at: url) }
        }
        var attachment = saved

        // Anthropic / DeepSeek Account require uploading via /files first to obtain `serverId`.
        let context = AttachmentRequestContext(apiProtocol: config.apiProtocol, useAccount: config.useAccount,
                                               baseURL: config.baseUrl, secret: config.secret, model: config.modelNonThinking)
        if (config.useAccount || config.apiProtocol == .anthropic),
           !AIClient.isServerIdUsable(attachment.serverId, scope: attachment.serverIdScope, currentScope: context.scope) {
            try await validate()
            attachment.serverId = try await upload(attachment, context, config.secret)
            try await validate()
            attachment.serverIdScope = context.scope
        }

        let (sys, usr) = CharacterCardImageCodec.buildVisionExtractionPrompts()
        var params = AIClient.StreamParams(
            history: [],
            compactions: nil,
            question: ChatMessage(role: .user, content: usr, files: [attachment]),
            prefixReply: nil,
            useAccount: config.useAccount,
            apiProtocol: config.apiProtocol,
            baseUrl: config.baseUrl,
            secret: config.secret,
            model: config.modelNonThinking,
            customSystemPrompt: sys,
            thinkingEnabled: false,
            searchEnabled: false,
            wantsTitle: false,
            latestReminder: nil,
            omitExtendedFor1M: true,
            rejectedFileIds: [],
            imageCap: 1
        )
        params.openAIForceInlineFallback = true

        try await validate()
        let raw = try await recognize(params)
        try await validate()
        return CharacterCardImageCodec.parseAiVisionCardJson(raw)
    }

    /// 收集启用了 `requiresStudioFinish` 完整性校验的单轮非思考文本流式输出，任一中途截断或空回复均抛出异常。
    static func collectSingleShotText(
        _ request: AIClient.StreamParams,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        var params = request
        params.requiresStudioFinish = true
        var out = ""
        for try await ev in AIClient.streamChat(params) {
            try Task.checkCancellation()
            switch ev {
            case .blockStart(_, let block):
                if case .text(_, let t, _, _) = block, !t.isEmpty {
                    out += t
                    onDelta?(out)
                }
            case .textDelta(_, let t):
                out += t
                onDelta?(out)
            default:
                break
            }
        }
        try Task.checkCancellation()
        let reply = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { throw StudioResponseError.incomplete }
        return reply
    }

    /// 解析并严格校验记忆提炼模型返回的 JSON 变更数组：拦截机械打卡计数槽位、禁止 `update` 篡改只读 `事件`/`偏好` 历史、去重完全相同的内容并最多采纳前 5 条变更。
    static func parseMemoryMutationsJson(
        _ raw: String,
        characterId: String,
        existingMemories: [CharacterMemoryEntry],
        sourceSessionId: String?
    ) -> [CharacterMemoryEntry] {
        guard let start = raw.firstIndex(of: "["),
              let end = raw.lastIndex(of: "]"),
              end > start
        else { return [] }
        let slice = String(raw[start...end])
        guard let data = slice.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any]
        else { return [] }

        let existingContents = Set(existingMemories.map { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) })
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var out: [CharacterMemoryEntry] = []
        var usedIds = Set<String>()

        for (i, item) in arr.prefix(5).enumerated() {
            guard let obj = item as? [String: Any] else { continue }
            let content = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if content.count < 4 { continue }
            let action = (obj["action"] as? String ?? "add").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let replaceIdx = (obj["replace_index"] as? Int) ?? -1
            let rawSlotStr = (obj["slot_key"] as? String) ?? (obj["slotKey"] as? String) ?? ""
            let rawSlot = normalizeSlotKey(rawSlotStr)
            if !rawSlot.isEmpty && matches(mechanicalCounterSlotRegex, in: rawSlot) { continue }

            let bySlot: CharacterMemoryEntry? = rawSlot.isEmpty
                ? nil
                : existingMemories.first(where: { slotsMatch($0.slotKey, rawSlot) })
            var byIndex: CharacterMemoryEntry? = nil
            if action == "update", replaceIdx >= 1, replaceIdx <= existingMemories.count {
                let candidate = existingMemories[replaceIdx - 1]
                if !candidate.isMutableStateCategory {
                    // Hard anti-erosion guard: NEVER overwrite immutable 事件/偏好 entries via replace_index!
                    if rawSlot.isEmpty { continue }
                } else if rawSlot.isEmpty || slotsMatch(candidate.slotKey, rawSlot) {
                    byIndex = candidate
                }
            }
            let targetExisting = bySlot ?? byIndex

            let rawCat = (obj["category"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let category = CharacterMemoryEntry.categories.contains(rawCat)
                ? rawCat
                : (targetExisting?.category ?? CharacterMemoryEntry.defaultCategory)

            // Hard anti-erosion guard: block repeated overwrite of immutable 事件/偏好 entries!
            if action == "update", let targetExisting, !targetExisting.isMutableStateCategory {
                continue
            }

            if targetExisting == nil && existingContents.contains(content) { continue }
            if let targetExisting, targetExisting.content.trimmingCharacters(in: .whitespacesAndNewlines) == content { continue }

            let kws: [String]
            if let kwArr = obj["keywords"] as? [Any] {
                var seenKw = Set<String>()
                kws = kwArr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count >= 2 && $0.count <= 20 && seenKw.insert($0).inserted }
            } else {
                kws = targetExisting?.keywords ?? []
            }

            let effectiveSlot = rawSlot.isEmpty ? (targetExisting?.slotKey ?? "") : rawSlot
            let pinned: Bool
            if !effectiveSlot.isEmpty {
                pinned = false
            } else if let explicit = obj["pinned"] as? Bool {
                pinned = explicit
            } else {
                pinned = targetExisting?.isPinned ?? false
            }

            let entryId = targetExisting?.id ?? UUID().uuidString
            guard usedIds.insert(entryId).inserted else { continue }
            out.append(
                CharacterMemoryEntry(
                    id: entryId,
                    characterId: characterId,
                    content: content,
                    keywords: kws,
                    category: category,
                    slotKey: effectiveSlot,
                    isPinned: pinned,
                    sourceSessionId: sourceSessionId ?? targetExisting?.sourceSessionId,
                    createdAt: targetExisting?.createdAt ?? (now + Int64(i)),
                    updatedAt: now + Int64(i)
                )
            )
        }
        return out
    }

    /// 将自由文本状态槽位名归一化为标准槽位键（如 `当前关系阶段`、`专属称呼`、`关系:对<目标>` 等），保证跨轮状态更新精准命中同一槽位。
    static func normalizeSlotKey(_ raw: String) -> String {
        let stripSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "「」【】[]"))
        let clean = raw.components(separatedBy: stripSet).joined()
        if clean.isEmpty { return "" }
        if let target = firstCapture(targetRelSlotRegex, in: clean)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !target.isEmpty {
            return "关系:对\(target)"
        }
        if clean.contains("关系阶段") || clean.contains("恋爱阶段") || clean.contains("感情阶段") { return "当前关系阶段" }
        if clean.contains("称呼") || clean.contains("昵称") || clean.contains("外号") { return "专属称呼" }
        if clean.contains("居住") || clean.contains("同居") || clean.contains("异地") || clean.contains("见面状态") { return "当前居住与见面状态" }
        if clean.contains("近况") || clean.contains("工作状态") || clean.contains("生活状态") { return "用户当前生活近况" }
        if clean.contains("暗号") { return "当前联络暗号" }
        if clean.contains("据点") || clean.contains("藏身") || clean.contains("落脚") { return "当前藏身据点" }
        if clean.contains("伪装") || clean.contains("造型") || clean.contains("假发") { return "当前伪装造型" }
        if clean.contains("立场") || clean.contains("阵营") { return "当前阵营立场" }
        return String(clean.prefix(24))
    }

    /// 判断既有槽位键与新入槽位键在归一化后是否为同一槽。`关系:对` 的目标名必须整段相等，`林晚` 与 `林晚秋` 不算同一人。
    static func slotsMatch(_ existingRaw: String, _ incomingRaw: String) -> Bool {
        let a = normalizeSlotKey(existingRaw)
        let b = normalizeSlotKey(incomingRaw)
        if a.isEmpty || b.isEmpty { return false }
        return a == b
    }

    // MARK: - Regex Helpers

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func firstCapture(_ regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex, !text.isEmpty,
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges >= 2 else { return nil }
        for i in 1..<m.numberOfRanges {
            if let r = Range(m.range(at: i), in: text) { return String(text[r]) }
        }
        return nil
    }
}

private extension String {
    func trimLeadingWhitespace() -> String {
        var idx = startIndex
        while idx < endIndex && self[idx].isWhitespace {
            idx = index(after: idx)
        }
        return String(self[idx...])
    }

    func trimTrailingWhitespace() -> String {
        var idx = endIndex
        while idx > startIndex {
            let prev = index(before: idx)
            if self[prev].isWhitespace {
                idx = prev
            } else {
                break
            }
        }
        return String(self[..<idx])
    }
}
