import Foundation
import Combine
#if canImport(PDFKit)
import PDFKit
#endif

extension FixedRuleExtraction {
    /// A resend can have a fresh message ID, UUID filename and display name. Only a
    /// verified match of the authorized local bytes may suppress that new upload.
    static func alreadyCovered(_ source: FixedRuleSource, previous: [FileAttachment]) -> Bool {
        guard !source.files.isEmpty, !previous.isEmpty else { return false }
        let names = Set(source.files.compactMap(\.localFileName))
        guard !names.isEmpty else { return false }
        let index = AttachmentContentIndex(files: source.files + previous, comparingWith: names)
        let known = Set(previous.compactMap(index.verifiedKey))
        return source.files.allSatisfy { file in
            guard let key = index.verifiedKey(file) else { return false }
            return known.contains(key)
        }
    }

    struct Input {
        var prompt: String
        var originals: [FileAttachment]
    }

    /// Images use no text budget. If a document will not fit, preserve its original:
    /// a head/tail excerpt could omit a mandatory clause halfway through a rulebook.
    static func input(_ source: FixedRuleSource) throws -> Input {
        // Upload-time directions such as “just reply received” must not be learned as rules.
        // Captions are used for local eligibility and source revalidation only.
        var parts = [String]()
        var originals = [FileAttachment]()
        var remaining = 96 * 1024
        for (index, file) in source.files.enumerated() {
            try Task.checkCancellation()
            guard file.excludeFromMemory != true else { throw FixedMemoryError.changed }
            let label = "资料 \(index + 1) · " + String(file.name.prefix(150))
            if file.isImage {
                originals.append(file)
                parts.append(label + "（随附图片）")
            } else if remaining > 0, let text = documentText(file, limit: remaining), text.utf16.count <= remaining {
                parts.append(label + "（文档正文）\n" + text)
                remaining -= text.utf16.count
            } else {
                originals.append(file)
                parts.append(label + "（随附文档）")
            }
        }
        guard !parts.isEmpty, !source.files.isEmpty else { throw FixedMemoryError.unavailable }
        // The provider adapters place the user text after any binary blocks. Keep
        // the format example at the end of that turn, outside the source excerpts.
        parts.append("""
        以上是待判定的附件。仅根据附件本身判断，不能从上传动作或任务推测长期要求。普通文章、照片、故事段落没有规则时，返回 {"isRule":false,"rules":[]}。
        只输出 JSON。没有对照表时，仅返回 isRule 和 rules，写明具体的条件、做法、禁忌与例外。
        普通规则要逐条写清适用条件、人物身份和关系、物品归属与行为。保留专名及其具体含义，不要只列出必须出现的词，也不要猜测原文没有的设定。
        只有原文列出了至少两个可逐行对应的实际行名，才使用下面的表格格式。若各份材料各自提出一个要求，应合并成普通规则，禁止把要求、步骤或列名编成行名。
        如果多份材料都按相同编号或名称列明对应关系，它们通常分别规定不同的事项。必须一次提取完整，按以下格式返回。
        - rules 只写所有行共用的要求，简短，不要复述表格、例文和备忘。
        - keys 按顺序列出完整的行名。每个名称只出现一次。
        - columns 是数组。先列第一个附件的要求，再追加其他每份附件的要求，不要只提取第一份。每份列出对照关系的资料都应有至少一列。source 是从 1 开始的附件号。本次共有 \(source.files.count) 个附件。
        - 每列的 pattern 是一个完整短句，用 {值} 代表该列的原文。按资料的实际要求可写“以「{值}」开头”“以「{值}」结尾”“正文必须写出「{值}」”。区分句首、句末和句中。values 每项只写对应的原词，不附加说明。
        - 格式示意（不照抄）：{"isRule":true,"rules":["共用规则"],"keys":["编号甲","编号乙"],"columns":[{"source":1,"pattern":"称呼为「{值}」","values":["甲称","乙称"]},{"source":2,"pattern":"地点为「{值}」","values":["甲地","乙地"]}]}。
        - 超过 32 行、只有部分附件列明对照关系或不能完整列出时，不要返回 keys 和 columns，改在 rules 里说明完整规则和查找方法。
        最后检查所有附件。每个单独的约定都要保留，不能用其他列代替或只给第一列。逐列核对原字与对应顺序，再输出 JSON。
        """)
        return Input(prompt: parts.joined(separator: "\n\n"), originals: originals)
    }

    private static func documentText(_ file: FileAttachment, limit: Int) -> String? {
        #if canImport(PDFKit)
        if (file.name as NSString).pathExtension.lowercased() == "pdf" {
            guard let url = AttachmentStore.localURL(for: file),
                  let document = PDFDocument(url: url), !document.isLocked,
                  (1...60).contains(document.pageCount) else { return nil }
            var text = ""
            var available = limit
            for index in 0..<document.pageCount {
                guard !Task.isCancelled, let page = document.page(at: index)?.string,
                      !page.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      page.utf16.count <= available else { return nil }
                text += page + "\n"
                available -= page.utf16.count + 1
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        #endif
        return AttachmentStore.readCompleteRuleOriginal(for: file, maxChars: limit)
    }

    /// Only text events from a normally completed response are accepted. The client
    /// additionally rejects template/refusal, malformed and truncated provider streams.
    static func collect(_ events: AsyncThrowingStream<AIStreamEvent, Error>, expectedSourceCount: Int) async throws -> String? {
        var raw = "", finished = false
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .blockStart(_, let block):
                if case .text(_, let value, _, let template) = block {
                    guard !template else { throw FixedMemoryError.unavailable }
                    raw += value
                }
            case .textDelta(_, let value): raw += value
            case .messageDelta(let reason, _):
                if let reason {
                    guard reason == "end_turn" || reason == "stop" else { throw FixedMemoryError.unavailable }
                    finished = true
                }
            default: break
            }
            guard raw.utf8.count <= 32_768 else { throw FixedMemoryError.unavailable }
        }
        try Task.checkCancellation()
        guard finished else { throw FixedMemoryError.unavailable }
        return try parse(raw, expectedSourceCount: expectedSourceCount)
    }
}

@MainActor
final class FixedRuleController: ObservableObject {
    private struct Key: Hashable { let session: UUID; let source: UUID }
    private var tasks: [Key: Task<Void, Never>] = [:]
    private var last: Task<Void, Never>?
    @Published private(set) var running = Set<UUID>()
    @Published private(set) var notices: [UUID: String] = [:]

    func cancel(_ session: UUID? = nil) {
        for (key, task) in tasks where session == nil || session == key.session { task.cancel() }
        if let session { notices.removeValue(forKey: session) } else { notices.removeAll() }
    }

    /// No quota fallback, sponsored compaction channel, or chat-history replay is
    /// allowed for this request. It has no dependency on the live reply stream.
    func schedule(session: UUID, question: UUID, selected: FixedRuleSource? = nil,
                  route: ChatQuotaRoute, store: ChatStore, settings: SettingsStore) {
        let key = Key(session: session, source: question)
        let manual = selected != nil
        let scope = settings.imageDescriptionScope
        let role = store.studioStore.activeBinding(for: session)
        guard route.mode == settings.authMode, route.current(settings), !scope.isEmpty,
              settings.hasActiveCredential, manual || settings.automaticRuleExtraction,
              !store.importingHistory, tasks[key] == nil, tasks.count < 12 else { return }
        let previous = last
        let en = settings.locale == .enUS
        running.insert(session)
        notices.removeValue(forKey: session)
        let task = Task { @MainActor [weak store] in
            defer {
                tasks.removeValue(forKey: key)
                if !tasks.keys.contains(where: { $0.session == session }) { running.remove(session) }
                if tasks.isEmpty { last = nil }
            }
            await previous?.value
            guard let store else { return }
            @MainActor func valid() -> Bool {
                !Task.isCancelled && route.current(settings) && settings.imageDescriptionScope == scope &&
                    (manual || settings.automaticRuleExtraction) && !store.importingHistory &&
                    store.session(withId: session)?.hasLoadedMessages == true &&
                    store.studioStore.activeBinding(for: session) == role
            }
            guard valid() else { return }
            do {
                let entries = store.session(withId: session)?.fixedMemories ?? []
                guard entries.filter({ !$0.removed }).count < FixedMemory.maxVisible,
                      entries.reduce(0, { $0 + $1.activeLength }) < FixedMemory.maxActive else {
                    throw FixedMemoryError.capacity
                }
                guard let source = try await store.ruleSources(session: session, settings: settings, question: question).first,
                      selected == nil || selected?.messages == source.messages && selected?.files == source.files &&
                        selected?.captions == source.captions, valid() else { throw FixedMemoryError.changed }
                let read = Task.detached(priority: .utility) { try FixedRuleExtraction.input(source) }
                let input = try await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
                guard valid() else { return }
                let uploads = TemporaryImageUploads()
                defer { uploads.release() }
                var files = [FileAttachment]()
                for file in input.originals {
                    guard valid() else { return }
                    if AIClient.isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: route.context.scope) {
                        files.append(file)
                    } else {
                        files.append(try await uploads.prepare(file, route: route))
                    }
                }
                guard valid() else { return }
                var params = route.characterConfig.backgroundRequest(prompt: input.prompt, system: FixedRuleExtraction.system)
                params.requiresStudioFinish = true
                params.maxOutputTokens = 2_400
                params.question.files = files
                params.imageCap = files.filter(\.isImage).count
                if route.context.isOpenAI && AIClient.openAIFileCapability(for: route.context.baseURL) == .openaiNested {
                    params.openAIFileBlockStyle = .openaiNested
                }
                let output = try await FixedRuleExtraction.collect(AIClient.streamChat(params), expectedSourceCount: source.files.count)
                guard valid() else { return }
                guard let text = output else {
                    if manual { notices[session] = en ? "No lasting rules found." : "未发现需要长期遵守的规则。" }
                    return
                }
                // Re-read owner grants, source path, exclusions, and suppression markers
                // after the network call. Never write back an old session snapshot.
                let fresh = try await store.ruleSources(session: session, settings: settings, question: question)
                guard valid(), fresh.first == source else { throw FixedMemoryError.changed }
                try store.saveFixedMemory(source.entry(text), session: session)
                let saved = en ? "Rules saved to fixed memory." : "已将规则保存到固定记忆。"
                notices[session] = saved
                if store.activeSessionId == session { store.showToast(saved) }
            } catch {
                if valid(), manual || (error as? FixedMemoryError) != .changed {
                    notices[session] = ((error as? FixedMemoryError) ?? .unavailable).message(english: en)
                }
            }
        }
        tasks[key] = task
        last = task
    }
}

extension ChatStore {
    func ruleSources(session: UUID, settings: SettingsStore, question: UUID? = nil) async throws -> [FixedRuleSource] {
        guard let chat = self.session(withId: session), chat.hasLoadedMessages, !importingHistory else {
            throw FixedMemoryError.changed
        }
        let path = chat.visibleMessages()
        let entries = chat.fixedMemories ?? []
        var inspected = path
        var previous: [FileAttachment] = []
        var previousPath = [ChatMessage]()
        var later = ArraySlice<ChatMessage>()
        if let question {
            guard let index = path.lastIndex(where: { $0.id == question }), index + 1 < path.count else { return [] }
            // Only inspect the selected occurrence and the bounded preceding run of
            // uploads. Never send unrelated history or query cross-chat image grants.
            let start = max(0, index - 10)
            inspected = Array(path[start...(index + 1)])
            later = path.dropFirst(index + 2)
            // Compare only occurrences that backed a previous rule on this branch.
            // This also covers blank removal markers, without retaining their text.
            var anchors: [UUID: Set<String>] = [:]
            for entry in entries where entry.kind == .rule {
                for id in entry.sourceMessageIds { anchors[id, default: []].formUnion(entry.sourceFileIds) }
            }
            if !anchors.isEmpty {
                for i in path.indices where i + 1 < path.count {
                    let original = path[i]
                    guard let ids = anchors[original.id], original.role == .user,
                          !AttachmentHistoryIntent.excludesOriginals(in: original.content),
                          CharacterCreationService.isCompletedReplyForMemory(path[i + 1]) else { continue }
                    previous += original.files.filter { ids.contains($0.id) && $0.excludeFromMemory != true }
                    previousPath += [original, path[i + 1]]
                }
            }
        }
        let catalog = try await imageCatalog(session: session, history: inspected + previousPath, settings: settings,
            includeShared: false, checkAvailability: false)
        try Task.checkCancellation()
        let visible = inspected, subsequent = later
        let authorized = previous.filter { !$0.isImage || !catalog.blocked.contains(ImageMemoryPlan.key($0)) }
        let scan = Task.detached(priority: .utility) { () throws -> [FixedRuleSource] in
            if !subsequent.isEmpty,
               ContextCompaction.fixedRuleOverrides(history: Array(subsequent), query: "").last?.enabled == false {
                return []
            }
            let candidates = FixedRuleSource.candidates(in: visible, existing: entries, automatic: question, blocked: catalog.blocked)
            if let source = candidates.first, FixedRuleExtraction.alreadyCovered(source, previous: authorized) {
                throw FixedMemoryError.duplicate
            }
            return candidates
        }
        let result = try await withTaskCancellationHandler(operation: { try await scan.value }, onCancel: { scan.cancel() })
        try Task.checkCancellation()
        guard let latest = self.session(withId: session), latest.hasLoadedMessages,
              latest.fixedMemoriesUpdatedAt == chat.fixedMemoriesUpdatedAt,
              latest.rootMessageId == chat.rootMessageId, latest.messages == chat.messages else {
            throw FixedMemoryError.changed
        }
        return result
    }
}
