import Foundation
import UIKit
import XCTest
import zlib
@testable import Nuwa

/// Exercise the actual stored originals, SQLite tree, recall, projection and three SSE request
/// builders. The only remote state here is a synthetic, scoped file_id. No model is contacted.
final class MediaMemoryAcceptanceTests: XCTestCase {
    private let owner = "fixture-owner"
    private let secret = "offline-fixture-token"
    private let protocols: [ApiProtocol] = [.openai, .anthropic, .gemini]

    private func context(_ api: ApiProtocol) -> AttachmentRequestContext {
        AttachmentRequestContext(apiProtocol: api, useAccount: false,
            baseURL: "https://request.\(api.rawValue).test.invalid", secret: secret, model: "fixture")
    }

    private func databaseURL() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("sessions.json")
    }

    private func save(_ bytes: Data, _ name: String, image: Bool = false) throws -> FileAttachment {
        let (file, stored) = try AttachmentStore.saveLocally(data: bytes, originalName: name, isImage: image)
        let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(stored, bytes)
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

    private struct BundleFiles {
        let tag: String
        let png: Data
        let pdf: Data
        let photo: FileAttachment
        let plain: FileAttachment
        let word: FileAttachment
        let paper: FileAttachment
        var all: [FileAttachment] { [photo, plain, word, paper] }
    }

    private func makeFiles(_ tag: String, color: UIColor, api: ApiProtocol) throws -> BundleFiles {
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

    private func span(_ q: ChatMessage, _ a: ChatMessage, _ files: BundleFiles) -> CompactionSpan {
        CompactionSpan(id: UUID(), startMessageId: q.id, endMessageId: a.id,
            title: "摘要", summary: "SUMMARY_\(files.tag)", keywords: nil, editedByUser: nil,
            source: .manual, coveredRounds: 1, originalTokensEstimate: 500, summaryTokensEstimate: 20,
            model: nil, createdAt: Date(), updatedAt: Date(),
            docTypes: [files.plain.id: "rule_or_persona", files.word.id: "rule_or_persona", files.paper.id: "reference"])
    }

    private func reopen(_ chat: ChatSession, at url: URL, revision: UInt64 = 1) throws -> ChatSession {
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

    private struct Wire {
        var images = [Data]()
        var papers = [Data]()
        var ids = [String]()
        var userText = ""
        var json = ""
        var omitted = 0
        var recalled = [String]()
    }

    private func capture(_ api: ApiProtocol, chat: ChatSession, url: URL, query: String,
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

    private func checkBundle(_ wire: Wire, _ files: BundleFiles, api: ApiProtocol, compacted: Bool,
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
}
