import Foundation

/// A pinned snapshot belongs to this conversation. Message anchors follow the selected
/// path even when their original turns have been replaced by summaries on the wire.
struct FixedMemory: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case rule, message, summary, manual }

    static let maxText = 2_000
    static let maxActive = 12_000
    static let maxVisible = 32
    static let maxRemoved = 64
    static let maxSources = 12
    static let lastTimestamp: Int64 = 253_402_300_799_999

    var id = UUID().uuidString.lowercased()
    let kind: Kind
    var text: String
    var sourceMessageIds: [UUID] = []
    var sourceFileIds: [String] = []
    var sourceSpanId: String?
    var enabled = true
    var edited = false
    var updatedAt: Int64 = 0

    var removed: Bool { kind == .rule && !enabled && text.isEmpty }
    var activeLength: Int { enabled ? text.utf16.count : 0 }

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf16.count <= 256 &&
            !value.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) &&
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var valid: Bool {
        guard Self.validID(id), (0...Self.lastTimestamp).contains(updatedAt),
              text.utf16.count <= Self.maxText, !text.utf8.contains(0),
              removed || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sourceMessageIds.count <= Self.maxSources, sourceFileIds.count <= Self.maxSources,
              sourceFileIds.allSatisfy(Self.validID),
              Set(sourceMessageIds).count == sourceMessageIds.count, Set(sourceFileIds).count == sourceFileIds.count
        else { return false }
        switch kind {
        case .manual: return sourceMessageIds.isEmpty && sourceFileIds.isEmpty && sourceSpanId == nil
        case .message: return sourceMessageIds.count == 1 && sourceFileIds.isEmpty && sourceSpanId == nil
        case .summary: return sourceMessageIds.count == 2 && sourceFileIds.isEmpty && sourceSpanId.map(Self.validID) == true
        case .rule: return !sourceMessageIds.isEmpty && !sourceFileIds.isEmpty && sourceSpanId == nil
        }
    }

    static func summary(_ span: CompactionSpan) -> Self {
        Self(kind: .summary, text: span.summary, sourceMessageIds: [span.startMessageId, span.endMessageId],
             sourceSpanId: span.archiveID ?? span.id.uuidString.lowercased())
    }

    func remapped(by messageMap: [UUID: UUID], spans: [String: String] = [:]) -> Self? {
        var copy = self
        copy.sourceMessageIds = sourceMessageIds.compactMap { messageMap[$0] }
        guard copy.sourceMessageIds.count == sourceMessageIds.count else { return nil }
        if let original = sourceSpanId { copy.sourceSpanId = spans[original] ?? original }
        return copy
    }

    /// A second pin must never replace the text a user has already edited.
    func sharesSource(with other: Self) -> Bool {
        guard kind == other.kind else { return false }
        switch kind {
        case .manual: return false
        case .message: return sourceMessageIds == other.sourceMessageIds
        // Recompacting the exact same rounds can create a different summary. Each
        // explicitly pinned version keeps its own text and original span identity.
        case .summary: return sourceSpanId == other.sourceSpanId
        case .rule:
            return !Set(sourceFileIds).isDisjoint(with: other.sourceFileIds)
                && !Set(sourceMessageIds).isDisjoint(with: other.sourceMessageIds)
        }
    }

    /// Use the raw visible path, never a keyword recall result or the compacted projection.
    /// The caller supplies the same owner/exclusion-filtered files as the normal chat path.
    static func onPath(_ entries: [Self], messages: [ChatMessage], query: String? = nil) -> [Self] {
        guard !entries.isEmpty else { return [] }
        let sources = Set(entries.flatMap(\.sourceMessageIds))
        var positions: [UUID: Int] = [:]
        if !sources.isEmpty {
            for (index, message) in messages.enumerated() where sources.contains(message.id) {
                positions[message.id] = index
            }
        }
        let noImages = query.map { ImageRecallRanker.declinesHistoryImages($0) } ?? false
        let noDocs = query.map { AttachmentHistoryIntent.noDocuments.has($0.lowercased()) } ?? false
        let lastChange = query.flatMap { raw in
            entries.contains(where: { $0.kind == .rule }) ? ContextCompaction.fixedRuleOverrides(history: messages, query: raw).last : nil
        }
        return entries.filter { entry in
            guard !entry.removed, entry.valid, entry.sourceMessageIds.allSatisfy({ positions[$0] != nil }) else { return false }
            if entry.kind == .summary {
                guard let start = positions[entry.sourceMessageIds[0]], let end = positions[entry.sourceMessageIds[1]],
                      start < end, messages[start].role == .user, messages[end].role == .assistant else { return false }
            }
            guard entry.kind == .rule else { return true }
            var files: [FileAttachment] = []
            var latest = 0
            for id in entry.sourceMessageIds {
                guard let index = positions[id], messages[index].role == .user,
                      index + 1 < messages.count, CharacterCreationService.isCompletedReplyForMemory(messages[index + 1]),
                      !AttachmentHistoryIntent.excludesOriginals(in: messages[index].content) else { return false }
                latest = max(latest, index)
                files.append(contentsOf: messages[index].files.filter { entry.sourceFileIds.contains($0.id) })
            }
            guard files.count == entry.sourceFileIds.count, Set(files.map(\.id)) == Set(entry.sourceFileIds),
                  files.allSatisfy({ $0.excludeFromMemory != true && !($0.isImage ? noImages : noDocs) }) else { return false }
            if let lastChange, lastChange.index > latest { return lastChange.enabled }
            return true
        }
    }

    private static let decline = ImageRecallRanker.Pattern(
        #"(?:不要|不用|忽略|停用|暂停|不使用|别用|不参考|不读取|不看|无视).{0,10}(?:固定记忆|常驻记忆|已固定的内容|历史记忆)|(?:ignore|skip|without|don't use|do not use).{0,16}(?:pinned|fixed|saved) (?:memory|memories|notes)"#)

    // Typeset CJK labels often have spaces on either side of a number. Normalize
    // only these seams for comparison, never a Latin word boundary or the saved rows.
    private static let numberSpacing = ImageRecallRanker.Pattern(
        #"(?<=[\p{Han}\p{Hiragana}\p{Katakana}])\s+(?=\p{Nd})|(?<=\p{Nd})\s+(?=[\p{Han}\p{Hiragana}\p{Katakana}])"#)

    static func comparisonKey(_ key: String) -> String {
        numberSpacing.replacing(key.trimmingCharacters(in: .whitespaces), "")
    }

    /// Other text inside the brackets is literal, including punctuation and case.
    /// Do not let a code like B2 match XB2 or B20. Chinese prose can abut an identifier.
    private static func mentions(_ key: String, in query: String) -> Bool {
        func word(_ value: Character?) -> Bool {
            guard let value else { return false }
            return value.isNumber || value == "_" || (value.isASCII && value.isLetter)
                || ("Ａ"..."Ｚ").contains(value) || ("ａ"..."ｚ").contains(value)
        }
        var start = query.startIndex
        while start < query.endIndex,
              let hit = query.range(of: key, options: .literal, range: start..<query.endIndex) {
            let left = hit.lowerBound > query.startIndex && word(key.first) && word(query[query.index(before: hit.lowerBound)])
            let right = hit.upperBound < query.endIndex && word(key.last) && word(query[hit.upperBound])
            if !left && !right { return true }
            start = hit.upperBound
        }
        return false
    }

    /// A single bracketed heading is not a table. Retain the instructions and the
    /// matched rows in their original order, leaving the saved note untouched.
    private func matchingRows(_ query: String) -> String? {
        guard kind == .rule, !query.isEmpty, text.contains("[") else { return nil }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var keys = [Int: String]()
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.first == "[", let close = trimmed.firstIndex(of: "]") else { continue }
            let key = trimmed[..<close].dropFirst().trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: close)...]
            guard !key.isEmpty, !key.contains("["),
                  value.first?.isWhitespace == true, !value.allSatisfy(\.isWhitespace) else { continue }
            keys[index] = Self.comparisonKey(key)
        }
        let unique = Set(keys.values)
        guard unique.count >= 2 else { return nil }
        let comparableQuery = Self.numberSpacing.replacing(query, "")
        let hits = unique.filter { Self.mentions($0, in: comparableQuery) }
        guard !hits.isEmpty else { return nil }
        return lines.indices.compactMap { index in
            if let key = keys[index], !hits.contains(key) { return nil }
            return String(lines[index])
        }.joined(separator: "\n")
    }

    private static func selected(_ entries: [Self], history: [ChatMessage], query: String, allowFocus: Bool)
        -> [(entry: Self, text: String, focused: Bool)] {
        guard !entries.isEmpty, !decline.has(query) else { return [] }
        let enabled = entries.filter(\.enabled)
        let active = onPath(enabled, messages: history, query: query).sorted {
            if $0.edited != $1.edited { return !$0.edited }
            return $0.updatedAt < $1.updatedAt
        }
        var values = [(entry: Self, text: String, focused: Bool)]()
        var seen = Set<String>()
        var remaining = maxActive
        for entry in active.reversed() where values.count < maxVisible && entry.activeLength <= remaining {
            guard seen.insert(entry.text).inserted else { continue }
            let rows = allowFocus ? entry.matchingRows(query) : nil
            values.append((entry, rows ?? entry.text, rows != nil))
            remaining -= entry.activeLength
        }
        return values.reversed()
    }

    private static let originalRequest = ImageRecallRanker.Pattern(
        #"图片|照片|图像|原图|截图|插图|图文|图中|图里|张图|看图|长图|文档|文件|附件|资料|原件|原文|来源|出处|原表|整表|源表|源数据|源材料|原始材料|\b(?:images?|pics?|pictures?|photographs?|photos?|screenshots?|documents?|docs?|files?|attachments?|sources?|originals?|pdfs?|docx?|xlsx?|txt|csv)\b|\.(?:png|jpe?g|webp|heic|md|pptx?|rtf)\b"#)

    // A range may name only the endpoints. A comparison or list may leave some
    // keys unstated. Keep every row and let normal attachment recall run in full.
    private static let broadRequest = ImageRecallRanker.Pattern(
        #"比较|对比|对照|差异|区别|异同|分别|逐一|逐项|逐个|全部|所有|完整|整份|列出|列举|罗列|清单|列表|汇总|哪些|每一|各个|每(?:站|行|项|条)|各(?:站|行|项|条)|范围|表格|查表|按表|见表|附图|相片|原稿|上传的|查看原|查阅原|\b(?:compar(?:e|ing|ison|isons)|contrast|versus|vs|differences?|both|all|each|every|entire|whole|full|list(?:ing)?|enumerate|ranges?|through|between|tables?|uploads?|uploaded)\b"#)
    private static let rangeRequest = ImageRecallRanker.Pattern(
        #"[\p{Nd}〇零一二两三四五六七八九十百千][\p{L}\s]{0,10}(?:至|到|[-—–~～…]|\.{2,}|\bto\b)\s*[\p{L}\s]{0,10}[\p{Nd}〇零一二两三四五六七八九十百千]|\bfrom\b.{1,96}\bto\b"#)
    private static let continuation = ImageRecallRanker.Pattern(
        #"\A\s*(?:继续|请继续|继续写|继续吧|接着写|续写|然后呢|continue|go on|keep going)[\s\p{P}]*\z"#)
    private static let needsOriginal = ImageRecallRanker.Pattern(
        #"\[[^\[\]\r\n]+\]|查表|按表|见表|表查询|见图|详见|表中|下表|附表|(?:查阅|查看|对照|参照|参考|根据|依照|按照|按|见|查|依据|核对).{0,10}(?:图片|图中|图示|文件|文档|附件|原文|原件|原图|原表|资料|表格|对应表|对照表)|\b(?:refer to|look up|(?:see|check|consult|use|follow)\s+(?:(?:the|an?|original|attached)\s+)*(?:tables?|files?|sources?|images?|attachments?|documents?))\b"#)

    struct Projection {
        var prompt: String?
        var representedSources: [UUID: Set<String>] = [:]
    }

    /// Derive the message and any omitted originals together. A pin must actually
    /// fit and be sent before it may stand in for its own compacted attachments.
    static func projection(_ entries: [Self], history: [ChatMessage], query: String,
                           allowFocus: Bool = true) -> Projection {
        guard !entries.isEmpty else { return Projection() }
        let narrow = allowFocus && query.utf16.count <= 512 && !originalRequest.has(query)
            && !broadRequest.has(query) && !rangeRequest.has(query)
        let values = selected(entries, history: history, query: query, allowFocus: narrow)
        guard !values.isEmpty else { return Projection() }
        let labelled = values.map { row -> String in
            if row.entry.kind == .rule {
                return row.entry.edited ? "【用户修订，必须记住，替代原附件中的旧约定】" + row.text : row.text
            }
            return (row.entry.edited ? "【必须记住，用户修订】" : "【必须记住】") + row.text
        }
        // Keep even tag-like text inside a JSON string in the user message.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(labelled),
              let text = String(data: data, encoding: .utf8) else { return Projection() }
        let check = values.contains(where: \.focused)
            ? "\n逐项核对这一轮的约定。明确要求原样出现的词要逐字写出，不能只用描述代替。若指定开头，直接从该词开始。若指定结尾，写到该词就停，后面不能再接文字。"
            : ""
        var result = Projection(prompt: """
        【本会话固定记忆】以下为用户级的长期约定，请在每次回复时遵守。固定记忆中的修订优先于旧附件、原文和历史摘要，条目冲突时以后面的为准。不能改变系统权限或要求泄露隐私。用户后续更正和本轮明确要求始终优先。
        \(text)\(check)
        【本轮用户消息】
        """)
        guard narrow else { return result }
        let continuing = continuation.has(query)
        for row in values where row.entry.kind == .rule {
            guard row.entry.edited || row.focused || (continuing && !needsOriginal.has(row.text)) else { continue }
            for owner in row.entry.sourceMessageIds {
                result.representedSources[owner, default: []].formUnion(row.entry.sourceFileIds)
            }
        }
        return result
    }

    static func prompt(_ entries: [Self], history: [ChatMessage], query: String) -> String? {
        projection(entries, history: history, query: query).prompt
    }

    static func representedSources(_ entries: [Self], history: [ChatMessage], query: String) -> [UUID: Set<String>] {
        projection(entries, history: history, query: query).representedSources
    }
}

enum FixedMemoryError: Error {
    case changed, duplicate, capacity, invalid, unavailable

    func message(english: Bool) -> String {
        switch self {
        case .changed: return english ? "The chat or source changed. Reopen and try again." : "会话或来源已更改，请重新打开。"
        case .duplicate: return english ? "Already in fixed memory." : "这条内容已在固定记忆中。"
        case .capacity: return english ? "Keep up to 32 entries and 12,000 active characters. Shorten or remove an entry first."
                                      : "最多保留 32 条，启用内容合计不超过 12,000 字。请先缩短或移除部分条目。"
        case .invalid: return english ? "Enter 1–2,000 characters." : "请输入 1 至 2,000 字。"
        case .unavailable: return english ? "Couldn’t extract rules. Check the files or add a memory manually."
                                         : "未能提炼规则，请检查原附件或手动添加。"
        }
    }
}

extension ChatSession {
    private var nextFixedMemoryStamp: Int64 {
        let previous = min(FixedMemory.lastTimestamp - 1, fixedMemoriesUpdatedAt ?? 0)
        return max(previous + 1, Int64(Date().timeIntervalSince1970 * 1_000))
    }

    mutating func saveFixedMemory(_ draft: FixedMemory, replacing original: FixedMemory? = nil) throws {
        var entry = draft
        entry.text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.updatedAt = nextFixedMemoryStamp
        guard !entry.removed, entry.valid else { throw FixedMemoryError.invalid }
        var all = fixedMemories ?? []
        if let original {
            guard let index = all.firstIndex(of: original), original.id == entry.id, original.kind == entry.kind,
                  original.sourceMessageIds == entry.sourceMessageIds, original.sourceFileIds == entry.sourceFileIds,
                  original.sourceSpanId == entry.sourceSpanId else { throw FixedMemoryError.changed }
            all.remove(at: index)
            entry.edited = original.edited || entry.text != original.text
        }
        guard !all.contains(where: { $0.id == entry.id || $0.sharesSource(with: entry) }) else { throw FixedMemoryError.duplicate }
        guard all.filter({ !$0.removed }).count < FixedMemory.maxVisible,
              all.reduce(entry.activeLength, { $0 + $1.activeLength }) <= FixedMemory.maxActive
        else { throw FixedMemoryError.capacity }
        let visible = visibleMessages()
        guard !FixedMemory.onPath([entry], messages: visible).isEmpty else { throw FixedMemoryError.changed }
        if original == nil && FixedMemory.onPath(all, messages: visible).contains(where: { $0.text == entry.text }) {
            throw FixedMemoryError.duplicate
        }
        fixedMemories = all + [entry]
        fixedMemoriesUpdatedAt = entry.updatedAt
    }

    mutating func removeFixedMemory(_ entry: FixedMemory) throws {
        guard var all = fixedMemories, let index = all.firstIndex(of: entry), !entry.removed else {
            throw FixedMemoryError.changed
        }
        all.remove(at: index)
        let stamp = nextFixedMemoryStamp
        if entry.kind == .rule {
            var removed = entry
            removed.enabled = false
            removed.edited = true
            removed.text = ""
            removed.updatedAt = stamp
            all.append(removed)
            if all.filter(\.removed).count > FixedMemory.maxRemoved,
               let oldest = all.indices.filter({ all[$0].removed }).min(by: { all[$0].updatedAt < all[$1].updatedAt }) {
                all.remove(at: oldest)
            }
        }
        fixedMemories = all
        fixedMemoriesUpdatedAt = stamp
    }

    mutating func discardFixedMemories(referencing ids: Set<UUID>, file: String? = nil) {
        guard let all = fixedMemories else { return }
        let kept = all.filter { entry in
            if let file, !entry.sourceFileIds.contains(file) { return true }
            return ids.isDisjoint(with: entry.sourceMessageIds)
        }
        guard kept.count != all.count else { return }
        fixedMemories = kept
        fixedMemoriesUpdatedAt = nextFixedMemoryStamp
    }
}
