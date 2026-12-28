import Foundation
import UIKit
import XCTest
import zlib
@testable import Nuwa

/// Exercise the actual stored originals, SQLite tree, recall, projection and three SSE request
/// builders. The only remote state here is a synthetic, scoped file_id. No model is contacted.
class MediaMemoryWireCase: XCTestCase {
    fileprivate let owner = "fixture-owner"
    fileprivate let secret = "offline-fixture-token"
    fileprivate let protocols: [ApiProtocol] = [.openai, .anthropic, .gemini]

    fileprivate func context(_ api: ApiProtocol) -> AttachmentRequestContext {
        AttachmentRequestContext(apiProtocol: api, useAccount: false,
            baseURL: "https://request.\(api.rawValue).test.invalid", secret: secret, model: "fixture")
    }

    fileprivate func databaseURL() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("sessions.json")
    }

    fileprivate func save(_ bytes: Data, _ name: String, image: Bool = false) throws -> FileAttachment {
        let (file, stored) = try AttachmentStore.saveLocally(data: bytes, originalName: name, isImage: image)
        let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(stored, bytes)
        return file
    }

    // Minimal OOXML package, with real CRCs. Keep the only Word text marker inside the document.
    fileprivate func docx(_ text: String) throws -> Data {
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

    fileprivate struct BundleFiles {
        let tag: String
        let png: Data
        let pdf: Data
        let photo: FileAttachment
        let plain: FileAttachment
        let word: FileAttachment
        let paper: FileAttachment
        var all: [FileAttachment] { [photo, plain, word, paper] }
    }

    fileprivate func makeFiles(_ tag: String, color: UIColor, api: ApiProtocol) throws -> BundleFiles {
        let bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
        let png = UIGraphicsImageRenderer(bounds: bounds).pngData { renderer in
            renderer.cgContext.setFillColor(color.cgColor)
            renderer.fill(bounds)
        }
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 240, height: 90)).pdfData { ctx in
            ctx.beginPage()
            ("PAPER_\(tag)" as NSString).draw(at: CGPoint(x: 12, y: 22), withAttributes: nil)
        }
        let suffix = String(repeating: "后续对话应完整保留以下约束。", count: 6)
        let photo = try save(png, "same.png", image: true)
        let plain = try save(Data("PLAIN_\(tag) \(suffix)".utf8), "same.txt")
        var word = try save(docx("WORD_\(tag) \(suffix)"), "same.docx")
        var paper = try save(pdf, "same.pdf")
        XCTAssertTrue(try XCTUnwrap(AttachmentStore.readCompleteRuleOriginal(for: word)).contains("WORD_\(tag)"))
        if api != .gemini {
            word.serverId = "file-word-\(tag)"
            word.serverIdScope = context(api).scope
        }
        if api == .openai {
            paper.serverId = "file-paper-\(tag)"
            paper.serverIdScope = context(api).scope
        }
        return BundleFiles(tag: tag, png: png, pdf: pdf, photo: photo, plain: plain, word: word, paper: paper)
    }

    fileprivate func span(_ q: ChatMessage, _ a: ChatMessage, _ files: BundleFiles) -> CompactionSpan {
        CompactionSpan(id: UUID(), startMessageId: q.id, endMessageId: a.id,
            title: "摘要", summary: "SUMMARY_\(files.tag)", keywords: nil, editedByUser: nil,
            source: .manual, coveredRounds: 1, originalTokensEstimate: 500, summaryTokensEstimate: 20,
            model: nil, createdAt: Date(), updatedAt: Date(),
            docTypes: [files.plain.id: "rule_or_persona", files.word.id: "rule_or_persona", files.paper.id: "reference"])
    }

    fileprivate func reopen(_ chat: ChatSession, at url: URL, revision: UInt64 = 1) throws -> ChatSession {
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: url)
        try db.save([chat], revisions: [chat.id: revision], legacyURL: url)
        for q in chat.visibleMessages() where q.role == .user && q.files.contains(where: \.isImage) {
            try db.claimImages(q, session: chat.id, owner: owner, legacyURL: url)
        }
        let reader = ChatHistoryPersistence()
        XCTAssertEqual(try reader.load(legacyURL: url).map(\.id), [chat.id])
        let restored = try reader.loadSession(chat.id, revision: revision, legacyURL: url)
        XCTAssertEqual(restored.visibleMessages().map(\.id), chat.visibleMessages().map(\.id))
        XCTAssertEqual(restored.visibleMessages().flatMap(\.files), chat.visibleMessages().flatMap(\.files))
        XCTAssertEqual(restored.compactions?.map(\.id), chat.compactions?.map(\.id))
        return restored
    }

    fileprivate struct Wire {
        var images = [Data]()
        var papers = [Data]()
        var ids = [String]()
        var userText = ""
        var json = ""
        var omitted = 0
        var recalled = [String]()
    }

    fileprivate func capture(_ api: ApiProtocol, chat: ChatSession, url: URL, query: String,
                         role: String? = nil, viewer: String? = nil, current: [FileAttachment] = [],
                         shared: [ImageMemoryKey: FileAttachment] = [:], inlineOnly: Bool = false) async throws -> Wire {
        let identity = viewer ?? owner, sessionContext = context(api)
        let visible = chat.visibleMessages()
        let notes = try ChatHistoryPersistence().imageNotes(session: chat.id, owner: identity, character: role, legacyURL: url)
        let catalog = ImageMemory.catalog(session: chat.id, history: visible, owner: identity, character: role,
                                          notes: notes, shared: shared)
        let history = ImageMemoryPlan.excluding(catalog.blocked, from: visible)
        var question = ChatMessage(role: .user, content: query, files: current)
        let lookup = ImageMemory.lookup(catalog, history: history, compactions: chat.compactions, question: question,
                                        context: sessionContext, continuing: false)
        if let recalled = lookup.text { question.content = "\(recalled.blockText)\n\n\(query)" }
        let params = AIClient.StreamParams(
            history: history, compactions: chat.compactions, question: question, prefixReply: nil,
            useAccount: false, apiProtocol: api, baseUrl: sessionContext.baseURL, secret: secret,
            model: sessionContext.model, customSystemPrompt: role.map { "ROLE_\($0)" } ?? "",
            thinkingEnabled: false, searchEnabled: false, wantsTitle: false, latestReminder: nil,
            omitExtendedFor1M: true, rejectedFileIds: [], imageCap: 5, openAIForceInlineFallback: inlineOnly,
            imageMemory: lookup.plan
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureSSE.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let events = try await AIClient.$streamSession.withValue(session) {
            var all = [AIStreamEvent]()
            for try await event in AIClient.streamChat(params) { all.append(event) }
            return all
        }
        var wire = Wire()
        wire.recalled = lookup.plan?.hits.map { $0.file.id } ?? []
        for event in events {
            if case .historyAttachmentsOmitted(let count) = event { wire.omitted += count }
        }
        wire.json = try await AIClient.collectSummary(AsyncThrowingStream { stream in
            for event in events { stream.yield(event) }
            stream.finish()
        })
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(wire.json.utf8)) as? [String: Any])
        let turns = try XCTUnwrap((body["contents"] ?? body["messages"]) as? [[String: Any]])
        let users = turns.filter { $0["role"] as? String == "user" }
        let last = try XCTUnwrap(users.last)
        XCTAssertTrue(String(decoding: try JSONSerialization.data(withJSONObject: last), as: UTF8.self).contains(query))
        for turn in users {
            if let text = turn["content"] as? String { wire.userText += "\n" + text; continue }
            let parts = try XCTUnwrap((turn["parts"] ?? turn["content"]) as? [[String: Any]])
            for part in parts {
                if let text = part["text"] as? String { wire.userText += "\n" + text; continue }
                let source = (part["source"] ?? part["inlineData"] ?? part["file"]) as? [String: Any]
                if let id = (source?["file_id"] ?? part["file_id"]) as? String {
                    wire.ids.append(id)
                } else if let image = part["image_url"] as? [String: Any], let uri = image["url"] as? String {
                    let prefix = "data:image/png;base64,"
                    XCTAssertTrue(uri.hasPrefix(prefix))
                    wire.images.append(try XCTUnwrap(Data(base64Encoded: String(uri.dropFirst(prefix.count)))))
                } else {
                    let base64 = try XCTUnwrap(source?["data"] as? String)
                    let bytes = try XCTUnwrap(Data(base64Encoded: base64))
                    switch (source?["media_type"] ?? source?["mimeType"]) as? String {
                    case "image/png": wire.images.append(bytes)
                    case "application/pdf": wire.papers.append(bytes)
                    default: XCTFail("Unexpected media type in \(api.rawValue)")
                    }
                }
            }
        }
        if let role { XCTAssertTrue(wire.json.contains("ROLE_\(role)")) }
        return wire
    }

    fileprivate func checkBundle(_ wire: Wire, _ files: BundleFiles, api: ApiProtocol, compacted: Bool,
                             file: StaticString = #filePath, line: UInt = #line) {
        let detail = "\(api.rawValue), compacted=\(compacted), \(files.tag)"
        XCTAssertEqual(wire.recalled, [files.photo.id], detail, file: file, line: line)
        XCTAssertEqual(wire.images, [files.png], detail, file: file, line: line)
        XCTAssertEqual(wire.papers, api == .openai ? [] : [files.pdf], detail, file: file, line: line)
        var references = [String]()
        if !compacted && api != .gemini { references.append("file-word-\(files.tag)") }
        if api == .openai { references.append("file-paper-\(files.tag)") }
        XCTAssertEqual(wire.ids, references, detail, file: file, line: line)
        XCTAssertEqual(wire.omitted, api == .gemini && !compacted ? 1 : 0, detail, file: file, line: line)
        let text = wire.userText
        XCTAssertEqual(text.components(separatedBy: "PLAIN_\(files.tag)").count - 1, 1, detail, file: file, line: line)
        for marker in ["WORD_\(files.tag)", "SUMMARY_\(files.tag)"] {
            XCTAssertEqual(text.components(separatedBy: marker).count - 1, compacted ? 1 : 0, detail, file: file, line: line)
        }
    }

}

final class MediaMemoryAcceptanceTests: MediaMemoryWireCase {
    func testMixedOriginalsAfterReopenAndRuleCompactionOnThreeProtocols() async throws {
        for api in protocols {
            let files = try makeFiles("ORCHID", color: .blue, api: api)
            let url = databaseURL()
            let q = ChatMessage(role: .user, content: "请收好这张图和三份资料。", files: files.all)
            let a = ChatMessage(role: .assistant, content: "收到")
            var chat = ChatSession(messages: [q, a])
            chat.ensureTreeNormalized()
            chat = try reopen(chat, at: url)
            let query = "第一张图是什么颜色？"
            let original = try await capture(api, chat: chat, url: url, query: query)
            checkBundle(original, files, api: api, compacted: false)
            chat.compactions = [span(q, a, files)]
            chat = try reopen(chat, at: url, revision: 2)
            let compacted = try await capture(api, chat: chat, url: url, query: query)
            checkBundle(compacted, files, api: api, compacted: true)
        }
    }

    func testRoleBranchSwitchRestoresOnlySelectedSameNamedMediaAndSummary() async throws {
        let url = databaseURL()
        let first = try makeFiles("MAPLE", color: .red, api: .anthropic)
        let second = try makeFiles("OCEAN", color: .blue, api: .anthropic)
        XCTAssertEqual(first.all.map(\.name), second.all.map(\.name))
        XCTAssertNotEqual(first.png, second.png)
        XCTAssertNotEqual(first.pdf, second.pdf)
        let opening = ChatMessage(role: .assistant, content: "欢迎来到档案馆。")
        let qa = ChatMessage(role: .user, content: "收好图片和档案。", files: first.all)
        let aa = ChatMessage(role: .assistant, content: "已收到。")
        let qb = ChatMessage(role: .user, content: "收好图片和档案。", files: second.all)
        let ab = ChatMessage(role: .assistant, content: "已收到。")
        var chat = ChatSession(messages: [opening, qa, aa], compactions: [span(qa, aa, first)])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        chat.appendBranch(parentId: opening.id, newMessages: [qb, ab])
        chat.compactions?.append(span(qb, ab, second))
        for (index, item) in [(qb, second, first), (qa, first, second), (qb, second, first)].enumerated() {
            let (question, selected, other) = item
            chat.selectVersion(messageId: question.id)
            chat = try reopen(chat, at: url, revision: UInt64(index + 2))
            let wire = try await capture(.anthropic, chat: chat, url: url, query: "第一张图是什么颜色？", role: "Archivist")
            checkBundle(wire, selected, api: .anthropic, compacted: true)
            for prefix in ["PLAIN_", "WORD_", "SUMMARY_"] {
                XCTAssertFalse(wire.json.contains(prefix + other.tag))
            }
        }
    }

    func testCharacterGrantSharesOnlyImageThenRevokesItAfterReopen() async throws {
        let url = databaseURL()
        let files = try makeFiles("PRIVATE", color: .purple, api: .openai)
        var original = files.photo
        original.serverId = "file-source-only"
        original.serverIdScope = context(.openai).scope
        let q = ChatMessage(role: .user, content: "CAPTION_PRIVATE", files: [original, files.plain, files.word, files.paper])
        let a = ChatMessage(role: .assistant, content: "ANSWER_PRIVATE", reasoning: "THINKING_PRIVATE")
        var source = ChatSession(messages: [q, a], compactions: [span(q, a, files)])
        source.ensureTreeNormalized()
        source = try reopen(source, at: url)
        let destination = ChatSession(title: "destination")
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: url)
        try db.save([source, destination], revisions: [source.id: 1, destination.id: 1], legacyURL: url)
        let role = "Guide", query = "还记得银月森林那张图片吗？"
        XCTAssertTrue(ImageRecallRanker.mayNeedSharedSources(query, hasNewPicture: false))
        func localRow() throws -> ImageMemoryRow {
            let notes = try db.imageNotes(session: source.id, owner: owner, character: role, legacyURL: url)
            return try XCTUnwrap(ImageMemory.catalog(session: source.id, history: source.visibleMessages(), owner: owner,
                character: role, notes: notes).rows.first)
        }
        let row = try localRow()
        let shared = [row.id: try XCTUnwrap(ImageMemory.source(row.id, in: source.visibleMessages()))]
        // Even a stale source cache may not bypass the current SQLite grant.
        func send(viewer: String, character: String?, expected: Bool) async throws {
            let reader = ChatHistoryPersistence()
            _ = try reader.load(legacyURL: url)
            let reopened = try reader.loadSession(destination.id, revision: 1, legacyURL: url)
            let wire = try await capture(.openai, chat: reopened, url: url, query: query,
                role: character, viewer: viewer, shared: shared)
            XCTAssertEqual(wire.images, expected ? [files.png] : [])
            XCTAssertEqual(wire.recalled, expected ? [original.id] : [])
            XCTAssertTrue(wire.ids.isEmpty)
            XCTAssertTrue(wire.papers.isEmpty)
            XCTAssertEqual(wire.omitted, 0)
            for marker in ["CAPTION_PRIVATE", "ANSWER_PRIVATE", "THINKING_PRIVATE", "SUMMARY_PRIVATE",
                           "PLAIN_PRIVATE", "WORD_PRIVATE", "file-source-only", "same.pdf", "same.docx", "same.txt"] {
                XCTAssertFalse(wire.json.contains(marker), marker)
            }
        }
        try await send(viewer: owner, character: role, expected: false)
        try db.saveImageNote(row, owner: owner, character: role, alias: "银月森林", visibility: .character, legacyURL: url)
        try await send(viewer: owner, character: role, expected: true)
        try await send(viewer: owner, character: "Other", expected: false)
        try await send(viewer: owner, character: nil, expected: false)
        try await send(viewer: "different-owner", character: role, expected: false)
        try db.saveImageNote(try localRow(), owner: owner, character: role, alias: "", visibility: .off, legacyURL: url)
        try await send(viewer: owner, character: role, expected: false)
    }

    func testSameNamedCurrentImageAndPrivateHistoryAfterCompaction() async throws {
        let url = databaseURL()
        let old = try makeFiles("HIDDEN", color: .orange, api: .anthropic)
        let new = try makeFiles("CURRENT", color: .green, api: .anthropic)
        let privateDocuments = [old.plain, old.word, old.paper].map { file -> FileAttachment in
            var copy = file
            copy.excludeFromMemory = true
            return copy
        }
        let q = ChatMessage(role: .user, content: "收好资料。", files: [old.photo] + privateDocuments)
        let a = ChatMessage(role: .assistant, content: "明白。")
        var chat = ChatSession(messages: [q, a], compactions: [span(q, a, old)])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let oldOnly = try await capture(.anthropic, chat: chat, url: url, query: "第一张图是什么颜色？")
        XCTAssertEqual(oldOnly.images, [old.png])
        let current = try await capture(.anthropic, chat: chat, url: url, query: "这张图是什么颜色？", current: [new.photo])
        XCTAssertEqual(current.images, [new.png])
        XCTAssertTrue(current.recalled.isEmpty)
        let declined = try await capture(.anthropic, chat: chat, url: url, query: "不要看之前的图片。")
        let other = try await capture(.anthropic, chat: chat, url: url, query: "第一张图是什么颜色？", viewer: "other")
        XCTAssertTrue(declined.images.isEmpty)
        XCTAssertTrue(other.images.isEmpty)
        for wire in [oldOnly, current, declined, other] {
            XCTAssertTrue(wire.ids.isEmpty)
            XCTAssertTrue(wire.papers.isEmpty)
            XCTAssertFalse(wire.json.contains("PLAIN_HIDDEN"))
            XCTAssertFalse(wire.json.contains("WORD_HIDDEN"))
            XCTAssertEqual(wire.omitted, 0)
        }
    }

    func testInlineOnlyRetryReportsUnreadableHistoryAndRejectsCurrentWord() async throws {
        let url = databaseURL()
        let files = try makeFiles("INLINE", color: .cyan, api: .openai)
        let q = ChatMessage(role: .user, content: "请保留附件。", files: files.all)
        let a = ChatMessage(role: .assistant, content: "明白。")
        var chat = ChatSession(messages: [q, a])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let query = "请复述三份文档里的约定。"
        let original = try await capture(.openai, chat: chat, url: url, query: query, inlineOnly: true)
        XCTAssertEqual(original.omitted, 2)
        XCTAssertEqual(original.images, [files.png])
        XCTAssertTrue(original.ids.isEmpty)
        XCTAssertTrue(original.papers.isEmpty)
        XCTAssertTrue(original.userText.contains("PLAIN_INLINE"))
        XCTAssertFalse(original.userText.contains("WORD_INLINE"))
        chat.compactions = [span(q, a, files)]
        chat = try reopen(chat, at: url, revision: 2)
        let compacted = try await capture(.openai, chat: chat, url: url, query: query, inlineOnly: true)
        XCTAssertEqual(compacted.omitted, 1)
        XCTAssertTrue(compacted.ids.isEmpty)
        XCTAssertTrue(compacted.images.isEmpty)
        XCTAssertTrue(compacted.papers.isEmpty)
        XCTAssertTrue(compacted.userText.contains("PLAIN_INLINE"))
        XCTAssertTrue(compacted.userText.contains("WORD_INLINE"))
        for api in [ApiProtocol.openai, .gemini] {
            do {
                _ = try await capture(api, chat: chat, url: url, query: query, current: [files.word], inlineOnly: true)
                XCTFail("The current Word file must fail closed on \(api.rawValue)")
            } catch let error as AttachmentDeliveryError {
                XCTAssertEqual(error.fileName, files.word.name)
            }
        }
    }
}

/// A separate suite so that a reproducible defect remains visible in the test report.
/// A replacement keyed by attachment ID must not blank a second, unrelated rule with the same name.
final class MediaMemoryFindingTests: MediaMemoryWireCase {
    func testReplacingOneRuleByIDDoesNotRemoveDifferentSameNamedRule() async throws {
        for useDocx in [false, true] {
            let url = databaseURL()
            let ext = useDocx ? "docx" : "txt"
            func rule(_ text: String, name: String) throws -> FileAttachment {
                let body = text + " " + String(repeating: "请在整场对话中严格遵守这份独立约定。", count: 4)
                let data = try (useDocx ? docx(body) : Data(body.utf8))
                return try save(data, "\(name).\(ext)")
            }
            let old = try rule("COSTUME_OLD", name: "rules")
            let unrelated = try rule("SPEECH_UNCHANGED", name: "rules")
            let replacement = try rule("COSTUME_NEW", name: "wardrobe")
            XCTAssertNotEqual(old.id, unrelated.id)
            XCTAssertNotEqual(ContextCompaction.attachmentDedupKey(old), ContextCompaction.attachmentDedupKey(unrelated))
            let qa = ChatMessage(role: .user, content: "这里只约束服装。", files: [old])
            let qb = ChatMessage(role: .user, content: "这里另有独立的说话规则。", files: [unrelated])
            let qc = ChatMessage(role: .user, content: "仅替换第一轮的服装规则，第二轮的说话规则仍然有效。", files: [replacement])
            let answer = ChatMessage(role: .assistant, content: "明白。")
            var chat = ChatSession(messages: [
                qa, ChatMessage(role: .assistant, content: "明白。"),
                qb, ChatMessage(role: .assistant, content: "明白。"), qc, answer
            ])
            chat.ensureTreeNormalized()
            let rounds = ContextCompaction.contextRounds(in: chat.visibleMessages())
            XCTAssertEqual(rounds.count, 3)
            guard !rounds.isEmpty else { return }
            let target = ContextCompaction.buildTarget(rawSlice: rounds, startOffset: 0, previousSummaries: [])
            let transcript = ContextCompaction.formatTranscriptForCompaction(target,
                attachmentTextResolver: { AttachmentStore.readTextForCompaction(for: $0) })
            for token in [old.id, unrelated.id, replacement.id, "COSTUME_OLD", "SPEECH_UNCHANGED", "COSTUME_NEW"] {
                XCTAssertTrue(transcript.contains(token), "missing before classification: \(token)")
            }
            let query = "复述现行服装规则和说话规则。"
            var summary = CompactionSpan(id: UUID(), startMessageId: qa.id, endMessageId: answer.id,
                title: "角色约定", summary: "收到三份材料。", keywords: nil, editedByUser: nil, source: .manual,
                coveredRounds: 3, originalTokensEstimate: 500, summaryTokensEstimate: 20, model: nil,
                createdAt: Date(), updatedAt: Date())
            for replace in [false, true] {
                let classification = replace ? "rule_replace:\(old.id)" : "rule_or_persona"
                let modelOutput = """
                {"doc_types":{"\(old.id)":"rule_or_persona","\(unrelated.id)":"rule_or_persona","\(replacement.id)":"\(classification)"}}
                收到三份材料。
                """
                let parsed = ContextCompaction.parseSummaryAndKeywords(modelOutput)
                XCTAssertEqual(parsed.docTypes?[replacement.id], classification)
                summary.docTypes = parsed.docTypes
                summary.summary = parsed.summary
                chat.compactions = [summary]
                chat = try reopen(chat, at: url, revision: replace ? 2 : 1)
                let wire = try await capture(.openai, chat: chat, url: url, query: query, role: "Stylist")
                XCTAssertEqual(wire.omitted, 0)
                XCTAssertEqual(wire.userText.contains("COSTUME_OLD"), !replace, ext)
                XCTAssertTrue(wire.userText.contains("COSTUME_NEW"), ext)
                XCTAssertEqual(wire.userText.components(separatedBy: "SPEECH_UNCHANGED").count - 1, 1,
                    "\(ext) replace=\(replace): an ID-specific wardrobe update also removed the independent speech rule")
            }
        }
    }
}
