/// 模块职责：无损分块上下文压缩（Context Compaction）与端侧零延迟历史记忆召回（IDF-Weighted Memory Recall）核心引擎，负责会话场景检测（文学创作 vs 通用协作）、UTF-8 字节级中英加权 Token 估算、分支感知的活跃/禁用跨度解析、规则类附件跨压缩保留、自动/手动/批量压缩目标切片规划、跨会话接力草稿生成及基于关键词与逆文档频率（IDF）的历史原文切片按需唤醒。
/// 调用链与依赖：1:1 对齐 `chat-demo/src/services/chat/compaction.ts`，被 `ChatStore`、`AIClient`、`CompactionValidation` 及上下文状态环 UI 调用；依赖 `CompactionRules`、`RecallIndex`、`AttachmentStore` 与 `AIClient.contextRounds`。
/// 核心约束与不变量：压缩始终是非破坏性的（原始消息完整保留在 `ChatSession.messages` 中，仅在构建模型请求时由 `projectContextItems` 将被覆盖轮次替换为 `<context_memory>` 合成对，且末尾 `protectedTailRounds` 轮原文受保护不压缩以维持语气连贯）。前 3 轮高优开场图在 6 张总预算内最多保住 4 张。未失效的 `rule_or_persona` 原文由代码挂到顶部静态锚定块，不要求模型抄写。投影时重复的 `### 0.` 口头规则只留最新一份，且 `<context_memory>` 属性与闭合标签做 XML 转义。历史召回采用纯本地 0ms 计算且严格遵守尾部已召回轮次去重（Append-Only Dedup）。

import Foundation

/// 会话语境场景分类（决定采用小说/角色扮演档案提示词还是通用协作摘要提示词）。
enum ConversationScene: String {
    case creative
    case general
}

/// 已成功锚定到当前可见分支具体轮次下标区间 `[startRoundIndex, endRoundIndex]` 的有效压缩跨度。
struct ResolvedCompaction: Equatable {
    let span: CompactionSpan
    let startRoundIndex: Int
    let endRoundIndex: Int
}

/// 上下文投影后的单个发送单元：一段压缩摘要合成对（可附带跨期保留的规则附件）或一轮原始问答。
enum ProjectedContextItem {
    case compaction(CompactionSpan, carriedFiles: [FileAttachment] = [])
    case round(question: ChatMessage, reply: ChatMessage)
}

/// 待提交给大模型生成阶段摘要的单个连续未压缩轮次切片目标。
struct CompactionTarget {
    let rounds: [(question: ChatMessage, reply: ChatMessage)]
    let startMessageId: UUID
    let endMessageId: UUID
    let startRoundNumber: Int
    let endRoundNumber: Int
    let scene: ConversationScene
    let title: String
    let originalTokensEstimate: Int
    var previousSummaries: [CompactionSpan]
    var strippedPreviousSummaries: Bool = false
}

/// 当前可见分支的完整上下文水位与压缩状态统计快照（驱动顶栏四色上下文圆环与自动压缩门控）。
struct ContextStats: Equatable {
    let totalRounds: Int
    let activeCompactions: [ResolvedCompaction]
    let disabledCompactions: [ResolvedCompaction]
    let compactedRounds: Int
    let uncompactedCount: Int
    let uncompactedTokens: Int
    let effectiveTokens: Int
    let estimatedProjectedTokens: Int
    let latestMeasuredInput: Int?
    let latestSingleRequestInput: Int?
    let recentUncompactedCount: Int
    let retryableBlockCount: Int
    let pressure: Double
    let canManualCompact: Bool
}

/// 当轮用户输入触发的本地历史原文召回结果（拼装好的 `<recalled_memory>` 文本块、命中的轮次编号与所属摘要标题）。
struct RecalledMemoryResult: Equatable {
    let blockText: String
    let roundNumbers: [Int]
    let spanTitles: [String]
}

/// 多分块批量压缩任务实时完成进度。
struct CompactionProgress: Equatable {
    let done: Int
    let total: Int
}

/// 单次自动或手动压缩批次的终态分类。
enum CompactionOutcomeStatus: Equatable, Sendable {
    case success
    case partial
    case empty
    case busy
    case aborted
    case failed
}

/// 压缩任务执行完毕后的汇总结果（成功/失败分块计数、错误码与是否存在因隐私/尺寸被略过的附件）。
struct CompactionOutcome: Equatable, Sendable {
    let status: CompactionOutcomeStatus
    let succeeded: Int
    let failed: Int
    let total: Int
    let errorCode: Int?
    let errorMessage: String?
    let hasAttachmentLimits: Bool

    init(
        status: CompactionOutcomeStatus,
        succeeded: Int = 0,
        failed: Int = 0,
        total: Int = 0,
        errorCode: Int? = nil,
        errorMessage: String? = nil,
        hasAttachmentLimits: Bool = false
    ) {
        self.status = status
        self.succeeded = succeeded
        self.failed = failed
        self.total = total
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.hasAttachmentLimits = hasAttachmentLimits
    }
}

/// 1:1 Swift port of chat-demo/src/services/chat/compaction.ts:
/// - Non-destructive chunked context compaction (auto pre-send + manual batch追赶)
/// - Branch-aware active compaction span resolution
/// - Pure-local 0ms IDF-weighted memory recall with Nuwa E2 append-only deduplication
enum ContextCompaction {
    private static let shortAcknowledgementLimit = 40

    /// Protected verbatim tail rounds so tone, style, and recent details remain intact.
    static let protectedTailRounds = 8
    /// Trigger automatic block compaction when uncompacted rounds reach this count.
    static let autoCompactUncompactedRounds = 20
    /// Trigger automatic block compaction when context input tokens reach this threshold (under 32K extended limit).
    static let autoCompactTokenThreshold = 28_000
    /// Incremental uncompacted-only token threshold once active spans already exist (prevents 6–8 round churn).
    static let autoCompactIncrementalTokenThreshold = 24_000
    /// Emergency total token ceiling for extreme sessions regardless of existing spans.
    static let autoCompactEmergencyTotalTokens = 64_000
    /// Proactively omit extended tools/title and enter 1M channel only right below the 32,768 server wall.
    static let proactive1MTokenThreshold = 31_000
    /// Hysteresis threshold below which 1M channel lock releases automatically after compaction.
    static let proactive1MReleaseTokenThreshold = 27_000
    /// Minimum rounds to fold in one auto compaction pass to avoid fragmenting prefix cache.
    static let autoMinCompactableRounds = 10
    static let autoEmergencyMinCompactableRounds = 6
    /// Bounded rule/reference attachment retention limits across active compacted spans.
    static let maxCarriedCompactionDocs = 4
    static let maxCarriedCompactionImages = 6
    static let maxProtectedOpeningRuleImages = 4
    static let maxCarriedPlainTextDocBytes = 40 * 1024
    static let maxCarriedRuleTextDocBytes = 80 * 1024
    static let maxCarriedRichDocBytes = 5 * 1024 * 1024
    static let maxCompactionAttachmentCharsPerFile = 6_000
    static let maxCompactionAttachmentCharsPerChunk = 16_000

    private static let ruleAttachmentSignalRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"格式|规则|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|提示词|指令|世界观|角色卡|大纲|禁止|切记|规范|遵守|strict|rule|format|prompt|style|guideline"#,
        options: [.caseInsensitive]
    )

    private static let ruleReplyAckRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"明白|收到|好的|严格遵守|严格按照|遵循|按照.{0,8}格式|记住|规则|要求|设定|环境描写|已了解"#,
        options: []
    )
    private static let ruleReplacementSignal = try? NSRegularExpression(
        pattern: #"替换|取代|覆盖|改用|更新规则|作废|replace|supersede"#, options: [.caseInsensitive]
    )

    private static let hashPrefixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^([0-9a-fA-F]{24,64})(?:_|\.)"#,
        options: []
    )

    private static let plainTextDocExts: Set<String> = [
        "txt", "md", "markdown", "mkd", "json", "json5", "jsonl", "csv", "tsv",
        "yaml", "yml", "toml", "ini", "cfg", "conf", "log", "xml", "html", "htm",
        "srt", "vtt", "rst", "adoc", "org"
    ]
    /// Maximum rounds / tokens per single auto span (calibrated for 0.65 CJK token weight, ~40k Chinese chars).
    static let maxCompactRoundsPerSpan = 25
    static let maxCompactTokensPerSpan = 26_000
    /// Maximum rounds / tokens per chunk during batch catch-up compaction (~49k Chinese chars).
    static let batchMaxRoundsPerSpan = 40
    static let batchMaxTokensPerSpan = 32_000
    /// Minimum tail / compactable rounds for manual compaction.
    static let manualMinTailRounds = 2
    static let manualMinCompactableRounds = 2
    /// Display context window scale for the 4-color status ring & progress bar (DeepSeek 1M window).
    static let displayContextWindowTokens = 1_000_000
    /// Concurrent chunk summarization workers.
    static let batchCompactConcurrency = 3
    /// Cap prior summaries included in compaction prompt so 80+ existing blocks never overflow context.
    static let maxPreviousSummariesInPrompt = 3
    /// Safe handoff prompt size limit (chars) for copy / new-chat draft prefill.
    static let maxHandoffChars = 36_000
    static let handoffTailRoundsWithMemory = 4
    static let handoffTailRoundsNoMemory = 6
    /// Reject stale pre-restore server usage when vastly below current projected token estimate.
    static let staleUsageRatioThreshold = 0.3

    private static let creativeSceneRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"角色扮演|扮演|人设|世界观|小说|剧情|伏笔|口癖|第一章|第一卷|章节|主控|设定|修仙|穿越|重生|「[^」]{2,}」|『[^』]{2,}』|(?:他|她)[^。\n]{0,12}(?:说道|低声|轻笑|皱眉|冷声|问道)"#,
        options: []
    )

    private static let keywordsLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\n*<!--\s*KEYWORDS:\s*([^\n]+?)\s*-->\s*$"#,
        options: [.caseInsensitive]
    )

    private static let recallIntentRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"记得|记不记得|来着|当初|之前|最早|上次|那次|那块|那半张|那个|刻着|写着|发誓|答应|说过|原话|临终|临走|叫什么|具体|背错|暗号|押的|真名|付出|失去|记得吗"#,
        options: []
    )

    private static let asciiTermRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9][A-Za-z0-9._-]{1,}"#,
        options: []
    )

    private static let quotedTermRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[「『“"]([^「『“"」』”]{2,12})[」』”"]"#,
        options: []
    )

    private static let cjkSegmentRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[\u4e00-\u9fff]{2,}"#,
        options: []
    )

    private static let recallStopWords: Set<String> = [
        "我们", "你们", "他们", "自己", "这个", "那个", "什么", "怎么", "为什么", "可以", "已经",
        "还是", "但是", "因为", "所以", "如果", "然后", "现在", "觉得", "知道", "看着", "抬头",
        "低声", "问道", "笑着", "摇头", "点头", "时候", "地方", "东西", "一下", "一点", "有些",
        "有点", "好像", "刚才", "其实", "不是", "没有", "不会", "不能", "应该", "可能", "这么",
        "那么", "这里", "那里", "出来", "进去",
    ]

    static let systemPromptCreative = """
    你是一位专业的小说编辑与剧情档案员，擅长为长篇写作与角色扮演整理高保真、低幻觉的记忆档案。
    记住叙述节奏、称呼、人物身份与情感边界，保留能代表说话方式的原句。只将用户明确提出的限制记为硬性规则，切勿把示例、意象或情绪推断升级为指令。情感陪伴需如实保留现实语境与边界，不擅自设定人物性别或虚构关系。
    你必须严格遵守以下规则：
    1. 忠实原文：严禁编造、脑补对话中未发生的事件、台词或心理活动。
    2. 保留专有名词：所有人名、昵称、地名、组织、招式、道具、特定称呼与角色口癖必须原样保留。
    3. 硬性规则零损耗：用户提出的任何格式规范、对话排版、环境/心理描写要求、字数或次数限制、人称视角、写作禁忌及附件中的规则，无论出现在开篇还是对话中途，必须逐条原样保留，严禁省略、合并或模糊概括。
    4. 增量不重复（硬性规则除外）：若提供了既有记忆，剧情与状态仅总结本次新增片段，不要重复抄写未变化剧情；但本段出现或重申的任何格式、篇幅、禁忌等硬性写作约束仍须完整保留。
    5. 直接输出记忆档案正文，不要输出任何开场白或元解释。
    """

    static let systemPromptGeneral = """
    你是一位严谨的对话上下文整理助手，擅长为长对话（日常咨询、学习、分析、技术协作等）提炼高保真、低冗余的阶段记忆。
    记住叙述节奏、称呼、人物身份与情感边界，保留能代表说话方式的原句。只将用户明确提出的限制记为硬性规则，切勿把示例、意象或情绪推断升级为指令。情感陪伴需如实保留现实语境与边界，不擅自设定人物性别或虚构关系。
    你必须严格遵守以下规则：
    1. 忠实原文：严禁编造对话中未出现的结论、数字、参数或事实。
    2. 硬性规则零损耗：人名、项目名、文件路径、代码标识、明确的数字/日期、输出格式规范、字数/次数约束及附件里的要求，无论出现在开篇还是中途，必须逐条原样保留。
    3. 增量不重复（硬性规范除外）：若提供了既有记忆，仅总结本次新增片段，不要重复抄写未变化内容；但本段出现或重申的输出格式与硬性约束必须完整保留。
    4. 高信息密度：删去客套寒暄与重复解释，保留目标、已定结论、关键依据与待办事项。
    5. 直接输出整理后的正文，不要输出任何开场白或元解释。
    """

    static func systemPrompt(for scene: ConversationScene, hasRepeatedRules: Bool = false) -> String {
        let prompt = scene == .creative ? systemPromptCreative : systemPromptGeneral
        guard hasRepeatedRules else { return prompt }
        return prompt + "\n标有「规则原文同文重传」的附件在更早记忆中独立保有完整原文。只记录重传事实，不从既有记忆补抄旧表。用户本段明确给出的要求、增删、撤销及适用范围仍须完整记录。"
    }

    // MARK: - Token Estimation & Formatting

    private static let tokenEstimateCache = LockedState {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = ChatMemoryBudget.isConstrainedDevice ? 2048 : 4096
        return cache
    }

    /// 收到系统内存警告时清空消息级 Token 估算缓存。
    static func purgeTokenCache() {
        tokenEstimateCache.withLock { $0.removeAllObjects() }
    }

    /// Fast UTF-8 byte-level token estimator matching the exact CJK/other heuristic without UTF-16 transcoding.
    static func estimateTextTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let counts: (cjk: Int, other: Int) = text.utf8.withContiguousStorageIfAvailable { buf in
            countTokenUnits(buf)
        } ?? countTokenUnits(Array(text.utf8))
        // Calibrated to DeepSeek's Chinese BPE tokenizer (~0.6-0.65 tokens/char) so <32K chats never jump to 1M prematurely.
        return max(1, Int(ceil(Double(counts.cjk) * 0.65 + Double(counts.other) * 0.3)))
    }

    private static func countTokenUnits<C: RandomAccessCollection>(_ bytes: C) -> (cjk: Int, other: Int)
    where C.Element == UInt8, C.Index == Int {
        var cjk = 0
        var other = 0
        let count = bytes.count
        var i = bytes.startIndex
        let end = bytes.endIndex
        while i < end {
            let b0 = bytes[i]
            if b0 < 0x80 {
                other += 1
                i += 1
            } else if b0 < 0xE0 {
                other += 1
                i += 2
            } else if b0 < 0xF0 {
                if i + 2 < end {
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    // Exact UTF-8 equivalents of:
                    //   U+3000..U+303F (E3 80 80 .. E3 80 BF)
                    //   U+3400..U+4DBF (E3 90 80 .. E4 B6 BF)
                    //   U+4E00..U+9FFF (E4 B8 80 .. E9 BF BF)
                    //   U+FF00..U+FFEF (EF BC 80 .. EF BF AF)
                    let isCJK: Bool
                    if b0 >= 0xE5 && b0 <= 0xE9 {
                        isCJK = true
                    } else if b0 == 0xE4 {
                        isCJK = (b1 <= 0xB6) || (b1 >= 0xB8)
                    } else if b0 == 0xE3 {
                        isCJK = (b1 == 0x80) || (b1 >= 0x90)
                    } else if b0 == 0xEF {
                        isCJK = (b1 >= 0xBC) && (b1 < 0xBF || b2 <= 0xAF)
                    } else {
                        isCJK = false
                    }
                    if isCJK {
                        cjk += 1
                    } else {
                        other += 1
                    }
                } else {
                    other += 1
                }
                i += 3
            } else {
                // 4-byte UTF-8 scalar = UTF-16 surrogate pair (2 code units).
                other += 2
                i += 4
            }
        }
        _ = count
        return (cjk, other)
    }

    /// A same-size edit can leave every sampled byte unchanged. Hash every byte
    /// without retaining a second copy of a long conversation in the cache.
    private static func contentSignature(_ text: String) -> Int {
        var hash = Hasher()
        if text.utf8.withContiguousStorageIfAvailable({ buffer in
            hash.combine(bytes: UnsafeRawBufferPointer(buffer))
            return true
        }) == nil {
            for byte in text.utf8 { hash.combine(byte) }
        }
        return hash.finalize()
    }

    private static func cachedTokens(for message: ChatMessage, isReply: Bool) -> Int {
        let text = isReply ? message.fullTextContent : message.content
        guard !text.isEmpty else { return 0 }
        let utf8Count = text.utf8.count
        if message.isStreaming || utf8Count < 64 {
            return estimateTextTokens(text)
        }
        let sig = contentSignature(text)
        let key = "\(message.id.uuidString):\(isReply ? 1 : 0):\(utf8Count):\(sig)" as NSString
        if let hit = tokenEstimateCache.withLock({ $0.object(forKey: key)?.intValue }) {
            return hit
        }
        let estimated = estimateTextTokens(text)
        tokenEstimateCache.withLock { $0.setObject(NSNumber(value: estimated), forKey: key) }
        return estimated
    }

    static func estimateRoundTokens(_ round: (question: ChatMessage, reply: ChatMessage)) -> Int {
        cachedTokens(for: round.question, isReply: false) + cachedTokens(for: round.reply, isReply: true) + 16
    }

    static func formatTokens(_ tokens: Int) -> String {
        let million = 1_000_000
        if tokens >= million {
            return String(format: "%.2fM", Double(tokens) / Double(million))
        }
        if tokens >= 1_000 {
            return String(format: "%.1fk", Double(tokens) / 1_000.0)
        }
        return String(tokens)
    }

    // MARK: - Scene Detection

    /// 采样对话首尾轮次与既有摘要标题，启发式判定当前会话属于文学创作/角色扮演（`.creative`）还是通用咨询协作（`.general`）。
    static func detectConversationScene(
        _ rounds: [(question: ChatMessage, reply: ChatMessage)],
        sessionRounds: [(question: ChatMessage, reply: ChatMessage)]? = nil,
        activeCompactions: [ResolvedCompaction]? = nil
    ) -> ConversationScene {
        guard let regex = creativeSceneRegex else { return .general }
        func scoreSample(_ sample: [(question: ChatMessage, reply: ChatMessage)]) -> Int {
            var score = 0
            let headCount = min(sample.count, 6)
            for i in 0..<headCount {
                let text = "\(sample[i].question.content)\n\(sample[i].reply.fullTextContent)"
                let range = NSRange(text.startIndex..., in: text)
                if CompactionRules.styleSignal(text) { return 3 }
                score += regex.numberOfMatches(in: text, options: [], range: range)
                if score >= 3 { return score }
            }
            if sample.count > headCount {
                let tailStart = max(headCount, sample.count - 4)
                for i in tailStart..<sample.count {
                    let text = "\(sample[i].question.content)\n\(sample[i].reply.fullTextContent)"
                    let range = NSRange(text.startIndex..., in: text)
                    if CompactionRules.styleSignal(text) { return 3 }
                    score += regex.numberOfMatches(in: text, options: [], range: range)
                    if score >= 3 { return score }
                }
            }
            return score
        }

        if scoreSample(rounds) >= 3 { return .creative }
        if activeCompactions?.contains(where: { $0.span.title.contains("剧情记忆") }) == true {
            return .creative
        }
        if let sessionRounds, scoreSample(sessionRounds) >= 3 {
            return .creative
        }
        return .general
    }

    // MARK: - Branch-Aware Compaction Resolution & Projection

    static func contextRounds(in messages: [ChatMessage]) -> [(question: ChatMessage, reply: ChatMessage)] {
        AIClient.contextRounds(messages)
    }

    /// 将会话保存的 `CompactionSpan` 列表映射到当前可见分支的问答轮次下标上，按起始位置升序、跨度更长优先、更新时间更新优先贪心消解重叠，输出互不重叠的活跃压缩跨度序列。
    static func resolveActiveCompactions(
        rounds: [(question: ChatMessage, reply: ChatMessage)],
        compactions: [CompactionSpan]?
    ) -> [ResolvedCompaction] {
        guard let compactions, !compactions.isEmpty, !rounds.isEmpty else { return [] }
        var userIndexById = [UUID: Int](minimumCapacity: rounds.count)
        var replyIndexById = [UUID: Int](minimumCapacity: rounds.count)
        for (i, round) in rounds.enumerated() {
            userIndexById[round.question.id] = i
            replyIndexById[round.reply.id] = i
        }

        var matched: [ResolvedCompaction] = []
        for span in compactions {
            if span.disabled == true { continue }
            if let startIdx = userIndexById[span.startMessageId],
               let endIdx = replyIndexById[span.endMessageId],
               startIdx <= endIdx {
                matched.append(ResolvedCompaction(span: withCurrentEstimate(span), startRoundIndex: startIdx, endRoundIndex: endIdx))
            }
        }
        if matched.count <= 1 { return matched }

        matched.sort { lhs, rhs in
            if lhs.startRoundIndex != rhs.startRoundIndex {
                return lhs.startRoundIndex < rhs.startRoundIndex
            }
            let lenL = lhs.endRoundIndex - lhs.startRoundIndex
            let lenR = rhs.endRoundIndex - rhs.startRoundIndex
            if lenL != lenR {
                return lenL > lenR
            }
            return lhs.span.updatedAt.timeIntervalSinceReferenceDate > rhs.span.updatedAt.timeIntervalSinceReferenceDate
        }

        var active: [ResolvedCompaction] = []
        var coveredUntil = -1
        for item in matched {
            if item.startRoundIndex > coveredUntil {
                active.append(item)
                coveredUntil = item.endRoundIndex
            }
        }
        return active
    }

    /// 解析当前可见分支上所有处于已禁用（`disabled == true`）状态的压缩跨度（用于 UI 展示与恢复启用，以及全覆盖替换清理）。
    static func resolveDisabledCompactions(
        rounds: [(question: ChatMessage, reply: ChatMessage)],
        compactions: [CompactionSpan]?
    ) -> [ResolvedCompaction] {
        guard let compactions, !compactions.isEmpty, !rounds.isEmpty else { return [] }
        var userIndexById = [UUID: Int](minimumCapacity: rounds.count)
        var replyIndexById = [UUID: Int](minimumCapacity: rounds.count)
        for (i, round) in rounds.enumerated() {
            userIndexById[round.question.id] = i
            replyIndexById[round.reply.id] = i
        }
        var disabled: [ResolvedCompaction] = []
        for span in compactions where span.disabled == true {
            if let startIdx = userIndexById[span.startMessageId],
               let endIdx = replyIndexById[span.endMessageId],
               startIdx <= endIdx {
                disabled.append(ResolvedCompaction(span: withCurrentEstimate(span), startRoundIndex: startIdx, endRoundIndex: endIdx))
            }
        }
        disabled.sort { lhs, rhs in
            if lhs.startRoundIndex != rhs.startRoundIndex {
                return lhs.startRoundIndex < rhs.startRoundIndex
            }
            return lhs.span.updatedAt.timeIntervalSinceReferenceDate > rhs.span.updatedAt.timeIntervalSinceReferenceDate
        }
        return disabled
    }

    private struct CarriedAttachmentCandidate {
        let spanIndex: Int
        let roundIndex: Int
        let fileOrder: Int
        let priority: Int
        let file: FileAttachment
    }

    private static func matchesRegex(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    static func attachmentDedupKey(_ file: FileAttachment) -> String? {
        if let local = file.localFileName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           let regex = hashPrefixRegex,
           let m = regex.firstMatch(in: local, options: [], range: NSRange(local.startIndex..., in: local)),
           m.numberOfRanges >= 2,
           let r = Range(m.range(at: 1), in: local) {
            return "hash:\(local[r].lowercased())"
        }
        if let scope = file.serverIdScope, !scope.isEmpty, let sid = file.serverId, !sid.isEmpty {
            return "remote:\(scope):\(sid)"
        }
        if !file.id.isEmpty { return "local:\(file.id)" }
        guard let path = file.localFileName, !path.isEmpty else { return nil }
        return "path:\(path)"
    }

    /// A replacement names an original, never every independent upload of its bytes.
    private static func originalKey(_ file: FileAttachment) -> String? {
        if let name = file.localFileName, !name.isEmpty { return "path:\(name)" }
        return attachmentDedupKey(file)
    }

    private static func isEligibleCarriedDoc(_ file: FileAttachment, priority: Int) -> Bool {
        let ext = (file.name as NSString).pathExtension.lowercased()
        let bytes: Int
        if file.size > 0 {
            bytes = file.size
        } else if let url = AttachmentStore.localURL(for: file),
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 {
            bytes = size
        } else {
            return false
        }
        if plainTextDocExts.contains(ext) {
            let limit = priority >= 3 ? maxCarriedRuleTextDocBytes : maxCarriedPlainTextDocBytes
            return bytes <= limit
        }
        return bytes <= maxCarriedRichDocBytes
    }

    /// Deterministically selects bounded rule/reference attachments (files + images) from active
    /// compacted spans. Keep uncovered user references in their original positions.
    static func selectCarriedAttachmentsBySpan(
        rounds: [(question: ChatMessage, reply: ChatMessage)],
        active: [ResolvedCompaction],
        excludedFileIds: Set<String> = [],
        excludedDedupKeys: Set<String> = [],
        supersededSources: Set<String> = [],
        document: DocumentRecall.Selection = .init(),
        identities: AttachmentContentIndex = .init(),
        current: [FileAttachment] = []
    ) -> [Int: [FileAttachment]] {
        guard !active.isEmpty, !rounds.isEmpty else { return [:] }
        // An explicit original in the uncovered history wins over a carried copy.
        var covered = Set<Int>()
        for span in active { covered.formUnion(span.startRoundIndex...span.endRoundIndex) }
        var uncoveredFiles = Set(current.compactMap(identities.key))
        for index in rounds.indices where !covered.contains(index) {
            for file in rounds[index].question.files where !document.blocks(file, roundIndex: index) {
                if let key = identities.key(file) { uncoveredFiles.insert(key) }
            }
        }
        var dedupedDocs: [String: [CarriedAttachmentCandidate]] = [:]
        var dedupedImgs: [String: [CarriedAttachmentCandidate]] = [:]
        // The latest usable bytes may belong to a later span. Only a qualifying
        // appearance in the first three turns earns an opening slot.
        var opening = [String: (priority: Int, round: Int, order: Int)]()

        for (spanIdx, resolved) in active.enumerated() {
            let upper = min(resolved.endRoundIndex, rounds.count - 1)
            guard resolved.startRoundIndex <= upper else { continue }
            for rIdx in resolved.startRoundIndex...upper {
                let round = rounds[rIdx]
                let files = round.question.files
                if files.isEmpty { continue }
                // A re-upload already sent in the tail needs no question or reply scan.
                lazy var roundPriority: Int = {
                    let qTrim = round.question.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if matchesRegex(ruleAttachmentSignalRegex, in: qTrim) { return 3 }
                    if rIdx < 3 { return 2 }
                    guard qTrim.count <= shortAcknowledgementLimit else { return 1 }
                    let head = round.reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320)
                    return matchesRegex(ruleReplyAckRegex, in: String(head)) ? 2 : 1
                }()
                for (fIdx, f) in files.enumerated() {
                    if f.excludeFromMemory == true || excludedFileIds.contains(f.id)
                        || originalKey(f).map(supersededSources.contains) == true { continue }
                    let requested = !f.isImage && document.hit?.matches(f, roundIndex: rIdx) == true
                    guard let key = identities.key(f),
                          requested || !uncoveredFiles.contains(key),
                          !excludedDedupKeys.contains(key)
                    else { continue }
                    var filePriority = matchesRegex(ruleAttachmentSignalRegex, in: f.name) ? 3 : roundPriority
                    let docType = lookupDocType(resolved.span.docTypes, file: f)
                    if let cls = docType {
                        // one_off is a summary model's classification, not a user's opt-out.
                        if cls == "one_off" && !requested { continue }
                        if cls == "rule_or_persona" || cls.hasPrefix("rule_replace:") { filePriority = 3 }
                    }
                    if !f.isImage {
                        if document.focusOnSource && !requested {
                            // Carry order differs from upload order. A focused request still
                            // needs active rules, including those without a text anchor.
                            guard filePriority >= 3, docType != "reference" else { continue }
                        } else if document.blocks(f, roundIndex: rIdx) { continue }
                        if !requested && !isEligibleCarriedDoc(f, priority: filePriority) { continue }
                    }
                    if f.isImage, rIdx < 3, filePriority >= 2, opening[key] == nil {
                        opening[key] = (filePriority, rIdx, fIdx)
                    }
                    let previous = (f.isImage ? dedupedImgs[key] : dedupedDocs[key]) ?? []
                    if !f.isImage && previous.contains(where: {
                        document.hit?.matches($0.file, roundIndex: $0.roundIndex) == true
                    }) { continue }
                    let merged = max(previous.last?.priority ?? 0, filePriority)
                    var group = previous.first?.roundIndex == rIdx && !requested ? previous : []
                    group.append(CarriedAttachmentCandidate(
                        spanIndex: spanIdx, roundIndex: rIdx, fileOrder: fIdx, priority: merged, file: f
                    ))
                    if f.isImage { dedupedImgs[key] = group } else { dedupedDocs[key] = group }
                }
            }
        }

        if dedupedDocs.isEmpty && dedupedImgs.isEmpty { return [:] }

        func rankSort(_ lhs: CarriedAttachmentCandidate, _ rhs: CarriedAttachmentCandidate) -> Bool {
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.roundIndex != rhs.roundIndex { return lhs.roundIndex > rhs.roundIndex }
            return lhs.fileOrder > rhs.fileOrder
        }

        func choose(_ candidates: [CarriedAttachmentCandidate], cap: Int) -> [CarriedAttachmentCandidate] {
            var ordered = candidates.sorted(by: rankSort)
            // Preserve the initial explicit rule even if six later screenshots
            // also mention rules. Remaining slots still prefer recent updates.
            if let anchor = ordered.lastIndex(where: { $0.priority >= 3 }) {
                let initial = ordered.remove(at: anchor)
                ordered.insert(initial, at: 0)
            }
            // A named reference consumes a slot inside the original budget. Moving it
            // ahead of the normal ranking also keeps the opening rule in the next slot.
            if let hit = document.hit, let index = ordered.firstIndex(where: {
                hit.matches($0.file, roundIndex: $0.roundIndex)
            }) {
                let original = ordered.remove(at: index)
                ordered.insert(original, at: 0)
            }
            return Array(ordered.prefix(cap))
        }
        let chosenDocs = choose(Array(dedupedDocs.values.joined()), cap: maxCarriedCompactionDocs)
        let images = Array(dedupedImgs.values.joined())
        let protectedOpening = opening
            .sorted { lhs, rhs in
                if lhs.value.priority != rhs.value.priority { return lhs.value.priority > rhs.value.priority }
                if lhs.value.round != rhs.value.round { return lhs.value.round < rhs.value.round }
                return lhs.value.order < rhs.value.order
            }
            .prefix(min(maxProtectedOpeningRuleImages, maxCarriedCompactionImages))
            .compactMap { dedupedImgs[$0.key]?.first }
        let remainingImageCap = max(0, maxCarriedCompactionImages - protectedOpening.count)
        let laterImages = images
            .filter { candidate in
                !protectedOpening.contains { $0.roundIndex == candidate.roundIndex && $0.fileOrder == candidate.fileOrder }
            }
            .sorted(by: rankSort)
            .prefix(remainingImageCap)
        let chosenImgs = protectedOpening + Array(laterImages)

        var buckets: [Int: [CarriedAttachmentCandidate]] = [:]
        for c in chosenDocs { buckets[c.spanIndex, default: []].append(c) }
        for c in chosenImgs { buckets[c.spanIndex, default: []].append(c) }

        var result: [Int: [FileAttachment]] = [:]
        result.reserveCapacity(buckets.count)
        for (sIdx, list) in buckets {
            let ordered = list.sorted { a, b in
                if a.roundIndex != b.roundIndex { return a.roundIndex < b.roundIndex }
                return a.fileOrder < b.fileOrder
            }
            result[sIdx] = ordered.map(\.file)
        }
        return result
    }

    /// 判断压缩完成后是否满足退出 1M 长上下文降级通道的回滞条件（总输入低于 27K 释放阈值且上下文中无任何需要长窗口的富文档附件）。
    static func shouldRelease1MMode(
        effectiveTokens: Int,
        questionTokens: Int,
        projectedItems: [ProjectedContextItem],
        currentFiles: [FileAttachment] = []
    ) -> Bool {
        if effectiveTokens + questionTokens >= proactive1MReleaseTokenThreshold { return false }
        if currentFiles.contains(where: CompactionRules.needsLongContext) { return false }
        for item in projectedItems {
            let files: [FileAttachment]
            switch item {
            case .compaction(_, let carried): files = carried
            case .round(let question, _): files = question.files
            }
            if files.contains(where: CompactionRules.needsLongContext) { return false }
        }
        return true
    }

    /// Run file comparison and rule extraction off ChatStore's main actor, retaining
    /// cancellation of the sending task. Upload and recovery use the same projection.
    static func deliveryProjection(history: [ChatMessage], compactions: [CompactionSpan]?,
                                   request: DocumentRecall, imageMemory: ImageMemoryPlan?,
                                   fixedMemories: [FixedMemory] = []) async
        -> (items: [ProjectedContextItem], requested: FileAttachment?) {
        var requested: FileAttachment?
        let items = projectContextItems(history: history, compactions: compactions, documentRequest: request,
            imageMemory: imageMemory, fixedMemories: fixedMemories, onDocumentSelected: { requested = $0 },
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
        return (items, requested)
    }

    private static func omitRepresentedSources(_ sources: [UUID: Set<String>],
                                                from rounds: inout [(question: ChatMessage, reply: ChatMessage)],
                                                active: [ResolvedCompaction]) {
        guard !sources.isEmpty else { return }
        for span in active {
            for index in span.startRoundIndex...span.endRoundIndex {
                guard let ids = sources[rounds[index].question.id] else { continue }
                rounds[index].question.files.removeAll { ids.contains($0.id) }
            }
        }
    }

    /// 将完整可见历史与活跃压缩跨度投影为线性发送项序列。`readRuleText` 有值时，把未失效的规则原文挂到顶部静态锚定块。
    static func projectContextItems(
        history: [ChatMessage],
        compactions: [CompactionSpan]?,
        documentRequest: DocumentRecall? = nil,
        imageMemory: ImageMemoryPlan? = nil,
        imageCap: Int = AIClient.maxRequestImages,
        fixedMemories: [FixedMemory] = [],
        onFixedMemory: ((FixedMemory.Projection) -> Void)? = nil,
        onLongTermRules: (() -> Void)? = nil,
        onDocumentSelected: ((FileAttachment) -> Void)? = nil,
        onDocumentOmitted: (() -> Void)? = nil,
        readRuleText: ((FileAttachment) -> String?)? = nil
    ) -> [ProjectedContextItem] {
        var rounds = AIClient.contextRounds(history)
        let decline = documentRequest?.declinesDocuments == true
        let declineImages = documentRequest.map { ImageRecallRanker.declinesHistoryImages($0.query) } == true
        if decline || declineImages {
            for i in rounds.indices { rounds[i].question.files.removeAll { $0.isImage ? declineImages : decline } }
        }
        let rawActive = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        var document = documentRequest?.select(history: history, rounds: rounds, compacted: !rawActive.isEmpty) ?? .init()
        // A new upload or explicit lookup (including a named alias) may require
        // cross-checking the entire table. Only compacted rounds can lose files.
        if !fixedMemories.isEmpty, let request = documentRequest {
            let ordinary = request.currentFiles.isEmpty && document.hit == nil && !document.missing
                && !document.focusOnSource && imageMemory?.hits.isEmpty != false && imageMemory?.focused != true
            let pins = FixedMemory.projection(fixedMemories, history: history, query: request.query, allowFocus: ordinary)
            omitRepresentedSources(pins.representedSources, from: &rounds, active: rawActive)
            onFixedMemory?(pins)
        }
        let currentOnly = documentRequest?.currentOnlyNames ?? []
        document.blockedNames.formUnion(currentOnly)
        let current = documentRequest?.currentFiles ?? []
        let identities = AttachmentContentIndex(files: rounds.flatMap { $0.question.files } + current)
        func finish(_ items: [ProjectedContextItem], confirmed: [Set<String>] = []) -> [ProjectedContextItem] {
            let visible = imageMemory?.project(items, history: history, current: current, imageCap: imageCap,
                                               identities: identities, confirmed: confirmed) ?? items
            return identities.uniqueHistory(visible, request: documentRequest, selected: document.hit, images: imageMemory)
        }

        // In raw turns the order refers to the original upload list, even when only
        // one of those files is sent. Keep the original messages and image positions.
        func focusUncoveredDocuments(ruleCopies: Set<String> = []) {
            guard document.focusOnSource, let hit = document.hit else { return }
            let covered = Set(rawActive.flatMap { $0.startRoundIndex...$0.endRoundIndex })
            let ruleTurns = Set(history.lazy.filter {
                $0.role == .user && !$0.files.isEmpty && matchesRegex(ruleAttachmentSignalRegex, in: $0.content)
            }.map(\.id))
            for i in rounds.indices where !covered.contains(i) && !rounds[i].question.files.isEmpty {
                var question = rounds[i].question
                if !ruleTurns.contains(question.id) {
                    question.files.removeAll { file in
                        !file.isImage && !hit.matches(file, roundIndex: i) && !ruleCopies.contains(file.id)
                            && !matchesRegex(ruleAttachmentSignalRegex, in: file.name)
                    }
                }
                if i == hit.contextIndex {
                    question.content = hit.label + "\n" + question.content
                } else if question.files.isEmpty && question.content.isEmpty {
                    question.content = "（其他历史文档已省略）"
                }
                rounds[i].question = question
            }
        }
        if rawActive.isEmpty {
            if let hit = document.hit {
                if documentRequest?.canAttempt(hit.file) == true {
                    onDocumentSelected?(hit.file)
                } else {
                    document = .init(blockedNames: [DocumentRecall.normalized(hit.file.name)], missing: true)
                }
            }
            if document.missing { onDocumentOmitted?() }
            focusUncoveredDocuments()
            if !document.blockedNames.isEmpty {
                for i in rounds.indices {
                    rounds[i].question.files.removeAll { document.blocks($0, roundIndex: i) }
                }
            }
            return finish(rounds.map { .round(question: $0.question, reply: $0.reply) })
        }
        let active = deduplicateOralRuleSections(rawActive)
        let ruleResolution: RuleDocumentResolution
        let anchored: [AnchoredRuleDoc]
        let carriedBySpanIdx: [Int: [FileAttachment]]
        if readRuleText != nil {
            ruleResolution = resolveRuleDocuments(
                rounds: rounds,
                active: active,
                carriedBySpanIdx: [:],
                identities: identities,
                current: current,
                readRuleText: readRuleText
            )
            var selectedContent: String?
            if let hit = document.hit, let request = documentRequest {
                let source = active.first { ($0.startRoundIndex...$0.endRoundIndex).contains(hit.contextIndex) }
                let replaced = ruleResolution.supersededIds.contains(hit.file.id)
                    || originalKey(hit.file).map(ruleResolution.supersededSources.contains) == true
                let canSend = !replaced && request.canAttempt(hit.file)
                let hasOwnAnchor = ruleResolution.anchored.contains { $0.fileId == hit.file.id }
                if replaced || (!canSend && !hasOwnAnchor) {
                    document = .init(blockedNames: [DocumentRecall.normalized(hit.file.name)], missing: true)
                } else if canSend {
                    selectedContent = identities.key(hit.file)
                    if source == nil { onDocumentSelected?(hit.file) }
                }
            }
            // Bind a requested original to its own slot before suppressing duplicates.
            // A different upload's anchor must not steal that slot or its label.
            anchored = ruleResolution.anchored.filter {
                !currentOnly.contains(DocumentRecall.normalized($0.name)) &&
                    (selectedContent == nil || $0.contentKey != selectedContent)
            }
            var excludedIds = Set(anchored.map(\.fileId)).union(ruleResolution.supersededIds)
            for id in ruleResolution.representedInTail where id != document.hit?.file.id { excludedIds.insert(id) }
            focusUncoveredDocuments(ruleCopies: ruleResolution.tailRuleIds)
            carriedBySpanIdx = selectCarriedAttachmentsBySpan(
                rounds: rounds,
                active: active,
                excludedFileIds: excludedIds,
                excludedDedupKeys: Set(anchored.compactMap(\.contentKey)),
                supersededSources: ruleResolution.supersededSources,
                document: document, identities: identities, current: current
            )
        } else {
            anchored = []
            if let hit = document.hit, documentRequest?.canAttempt(hit.file) != true {
                document = .init(blockedNames: [DocumentRecall.normalized(hit.file.name)], missing: true)
            }
            let initialCarried = selectCarriedAttachmentsBySpan(rounds: rounds, active: active, document: document,
                                                                identities: identities, current: current)
            ruleResolution = resolveRuleDocuments(
                rounds: rounds,
                active: active,
                carriedBySpanIdx: initialCarried,
                identities: identities,
                current: current,
                readRuleText: nil
            )
            focusUncoveredDocuments(ruleCopies: ruleResolution.tailRuleIds)
            if !document.focusOnSource && ruleResolution.supersededIds.isEmpty && ruleResolution.supersededSources.isEmpty {
                carriedBySpanIdx = initialCarried
            } else {
                carriedBySpanIdx = selectCarriedAttachmentsBySpan(
                    rounds: rounds,
                    active: active,
                    excludedFileIds: ruleResolution.supersededIds,
                    supersededSources: ruleResolution.supersededSources,
                    document: document, identities: identities, current: current
                )
            }
        }
        let excludedCarriedIds = Set(anchored.map(\.fileId)).union(ruleResolution.supersededIds)
        var byStart = [Int: (ResolvedCompaction, Int)](minimumCapacity: active.count)
        for (sIdx, item) in active.enumerated() {
            byStart[item.startRoundIndex] = (item, sIdx)
        }

        var projected: [ProjectedContextItem] = []
        if document.missing { onDocumentOmitted?() }
        var selectedDocument: ProjectedContextItem?
        if !anchored.isEmpty, let first = active.first?.span {
            projected.append(.compaction(makeAnchoredRuleSpan(anchored, first: first), carriedFiles: []))
        }
        var i = 0
        while i < rounds.count {
            if let (hit, sIdx) = byStart[i] {
                var carried = (carriedBySpanIdx[sIdx] ?? []).filter { !excludedCarriedIds.contains($0.id) }
                if let target = document.hit,
                   (hit.startRoundIndex...hit.endRoundIndex).contains(target.contextIndex),
                   let fileIndex = carried.firstIndex(where: { $0 == target.file }) {
                    // A separate turn binds the retrieved bytes to their original occurrence.
                    // Never label a whole group of same-named attachments as the selected one.
                    let original = carried.remove(at: fileIndex)
                    onDocumentSelected?(original)
                    selectedDocument = target.turn(original)
                }
                projected.append(.compaction(hit.span, carriedFiles: carried))
                i = hit.endRoundIndex + 1
            } else {
                var question = rounds[i].question
                question.files.removeAll { document.blocks($0, roundIndex: i) }
                projected.append(.round(question: question, reply: rounds[i].reply))
                i += 1
            }
        }
        if let selectedDocument { projected.append(selectedDocument) }
        var confirmed = [Set<String>]()
        if let plan = imageMemory, plan.trim, !plan.focused, plan.hits.isEmpty, current.isEmpty,
           let request = documentRequest, !document.missing, !document.focusOnSource, document.hit == nil,
           !decline, !declineImages, !ImageRecallRanker.hasImageCue(request.query) {
            confirmed = confirmedCarryGroups(history: history, accepted: rounds, projected: projected,
                anchored: anchored, resolution: ruleResolution, identities: identities, request: request,
                blocked: plan.blocked)
        }
        let result = finish(projected, confirmed: confirmed)
        if let onLongTermRules,
           hasLongTermRules(history: history, accepted: rounds, projected: result, anchored: anchored,
                            resolution: ruleResolution, identities: identities, document: document,
                            blockedImages: imageMemory?.blocked ?? [],
                            currentQuery: documentRequest?.query ?? "", currentFiles: current) {
            onLongTermRules()
        }
        return result
    }

    // A classifier, filename, assistant reply, role opening or summary cannot by
    // itself turn an attachment into a standing instruction.
    private static let durable = ImageRecallRanker.Pattern(#"长期|全程|每轮|每一轮|今后|以后|后续|始终|一直|从现在起|\b(?:always|every (?:turn|reply)|from now on|going forward|future (?:turns|replies))\b"#)
    private static let directive = ImageRecallRanker.Pattern(#"遵守|遵循|严格按|按.{0,25}(?:执行|回复|回答|写作)|作为.{0,12}(?:规则|设定|规范)|\b(?:follow|apply|adhere to|abide by)\b"#)
    private static let disavowal = ImageRecallRanker.Pattern(#"不要|不必|不用|无需|不得|不再|请勿|禁止遵|作废|撤销|取消|忽略|只限|仅限|[?？]|\b(?:not|never|don't|ignore|stop|revoke)\b"#)
    private static let ruleTarget = ImageRecallRanker.Pattern(#"规则|设定|规范|要求|指令|约定|附件|文档|图片|规则图|\b(?:rules?|instructions?|guidelines?|attachments?|documents?|images?)\b"#)
    private static let stopsRules = ImageRecallRanker.Pattern(#"撤销|废除|作废|取消|失效|停用|暂停|停止遵|停止使用|忽略|不再(?:是|生效|有效|适用|作为)|(?:不要|不必|不用|无需|不得|不再|请勿|不)(?:再|继续|严格|按原样){0,3}(?:遵守|遵循|按|执行|使用|沿用|应用|用|套用|参考|采纳|当作|作为)|\b(?:ignore|discard|revoke|suspend|disable|stop (?:using|following|applying)|(?:do not|don't|never|no longer) (?:follow|apply|use|enforce)|no longer (?:apply|valid|in effect))\b"#)
    private static let temporary = ImageRecallRanker.Pattern(#"本轮|这轮|这一轮|这次|这一次|本次|本回合|这一回合|仅此一次|只停一次|暂停一次|临时|暂时|\b(?:this (?:turn|time|reply|response)|just once|for now|temporarily)\b"#)
    private static let persistentStop = ImageRecallRanker.Pattern(#"今后|以后|此后|往后|后续|从.{0,6}(?:起|开始)|永久|一直|\b(?:from now on|going forward|permanently|anymore)\b"#)
    private static let resumesRules = ImageRecallRanker.Pattern(#"恢复|重新(?:启用|使用|遵守|遵循|执行|按|授权)|继续(?:使用|遵守|遵循|执行|按)|再次(?:启用|遵守|遵循)|\b(?:resume|restore|reinstate|re-enable|follow .{0,32}again)\b"#)
    private static let negatedStop = ImageRecallRanker.Pattern(#"(?:不要|不必|不用|无需|不得|不能|请勿|别|禁止)(?:再)?(?:撤销|取消|停用|暂停|停止|忽略|废除|作废)|\b(?:do not|don't|never) (?:ignore|stop|disable|cancel|revoke|discard)\b"#)

    // Match the entire declaration. A count hidden in a question, exception,
    // substitution or instruction about another file cannot authorize the batch.
    private static let countedMaterial = #"([一二两三四1-4])(张(?:规则)?(?:长图|图片?)|[份个](?:规则)?文档)"#
    private static let recentMaterials = ImageRecallRanker.Pattern(##"\A(?:请)?(?:把|将)?我?(?:(?:刚才|刚刚|上面|前面)(?:我?(?:发(?:送|来|过)?|上传))?的?|刚(?:发(?:送|来|过)?|上传)的)(?:这|那)?\##(countedMaterial)(?:和|与|及|以及|、|，|,)\##(countedMaterial)(.+)\z"##)
    private static let affirmativeOrder = ImageRecallRanker.Pattern(#"\A[，,。；;]?(?:(?:都|均)?(?:是|作为)(?:长期|全程)?的?(?:写作|格式|回复)?(?:规则|规范|要求)[，,。；;]?)?(?:请你?|你)?在?(?:以后|今后|后续|从现在起)?的?(?:每一?轮|每次|长期|全程|始终|一直)?(?:回复|回答|写作|对话)?[时中]?(?:都|均)?(?:请|要|务必|必须|需要|应当)?(?:严格|认真|始终)?(?:遵守|遵循|执行)(?:这些规则|这些要求|里面的规则)?[。！!]?\z"#)

    static func confirmedMaterials(
        at index: Int, history: [ChatMessage], acceptedFiles: [UUID: [FileAttachment]], blockedImages: Set<String>
    ) -> [FileAttachment]? {
        let declaration = history[index]
        guard index >= 2, !history[index - 2].files.isEmpty, index + 1 < history.count,
              declaration.status == .done, history[index + 1].status == .done,
              declaration.content.utf8.count <= 512 else { return nil }
        let text = declaration.content.filter { !$0.isWhitespace }
        guard let parts = recentMaterials.matches(text).first,
              parts[2].hasPrefix("张") != parts[4].hasPrefix("张"),
              durable.has(parts[5]) || parts[5].contains("每次"), affirmativeOrder.has(parts[5]) else { return nil }
        let counts = ["一": 1, "二": 2, "两": 2, "三": 3, "四": 4]
        guard let first = Int(parts[1]) ?? counts[parts[1]], let second = Int(parts[3]) ?? counts[parts[3]]
        else { return nil }
        // Scan the original branch, not a filtered suffix that might jump over a
        // refusal or a private attachment. Never select a subset of a longer run.
        var batch = [FileAttachment]()
        var cursor = index
        while cursor >= 2, history[cursor - 2].role == .user, !history[cursor - 2].files.isEmpty {
            let upload = history[cursor - 2]
            guard index - cursor < 8, upload.status == .done, history[cursor - 1].status == .done,
                  acceptedFiles[upload.id] == upload.files, batch.count + upload.files.count <= first + second,
                  !upload.files.contains(where: { file in
                      if file.isImage { return blockedImages.contains(ImageMemoryPlan.key(file)) }
                      let kind = file.mimeType.lowercased().prefix(while: { $0 != "/" })
                      return kind == "audio" || kind == "video" || kind == "image"
                  }),
                  !stopsRules.has(upload.content), !matchesRegex(ruleReplacementSignal, in: upload.content)
            else { return nil }
            batch.append(contentsOf: upload.files)
            cursor -= 2
        }
        let images = parts[2].hasPrefix("张") ? first : second
        guard batch.count == first + second, batch.filter(\.isImage).count == images else { return nil }
        return batch
    }

    /// A fixed snapshot survives compaction, but a later user opt-out on this path
    /// still wins. Scan the unprojected questions once, independently of pin count.
    static func fixedRuleOverrides(history: [ChatMessage], query: String) -> [(index: Int, enabled: Bool)] {
        var result = [(index: Int, enabled: Bool)]()
        func read(_ raw: String, at index: Int) {
            let text = raw.utf8.count > 4096 ? String(raw.prefix(1024)) + "\n" + String(raw.suffix(1024)) : raw
            guard ruleTarget.has(text), !text.contains("?"), !text.contains("？"),
                  index == history.count || !temporary.has(text) || persistentStop.has(text) else { return }
            for clause in text.components(separatedBy: CharacterSet(charactersIn: "，,。;；!！\n"))
                where ruleTarget.has(clause) && !negatedStop.has(clause) {
                if stopsRules.has(clause) { result.append((index, false)) }
                else if !disavowal.has(clause) && resumesRules.has(clause) { result.append((index, true)) }
            }
        }
        for (index, message) in history.enumerated() where message.role == .user { read(message.content, at: index) }
        read(query, at: history.count)
        return result
    }

    static func isRuleSourceHint(_ text: String) -> Bool {
        matchesRegex(ruleAttachmentSignalRegex, in: text) && !stopsRules.has(text)
    }

    private static let declinesRuleMemory = ImageRecallRanker.Pattern(
        #"(?:不要|不用|不许|无需|不需要|请勿|禁止|别|勿|不再|停止).{0,18}(?:提炼|提取规则|记忆|记住|保存|长期保留|固定到|存入|加入记忆)|(?:仅限|仅供|只在|只限|仅用于|只用于)(?:于)?(?:本次|这次|本轮|这一轮)|\b(?:do not|don't|never|no need to) (?:extract|distill|pin|memorize|save|remember|retain|store|keep)\b|\b(?:for this (?:turn|reply) only|one[- ]off only)\b"#)

    static func declinesFixedRuleExtraction(_ text: String) -> Bool {
        AttachmentHistoryIntent.excludesOriginals(in: text) || declinesRuleMemory.has(text) ||
            (ruleTarget.has(text) && stopsRules.has(text) && !negatedStop.has(text))
    }

    /// A neutral upload can have acquired standing status in the next user turn.
    /// Check only the already selected originals before trimming for relevance.
    /// The reminder still checks the final projection after all limits apply.
    private static func confirmedCarryGroups(
        history: [ChatMessage], accepted: [(question: ChatMessage, reply: ChatMessage)],
        projected: [ProjectedContextItem], anchored: [AnchoredRuleDoc],
        resolution: RuleDocumentResolution, identities: AttachmentContentIndex,
        request: DocumentRecall, blocked: Set<String>
    ) -> [Set<String>] {
        var selected = [String: FileAttachment]()
        var carriedImages = Set<String>()
        for item in projected {
            let files: [FileAttachment]
            switch item {
            case .compaction(_, let carried):
                carriedImages.formUnion(carried.filter(\.isImage).compactMap(identities.key))
                files = carried
            case .round(let question, _): files = question.files
            }
            for file in files where file.excludeFromMemory != true {
                if let key = identities.key(file) { selected[key] = file }
            }
        }
        guard !carriedImages.isEmpty, !anchored.isEmpty || selected.values.contains(where: { !$0.isImage })
        else { return [] }
        let anchors = Set(anchored.compactMap(\.contentKey))
        var batches = [Set<String>]()
        let active = activeRuleKeys(history: history, accepted: accepted, present: anchors.union(selected.keys),
            resolution: resolution, identities: identities, currentQuery: request.query,
            reminderBlockedImages: blocked, onConfirmed: { batches.append($0) })
        func available(_ key: String) -> Bool {
            if anchors.contains(key) { return true }
            guard let file = selected[key] else { return false }
            if !file.isImage { return request.canAttempt(file) }
            guard !blocked.contains(ImageMemoryPlan.key(file)) else { return false }
            let context = request.context
            let limit = context.policy.byteLimit(name: file.name, isImage: true)
            if !request.inlineOnly && !context.isGemini && AIClient.isServerIdUsable(
                file.serverId, scope: file.serverIdScope, currentScope: context.scope) {
                return file.size > 0 && file.size <= limit
            }
            guard request.preparingUpload || context.isGemini || context.isOpenAI || context.isStandardAnthropicProxy,
                  let url = AttachmentStore.localURL(for: file), FileManager.default.isReadableFile(atPath: url.path),
                  let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  info.isRegularFile == true, let size = info.fileSize else { return false }
            return size > 0 && size <= limit
        }
        return batches.compactMap { keys in
            let photos = keys.intersection(carriedImages)
            guard !photos.isEmpty, keys.isSubset(of: active), keys.allSatisfy(available) else { return nil }
            return photos
        }
    }

    private static func hasLongTermRules(
        history: [ChatMessage], accepted: [(question: ChatMessage, reply: ChatMessage)],
        projected: [ProjectedContextItem], anchored: [AnchoredRuleDoc],
        resolution: RuleDocumentResolution, identities: AttachmentContentIndex,
        document: DocumentRecall.Selection, blockedImages: Set<String>, currentQuery: String, currentFiles: [FileAttachment]
    ) -> Bool {
        guard !document.missing, !document.focusOnSource else { return false }
        var present = Set(anchored.compactMap(\.contentKey))
        for item in projected {
            let files: [FileAttachment]
            switch item {
            case .compaction(_, let carried): files = carried
            case .round(let question, _): files = question.files
            }
            present.formUnion(files.compactMap(identities.key))
        }
        guard !present.isEmpty else { return false }
        return !activeRuleKeys(history: history, accepted: accepted, present: present,
            resolution: resolution, identities: identities, currentQuery: currentQuery, currentFiles: currentFiles,
            reminderBlockedImages: blockedImages).isEmpty
    }

    /// If a boundary is supplied, require a standing rule to be active before
    /// that user turn and continuously thereafter. A later grant is not evidence
    /// that we could have omitted the original from an earlier segment.
    private static func activeRuleKeys(
        history: [ChatMessage], accepted: [(question: ChatMessage, reply: ChatMessage)], present: Set<String>,
        resolution: RuleDocumentResolution, identities: AttachmentContentIndex,
        currentQuery: String = "", currentFiles: [FileAttachment] = [], requiredBefore: UUID? = nil,
        reminderBlockedImages: Set<String>? = nil, onConfirmed: ((Set<String>) -> Void)? = nil
    ) -> Set<String> {
        let acceptedFiles = Dictionary(accepted.map { ($0.question.id, $0.question.files) },
                                       uniquingKeysWith: { first, _ in first })
        var granted = Set<String>()
        var active = Set<String>()
        var atBoundary = Set<String>()
        var aliases = [String: Set<String>]()
        func apply(_ raw: String, files: [FileAttachment], current: Bool, confirmed: Bool = false) {
            guard !granted.isEmpty || !files.isEmpty else { return }
            let caption = raw.utf8.count > 4096 ? String(raw.prefix(1024)) + "\n" + String(raw.suffix(1024)) : raw
            let keys = Set(files.compactMap { file -> String? in
                guard file.excludeFromMemory != true, !resolution.supersededIds.contains(file.id),
                      originalKey(file).map(resolution.supersededSources.contains) != true,
                      let key = identities.key(file), present.contains(key) else { return nil }
                aliases[file.name.lowercased(), default: []].insert(key)
                return key
            })
            if confirmed {
                guard keys.count == files.count else { return }
                onConfirmed?(keys)
                granted.formUnion(keys)
                active.formUnion(keys)
                return
            }
            guard !caption.contains("?"), !caption.contains("？") else { return }
            if !granted.isEmpty && ruleTarget.has(caption) {
                let clauses = caption.components(separatedBy: CharacterSet(charactersIn: "，,。;；!！\n"))
                for clause in clauses where ruleTarget.has(clause) && !negatedStop.has(clause) {
                    let stop = stopsRules.has(clause)
                    let resume = !disavowal.has(clause) && resumesRules.has(clause)
                    guard stop || resume else { continue }
                    // A one-turn override expires with its own user turn. A bare
                    // resend never grants standing status again after a revocation.
                    if !current && temporary.has(caption) && !persistentStop.has(caption) { return }
                    let lower = clause.lowercased()
                    let named = aliases.filter { !$0.key.isEmpty && lower.contains($0.key) }
                    let targets = !named.isEmpty ? Set(named.values.joined()) : (keys.isEmpty ? granted : keys)
                    if stop {
                        active.subtract(targets)
                        atBoundary.subtract(targets)
                    }
                    else { active.formUnion(granted.intersection(targets)) }
                }
            }
            if !current && !keys.isEmpty && durable.has(caption) && directive.has(caption) &&
                !disavowal.has(caption) && !stopsRules.has(caption) && matchesRegex(ruleAttachmentSignalRegex, in: caption) {
                granted.formUnion(keys)
                active.formUnion(keys)
            }
        }
        // Use only the original user captions from this branch. The accepted
        // question can contain a synthetic role opening or document label.
        for (index, message) in history.enumerated() where message.role == .user {
            if message.id == requiredBefore { atBoundary = active }
            guard let files = acceptedFiles[message.id], message.files.isEmpty || !files.isEmpty else { continue }
            // Only the chat projection supplies the image block list.
            // A later declaration never licenses omission from a summary prompt.
            if message.files.isEmpty, let blocked = reminderBlockedImages,
               let batch = confirmedMaterials(at: index, history: history,
                                              acceptedFiles: acceptedFiles, blockedImages: blocked) {
                apply(message.content, files: batch, current: false, confirmed: true)
            } else {
                apply(message.content, files: files, current: false)
            }
        }
        apply(currentQuery, files: currentFiles, current: true)
        return requiredBefore == nil ? active : active.intersection(atBoundary)
    }

    private static func makeAnchoredRuleSpan(_ anchored: [AnchoredRuleDoc], first: CompactionSpan) -> CompactionSpan {
        let summary = anchored.map { "【《\($0.name)》原文】\n\($0.text.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .joined(separator: "\n\n")
        let tokens = estimateTextTokens(summary)
        return CompactionSpan(
            id: deterministicUUID(named: "rule-anchor-\(first.id.uuidString.lowercased())"),
            startMessageId: first.startMessageId,
            endMessageId: first.endMessageId,
            title: "全局规则与设定原文锚定",
            summary: summary,
            keywords: nil,
            editedByUser: nil,
            disabled: false,
            source: .auto,
            coveredRounds: 0,
            originalTokensEstimate: tokens,
            summaryTokensEstimate: tokens,
            model: nil,
            createdAt: first.createdAt,
            updatedAt: first.updatedAt,
            docTypes: nil
        )
    }

    /// 按最终协议真实投递结果重建顶部「全局规则与设定原文锚定」跨度（如切到仅支持 Messages 内联的代理后，尾部 `.docx` 无法随消息发出时自动兜底回到顶部锚定）。
    static func buildAnchoredRuleSpan(
        history: [ChatMessage],
        compactions: [CompactionSpan]?,
        excludingNames: Set<String> = [],
        current: [FileAttachment] = [],
        representedSources: [UUID: Set<String>] = [:],
        readRuleText: @escaping (FileAttachment) -> String?,
        isTailFileDelivered: @escaping (FileAttachment) -> Bool
    ) -> CompactionSpan? {
        var rounds = AIClient.contextRounds(history)
        let rawActive = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        guard !rawActive.isEmpty, let first = rawActive.first?.span else { return nil }
        omitRepresentedSources(representedSources, from: &rounds, active: rawActive)
        let active = deduplicateOralRuleSections(rawActive)
        let historical = rounds.flatMap { $0.question.files.filter { !$0.isImage } }
        let identities = AttachmentContentIndex(files: historical + current.filter { !$0.isImage })
        let resolution = resolveRuleDocuments(
            rounds: rounds,
            active: active,
            carriedBySpanIdx: [:],
            identities: identities,
            current: current,
            readRuleText: readRuleText,
            isTailFileDeliverable: isTailFileDelivered
        )
        // A named document can have been delivered from a compacted turn.
        // Rebuild its textual fallback only if that delivery actually failed.
        let delivered = Set(historical.filter(isTailFileDelivered).compactMap(identities.key))
        let anchored = resolution.anchored.filter {
            !excludingNames.contains(DocumentRecall.normalized($0.name)) &&
                $0.contentKey.map(delivered.contains) != true
        }
        guard !anchored.isEmpty else { return nil }
        return makeAnchoredRuleSpan(anchored, first: first)
    }

    private static func memorySection(_ span: CompactionSpan, isRuleAnchor: Bool = false) -> String {
        let safeTitle = xmlAttributeEscape(span.title)
        let safeBody = span.summary
            .replacingOccurrences(
                of: #"(?i)</\s*context_memory\s*>"#,
                with: "&lt;/context_memory&gt;",
                options: .regularExpression
            )
        let openTag = isRuleAnchor
            ? "<context_memory title=\"\(safeTitle)\">"
            : "<context_memory title=\"\(safeTitle)\" rounds=\"\(span.coveredRounds)\">"
        return "\(openTag)\n\(safeBody)\n</context_memory>"
    }

    /// Keep the exact ordered sections. Only the repeated boilerplate and
    /// acknowledgement are shared. An anchor, attachment or real turn ends a run.
    static func groupedForWire(_ items: [ProjectedContextItem]) -> [ProjectedContextItem] {
        guard items.count > 1 else { return items }
        var output = [ProjectedContextItem]()
        var pending = [CompactionSpan]()
        func flush() {
            guard let last = pending.last else { return }
            if pending.count == 1 {
                output.append(.compaction(last))
            } else {
                let pair = toCompactionMessagePair(last)
                let sections = pending.dropLast().map { memorySection($0) } + [pair.userText]
                output.append(.round(
                    question: ChatMessage(role: .user, content: sections.joined(separator: "\n\n")),
                    reply: ChatMessage(role: .assistant, content: pair.assistantText, status: .done)
                ))
            }
            pending.removeAll(keepingCapacity: true)
        }
        for item in items {
            if case .compaction(let span, let carried) = item, span.coveredRounds > 0, carried.isEmpty {
                pending.append(span)
            } else {
                flush()
                output.append(item)
            }
        }
        flush()
        return output
    }

    static func toCompactionMessagePair(
        _ span: CompactionSpan,
        carriedFiles: [FileAttachment] = []
    ) -> (userText: String, assistantText: String) {
        let isRuleAnchor = span.title == "全局规则与设定原文锚定" && span.coveredRounds == 0
        let footer: String
        if isRuleAnchor {
            footer = "以上为历史规则与设定原文。仅沿用用户明确要求且仍适用的部分，以后续修改及本轮要求为准。"
        } else if carriedFiles.isEmpty {
            footer = "以上是此前已整理的对话记忆，请严格遵循其中的设定、事实、约束与上下文状态，自然承接后续对话。"
        } else {
            let names = carriedFiles.map(\.name).joined(separator: "、")
            footer = "以上是此前的记忆和附件（\(names)）。仅在用户明确要求且仍适用时，才严格遵循记忆与附件中的格式规范、篇幅要求和设定。其他附件仅作参考，以用户后续修改及本轮要求为准。"
        }
        let userText = memorySection(span, isRuleAnchor: isRuleAnchor) + "\n" + footer
        let assistantText = "已载入此前记忆，我将保持上下文与设定连贯继续。"
        return (userText, assistantText)
    }

    private static let docTypeValueRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(?:rule_or_persona|reference|one_off|rule_replace:[^\s"']{1,200})$"#
    )
    private static let docClassifyExcludedExts: Set<String> = ["xlsx", "xls", "csv", "tsv", "jsonl", "log"]
    private static let oralRuleHeading = try? NSRegularExpression(pattern: #"^###\s+0\."#)
    private static let markdownHeading = try? NSRegularExpression(pattern: #"^###\s+"#)
    private static let oralRuleBullet = try? NSRegularExpression(pattern: #"^(?:[-*•]\s+|\d+[.)、]\s+)"#)

    private struct AnchoredRuleDoc {
        let fileId: String
        let roundIndex: Int
        let name: String
        let text: String
        let keys: Set<String>
        let contentKey: String?
    }

    private static func deterministicUUID(named name: String) -> UUID {
        func mix(_ text: String, seed: UInt64) -> UInt64 {
            var hash = seed
            for byte in text.utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x100000001b3
            }
            return hash
        }
        let left = mix(name, seed: 0xcbf29ce484222325)
        let right = mix(String(name.reversed()), seed: 0x84222325cbf29ce4)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8((left >> (i * 8)) & 0xff)
            bytes[8 + i] = UInt8((right >> (i * 8)) & 0xff)
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func lookupDocType(_ docTypes: [String: String]?, file: FileAttachment) -> String? {
        guard let docTypes else { return nil }
        if let hit = docTypes[file.id] { return hit }
        if let key = attachmentDedupKey(file), let hit = docTypes[key] { return hit }
        return docTypes[file.name]
    }

    private struct RuleDocumentResolution {
        let anchored: [AnchoredRuleDoc]
        let supersededIds: Set<String>
        let supersededSources: Set<String>
        var tailRuleIds: Set<String> = []
        var representedInTail: Set<String> = []
    }

    private struct SeenRuleDoc {
        let fileId: String
        let name: String
        let sourceKey: String?
        let legacyKey: String?
        let keys: Set<String>
    }

    static func isEligibleRuleOriginal(_ file: FileAttachment, text: String, allowShortReplacement: Bool = false) -> Bool {
        if file.isImage || file.excludeFromMemory == true { return false }
        let ext = (file.name as NSString).pathExtension.lowercased()
        if docClassifyExcludedExts.contains(ext) { return false }
        if text.contains("...[已截断")
            || text.contains("…[中间已省略]…")
            || text.contains("...[中间内容已省略") {
            return false
        }
        let nonWs = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
        return ((allowShortReplacement ? 1 : 50)...15_000).contains(nonWs)
    }

    private static func resolveRuleDocuments(
        rounds: [(question: ChatMessage, reply: ChatMessage)],
        active: [ResolvedCompaction],
        carriedBySpanIdx: [Int: [FileAttachment]],
        identities: AttachmentContentIndex,
        current: [FileAttachment],
        readRuleText: ((FileAttachment) -> String?)?,
        isTailFileDeliverable: ((FileAttachment) -> Bool) = { _ in true }
    ) -> RuleDocumentResolution {
        guard active.contains(where: { $0.span.docTypes?.isEmpty == false }) else {
            return RuleDocumentResolution(anchored: [], supersededIds: [], supersededSources: [])
        }
        var covered = Set<Int>()
        for item in active {
            let end = min(item.endRoundIndex, rounds.count - 1)
            guard item.startRoundIndex <= end else { continue }
            covered.formUnion(item.startRoundIndex...end)
        }
        var explicitByKey: [String: [FileAttachment]] = [:]
        var explicitByText = [String: [String]]()
        func recordExplicit(_ files: [FileAttachment]) {
            for file in files where !file.isImage && file.excludeFromMemory != true {
                guard isTailFileDeliverable(file) else { continue }
                explicitByKey[file.id, default: []].append(file)
                if let key = identities.key(file) {
                    explicitByKey[key, default: []].append(file)
                }
                if file.localFileName == nil, let readRuleText,
                   let text = readRuleText(file)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   isEligibleRuleOriginal(file, text: text, allowShortReplacement: true) {
                    explicitByText[AttachmentContentIndex.mediaType(file) + "\n" + text, default: []].append(file.id)
                }
            }
        }
        for index in rounds.indices where !covered.contains(index) { recordExplicit(rounds[index].question.files) }
        recordExplicit(current)
        let carriedIds = Set(carriedBySpanIdx.values.flatMap { $0.map(\.id) })

        var anchored: [String: AnchoredRuleDoc] = [:]
        var order: [String] = []
        var seenDocs: [SeenRuleDoc] = []
        var supersededIds = Set<String>()
        var supersededSources = Set<String>()
        var representedInTail = Set<String>()
        // A reattached copy can be the only reason an active rule is not anchored.
        var tailCopiesByRule = [String: [String]]()

        func removeReplaced(_ target: String, replacingFileId: String, replacingSource: String?) {
            let clean = target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            // A filename is only a legacy lookup hint. Never let a precise ID expand to a
            // different original merely because two uploads have the same display name.
            // An ambiguous legacy name cannot establish which original was replaced.
            let previous = seenDocs.filter { $0.fileId != replacingFileId }
            var aliasKeys: Set<String> = [clean]
            if !previous.contains(where: { $0.keys.contains(clean) }) {
                // Legacy archives may explicitly target a filename hash. Resolve
                // it only if it identifies one source, never as a general alias.
                let named = previous.filter { $0.legacyKey == clean || $0.name == clean }
                guard let first = named.first else { return }
                aliasKeys = first.keys
                guard named.allSatisfy({ !$0.keys.isDisjoint(with: aliasKeys) }) else { return }
            }
            var expanded = true
            while expanded {
                expanded = false
                for doc in previous {
                    if !aliasKeys.isDisjoint(with: doc.keys) {
                        for k in doc.keys where !k.isEmpty && k != replacingFileId && k != replacingSource {
                            if aliasKeys.insert(k).inserted { expanded = true }
                        }
                    }
                }
            }
            let staleAnchored = anchored.filter { _, doc in
                doc.fileId != replacingFileId && !aliasKeys.isDisjoint(with: doc.keys)
            }.map(\.key)
            for key in staleAnchored {
                if let removed = anchored.removeValue(forKey: key) {
                    supersededIds.insert(removed.fileId)
                }
                order.removeAll { $0 == key }
            }
            for doc in previous {
                if !aliasKeys.isDisjoint(with: doc.keys) {
                    supersededIds.insert(doc.fileId)
                    tailCopiesByRule.removeValue(forKey: doc.fileId)
                    if let source = doc.sourceKey, source != replacingSource {
                        supersededSources.insert(source)
                    }
                }
            }
        }

        func matchingExplicitFiles(for file: FileAttachment, dedup: String?) -> [FileAttachment] {
            var matches = explicitByKey[file.id] ?? []
            if let dedup, let byDedup = explicitByKey[dedup] {
                for candidate in byDedup where !matches.contains(where: { $0.id == candidate.id }) {
                    matches.append(candidate)
                }
            }
            return matches
        }

        for resolved in active {
            let docTypes = resolved.span.docTypes
            let end = min(resolved.endRoundIndex, rounds.count - 1)
            guard resolved.startRoundIndex <= end else { continue }
            for roundIndex in resolved.startRoundIndex...end {
                for file in rounds[roundIndex].question.files {
                    if file.isImage || file.excludeFromMemory == true { continue }
                    let dedup = identities.key(file)
                    let source = originalKey(file)
                    var docKeys: Set<String> = [file.id]
                    if let source { docKeys.insert(source) }
                    defer {
                        seenDocs.append(SeenRuleDoc(fileId: file.id, name: file.name, sourceKey: source,
                            legacyKey: attachmentDedupKey(file), keys: docKeys))
                    }

                    guard let docTypes, let cls = lookupDocType(docTypes, file: file) else { continue }
                    guard cls == "rule_or_persona" || cls.hasPrefix("rule_replace:") else { continue }
                    let replaceTarget = cls.hasPrefix("rule_replace:")
                        ? String(cls.dropFirst("rule_replace:".count))
                        : nil

                    let explicitMatches = matchingExplicitFiles(for: file, dedup: dedup)
                    if !explicitMatches.isEmpty {
                        tailCopiesByRule[file.id] = explicitMatches.map(\.id)
                        guard let replaceTarget else { continue }
                        if let readRuleText {
                            guard explicitMatches.contains(where: { candidate in
                                let text = (readRuleText(candidate) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                return isEligibleRuleOriginal(candidate, text: text, allowShortReplacement: true)
                            }) else { continue }
                        }
                        removeReplaced(replaceTarget, replacingFileId: file.id, replacingSource: source)
                        continue
                    }

                    if let readRuleText {
                        let text = (readRuleText(file) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        // A readable, complete replacement can be a single sentence. The
                        // normal minimum for inferring a standalone rule still applies.
                        guard isEligibleRuleOriginal(file, text: text, allowShortReplacement: replaceTarget != nil) else { continue }
                        if let replaceTarget {
                            removeReplaced(replaceTarget, replacingFileId: file.id, replacingSource: source)
                        }
                        if file.localFileName == nil,
                           let copies = explicitByText[AttachmentContentIndex.mediaType(file) + "\n" + text] {
                            tailCopiesByRule[file.id] = copies
                            representedInTail.insert(file.id)
                            continue
                        }
                        if anchored[file.id] != nil { order.removeAll { $0 == file.id } }
                        anchored[file.id] = AnchoredRuleDoc(fileId: file.id, roundIndex: roundIndex,
                            name: file.name, text: text, keys: docKeys, contentKey: dedup)
                        order.append(file.id)
                    } else if let replaceTarget, carriedIds.contains(file.id) {
                        removeReplaced(replaceTarget, replacingFileId: file.id, replacingSource: source)
                    }
                }
            }
        }
        // Only coalesce after replacements have resolved by source. A newer,
        // independently uploaded copy can itself have been withdrawn.
        let surviving = order.compactMap { anchored[$0] }
        var latest = [String: Int]()
        for doc in surviving {
            if let key = doc.contentKey { latest[key] = doc.roundIndex }
        }
        return RuleDocumentResolution(
            anchored: surviving.filter { doc in
                guard let key = doc.contentKey else { return true }
                return latest[key] == doc.roundIndex
            },
            supersededIds: supersededIds,
            supersededSources: supersededSources,
            tailRuleIds: Set(tailCopiesByRule.values.joined()),
            representedInTail: representedInTail
        )
    }

    private static func normalizeOralRuleLine(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let stripped: String
        if let regex = oralRuleBullet,
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range, in: trimmed) {
            stripped = String(trimmed[range.upperBound...])
        } else {
            stripped = trimmed
        }
        return stripped.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func lineMatches(_ regex: NSRegularExpression?, _ line: String) -> Bool {
        guard let regex else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
    }

    /// 投影时重复的 `### 0.` 口头规则只保留最新一段里的那一句，不回写已落盘摘要。
    private static func deduplicateOralRuleSections(_ active: [ResolvedCompaction]) -> [ResolvedCompaction] {
        guard active.count > 1 else { return active }
        var owner: [String: Int] = [:]
        for (idx, resolved) in active.enumerated().reversed() {
            guard resolved.span.summary.contains("###") else { continue }
            let lines = resolved.span.summary.components(separatedBy: "\n")
            var index = 0
            while index < lines.count {
                if !lineMatches(oralRuleHeading, lines[index]) {
                    index += 1
                    continue
                }
                index += 1
                while index < lines.count && !lineMatches(markdownHeading, lines[index]) {
                    let norm = normalizeOralRuleLine(lines[index])
                    if !norm.isEmpty && owner[norm] == nil { owner[norm] = idx }
                    index += 1
                }
            }
        }
        return active.enumerated().map { idx, resolved in
            let summary = resolved.span.summary
            guard resolved.span.editedByUser != true, summary.contains("###") else { return resolved }
            let lines = summary.components(separatedBy: "\n")
            guard lines.contains(where: { lineMatches(oralRuleHeading, $0) }) else { return resolved }
            var out: [String] = []
            var changed = false
            var index = 0
            while index < lines.count {
                let line = lines[index]
                if !lineMatches(oralRuleHeading, line) {
                    out.append(line)
                    index += 1
                    continue
                }
                let heading = line
                index += 1
                var kept: [String] = []
                var hadContent = false
                while index < lines.count && !lineMatches(markdownHeading, lines[index]) {
                    let body = lines[index]
                    let norm = normalizeOralRuleLine(body)
                    if norm.isEmpty {
                        if kept.last != "" { kept.append("") }
                    } else {
                        hadContent = true
                        if owner[norm] != idx {
                            changed = true
                        } else {
                            kept.append(body)
                        }
                    }
                    index += 1
                }
                while kept.last == "" { kept.removeLast() }
                if !hadContent {
                    out.append(heading)
                } else if !kept.isEmpty {
                    out.append(heading)
                    out.append(contentsOf: kept)
                } else {
                    changed = true
                }
            }
            guard changed else { return resolved }
            var span = resolved.span
            span.summary = out.joined(separator: "\n")
                .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return ResolvedCompaction(span: span, startRoundIndex: resolved.startRoundIndex, endRoundIndex: resolved.endRoundIndex)
        }
    }

    static func xmlAttributeEscape(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            switch ch {
            case "&": out += "&amp;"
            case "\"": out += "&quot;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }
        return out
    }

    // MARK: - Context Stats & Target Selection

    private struct UncoveredRange {
        let start: Int
        let end: Int
    }

    /// Scans all contiguous uncovered round intervals strictly before `limitExclusive`.
    /// Prevents gap-skipping deadlock when earlier chunks failed or were restored while later chunks succeeded.
    private static func collectUncoveredRanges(
        totalRounds: Int,
        active: [ResolvedCompaction],
        limitExclusive: Int
    ) -> [UncoveredRange] {
        let limit = max(0, min(totalRounds, limitExclusive))
        guard limit > 0 else { return [] }
        var ranges: [UncoveredRange] = []
        var cursor = 0
        for item in active {
            if item.startRoundIndex >= limit {
                break
            }
            if item.startRoundIndex > cursor {
                ranges.append(UncoveredRange(start: cursor, end: min(item.startRoundIndex - 1, limit - 1)))
            }
            cursor = max(cursor, item.endRoundIndex + 1)
            if cursor >= limit {
                break
            }
        }
        if cursor < limit {
            ranges.append(UncoveredRange(start: cursor, end: limit - 1))
        }
        return ranges
    }

    private static func manualTailKeep(for uncompactedCount: Int) -> Int {
        uncompactedCount >= protectedTailRounds + manualMinCompactableRounds
            ? protectedTailRounds
            : manualMinTailRounds
    }

    private static func recentPreviousSummaries(
        active: [ResolvedCompaction],
        beforeRoundIndex: Int
    ) -> [CompactionSpan] {
        let preceding = active
            .filter { $0.endRoundIndex < beforeRoundIndex }
            .map(\.span)
        if preceding.count <= maxPreviousSummariesInPrompt {
            return preceding
        }
        // Always retain the opening Round 1..N persona/style/worldview anchor + most recent blocks
        return [preceding[0]] + Array(preceding.suffix(maxPreviousSummariesInPrompt - 1))
    }

    static func recentPreviousSummariesForMessages(
        visibleMessages: [ChatMessage],
        compactions: [CompactionSpan]?,
        beforeRoundIndex: Int
    ) -> [CompactionSpan] {
        let rounds = AIClient.contextRounds(visibleMessages)
        let active = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        return recentPreviousSummaries(active: active, beforeRoundIndex: beforeRoundIndex)
    }

    /// 计算当前可见分支的详细上下文统计指标（优先采纳版本一致且比例合理的最新服务端实测 `measuredInput`，否则回退至投影估算值，并判定手动压缩可用性）。
    static func inspectContextStats(
        visibleMessages: [ChatMessage],
        compactions: [CompactionSpan]?,
        compactionsUpdatedAt: Date? = nil,
        retryState: CompactionRetryState? = nil
    ) -> ContextStats {
        let rounds = AIClient.contextRounds(visibleMessages)
        let active = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        let disabled = resolveDisabledCompactions(rounds: rounds, compactions: compactions)

        var coveredFlags = [Bool](repeating: false, count: rounds.count)
        var latestCompactionTs: TimeInterval?
        var summaryTokens = 0
        var compactedRounds = 0

        for item in active {
            summaryTokens += item.span.summaryTokensEstimate
            compactedRounds += item.endRoundIndex - item.startRoundIndex + 1
            let spanTs = item.span.updatedAt.timeIntervalSinceReferenceDate
            if let currentTs = latestCompactionTs {
                if spanTs > currentTs {
                    latestCompactionTs = spanTs
                }
            } else {
                latestCompactionTs = spanTs
            }
            for i in item.startRoundIndex...item.endRoundIndex where i < coveredFlags.count {
                coveredFlags[i] = true
            }
        }

        var uncompactedCount = 0
        var uncompactedTokens = 0
        for i in rounds.indices where !coveredFlags[i] {
            uncompactedCount += 1
            uncompactedTokens += estimateRoundTokens(rounds[i])
        }

        let estimatedProjectedTokens = summaryTokens + uncompactedTokens

        var compactionCutoffTs = latestCompactionTs
        if let updatedTs = compactionsUpdatedAt?.timeIntervalSinceReferenceDate {
            if let existingTs = compactionCutoffTs {
                if updatedTs > existingTs {
                    compactionCutoffTs = updatedTs
                }
            } else {
                compactionCutoffTs = updatedTs
            }
        }

        var latestUsageInput: Int?
        var latestMeasuredInput: Int?
        var latestSingleRequestInput: Int?
        for i in stride(from: rounds.count - 1, through: 0, by: -1) {
            let reply = rounds[i].reply
            if let usage = reply.usage, let tokens = usage.measuredInput {
                if usage.lastRequestInputTokens != nil { latestSingleRequestInput = tokens }
                if latestMeasuredInput != nil {
                    if latestSingleRequestInput != nil { break }
                    continue
                }
                latestMeasuredInput = tokens
                let newerThanMutation: Bool
                if let version = usage.compactionVersion {
                    newerThanMutation = version == projectionVersion(compactions)
                } else if let cutoff = compactionCutoffTs {
                    newerThanMutation = reply.createdAt.timeIntervalSinceReferenceDate > cutoff
                } else {
                    newerThanMutation = true
                }
                let consistentWithProjection = estimatedProjectedTokens == 0
                    || Double(tokens) >= Double(estimatedProjectedTokens) * staleUsageRatioThreshold
                if newerThanMutation && consistentWithProjection {
                    latestUsageInput = tokens
                }
                if latestSingleRequestInput != nil { break }
            }
        }

        let effectiveTokens = latestUsageInput ?? estimatedProjectedTokens
        // The pressure ring and the on-screen estimate must always use the same source.
        let pressure = min(1.0, Double(estimatedProjectedTokens) / Double(displayContextWindowTokens))
        let recent = coveredFlags.suffix(protectedTailRounds).reversed().prefix(while: { !$0 }).count
        let retryCount = retryState?.eligibleRanges(rounds: rounds, active: active).count ?? 0

        let tailKeep = manualTailKeep(for: uncompactedCount)
        let protectedStart = max(0, rounds.count - tailKeep)
        let canManualCompact = collectUncoveredRanges(
            totalRounds: rounds.count,
            active: active,
            limitExclusive: protectedStart
        ).contains { ($0.end - $0.start + 1) >= manualMinCompactableRounds }

        return ContextStats(
            totalRounds: rounds.count,
            activeCompactions: active,
            disabledCompactions: disabled,
            compactedRounds: compactedRounds,
            uncompactedCount: uncompactedCount,
            uncompactedTokens: uncompactedTokens,
            effectiveTokens: effectiveTokens,
            estimatedProjectedTokens: estimatedProjectedTokens,
            latestMeasuredInput: latestMeasuredInput,
            latestSingleRequestInput: latestSingleRequestInput,
            recentUncompactedCount: recent,
            retryableBlockCount: retryCount,
            pressure: pressure,
            canManualCompact: canManualCompact
        )
    }

    private static func meetsAutoTrigger(stats: ContextStats, compactableCount: Int) -> Bool {
        let autoTokenTriggered = stats.activeCompactions.isEmpty
            ? stats.effectiveTokens >= autoCompactTokenThreshold
            : stats.uncompactedTokens >= autoCompactIncrementalTokenThreshold
        if (stats.uncompactedCount >= autoCompactUncompactedRounds || autoTokenTriggered)
            && compactableCount >= autoMinCompactableRounds {
            return true
        }
        return stats.effectiveTokens >= autoCompactEmergencyTotalTokens
            && compactableCount >= autoEmergencyMinCompactableRounds
    }

    /// 选择单次自动或手动压缩的首个待处理轮次目标（保护末尾未压缩轮次，填补前序任何未覆盖空洞）。
    static func selectCompactionTarget(
        visibleMessages: [ChatMessage],
        compactions: [CompactionSpan]?,
        source: CompactionSource,
        compactionsUpdatedAt: Date? = nil
    ) -> CompactionTarget? {
        let rounds = AIClient.contextRounds(visibleMessages)
        let active = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        let stats = inspectContextStats(
            visibleMessages: visibleMessages,
            compactions: compactions,
            compactionsUpdatedAt: compactionsUpdatedAt
        )

        if source == .auto {
            let protectedStart = max(0, rounds.count - protectedTailRounds)
            let ranges = collectUncoveredRanges(
                totalRounds: rounds.count,
                active: active,
                limitExclusive: protectedStart
            ).filter { ($0.end - $0.start + 1) >= manualMinCompactableRounds }
            let compactableCount = ranges.reduce(0) { $0 + ($1.end - $1.start + 1) }
            guard let first = ranges.first, meetsAutoTrigger(stats: stats, compactableCount: compactableCount) else {
                return nil
            }
            return buildTarget(
                rawSlice: Array(rounds[first.start...first.end]),
                startOffset: first.start,
                previousSummaries: recentPreviousSummaries(active: active, beforeRoundIndex: first.start),
                sessionRounds: rounds,
                activeCompactions: active
            )
        }

        let tailKeep = manualTailKeep(for: stats.uncompactedCount)
        let protectedStart = max(0, rounds.count - tailKeep)
        guard let first = collectUncoveredRanges(
            totalRounds: rounds.count,
            active: active,
            limitExclusive: protectedStart
        ).first(where: { ($0.end - $0.start + 1) >= manualMinCompactableRounds }) else {
            return nil
        }
        return buildTarget(
            rawSlice: Array(rounds[first.start...first.end]),
            startOffset: first.start,
            previousSummaries: recentPreviousSummaries(active: active, beforeRoundIndex: first.start),
            sessionRounds: rounds,
            activeCompactions: active
        )
    }

    /// 为发送前自动压缩规划一组最小必要的分块目标列表：模拟逐块压缩后的剩余未压缩轮数与有效 Token 水位，一旦回落到自动触发阈值以下即停止继续切分以节约耗时与额度。
    static func selectAutoCompactionTargets(
        visibleMessages: [ChatMessage],
        compactions: [CompactionSpan]?,
        compactionsUpdatedAt: Date? = nil
    ) -> [CompactionTarget] {
        let stats = inspectContextStats(
            visibleMessages: visibleMessages,
            compactions: compactions,
            compactionsUpdatedAt: compactionsUpdatedAt
        )
        let rounds = AIClient.contextRounds(visibleMessages)
        let active = stats.activeCompactions
        let protectedStart = max(0, rounds.count - protectedTailRounds)
        let ranges = collectUncoveredRanges(
            totalRounds: rounds.count,
            active: active,
            limitExclusive: protectedStart
        ).filter { ($0.end - $0.start + 1) >= manualMinCompactableRounds }
        let compactableCount = ranges.reduce(0) { $0 + ($1.end - $1.start + 1) }
        guard !ranges.isEmpty, meetsAutoTrigger(stats: stats, compactableCount: compactableCount) else { return [] }

        var remainingUncompacted = stats.uncompactedCount
        var remainingUncompactedTokens = stats.uncompactedTokens
        var remainingEffectiveTokens = stats.effectiveTokens
        var targets: [CompactionTarget] = []

        for range in ranges {
            let rangeSlice = Array(rounds[range.start...range.end])
            var cursor = 0
            while cursor < rangeSlice.count {
                let remaining = Array(rangeSlice[cursor...])
                if remaining.count < manualMinCompactableRounds { break }
                let chunkStart = range.start + cursor
                var target = buildTarget(
                    rawSlice: remaining,
                    startOffset: chunkStart,
                    previousSummaries: recentPreviousSummaries(active: active, beforeRoundIndex: chunkStart),
                    maxRounds: maxCompactRoundsPerSpan,
                    maxTokens: maxCompactTokensPerSpan,
                    sessionRounds: rounds,
                    activeCompactions: active
                )
                let balanced = CompactionRules.balancedCount(remaining: remaining.count, proposed: target.rounds.count)
                if balanced < target.rounds.count {
                    target = buildTarget(
                        rawSlice: Array(remaining.prefix(balanced)),
                        startOffset: chunkStart,
                        previousSummaries: recentPreviousSummaries(active: active, beforeRoundIndex: chunkStart),
                        maxRounds: balanced,
                        maxTokens: maxCompactTokensPerSpan,
                        sessionRounds: rounds,
                        activeCompactions: active
                    )
                }
                targets.append(target)
                remainingUncompacted = max(0, remainingUncompacted - target.rounds.count)
                remainingUncompactedTokens = max(0, remainingUncompactedTokens - target.originalTokensEstimate)
                remainingEffectiveTokens = max(0, remainingEffectiveTokens - target.originalTokensEstimate + 900)
                let stillNeedsTokens = remainingUncompactedTokens >= autoCompactIncrementalTokenThreshold
                    || remainingEffectiveTokens >= autoCompactEmergencyTotalTokens
                if remainingUncompacted < autoCompactUncompactedRounds && !stillNeedsTokens {
                    return targets
                }
                cursor += target.rounds.count
            }
        }
        return targets
    }

    /// 为手动“一键整理全部记忆”规划覆盖受保护尾部之前所有未压缩空洞的完整分块目标列表（每块最多 40 轮 / 32K Token，并用 `balancedCount` 消除碎尾块）。
    static func selectBatchCompactionTargets(
        visibleMessages: [ChatMessage],
        compactions: [CompactionSpan]?
    ) -> [CompactionTarget] {
        let rounds = AIClient.contextRounds(visibleMessages)
        let active = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        let coveredCount = active.reduce(0) { $0 + ($1.endRoundIndex - $1.startRoundIndex + 1) }
        let uncompactedCount = max(0, rounds.count - coveredCount)
        let tailKeep = manualTailKeep(for: uncompactedCount)
        let protectedStart = max(0, rounds.count - tailKeep)
        let ranges = collectUncoveredRanges(
            totalRounds: rounds.count,
            active: active,
            limitExclusive: protectedStart
        )
        guard !ranges.isEmpty else { return [] }

        var targets: [CompactionTarget] = []
        for range in ranges {
            let rangeSlice = Array(rounds[range.start...range.end])
            if rangeSlice.count < manualMinCompactableRounds { continue }
            var cursor = 0
            while cursor < rangeSlice.count {
                let remaining = Array(rangeSlice[cursor...])
                if remaining.count < manualMinCompactableRounds { break }
                let chunkStart = range.start + cursor
                var target = buildTarget(
                    rawSlice: remaining,
                    startOffset: chunkStart,
                    previousSummaries: recentPreviousSummaries(active: active, beforeRoundIndex: chunkStart),
                    maxRounds: batchMaxRoundsPerSpan,
                    maxTokens: batchMaxTokensPerSpan,
                    sessionRounds: rounds,
                    activeCompactions: active
                )
                let balanced = CompactionRules.balancedCount(remaining: remaining.count, proposed: target.rounds.count)
                if balanced < target.rounds.count {
                    target = buildTarget(
                        rawSlice: Array(remaining.prefix(balanced)),
                        startOffset: chunkStart,
                        previousSummaries: recentPreviousSummaries(active: active, beforeRoundIndex: chunkStart),
                        maxRounds: balanced,
                        maxTokens: batchMaxTokensPerSpan,
                        sessionRounds: rounds,
                        activeCompactions: active
                    )
                }
                targets.append(target)
                cursor += target.rounds.count
            }
        }
        return targets
    }

    /// 当单个压缩分块超出模型输入限制时，将其沿轮次中点对半拆分为左右两个子目标以供降级重试。
    static func splitCompactionTarget(_ target: CompactionTarget) -> (CompactionTarget, CompactionTarget)? {
        guard target.rounds.count >= manualMinCompactableRounds * 2 else { return nil }
        let mid = target.rounds.count / 2
        let startOffset = target.startRoundNumber - 1
        let left = buildTarget(
            rawSlice: Array(target.rounds[..<mid]),
            startOffset: startOffset,
            previousSummaries: target.previousSummaries,
            maxRounds: mid,
            maxTokens: Int.max,
            forcedScene: target.scene
        )
        let right = buildTarget(
            rawSlice: Array(target.rounds[mid...]),
            startOffset: startOffset + mid,
            previousSummaries: target.previousSummaries,
            maxRounds: target.rounds.count - mid,
            maxTokens: Int.max,
            forcedScene: target.scene
        )
        return (left, right)
    }

    private static func truncateForHandoff(_ text: String, maxChars: Int) -> String {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= maxChars { return cleaned }
        let headLen = Int(Double(maxChars) * 0.45)
        let tailLen = max(100, maxChars - headLen - 16)
        return "\(String(cleaned.prefix(headLen)))\n…（中间省略）…\n\(String(cleaned.suffix(tailLen)))"
    }

    /// 生成用于“携带记忆开启新对话”或复制接力提示词的结构化交接文本（严格控制在 36,000 字符上限内，优先完整保留开篇首段记忆锚点、最近各段记忆与末尾原文衔接轮次）。
    static func buildSessionHandoffText(
        visibleMessages: [ChatMessage],
        compactions: [CompactionSpan]?
    ) -> String {
        let rounds = AIClient.contextRounds(visibleMessages)
        let active = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        guard !rounds.isEmpty || !active.isEmpty else { return "" }

        let scene = detectConversationScene(Array(rounds.suffix(6)))
        let intro = scene == .creative
            ? "以下是我从上一个对话整理带过来的核心记忆与近期剧情衔接，请先阅读并严格继承其中的人设、世界观、关系状态与约定，不要编造未发生的内容；确认接收后请简短回应，我们从这里继续："
            : "以下是我从上一个对话整理带过来的阶段记忆与近期上下文，请先阅读并继承其中的背景、已定结论、约束条件与偏好；确认接收后请简短回应，我们从这里继续："

        var sections: [String] = [intro]
        var remainingBudget = maxHandoffChars - intro.count

        var coveredSet = Set<Int>()
        for item in active {
            for i in item.startRoundIndex...item.endRoundIndex {
                coveredSet.insert(i)
            }
        }
        let uncompactedIndices = rounds.indices.filter { !coveredSet.contains($0) }
        let tailLimit = active.isEmpty ? handoffTailRoundsNoMemory : handoffTailRoundsWithMemory
        let tailIndices = uncompactedIndices.isEmpty
            ? Array(rounds.indices.suffix(tailLimit))
            : Array(uncompactedIndices.suffix(tailLimit))
        let maxMsgChars = active.isEmpty ? 1_500 : 1_200

        var tailSection = ""
        if !tailIndices.isEmpty {
            let tailBody = tailIndices.map { idx in
                let round = rounds[idx]
                let rawUser = round.question.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let userText = truncateForHandoff(rawUser.isEmpty ? "（附件消息）" : rawUser, maxChars: maxMsgChars)
                let replyText = truncateForHandoff(round.reply.fullTextContent, maxChars: maxMsgChars)
                return "--- 第 \(idx + 1) 轮 ---\n【用户】\(userText)\n【助手】\(replyText)"
            }.joined(separator: "\n\n")
            tailSection = "## 近期原文衔接\n\(tailBody)"
            remainingBudget = max(4_000, remainingBudget - tailSection.count - 64)
        }

        if !active.isEmpty {
            let formattedSpans = active.map { item in
                "### \(item.span.title)\n\(item.span.summary.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            let totalChars = formattedSpans.reduce(0) { $0 + $1.count + 2 }
            let memoryBody: String
            if totalChars <= remainingBudget {
                memoryBody = formattedSpans.joined(separator: "\n\n")
            } else {
                var pickedTail: [String] = []
                let firstBlock = formattedSpans[0]
                var used = firstBlock.count + 64
                if formattedSpans.count > 1 {
                    for i in stride(from: formattedSpans.count - 1, through: 1, by: -1) {
                        let block = formattedSpans[i]
                        if used + block.count + 2 > remainingBudget && !pickedTail.isEmpty {
                            break
                        }
                        pickedTail.insert(block, at: 0)
                        used += block.count + 2
                    }
                }
                let omittedCount = max(0, formattedSpans.count - 1 - pickedTail.count)
                var parts = [firstBlock]
                if omittedCount > 0 {
                    parts.append("（中间已省略 \(omittedCount) 段较早阶段记忆，如需完整细节可随时回原对话查阅）")
                }
                parts.append(contentsOf: pickedTail)
                memoryBody = parts.joined(separator: "\n\n")
            }
            sections.append("## 已整理阶段记忆（共 \(active.count) 段）\n\(memoryBody)")
        }

        if !tailSection.isEmpty {
            sections.append(tailSection)
        }

        return sections.joined(separator: "\n\n")
    }

    private static func capCompactionSlice(
        _ slice: [(question: ChatMessage, reply: ChatMessage)],
        maxRounds: Int,
        maxTokens: Int
    ) -> [(question: ChatMessage, reply: ChatMessage)] {
        var capped: [(question: ChatMessage, reply: ChatMessage)] = []
        var tokens = 0
        for round in slice {
            let roundTokens = estimateRoundTokens(round)
            if capped.count >= manualMinCompactableRounds && (capped.count >= maxRounds || tokens + roundTokens > maxTokens) {
                break
            }
            capped.append(round)
            tokens += roundTokens
        }
        return capped
    }

    static func buildTarget(
        rawSlice: [(question: ChatMessage, reply: ChatMessage)],
        startOffset: Int,
        previousSummaries: [CompactionSpan],
        maxRounds: Int = maxCompactRoundsPerSpan,
        maxTokens: Int = maxCompactTokensPerSpan,
        sessionRounds: [(question: ChatMessage, reply: ChatMessage)]? = nil,
        activeCompactions: [ResolvedCompaction]? = nil,
        forcedScene: ConversationScene? = nil
    ) -> CompactionTarget {
        let slice = capCompactionSlice(rawSlice, maxRounds: maxRounds, maxTokens: maxTokens)
        let startRoundNumber = startOffset + 1
        let endRoundNumber = startOffset + slice.count
        let scene = forcedScene ?? detectConversationScene(slice, sessionRounds: sessionRounds, activeCompactions: activeCompactions)
        let originalTokensEstimate = slice.reduce(0) { $0 + estimateRoundTokens($1) }
        let title = scene == .creative
            ? "第 \(startRoundNumber)–\(endRoundNumber) 轮剧情记忆"
            : "第 \(startRoundNumber)–\(endRoundNumber) 轮对话记忆"
        return CompactionTarget(
            rounds: slice,
            startMessageId: slice[0].question.id,
            endMessageId: slice[slice.count - 1].reply.id,
            startRoundNumber: startRoundNumber,
            endRoundNumber: endRoundNumber,
            scene: scene,
            title: title,
            originalTokensEstimate: originalTokensEstimate,
            previousSummaries: previousSummaries
        )
    }

    // MARK: - Prompt Formatting & Parsing

    // Positions in this exact frozen target, so even reused upload IDs cannot
    // suppress an adjacent attachment with different bytes or media type.
    typealias RepeatedRuleOriginals = [UUID: Set<Int>]
    private static let ruleEdit = ImageRecallRanker.Pattern(#"新增|增加|修改|更改|变更|改为|删去|删除|修订|更新|补充规则|新版|改版|恢复|重新(?:启用|授权)|再次启用|\b(?:add|edit|change|modify|remove|revise|update|new version|restore|reinstate|re-enable)\b"#)

    /// This runs on the authorized worker, never on the UI actor. Only already
    /// committed, active spans can establish independent evidence. Previous prompt
    /// summaries are a small, optional sample and cannot establish ownership.
    static func repeatedRuleOriginals(
        for target: CompactionTarget, visible: [ChatMessage], compactions: [CompactionSpan]?
    ) -> RepeatedRuleOriginals {
        guard !Task.isCancelled, target.startRoundNumber > 1, !target.rounds.isEmpty,
              let compactions, !compactions.isEmpty else { return [:] }
        let incoming = target.rounds.flatMap { $0.question.files.filter { !$0.isImage && $0.excludeFromMemory != true } }
        let names = Set(incoming.compactMap(\.localFileName))
        guard !names.isEmpty else { return [:] }
        let rounds = AIClient.contextRounds(visible)
        let start = target.startRoundNumber - 1
        guard start <= rounds.count - target.rounds.count,
              zip(rounds[start...], target.rounds).allSatisfy({ live, frozen in
                  live.question.id == frozen.question.id && live.reply.id == frozen.reply.id &&
                      live.question.files == frozen.question.files && live.question.content == frozen.question.content
              }) else { return [:] }
        let active = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        guard active.contains(where: { $0.endRoundIndex < start && $0.span.docTypes?.isEmpty == false }),
              !active.contains(where: { $0.startRoundIndex < start + target.rounds.count && $0.endRoundIndex >= start })
        else { return [:] }
        let documents = rounds.flatMap { $0.question.files.filter { !$0.isImage } }
        let identities = AttachmentContentIndex(files: documents, comparingWith: names)
        let compared = Set(incoming.compactMap(identities.verifiedKey))
        guard !compared.isEmpty, !Task.isCancelled, active.contains(where: { entry in
            guard entry.endRoundIndex < start, let types = entry.span.docTypes else { return false }
            return rounds[entry.startRoundIndex...entry.endRoundIndex].contains { round in
                round.question.files.contains { file in
                    guard !file.isImage, let key = identities.verifiedKey(file), compared.contains(key),
                          let kind = lookupDocType(types, file: file) else { return false }
                    return kind == "rule_or_persona" || kind.hasPrefix("rule_replace:")
                }
            }
        }) else { return [:] }
        let resolution = resolveRuleDocuments(
            rounds: rounds, active: active, carriedBySpanIdx: [:], identities: identities, current: [],
            readRuleText: { Task.isCancelled ? nil : AttachmentStore.readCompleteRuleOriginal(for: $0) },
            isTailFileDeliverable: { _ in false }
        )
        // Other ranges may still be in flight. Without a committed replacement
        // mapping we cannot assume that an older document is still in force.
        let unresolvedReplacement = rounds.indices.last { index in
            let question = rounds[index].question
            guard question.files.contains(where: { !$0.isImage }),
                  matchesRegex(ruleReplacementSignal, in: question.content) else { return false }
            guard let entry = active.first(where: { ($0.startRoundIndex...$0.endRoundIndex).contains(index) })
                else { return true }
            return !question.files.contains {
                lookupDocType(entry.span.docTypes, file: $0)?.hasPrefix("rule_replace:") == true
            }
        }
        let earlier = Set(resolution.anchored.compactMap { doc -> String? in
            guard doc.roundIndex < start, doc.roundIndex >= (unresolvedReplacement ?? 0),
                  let key = doc.contentKey, compared.contains(key) else { return nil }
            return key
        })
        guard !earlier.isEmpty, !Task.isCancelled else { return [:] }
        let eligible = activeRuleKeys(history: visible, accepted: rounds, present: earlier,
            resolution: resolution, identities: identities, requiredBefore: target.startMessageId)
        guard !eligible.isEmpty else { return [:] }
        var result = RepeatedRuleOriginals()
        for (question, _) in target.rounds {
            let text = question.content
            guard !matchesRegex(ruleReplacementSignal, in: text), !ruleEdit.has(text),
                  !stopsRules.has(text) else { continue }
            for (position, file) in question.files.enumerated() where !file.isImage {
                guard let key = identities.verifiedKey(file), eligible.contains(key),
                      !resolution.supersededIds.contains(file.id),
                      originalKey(file).map(resolution.supersededSources.contains) != true else { continue }
                result[question.id, default: []].insert(position)
            }
        }
        return result
    }

    /// 将 `CompactionTarget` 格式化为发给摘要模型的完整用户提示词（包含前序锚点记忆参考、有界提取的本地文档/授权 OCR 文本摘录以及分场景结构化大纲与 `KEYWORDS` 尾注指令）。
    static func formatTranscriptForCompaction(
        _ target: CompactionTarget,
        includeImageText: Bool = false,
        repeatedRules: RepeatedRuleOriginals = [:],
        attachmentTextResolver: ((FileAttachment) -> String?)? = nil
    ) -> String {
        var sections: [String] = []

        if !target.previousSummaries.isEmpty {
            let prevText = target.previousSummaries
                .map { "[\($0.title)]\n\($0.summary)" }
                .joined(separator: "\n\n")
            let guidance = repeatedRules.isEmpty
                ? "仅供参考，请勿重复抄写未变化剧情；若本段重申或补充了硬性格式/写作规则仍须完整记录"
                : "仅供参考。同文重传的附件原文已独立保留，不要从旧记忆复述。完整记录本段用户明确提出的要求及变更"
            sections.append("【既有记忆（\(guidance)）】\n\(prevText)")
        }

        let isOpeningBlock = target.startRoundNumber == 1
        var remainingAttachmentBudget = maxCompactionAttachmentCharsPerChunk
        var classifiable: [(key: String, name: String)] = []
        var seenClassifiable = Set<String>()
        let transcript = target.rounds.enumerated().map { idx, round in
            let roundNo = target.startRoundNumber + idx
            let rawUser = round.question.content.trimmingCharacters(in: .whitespacesAndNewlines)
            var attachmentNotes: [String] = []
            for (position, file) in round.question.files.enumerated() where file.excludeFromMemory != true {
                if !file.isImage, repeatedRules[round.question.id]?.contains(position) == true {
                    attachmentNotes.append("【规则原文同文重传《\(file.name)》，原文已在更早记忆中保留】")
                    continue
                }
                if (!file.isImage || includeImageText), let resolver = attachmentTextResolver, remainingAttachmentBudget > 256,
                   let extracted = resolver(file)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !extracted.isEmpty {
                    let ext = (file.name as NSString).pathExtension.lowercased()
                    let replacement = matchesRegex(ruleReplacementSignal, in: rawUser)
                    if !file.isImage && isEligibleRuleOriginal(file, text: extracted, allowShortReplacement: replacement)
                        && seenClassifiable.insert(file.id).inserted {
                        classifiable.append((file.id, file.name))
                    } else if !file.isImage && docClassifyExcludedExts.contains(ext) {
                        // 表格和日志不要求模型输出 doc_types。
                    }
                    let cap = min(maxCompactionAttachmentCharsPerFile, remainingAttachmentBudget)
                    let clamped = CompactionRules.excerpt(extracted, limit: cap)
                    remainingAttachmentBudget = max(0, remainingAttachmentBudget - clamped.count)
                    let kind = file.isImage ? "图片识别文字，可能有误" : "文档摘录"
                    attachmentNotes.append("【附带\(kind)《\(file.name)》】\n\(clamped)")
                    continue
                }
                if file.isImage {
                    attachmentNotes.append("【附带图片：《\(file.name)》（本段未提供原图及识别文字，只记录对话明确提及的内容）】")
                } else {
                    attachmentNotes.append("【附带文档：《\(file.name)》（本段未提供文件正文，只记录对话明确提及的内容）】")
                }
            }
            var userParts: [String] = []
            if !rawUser.isEmpty { userParts.append(rawUser) }
            if !attachmentNotes.isEmpty { userParts.append(attachmentNotes.joined(separator: "\n\n")) }
            let userText = userParts.isEmpty ? "（附件消息）" : userParts.joined(separator: "\n\n")
            let replyText = round.reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines)
            return "--- 第 \(roundNo) 轮 ---\n【用户】\n\(userText)\n\n【助手】\n\(replyText)"
        }.joined(separator: "\n\n")

        sections.append("【本次需要整理的对话片段（第 \(target.startRoundNumber)–\(target.endRoundNumber) 轮）】\n\(transcript)")
        if !classifiable.isEmpty {
            var previousRuleKeys: [String] = []
            var seenKeys = Set<String>()
            for prev in target.previousSummaries {
                for (key, value) in prev.docTypes ?? [:] where value == "rule_or_persona" || value.hasPrefix("rule_replace:") {
                    if seenKeys.insert(key).inserted { previousRuleKeys.append(key) }
                }
            }
            let docList = classifiable.map { "- \"\($0.key)\": 《\($0.name)》" }.joined(separator: "\n")
            let replaceHint = previousRuleKeys.isEmpty
                ? "；若明确取代本段内更早的同职责规则文档，填 \"rule_replace:<oldKey>\""
                : "；若某新规则文档明确取代此前规则文档（已有键：\(previousRuleKeys.joined(separator: ", "))），填 \"rule_replace:<oldKey>\""
            sections.append("""
            【附带文本文档角色判定（必须在输出的第 1 行单独输出紧凑单行 JSON，不加代码块围栏，第 2 行起输出记忆正文）】
            待判定文档键列表：
            \(docList)
            请在第 1 行输出：{"doc_types": {"<key>": "rule_or_persona|rule_replace:<oldKey>|reference|one_off"}}
            判定标准：全程生效的人设卡/世界观/格式与写作规则填 "rule_or_persona"\(replaceHint)；后续仍需查阅的参考资料填 "reference"；仅单轮一次性处理的素材填 "one_off"。不要把长规则原文抄进摘要。
            """)
        }

        let targetMaxChars = min(3_200, max(300, Int(Double(target.originalTokensEstimate) * 0.55)))
        let lengthBudgetHint = "篇幅控制：本段原文约 \(target.originalTokensEstimate) tokens，摘要总篇幅务必精炼且明显短于原文（建议控制在约 \(targetMaxChars) 字以内），切勿逐段照抄原文或重复复述【既有记忆】中未变更的旧内容。"

        if target.scene == .creative {
            let anchorHint = isOpeningBlock
                ? "（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）"
                : "（仅记录本段新增或变更的设定）"
            sections.append("""
            \(lengthBudgetHint)
            请按以下结构输出整理后的记忆档案（无内容的条目可省略）：
            ### 0. 硬性格式、篇幅与写作约束
            仅逐条原样保留用户明确提出的格式、量化限制、视角和禁忌，并说明适用范围。用一小段自然语言和代表性原句保留原文语气、叙述风格、节奏、称谓、情绪和陪伴边界，避免把文学意象写成命令。
            - ...
            ### 1. 核心设定与人设锚点\(anchorHint)
            - ...
            ### 2. 剧情脉络
            - ...
            ### 3. 人物状态与关系变化
            - 角色名：当前位置 / 状态 / 关系变化 / 秘密
            ### 4. 关键物品、约定与未回收伏笔
            - ...
            ### 5. 尾声衔接锚点
            - （本片段结束时的精确时间、地点、在场人物与动作）

            最后另起一行，列出 5–12 个本段最核心的专有名词、人名、地点或道具关键词（用顿号分隔）：
            <!-- KEYWORDS: 关键词1、关键词2、关键词3 -->
            """)
        } else {
            let goalHint = isOpeningBlock
                ? "（提炼用户背景、核心需求、格式或风格要求）"
                : "（仅记录本段新增或变更的要求）"
            sections.append("""
            \(lengthBudgetHint)
            请按以下结构输出整理后的阶段记忆（无内容的条目可省略）：
            ### 0. 明确提出的格式与约束
            原样保留明确要求的模板、量化限制与禁止项。示例和语气偏好另用自然语言描述，不添加原文中没有的限制。
            - ...
            ### 1. 核心目标与约束偏好\(goalHint)
            - ...
            ### 2. 已确认的结论与关键事实
            - ...
            ### 3. 重要细节（数据 / 专有名词 / 路径 / 决策依据）
            - ...
            ### 4. 未决问题与后续衔接点
            - ...

            最后另起一行，列出 5–12 个本段最核心的专有名词、主题或实体关键词（用顿号分隔）：
            <!-- KEYWORDS: 关键词1、关键词2、关键词3 -->
            """)
        }

        return sections.joined(separator: "\n\n")
    }

    /// 从摘要模型输出剥离首行 `doc_types` 与末尾 `<!-- KEYWORDS: ... -->`。JSON 不合法时整段原文保持不动。
    static func parseSummaryAndKeywords(_ raw: String) -> (summary: String, keywords: [String], docTypes: [String: String]?) {
        let stripped = stripLeadingDocTypes(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        let trimmed = stripped.body
        guard let regex = keywordsLineRegex,
              let match = regex.firstMatch(in: trimmed, options: [], range: NSRange(trimmed.startIndex..., in: trimmed)),
              match.numberOfRanges >= 2,
              let matchRange = Range(match.range, in: trimmed),
              let captureRange = Range(match.range(at: 1), in: trimmed)
        else {
            return (trimmed, [], stripped.docTypes)
        }
        let summary = String(trimmed[..<matchRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let separators = CharacterSet(charactersIn: "、,，/｜|")
        var seen = Set<String>()
        var keywords: [String] = []
        for piece in String(trimmed[captureRange]).components(separatedBy: separators) {
            let item = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if item.count >= 2 && item.count <= 24 && seen.insert(item).inserted {
                keywords.append(item)
            }
        }
        return (summary, keywords, stripped.docTypes)
    }

    private static func stripLeadingDocTypes(_ trimmed: String) -> (body: String, docTypes: [String: String]?) {
        guard !trimmed.isEmpty else { return (trimmed, nil) }
        let fence = try? NSRegularExpression(
            pattern: #"^```(?:json)?\s*\r?\n(\{[^\r\n]*"doc_types"[^\r\n]*\})\r?\n```\s*(?:\r?\n|$)"#,
            options: [.caseInsensitive]
        )
        let candidate: String
        let rest: String
        if let fence,
           let match = fence.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           match.numberOfRanges >= 2,
           let whole = Range(match.range, in: trimmed),
           let capture = Range(match.range(at: 1), in: trimmed) {
            candidate = String(trimmed[capture]).trimmingCharacters(in: .whitespacesAndNewlines)
            rest = String(trimmed[whole.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            let firstLine: String
            let remainder: String
            if let newline = trimmed.firstIndex(of: "\n") {
                firstLine = String(trimmed[..<newline])
                remainder = String(trimmed[trimmed.index(after: newline)...])
            } else {
                firstLine = trimmed
                remainder = ""
            }
            let first = firstLine.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            guard first.hasPrefix("{"), first.hasSuffix("}"), first.contains("\"doc_types\"") else {
                return (trimmed, nil)
            }
            candidate = first
            rest = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let data = candidate.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawMap = object["doc_types"] as? [String: Any] else {
            return (trimmed, nil)
        }
        var docTypes: [String: String] = [:]
        for (key, value) in rawMap {
            let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanKey.isEmpty, cleanKey.count <= 256, let text = value as? String else { continue }
            let cleanValue = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleanValue != "null", matchesRegex(docTypeValueRegex, in: cleanValue) else { continue }
            docTypes[cleanKey] = cleanValue
        }
        guard !docTypes.isEmpty else { return (trimmed, nil) }
        return (rest, docTypes)
    }

    // MARK: - V1 Pure-Local Zero-Latency Memory Recall (Nuwa E2 Append-Only Dedup)

    private static let maxRecallQuerySampleChars = 800
    private static let maxRecallTerms = 96

    private static func sampleQueryForRecall(_ text: String) -> String {
        guard text.count > maxRecallQuerySampleChars else { return text }
        let headCount = 500
        let tailCount = maxRecallQuerySampleChars - headCount
        let head = text.prefix(headCount)
        let tail = text.suffix(tailCount)
        return "\(head)\n\(tail)"
    }

    private static func extractRecallTerms(_ rawText: String) -> [String] {
        let text = sampleQueryForRecall(rawText)
        var terms = Set<String>()
        var ordered: [String] = []
        func insert(_ term: String) {
            guard ordered.count < maxRecallTerms else { return }
            if terms.insert(term).inserted {
                ordered.append(term)
            }
        }

        let nsRange = NSRange(text.startIndex..., in: text)

        if let regex = quotedTermRegex {
            for match in regex.matches(in: text, options: [], range: nsRange) {
                if ordered.count >= maxRecallTerms { break }
                if match.numberOfRanges >= 2, let range = Range(match.range(at: 1), in: text) {
                    let phrase = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !phrase.isEmpty && !recallStopWords.contains(phrase) {
                        insert(phrase)
                    }
                }
            }
        }

        if let regex = asciiTermRegex {
            for match in regex.matches(in: text, options: [], range: nsRange) {
                if ordered.count >= maxRecallTerms { break }
                if let range = Range(match.range, in: text) {
                    insert(String(text[range]).lowercased())
                }
            }
        }

        if let regex = cjkSegmentRegex {
            for match in regex.matches(in: text, options: [], range: nsRange) {
                if ordered.count >= maxRecallTerms { break }
                if let range = Range(match.range, in: text) {
                    let chars = Array(text[range])
                    for n in [3, 2] where chars.count >= n {
                        for i in 0...(chars.count - n) {
                            if ordered.count >= maxRecallTerms { break }
                            let gram = String(chars[i..<(i + n)])
                            if !recallStopWords.contains(gram) {
                                insert(gram)
                            }
                        }
                    }
                }
            }
        }

        return ordered
    }

    private static func cropAroundHit(_ text: String, lowerTerms: [String], maxLen: Int) -> String {
        if text.count <= maxLen { return text }
        let chars = Array(text)
        if chars.count <= maxLen { return text }
        let lower = text.lowercased()
        var earliestOffset: Int?
        for term in lowerTerms {
            if let range = lower.range(of: term) {
                let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if earliestOffset == nil || offset < earliestOffset! {
                    earliestOffset = offset
                }
            }
        }
        guard let hit = earliestOffset, hit > maxLen / 2 else {
            return String(chars.prefix(maxLen))
        }
        let start = min(chars.count - maxLen, max(0, hit - maxLen / 3))
        let prefix = start > 0 ? "…" : ""
        return prefix + String(chars[start..<(start + maxLen)])
    }

    private static func extractFocusedSnippet(_ text: String, terms: [String], maxLen: Int = 700) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= maxLen { return trimmed }
        let lowerTerms = terms.map { $0.lowercased() }
        let paras = trimmed.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard paras.count > 1 else { return cropAroundHit(trimmed, lowerTerms: lowerTerms, maxLen: maxLen) }
        var bestIdx = paras.count - 1
        var bestHits = -1
        for (i, para) in paras.enumerated() {
            let lower = para.lowercased()
            var hits = 0
            for term in lowerTerms where lower.contains(term) {
                hits += 1
            }
            if hits >= bestHits {
                bestHits = hits
                bestIdx = i
            }
        }
        let start = max(0, bestIdx - 1)
        let end = min(paras.count, bestIdx + 2)
        let slice = paras[start..<end].joined(separator: "\n")
        return cropAroundHit(slice, lowerTerms: lowerTerms, maxLen: maxLen)
    }

    /// 纯本地零网络延迟的 IDF 加权历史原文召回器：当当轮提问包含回忆意图词或命中已压缩跨度关键词时，对已被压缩的历史轮次按逆文档频率打分（跳过尾部未压缩区已召回过的轮次），提取最多 2 轮高相关聚焦原文切片封装为 `<recalled_memory>`。
    static func recallRelevantHistory(
        queryText: String,
        history: [ChatMessage],
        compactions: [CompactionSpan]?,
        excludingRounds: Set<Int> = []
    ) -> RecalledMemoryResult? {
        let trimmedQuery = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, let compactions, !compactions.isEmpty else { return nil }
        let rounds = AIClient.contextRounds(history)
        let active = resolveActiveCompactions(rounds: rounds, compactions: compactions)
        guard !active.isEmpty else { return nil }

        struct CoveredEntry {
            let roundNumber: Int
            let spanTitle: String
            let userText: String
            let replyText: String
            let docLower: String
        }

        var covered: [CoveredEntry] = []
        var coveredIndexes = Set<Int>()
        var allKeywords = Set<String>()

        for item in active {
            for kw in item.span.keywords ?? [] {
                let phrase = RecallIndex.normalize(kw)
                if !phrase.isEmpty, !recallStopWords.contains(phrase) { allKeywords.insert(phrase) }
            }
            for i in item.startRoundIndex...item.endRoundIndex where i < rounds.count {
                coveredIndexes.insert(i)
                let userText = rounds[i].question.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let replyText = rounds[i].reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines)
                covered.append(CoveredEntry(
                    roundNumber: i + 1,
                    spanTitle: item.span.title,
                    userText: userText,
                    replyText: replyText,
                    docLower: RecallIndex.normalize("\(userText)\n\(replyText)")
                ))
            }
        }

        guard !covered.isEmpty else { return nil }

        var tailParts: [String] = []
        var alreadyRecalledInTail = excludingRounds
        for i in rounds.indices where !coveredIndexes.contains(i) {
            tailParts.append(rounds[i].question.content)
            tailParts.append(rounds[i].reply.fullTextContent)
            if let rec = rounds[i].reply.recalledMemory, let bt = rec.blockText, !bt.isEmpty {
                for num in rec.roundNumbers {
                    alreadyRecalledInTail.insert(num)
                }
            }
        }
        let tailLower = tailParts.joined(separator: "\n").lowercased()

        let hasIntent: Bool = {
            guard let regex = recallIntentRegex else { return false }
            let range = NSRange(trimmedQuery.startIndex..., in: trimmedQuery)
            return regex.firstMatch(in: trimmedQuery, options: [], range: range) != nil
        }()
        let matches = RecallIndex.matches(query: trimmedQuery, tail: tailLower, keywords: allKeywords)
        guard hasIntent || !matches.isEmpty else { return nil }
        let indexed = Set(matches)
        let queryTerms = matches + extractRecallTerms(trimmedQuery).filter { !indexed.contains($0.lowercased()) }
        guard !queryTerms.isEmpty else { return nil }

        let totalCovered = covered.count
        let maxDf = max(3, Int(floor(Double(totalCovered) * 0.12)))
        var usefulTerms: [(lower: String, weight: Double)] = []

        for term in queryTerms {
            let lower = term.lowercased()
            var df = 0
            for entry in covered where entry.docLower.contains(lower) {
                df += 1
            }
            if df > 0 && df <= maxDf {
                let idf = log(Double(totalCovered + 1) / (Double(df) + 0.5)) + 0.5
                let lengthBoost = term.count >= 3 ? 1.5 : 1.0
                let indexBoost = allKeywords.contains(lower) ? 1.6 : 1.0
                let tailPenalty = tailLower.contains(lower) ? 0.35 : 1.0
                usefulTerms.append((lower, idf * lengthBoost * indexBoost * tailPenalty))
            }
        }

        guard !usefulTerms.isEmpty || !indexed.isEmpty else { return nil }

        var scored: [(entry: CoveredEntry, score: Double)] = []
        for entry in covered {
            if alreadyRecalledInTail.contains(entry.roundNumber) { continue }
            let direct = matches.contains { RecallIndex.contains(entry.docLower, term: $0) }
            var score = direct ? 9.0 : 0.0
            for t in usefulTerms where entry.docLower.contains(t.lower) {
                score += t.weight
            }
            if score > 0 {
                scored.append((entry, score))
            }
        }

        scored.sort { $0.score > $1.score }
        let threshold = totalCovered >= 30 ? 8.0 : 4.2
        let top = scored
            .filter { $0.score >= threshold }
            .prefix(2)
            .map(\.entry)
            .sorted { $0.roundNumber < $1.roundNumber }

        guard !top.isEmpty else { return nil }

        let snippets = top.map { entry in
            "[第 \(entry.roundNumber) 轮原始片段 · \(entry.spanTitle)]\n用户：\(extractFocusedSnippet(entry.userText, terms: queryTerms))\n助手：\(extractFocusedSnippet(entry.replyText, terms: queryTerms))"
        }

        var uniqueTitles: [String] = []
        var seenTitles = Set<String>()
        for entry in top where seenTitles.insert(entry.spanTitle).inserted {
            uniqueTitles.append(entry.spanTitle)
        }

        let blockText = "<recalled_memory note=\"以下仅是较早时间点的历史原文切片，仅供核对具体细节；人物当前关系与场景状态请严格以近期对话为准\">\n\(snippets.joined(separator: "\n\n"))\n</recalled_memory>"
        return RecalledMemoryResult(
            blockText: blockText,
            roundNumbers: top.map(\.roundNumber),
            spanTitles: uniqueTitles
        )
    }

    // MARK: - Span Mutation Helpers

    static func upsertSpan(
        _ span: CompactionSpan,
        into existing: [CompactionSpan]?
    ) -> [CompactionSpan] {
        var list = existing ?? []
        var cleanSpan = span
        cleanSpan.disabled = nil
        if let idx = list.firstIndex(where: { $0.id == cleanSpan.id }) {
            list[idx] = cleanSpan
        } else {
            list.append(cleanSpan)
        }
        return list
    }

    static func disableSpan(id spanId: UUID, in existing: [CompactionSpan]?) -> (spans: [CompactionSpan]?, changed: Bool) {
        guard var list = existing, !list.isEmpty else { return (existing, false) }
        var changed = false
        for i in list.indices where list[i].id == spanId && list[i].disabled != true {
            list[i].disabled = true
            changed = true
        }
        return (list, changed)
    }

    static func disableAllSpans(in existing: [CompactionSpan]?) -> (spans: [CompactionSpan]?, disabledCount: Int) {
        guard var list = existing, !list.isEmpty else { return (existing, 0) }
        var count = 0
        for i in list.indices where list[i].disabled != true {
            list[i].disabled = true
            count += 1
        }
        return (list, count)
    }

    static func enableDisabledSpans(in existing: [CompactionSpan]?) -> (spans: [CompactionSpan]?, enabledCount: Int) {
        guard var list = existing, !list.isEmpty else { return (existing, 0) }
        var count = 0
        for i in list.indices where list[i].disabled == true {
            list[i].disabled = nil
            count += 1
        }
        return (list, count)
    }
}
