import Foundation

/// An ephemeral projection shared by upload negotiation, file-id recovery and all three wires.
/// Neither synthetic turns nor another chat's source transcript are ever persisted.
struct ImageMemoryPlan {
    struct Hit {
        let row: ImageMemoryRow
        var file: FileAttachment
        let caption: String
        let reply: String
    }

    var hits: [Hit]
    let blocked: Set<String>
    let focused: Bool
    let trim: Bool

    static func excluding(_ blocked: Set<String>, from history: [ChatMessage]) -> [ChatMessage] {
        guard !blocked.isEmpty else { return history }
        return history.map { message in
            guard message.role == .user, !message.files.isEmpty else { return message }
            var copy = message
            for i in copy.files.indices where copy.files[i].isImage && blocked.contains(key(copy.files[i])) {
                copy.files[i].excludeFromMemory = true
            }
            return copy
        }
    }

    static func key(_ file: FileAttachment) -> String {
        if let local = file.localFileName, !local.isEmpty {
            let digest = ContextCompaction.attachmentDedupKey(file)
            if let digest, digest.hasPrefix("hash:") { return digest }
            return "local:\(local)"
        }
        return !file.id.isEmpty ? "id:\(file.id)" : ContextCompaction.attachmentDedupKey(file) ?? ""
    }

    mutating func applyUploads(_ map: [AttachmentUploadKey: String], scope: String) {
        for index in hits.indices where hits[index].row.external {
            guard let id = map[AttachmentUploadKey(hits[index].file)] else { continue }
            hits[index].file.serverId = id
            hits[index].file.serverIdScope = scope
        }
    }

    func project(_ items: [ProjectedContextItem], history: [ChatMessage], current: [FileAttachment],
                 imageCap: Int, identities: AttachmentContentIndex = .init(),
                 confirmed: [Set<String>] = []) -> [ProjectedContextItem] {
        func content(_ file: FileAttachment) -> String { identities.key(file) ?? Self.key(file) }
        var originals = [UUID: ChatMessage]()
        var protected = Set<String>()
        var opening = [String: Int]()
        var openingRules = Set<String>()
        var index = 0
        let rule = #"规则|设定|角色卡|人物卡|世界观|人设|样式|参考图|\b(?:rule|persona|reference|character sheet)\b"#
        for m in history where m.role == .user {
            index += 1
            guard !m.files.isEmpty else { continue }
            originals[m.id] = m
            let text = String(m.content.prefix(1200))
            let hasRule = text.range(of: rule, options: [.regularExpression, .caseInsensitive]) != nil
            for file in m.files where file.isImage && file.excludeFromMemory != true && !blocked.contains(Self.key(file)) {
                let key = content(file)
                let isRule = hasRule || file.name.range(of: rule, options: [.regularExpression, .caseInsensitive]) != nil
                if index <= 3 && opening[key] == nil {
                    opening[key] = opening.count
                    if isRule { openingRules.insert(key) }
                }
                if isRule { protected.insert(key) }
            }
        }
        let active = items.compactMap { item -> UUID? in
            if case .round(let question, _) = item { return question.id }
            return nil
        }
        let keepInPlace = Set(focused ? Array(active.suffix(ContextCompaction.protectedTailRounds)) : active)
        let explicit = Set(hits.map { content($0.file) })
        let currentKeys = Set(current.filter(\.isImage).map(content))
        var carryKeys = Set<String>()
        var carries = [String]()
        for item in items.reversed() {
            guard case .compaction(_, let files) = item else { continue }
            for file in files.reversed() where file.isImage {
                let key = content(file)
                guard !explicit.contains(key), !blocked.contains(Self.key(file)), !currentKeys.contains(key),
                      carryKeys.insert(key).inserted else { continue }
                carries.append(key)
            }
        }
        func priority(_ key: String) -> Int {
            if openingRules.contains(key) { return 3 }
            if protected.contains(key) { return 2 }
            return opening[key] == nil ? 0 : 1
        }
        let restored = hits.filter { $0.row.external || !keepInPlace.contains($0.row.id.message) }
        let cap = max(0, min(AIClient.maxOpenAIInlineImages, imageCap) - current.filter(\.isImage).count - explicit.count)
        let carryCap = max(0, ContextCompaction.maxCarriedCompactionImages - restored.count)
        if trim && !focused && hits.isEmpty && !confirmed.isEmpty {
            // Reserve all existing rules first. Keep a confirmed group only if the
            // complete batch already survived selection and fits the same budget.
            var reserved = protected.intersection(carryKeys)
            for group in confirmed where group.isSubset(of: carryKeys) {
                let combined = reserved.union(group)
                if combined.count <= min(cap, carryCap) { reserved = combined }
            }
            protected.formUnion(reserved)
        }
        if trim || focused { carries.removeAll { !protected.contains($0) } }
        let selectedCarries = Set(carries.sorted { lhs, rhs in
            if priority(lhs) != priority(rhs) { return priority(lhs) > priority(rhs) }
            if openingRules.contains(lhs) { return (opening[lhs] ?? Int.max) < (opening[rhs] ?? Int.max) }
            return false
        }.prefix(min(cap, carryCap)))
        var recent = Set<String>()
        if !hits.isEmpty {
            for item in items.reversed() {
                guard case .round(let question, _) = item else { continue }
                for file in question.files.reversed() where file.isImage && recent.count < cap - selectedCarries.count {
                    let key = content(file)
                    if !blocked.contains(Self.key(file)), !explicit.contains(key), !currentKeys.contains(key),
                       !focused || protected.contains(key) { recent.insert(key) }
                }
            }
        }

        func label(_ text: String, _ group: [Hit]) -> String {
            guard let first = group.first else { return text }
            var parts: [String] = []
            if !first.row.external, first.row.round > 0 {
                let ordinals = group.map { "第\($0.row.ordinal)张" }.joined(separator: "、")
                parts.append("【历史图片 · 原对话第\(first.row.round)轮 · \(ordinals)】")
            }
            if !text.isEmpty { parts.append(text) }
            let labels = group.compactMap { hit -> String? in
                let row = hit.row
                if row.count > 1 {
                    return "原第 \(row.slot + 1) 张" + (row.alias.isEmpty ? "" : "「\(row.alias)」")
                }
                return row.alias.isEmpty || text.contains(row.alias) ? nil : row.alias
            }
            if !labels.isEmpty { parts.append("图片对应：" + labels.joined(separator: "、")) }
            return parts.joined(separator: "\n")
        }

        var output = [ProjectedContextItem]()
        var sent = Set(current.filter(\.isImage).map(AttachmentUploadKey.init))
        for item in items {
            switch item {
            case .compaction(let span, let carried):
                let files = carried.filter { file in
                    guard file.isImage else { return true }
                    return selectedCarries.contains(content(file)) && sent.insert(AttachmentUploadKey(file)).inserted
                }
                if !span.summary.isEmpty || !span.title.isEmpty || !files.isEmpty {
                    output.append(.compaction(span, carriedFiles: files))
                }
            case .round(var question, let reply):
                let group = hits.filter { !$0.row.external && $0.row.id.message == question.id }
                let hadFiles = !question.files.isEmpty
                let questionId = question.id
                question.files.removeAll { file in
                    guard file.isImage else { return false }
                    let key = content(file)
                    let source = Self.key(file)
                    if blocked.contains(source) || file.excludeFromMemory == true || sent.contains(AttachmentUploadKey(file))
                        || currentKeys.contains(key) { return true }
                    if explicit.contains(key) {
                        guard keepInPlace.contains(questionId), group.contains(where: { $0.file.id == file.id }) else { return true }
                    } else if (focused && !protected.contains(key)) || (!hits.isEmpty && !recent.contains(key)) {
                        return true
                    }
                    sent.insert(AttachmentUploadKey(file))
                    return false
                }
                if question.files.isEmpty, question.content.isEmpty, hadFiles {
                    question.content = group.isEmpty ? "（历史附件已省略）" : "（原图附在历史图片资料中）"
                } else if !group.isEmpty, keepInPlace.contains(question.id) {
                    question.content = label(question.content, group)
                }
                output.append(.round(question: question, reply: reply))
            }
        }

        var grouped = Set<UUID>()
        for hit in restored {
            let sourceID = hit.row.id.message
            let group: [Hit]
            if hit.row.external { group = [hit] }
            else {
                guard grouped.insert(sourceID).inserted else { continue }
                group = restored.filter { !$0.row.external && $0.row.id.message == sourceID }.sorted { $0.row.slot < $1.row.slot }
            }
            let files = group.compactMap { candidate -> FileAttachment? in
                let file: FileAttachment?
                if candidate.row.external { file = candidate.file }
                else {
                    // Refreshes on retry update the transcript snapshot, not the lookup hit.
                    file = originals[sourceID]?.files.first {
                        $0.id == candidate.file.id && $0.localFileName == candidate.file.localFileName && $0.isImage
                    }
                }
                guard let file, file.excludeFromMemory != true, !blocked.contains(Self.key(file)),
                      !currentKeys.contains(content(file)),
                      sent.insert(AttachmentUploadKey(file)).inserted else { return nil }
                return file
            }
            guard !files.isEmpty else { continue }
            let question = ChatMessage(id: hit.row.external ? UUID() : sourceID, role: .user,
                content: label(hit.caption, group), files: files)
            let answer = !hit.row.external && active.contains(sourceID) ? "已载入这段历史图片资料。" : hit.reply
            output.append(.round(question: question, reply: ChatMessage(role: .assistant, content: answer, status: .done)))
        }
        return output
    }
}

extension AIClient.StreamParams {
    var documentRequest: DocumentRecall {
        let context = AttachmentRequestContext(apiProtocol: apiProtocol, useAccount: useAccount,
            baseURL: baseUrl, secret: secret, model: model)
        let inline = context.isOpenAI && (openAIForceInlineFallback || AIClient.openAIFileCapability(for: baseUrl) == .unsupported)
        return DocumentRecall(query: originalDocumentQuery ?? question.content, context: context,
                              inlineOnly: inline, currentFiles: question.files)
    }

    func projectedItems(onDocumentOmitted: (() -> Void)? = nil,
                        onLongTermRules: (() -> Void)? = nil,
                        onFixedMemory: ((FixedMemory.Projection) -> Void)? = nil,
                        readRuleText: ((FileAttachment) -> String?)? = nil) -> [ProjectedContextItem] {
        ContextCompaction.projectContextItems(history: history, compactions: compactions,
            documentRequest: documentRequest, imageMemory: imageMemory, imageCap: imageCap,
            fixedMemories: fixedMemories, onFixedMemory: onFixedMemory,
            onLongTermRules: onLongTermRules, onDocumentOmitted: onDocumentOmitted, readRuleText: readRuleText)
    }
}
