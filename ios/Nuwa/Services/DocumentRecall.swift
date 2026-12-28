import Foundation

/// A refusal about "attachments" covers both kinds. Do not let it spill into the
/// next clause, e.g. "别用旧图片，请查第一轮的文档".
enum AttachmentHistoryIntent {
    private static let zh = #"(?:不用|(?:不要|不许|请勿|切勿|禁止|别|停止|取消|无需|不需要)(?:再)?(?:用|看|查看|回看|调取|检索|引用|使用|读|回忆|回顾|找|附带|附上|加载|发送|上传|传送|带上|调用|访问|查阅|载入|记忆))[^，。；！？,;!?\n]{0,24}"#
    private static let en = #"\b(?:do not|don't|never) (?:read|use|refer to|include|look at|retrieve|send|upload|attach|load|view) [^,.;!?\n]{0,32}"#
    static let noImages = ImageRecallRanker.Pattern(##"\##(zh)(?:图|照片|相片|附件)|\##(en)(?:image|photo|picture|pic|screenshot|photograph|attachment)s?\b"##)
    static let noDocuments = ImageRecallRanker.Pattern(##"\##(zh)(?:文档|文件|资料|附件|txt|docx?|pdf)|\##(en)(?:document|file|attachment)s?\b"##)
    private static let originalOptOut = ImageRecallRanker.Pattern(#"(?:不要|不用|请勿|禁止|别|无需).{0,8}(?:保留|记住|记忆|存档|保存|再用|再读|再使用|再引用)(?:这|该|此|本|附件|文件|文档|资料|图片|照片|原件)|(?:仅限|仅供|只限)(?:于)?本轮|(?:仅|只在)本轮(?:使用|处理|有效)|\b(?:do not|don't|never) (?:save|remember|retain|reuse)\b"#)

    static func excludesOriginals(in caption: String) -> Bool {
        let head = caption.prefix(2048)
        if originalOptOut.has(String(head)) { return true }
        return head.endIndex != caption.endIndex && originalOptOut.has(String(caption.suffix(2048)))
    }
}

/// The query comes from the current user turn, before adding recalled text or role knowledge.
/// No document contents, shared-image grants or off-branch messages are searched for aliases.
struct DocumentRecall {
    let query: String
    let context: AttachmentRequestContext
    var inlineOnly = false
    var preparingUpload = false
    var currentFiles: [FileAttachment] = []

    struct Hit {
        let round: Int
        let contextIndex: Int
        let ordinal: Int
        let slot: Int
        let file: FileAttachment
        let caption: String

        func matches(_ candidate: FileAttachment, roundIndex: Int) -> Bool {
            roundIndex == contextIndex && file.id == candidate.id && file.localFileName == candidate.localFileName
        }

        var label: String {
            let name = String(file.name.prefix(180)).components(separatedBy: .newlines).joined(separator: " ")
            return "【历史文档 · 原对话第\(round)轮第\(slot)份 · 全程第\(ordinal)份】\(name)"
        }

        func turn(_ original: FileAttachment) -> ProjectedContextItem {
            return .round(question: ChatMessage(role: .user, content: label, files: [original]),
                          reply: ChatMessage(role: .assistant, content: "已标注所查文档的原始位置。"))
        }
    }

    struct Selection {
        var hit: Hit?
        var blockedNames: Set<String> = []
        var missing = false
        var focusOnSource = false

        func blocks(_ file: FileAttachment, roundIndex: Int) -> Bool {
            guard !file.isImage, !blockedNames.isEmpty,
                  hit?.matches(file, roundIndex: roundIndex) != true else { return false }
            return blockedNames.contains(DocumentRecall.normalized(file.name))
        }
    }

    private typealias Pattern = ImageRecallRanker.Pattern
    private static let n = #"(?:[0-9]{1,9}|[零〇一二两三四五六七八九十百千]{1,8})"#
    private static let round = Pattern(##"第\s*(\##(n))\s*(?:轮|回合)|\b(?:round|turn)\s*#?\s*(\d{1,9})\b"##)
    private static let ordinal = Pattern(##"第\s*(\##(n))\s*(?:份|个(?=文档|附件|文件))|\b(first|second|third|fourth|fifth|\d{1,9}(?:st|nd|rd|th))\s+(?:file|document|attachment)s?\b"##)
    private static let reverse = Pattern(##"倒数\s*第\s*(\##(n))\s*(?:份|个(?=文档|附件|文件))"##)
    private static let history = Pattern(#"之前|以前|先前|此前|上次|上一份|上一版|历史|原先|旧版|旧的|新旧|旧(?:附件|文档|文件)|\b(?:prior|old|previous|earlier)\b"#)
    private static let compare = Pattern(#"对比|比较|区别|异同|差异|\b(?:compare|contrast|versus|differences?)\b"#)
    private static let onlySource = Pattern(#"(?:只|仅)(?:看|查看|查阅|查询|查|阅读|读|参考|依据|根据|核对|调取|检索|打开|使用)|\bonly\s+(?:read|use|check|consult|review|open|look at)\b"#)
    private static let first = Pattern(#"最早|最初|最开始|\bearliest\b"#)
    private static let last = Pattern(#"上一份|最后一份|最近一份|最新|\b(?:last|latest|previous)\b"#)
    private static let cue = Pattern(#"文档|文件|附件|资料|原文|表格|\b(?:files?|documents?|attachments?)\b"#)
    private static let kind = Pattern(#"(?<![a-z0-9_])(txt|docx?|pdf|md|xlsx?|pptx?|csv|rtf|json|epub|odt|html)(?![a-z0-9_])"#)
    private static let explicitFilename = Pattern(#"[\u3400-\u9fffa-z0-9_-]+\.(?:txt|docx?|pdf|md|xlsx?|pptx?|csv|rtf|json|epub|odt|html)(?![a-z0-9_])"#)
    private static let quoted = Pattern(#"[「『“《【"']([^」』”》】"'\n]{2,64})[」』”》】"']"#)
    private static let quotedField = Pattern(#"(?:里|中|内)(?:的|写的|记录的|标注的)?\s*[「『“【"'][^」』”】"'\n]{1,64}[」』”】"']"#)
    private static let named = Pattern(#"(?:命名为?|称为|叫做?|名字是|名称是|代号是?|别名为?|记作|简称|取名为?|\b(?:named|called|labelled|labeled)\s+)\s*[:：]?\s*([^「『“《【"'，。！？、,.!?\n]{2,48})"#)
    private static let bareAlias = Pattern(#"^(?!请|查看|查找|回看|读取|阅读|之前|上次|以前|历史|所有|全部)(?:[\u3400-\u9fff]{2,24}|[a-z0-9_-]{2,32})\s+(?:txt|docx?|pdf|md|csv|xlsx?|pptx?)(?:$|[\s的，。?？])"#)

    static func normalized(_ raw: String) -> String {
        RecallIndex.normalize(raw.precomposedStringWithCompatibilityMapping)
    }

    private var normalizedQuery: String {
        let head = query.prefix(2048)
        if head.endIndex == query.endIndex { return Self.normalized(String(head)) }
        return Self.normalized(String(head.prefix(1024)) + " " + String(query.suffix(1024)))
    }

    // "第一轮的 sample.docx，请勿猜第二轮" names one source. A negative clause is
    // neither another requested turn nor a blanket opt-out from the first one.
    private var intent: (text: String, exclusive: Bool) {
        let q = normalizedQuery
        if let cut = q.range(of: #"[,，。;；!?！？]\s*(?:请勿|不要|不许|不用|别|切勿|禁止|勿|do not|don't|never)"#,
                             options: .regularExpression) {
            let head = String(q[..<cut.lowerBound])
            if Self.round.has(head) || Self.ordinal.has(head) || Self.explicitFilename.has(head) {
                return (head, true)
            }
        }
        return (q, q.range(of: #"只(?:查|看|用|要)|仅(?:查|看|用)|\bonly\b"#, options: .regularExpression) != nil)
    }
    var declinesDocuments: Bool { AttachmentHistoryIntent.noDocuments.has(normalizedQuery) }

    /// A same-named current file takes precedence unless the user asks for an older source.
    var currentOnlyNames: Set<String> {
        let incoming = Set(currentFiles.filter { !$0.isImage }.map { Self.normalized($0.name) })
        guard !incoming.isEmpty else { return [] }
        let q = intent.text
        if Self.round.has(q) || Self.ordinal.has(q) || Self.first.has(q) || Self.history.has(q) { return [] }
        return incoming
    }

    /// Automatic carry has lower limits. An explicit request may use the existing delivery
    /// limits, but never an out-of-scope file ID or a same-named substitute.
    func canAttempt(_ file: FileAttachment) -> Bool {
        let limit = context.policy.byteLimit(name: file.name, isImage: false)
        guard file.size <= limit else { return false }
        if !inlineOnly && !context.isGemini && file.size > 0 &&
            AIClient.isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: context.scope) {
            return true
        }
        guard let url = AttachmentStore.localURL(for: file),
              FileManager.default.isReadableFile(atPath: url.path),
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size > 0, size <= limit else { return false }
        if preparingUpload && !inlineOnly && !context.isGemini { return true }
        if context.isGemini || context.isStandardAnthropicProxy || context.isOpenAI {
            if AIClient.readInlineTextFile(for: file) != nil { return true }
            if context.isStandardAnthropicProxy { return AIClient.canInlineAnthropicProxyDocument(file) }
            if context.isGemini {
                let mime = file.mimeType.lowercased()
                let native = mime == "application/pdf" || mime.hasPrefix("video/") || mime.hasPrefix("audio/")
                    || AttachmentStore.fileExtension(of: file.name) == "pdf"
                return native && size <= AIClient.maxGeminiInlineFileBytes
            }
        }
        return false
    }

    private static func names(in caption: String) -> [String] {
        let text = normalized(String(caption.prefix(768)))
        return (quoted.matches(text) + named.matches(text)).map { $0[1].trimmingCharacters(in: .whitespaces) }
    }

    func select(history: [ChatMessage], rounds: [(question: ChatMessage, reply: ChatMessage)], compacted: Bool) -> Selection {
        let (text, exclusive) = intent
        let q = Self.quotedField.replacing(text)
        let fallback = Selection(blockedNames: currentOnlyNames)
        guard !q.isEmpty, !Task.isCancelled, !declinesDocuments else { return fallback }
        let round = Self.round.number(in: q)
        let ordinal = Self.ordinal.number(in: q)
        let reverse = Self.reverse.number(in: q)
        let earliest = Self.first.has(q), latest = Self.last.has(q)
        let kinds = Set(Self.kind.matches(q).map { $0[1] })
        let cue = Self.cue.has(q) || !kinds.isEmpty || reverse != nil
        let quotes = Self.quoted.matches(q).map { $0[1] }
        guard cue || q.contains(".") || (!quotes.isEmpty && !ImageRecallRanker.hasImageCue(q)) else { return fallback }
        let explicitPosition = round != nil || ordinal != nil || earliest || latest
        if !fallback.blockedNames.isEmpty && (!Self.explicitFilename.has(q) ||
            fallback.blockedNames.contains(where: { RecallIndex.contains(q, term: $0) })) {
            return fallback
        }

        // Count the positions the user can see, including excluded files and refused turns.
        // Only an accepted context index can ever be projected or prepared for upload.
        let accepted = Dictionary(rounds.enumerated().map { ($0.element.question.id, $0.offset) },
                                  uniquingKeysWith: { first, _ in first })
        var entries = [Hit]()
        var visibleRound = 0
        for index in history.indices.dropLast() {
            let source = history[index]
            guard source.role == .user, history[index + 1].role == .assistant else { continue }
            visibleRound += 1
            var slot = 0
            for file in source.files where !file.isImage {
                slot += 1
                entries.append(Hit(round: visibleRound, contextIndex: accepted[source.id] ?? -1,
                                   ordinal: entries.count + 1, slot: slot, file: file, caption: source.content))
            }
        }
        guard !entries.isEmpty else { return Selection(missing: cue && explicitPosition && !rounds.isEmpty) }
        let filenames = Set(entries.map { Self.normalized($0.file.name) }.filter {
            $0.contains(".") && RecallIndex.contains(q, term: $0)
        })
        var pool = entries
        if !filenames.isEmpty {
            pool = pool.filter { filenames.contains(Self.normalized($0.file.name)) }
        } else if !kinds.isEmpty {
            pool = pool.filter { kinds.contains(($0.file.name as NSString).pathExtension.lowercased()) }
        }
        // This resolver attaches one historic source. A comparison of two historic
        // originals must never silently turn into a single-target retrieval.
        if Self.round.matches(q).count > 1 || Self.ordinal.matches(q).count > 1 || (earliest && latest) ||
            (Self.compare.has(q) && !currentFiles.contains(where: { !$0.isImage }) &&
             (filenames.count > 1 || kinds.count > 1 || quotes.count > 1 || (!explicitPosition && pool.count > 1))) {
            return Selection(blockedNames: Set(pool.map { Self.normalized($0.file.name) }), missing: true)
        }
        let named = pool.filter { entry in
            if Self.names(in: entry.caption).contains(where: { RecallIndex.contains(q, term: $0) }) { return true }
            let caption = Self.normalized(String(entry.caption.prefix(768)))
            return quotes.contains { RecallIndex.contains(caption, term: $0) }
        }
        let stems = pool.filter { entry in
            let stem = Self.normalized((entry.file.name as NSString).deletingPathExtension)
            return stem.count >= 2 && RecallIndex.contains(q, term: stem)
        }
        let unknownAlias = named.isEmpty && stems.isEmpty && cue && (!quotes.isEmpty ||
            (!explicitPosition && Self.bareAlias.has(q) && pool.contains { !Self.names(in: $0.caption).isEmpty }))
        if filenames.isEmpty && (Self.explicitFilename.has(q) || unknownAlias) {
            // A nonexistent alias or filename must not silently degrade to a matching file type.
            return Selection(blockedNames: Set(pool.map { Self.normalized($0.file.name) }), missing: true)
        }
        if !named.isEmpty {
            pool = named
        } else if filenames.isEmpty && !stems.isEmpty {
            pool = stems
        } else if filenames.isEmpty && (!cue || !explicitPosition) {
            return fallback
        }
        let possibleNames = Set(pool.map { Self.normalized($0.file.name) })
        if let round { pool = pool.filter { $0.round == round } }
        if let reverse {
            pool = (reverse > 0 && reverse <= pool.count) ? [pool[pool.count - reverse]] : []
        } else if let ordinal {
            pool = pool.filter { (round == nil ? $0.ordinal : $0.slot) == ordinal }
        } else if earliest != latest {
            pool = earliest ? Array(pool.prefix(1)) : Array(pool.suffix(1))
        }
        guard pool.count == 1, let target = pool.first else {
            // A bare round with several different attachments may refer to the whole group.
            if pool.count > 1 && possibleNames.count > 1 { return fallback }
            return Selection(blockedNames: possibleNames, missing: true)
        }
        let name = Self.normalized(target.file.name)
        guard target.contextIndex >= 0, target.file.excludeFromMemory != true,
              !AttachmentHistoryIntent.excludesOriginals(in: target.caption) else {
            return Selection(blockedNames: [name], missing: true)
        }
        let crowded = compacted && entries.count > ContextCompaction.maxCarriedCompactionDocs
        // "只回复" constrains the answer. Only a single ordinal or an explicit restriction
        // on which source to consult changes the set of ordinary history attachments.
        let singleOrdinal = ordinal != nil && !earliest && !latest
        let focus = (singleOrdinal || Self.onlySource.has(q)) && !Self.compare.has(q)
            && filenames.count <= 1 && kinds.count <= 1 && quotes.count <= 1
        let blockNamesakes = !focus && (crowded || exclusive || reverse != nil)
        return Selection(hit: target, blockedNames: blockNamesakes ? [name] : [], focusOnSource: focus)
    }
}
