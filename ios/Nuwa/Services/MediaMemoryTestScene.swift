import CryptoKit
import SwiftUI
import UIKit
import zlib

private let mediaMemoryLaunchArgument = "-NUWA_UI_TEST_MEDIA_MEMORY"

/// Firebase runs the Release UI-test target. Only this explicit QA launch skips the normal stores.
struct MediaMemoryTestScene: View {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(mediaMemoryLaunchArgument) }
    @State private var started = false
    @State private var report: String?

    var body: some View {
        Text(verbatim: report ?? "Reading offline fixtures…")
            .font(.caption)
            .accessibilityIdentifier(report == nil ? "nuwa.media.running" : "nuwa.media.result")
            .task {
                guard !started else { return }
                started = true
                let arguments = ProcessInfo.processInfo.arguments
                report = await Task.detached(priority: .userInitiated) {
                    do {
                        let probe = try MediaMemoryProbe(arguments)
                        return try probe.run()
                    } catch {
                        return "Failed \(error)"
                    }
                }.value
            }
    }
}

private struct ProbeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A fresh SQLite directory per runner. AttachmentStore resolves flat filenames, so reserve
/// a UUID namespace there and never remove anything except this run's recorded files.
private final class MediaMemoryProbe {
    private static let process = UUID().uuidString
    private let id: String
    private let seeding: Bool
    private let root: URL
    private let db = ChatHistoryPersistence()
    private let context = AttachmentRequestContext(apiProtocol: .anthropic, useAccount: false,
        baseURL: "https://qa.test.invalid", secret: "offline", model: "fixture")
    private var history: URL { root.appendingPathComponent("sessions.json") }
    private var prefix: String { "qa-media-\(id)-" }
    private var originals = [URL]()

    init(_ args: [String]) throws {
        guard let i = args.firstIndex(of: mediaMemoryLaunchArgument), args.count > i + 2,
              let run = UUID(uuidString: args[i + 1]), ["seed", "verify"].contains(args[i + 2]),
              let parent = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { throw ProbeFailure("invalid launch arguments") }
        id = run.uuidString
        seeding = args[i + 2] == "seed"
        root = parent.appendingPathComponent("NuwaMediaQA-\(run.uuidString)", isDirectory: true)
    }

    func run() throws -> String {
        let fm = FileManager.default
        var keepForRelaunch = false
        let manifest = root.appendingPathComponent("files.json")
        if seeding {
            guard !fm.fileExists(atPath: root.path) else { throw ProbeFailure("duplicate run") }
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        } else {
            let names = try JSONDecoder().decode([String].self, from: Data(contentsOf: manifest))
            guard names.count == 36, names.allSatisfy({ $0.hasPrefix(prefix) && ($0 as NSString).lastPathComponent == $0 })
            else { throw ProbeFailure("invalid attachment manifest") }
            originals = names.map { AttachmentStore.filesDirectory.appendingPathComponent($0) }
        }
        defer {
            if !keepForRelaunch {
                for url in originals { try? fm.removeItem(at: url) }
                try? fm.removeItem(at: root)
            }
        }
        let catalog = try db.load(legacyURL: history)
        guard catalog.count == (seeding ? 0 : 2) else { throw ProbeFailure("catalog count \(catalog.count)") }
        var report = ["run": id, "process": Self.process, "phase": seeding ? "seed" : "verify"]
        var chats = [ChatSession]()
        for mode in ["ordinary", "Archivist"] {
            let chat: ChatSession
            if seeding {
                chat = try makeChat(mode)
                chats.append(chat)
            } else {
                guard let entry = catalog.first(where: { $0.title == mode }) else { throw ProbeFailure("lost \(mode)") }
                chat = try db.loadSession(entry.id, revision: 1, legacyURL: history)
            }
            let files = chat.visibleMessages().flatMap(\.files)
            let images = files.filter(\.isImage), docs = files.filter { !$0.isImage }
            guard images.count == 12, docs.count == 6, Set(files.map(\.id)).count == 18,
                  Set(files.compactMap(\.localFileName)).count == 18, let span = chat.compactions?.first
            else { throw ProbeFailure("\(mode) lost media or compaction") }

            // The test runner holds the independent, pre-save digest. The second launch must
            // derive the same bytes and identities from the selected projected turns alone.
            let requested = docs + [images[4]]
            let selected = try (seeding ? requested : verify(chat, requested: requested))
            var evidence = Data("\(chat.id) \(span.id)".utf8)
            for file in selected {
                let (name, bytes) = try original(file)
                evidence.append(Data("\(file.id) \(name) \(file.serverId ?? "") \(bytes.count) ".utf8))
                evidence.append(bytes)
            }
            report[mode] = Data(SHA256.hash(data: evidence)).base64EncodedString()
            report[mode + ".images"] = String(images.count)
            report[mode + ".selected"] = String(selected.count)
        }
        if seeding {
            let revisions = Dictionary(uniqueKeysWithValues: chats.map { ($0.id, UInt64(1)) })
            try db.save(chats, revisions: revisions, legacyURL: history)
            for chat in chats {
                for question in chat.visibleMessages() where question.role == .user && !question.files.isEmpty {
                    try db.claimImages(question, session: chat.id, owner: id, legacyURL: history)
                }
            }
            try JSONEncoder().encode(originals.map(\.lastPathComponent)).write(to: manifest, options: .atomic)
        }
        let data = try JSONEncoder().encode(report)
        keepForRelaunch = seeding
        return String(decoding: data, as: UTF8.self)
    }

    private func original(_ file: FileAttachment) throws -> (String, Data) {
        guard let url = AttachmentStore.localURL(for: file), url.lastPathComponent.hasPrefix(prefix),
              originals.contains(url) else { throw ProbeFailure("unowned original \(file.name)") }
        let bytes = try Data(contentsOf: url)
        guard !bytes.isEmpty, bytes.count == file.size else { throw ProbeFailure("bad size \(file.name)") }
        return (url.lastPathComponent, bytes)
    }

    private func save(_ bytes: Data, ext: String) throws -> FileAttachment {
        let name = "sample." + ext
        let local = prefix + UUID().uuidString + "." + ext
        let url = AttachmentStore.filesDirectory.appendingPathComponent(local)
        try bytes.write(to: url, options: .withoutOverwriting)
        originals.append(url)
        return FileAttachment(name: name, size: bytes.count, isImage: ext == "png",
            mimeType: AttachmentStore.inferMimeType(fileName: name, isImage: ext == "png"), localFileName: local)
    }

    private func makeChat(_ mode: String) throws -> ChatSession {
        var messages = [ChatMessage]()
        if mode == "Archivist" { messages.append(ChatMessage(role: .assistant, content: "欢迎来到资料室。")) }
        var types = [String: String]()
        for n in 1...30 {
            var files = [FileAttachment]()
            if n <= 12 {
                let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
                let png = UIGraphicsImageRenderer(bounds: rect).pngData { renderer in
                    let hue = CGFloat(n + (mode == "ordinary" ? 0 : 12)) / 25
                    renderer.cgContext.setFillColor(UIColor(hue: hue, saturation: 1, brightness: 1, alpha: 1).cgColor)
                    renderer.fill(rect)
                }
                files.append(try save(png, ext: "png"))
            }
            if n <= 2 {
                let tag = "\(mode)_\(n)"
                let suffix = String(repeating: "后续对话请保留这份资料。", count: 6)
                let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 240, height: 90)).pdfData { ctx in
                    ctx.beginPage()
                    ("PAPER_\(tag)" as NSString).draw(at: CGPoint(x: 4, y: 12), withAttributes: nil)
                }
                let text = try save(Data("PLAIN_\(tag) \(suffix)".utf8), ext: "txt")
                var word = try save(docx("WORD_\(tag) \(suffix)"), ext: "docx")
                // Synthetic upload receipt only. Nothing here invokes a transport or upload API.
                word.serverId = "file-word-" + tag
                word.serverIdScope = context.scope
                files += [text, word, try save(pdf, ext: "pdf")]
                for file in files where !file.isImage { types[file.id] = "reference" }
            }
            let prompt = "第\(n)次观察记录。" + String(repeating: "记录日期和地貌特征。", count: 5)
            messages.append(ChatMessage(role: .user, content: prompt, files: files))
            messages.append(ChatMessage(role: .assistant, content: "这一条观察记录已归档，等待下一份。"))
        }
        var chat = ChatSession(title: mode, messages: messages)
        chat.ensureTreeNormalized()
        guard let target = ContextCompaction.selectCompactionTarget(visibleMessages: chat.visibleMessages(),
            compactions: nil, source: .auto), target.startRoundNumber == 1, target.endRoundNumber >= 12,
            target.endRoundNumber <= 30 - ContextCompaction.protectedTailRounds
        else { throw ProbeFailure("\(mode) wrong auto-compaction range") }
        let transcript = ContextCompaction.formatTranscriptForCompaction(target,
            attachmentTextResolver: { AttachmentStore.readTextForCompaction(for: $0) })
        for n in 1...2 {
            for kind in ["PLAIN", "WORD"] where !transcript.contains("\(kind)_\(mode)_\(n)") {
                throw ProbeFailure("\(mode) missing \(kind) source in transcript round \(n)")
            }
        }
        let json = try JSONSerialization.data(withJSONObject: ["doc_types": types])
        let modelOutput = String(decoding: json, as: UTF8.self) + "\n观察资料已分类归档，后续逐项核对。"
        chat.compactions = [try ContextCompaction.validateSummary(modelOutput, target: target, source: .auto, model: context.model)]
        return chat
    }

    private func verify(_ chat: ChatSession, requested: [FileAttachment]) throws -> [FileAttachment] {
        let mode = chat.title, role = mode == "Archivist" ? mode : nil
        let visible = chat.visibleMessages()
        let rounds = ContextCompaction.contextRounds(in: visible)
        let active = ContextCompaction.resolveActiveCompactions(rounds: rounds, compactions: chat.compactions)
        let carried = ContextCompaction.selectCarriedAttachmentsBySpan(rounds: rounds, active: active).values.flatMap { $0 }
        let photos = carried.filter(\.isImage), docs = carried.filter { !$0.isImage }
        guard rounds.count == 30, active.count == 1, active.first?.span.docTypes?.count == 6,
              photos.count == 6, docs.count == 4, !photos.contains(requested[6]), !docs.contains(requested[0])
        else { throw ProbeFailure("\(mode) expected 30 rounds and carry of 6 photos / 4 documents") }

        let notes = try db.imageNotes(session: chat.id, owner: id, character: role, legacyURL: history)
        let catalog = ImageMemory.catalog(session: chat.id, history: visible, owner: id, character: role, notes: notes)
        let foreign = ImageMemory.catalog(session: chat.id, history: visible, owner: "other", character: role, notes: notes)
        guard notes.count == 12, catalog.rows.allSatisfy(\.available), catalog.rows.count == 12,
              foreign.rows.isEmpty, foreign.blocked.count == 12 else { throw ProbeFailure("\(mode) image ownership") }

        func request(_ query: String, prefix: String) -> AIClient.StreamParams {
            var question = ChatMessage(role: .user, content: query)
            let lookup = ImageMemory.lookup(catalog, history: visible, compactions: chat.compactions,
                question: question, context: context, continuing: false)
            question.content = prefix + "\n\n" + (lookup.text?.blockText ?? "") + "\n\n" + query
            return AIClient.StreamParams(history: visible, compactions: chat.compactions, question: question,
                prefixReply: nil, useAccount: false, apiProtocol: context.apiProtocol, baseUrl: context.baseURL,
                secret: "offline", model: context.model, customSystemPrompt: role ?? "", thinkingEnabled: false,
                searchEnabled: false, wantsTitle: false, latestReminder: nil, omitExtendedFor1M: true,
                rejectedFileIds: [], imageCap: 5, imageMemory: lookup.plan, originalDocumentQuery: query)
        }

        var selected = [FileAttachment]()
        for (i, wanted) in requested.enumerated() {
            let round = wanted.isImage ? 5 : i / 3 + 1
            let query = wanted.isImage ? "第五张图片是什么颜色？" : "请查第\(round)轮的 \(wanted.name)"
            let decoy = wanted.isImage ? "第一张图片" : "请查第\(3 - round)轮的 \(wanted.name)"
            let params = request(query, prefix: decoy)
            let detail = "\(mode) \(query)"
            if wanted.isImage, params.imageMemory?.hits.map(\.file) != [wanted] {
                throw ProbeFailure("\(detail) image lookup")
            }
            let label = wanted.isImage ? "原对话第5轮" : "原对话第\(round)轮第\(i % 3 + 1)份"
            let turn = try selectedTurn(params, wanted: wanted, label: label, detail: detail)
            if !wanted.isImage {
                // A second model-generated question must not replace the original user intent.
                let next = DirectorContext.synthesis(from: params, prompt: decoy, model: "synthesis")
                _ = try selectedTurn(next, wanted: wanted, label: label, detail: detail + " synthesis")
            }
            let file = try checkDelivery(turn, tag: "\(mode)_\(round)", detail: detail)
            selected.append(file)
        }

        // Losing the first upload's scope must not silently substitute the second same-named Word file.
        var stale = request("请查第一轮的 sample.docx", prefix: "请查第二轮的 sample.docx")
        guard let source = stale.history.firstIndex(where: { $0.id == rounds[0].question.id }),
              let index = stale.history[source].files.firstIndex(of: requested[1])
        else { throw ProbeFailure("\(mode) missing Word source") }
        stale.history[source].files[index].serverIdScope = "foreign"
        var omitted = 0
        let items = stale.projectedItems(onDocumentOmitted: { omitted += 1 },
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
        let staleFiles = items.flatMap { files($0) }
        guard omitted == 1, !staleFiles.contains(where: { $0.name == "sample.docx" })
        else { throw ProbeFailure("\(mode) stale Word ID or same-name substitution") }
        return selected
    }

    private func files(_ item: ProjectedContextItem) -> [FileAttachment] {
        switch item {
        case .round(let question, _): return question.files
        case .compaction(_, let files): return files
        }
    }

    private func selectedTurn(_ params: AIClient.StreamParams, wanted: FileAttachment,
                              label: String, detail: String) throws -> ChatMessage {
        var omitted = 0
        let items = params.projectedItems(onDocumentOmitted: { omitted += 1 },
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
        let sameName = items.flatMap { files($0) }.filter { $0.name == wanted.name }
        guard omitted == 0, sameName == [wanted],
              case .round(let question, _)? = items.last, question.files == [wanted], question.content.contains(label)
        else { throw ProbeFailure("\(detail) wrong projection, matches=\(sameName.count), omitted=\(omitted)") }
        return question
    }

    private func checkDelivery(_ turn: ChatMessage, tag: String, detail: String) throws -> FileAttachment {
        var budget = 5
        guard let file = turn.files.first,
              let wire = AIClient.buildAnthropicUserTurnDetails(turn, rejectedFileIds: [], currentScope: context.scope,
                allowInlineFallback: true, inlineImageBudget: &budget),
              wire.deliveredCount == 1, wire.deliveredFileIds == [file.id]
        else { throw ProbeFailure("\(detail) not delivered") }
        let (_, bytes) = try original(file)
        let content = wire.message["content"]
        let blocks = content as? [[String: Any]]
        let source = blocks?.first?["source"] as? [String: Any]
        switch file.name {
        case "sample.txt":
            guard let text = content as? String, text.contains("PLAIN_\(tag)"),
                  text.contains(String(decoding: bytes, as: UTF8.self)) else { throw ProbeFailure("\(detail) TXT body") }
        case "sample.docx":
            guard AttachmentStore.readCompleteRuleOriginal(for: file)?.contains("WORD_\(tag)") == true,
                  source?["file_id"] as? String == "file-word-\(tag)" else { throw ProbeFailure("\(detail) Word receipt") }
        case "sample.pdf", "sample.png":
            guard let encoded = source?["data"] as? String, Data(base64Encoded: encoded) == bytes,
                  source?["media_type"] as? String == (file.isImage ? "image/png" : "application/pdf")
            else { throw ProbeFailure("\(detail) inline bytes") }
        default: throw ProbeFailure("\(detail) unexpected filename")
        }
        return file
    }

    // Minimal OOXML package, with real CRCs. Keep the only Word text marker inside the document.
    private func docx(_ text: String) throws -> Data {
        let entries = [
            ("[Content_Types].xml", """
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
            <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
            </Types>
            """),
            ("_rels/.rels", """
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
            </Relationships>
            """),
            ("word/document.xml", """
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
            <w:body><w:p><w:r><w:t>\(text)</w:t></w:r></w:p></w:body></w:document>
            """)
        ]
        var bytes = Data(), directory = Data()
        for (path, xml) in entries {
            let name = Data(path.utf8), payload = Data(xml.utf8)
            let crc = payload.withUnsafeBytes { buffer in
                UInt32(crc32_z(0, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count))
            }
            var header = Data()
            header.appendZipLE(UInt16(20))
            header.append(Data(count: 8)) // flags, store, time, date
            header.appendZipLE(crc)
            header.appendZipLE(UInt32(payload.count))
            header.appendZipLE(UInt32(payload.count))
            header.appendZipLE(UInt16(name.count))
            header.appendZipLE(UInt16(0))
            directory.appendZipLE(UInt32(0x02014B50))
            directory.appendZipLE(UInt16(20))
            directory.append(header)
            directory.append(Data(count: 10))
            directory.appendZipLE(UInt32(bytes.count))
            directory.append(name)
            bytes.appendZipLE(UInt32(0x04034B50))
            bytes.append(header)
            bytes.append(name)
            bytes.append(payload)
        }
        let footer = try ArchiveZipDirectory.footer(count: UInt64(entries.count),
            size: UInt64(directory.count), offset: UInt64(bytes.count))
        return bytes + directory + footer
    }
}
