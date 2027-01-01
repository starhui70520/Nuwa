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

    fileprivate func makeFiles(_ tag: String, color: UIColor, api: ApiProtocol, stem: String = "same") throws -> BundleFiles {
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
        let photo = try save(png, "\(stem).png", image: true)
        let plain = try save(Data("PLAIN_\(tag) \(suffix)".utf8), "\(stem).txt")
        var word = try save(docx("WORD_\(tag) \(suffix)"), "\(stem).docx")
        var paper = try save(pdf, "\(stem).pdf")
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
            imageMemory: lookup.plan, originalDocumentQuery: query, fixedMemories: chat.fixedMemories ?? []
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

final class LongRuleMemoryTests: MediaMemoryWireCase {
    func testFixedRuleReadingKeepsMiddleClausesAndNeverClassifiesPartialText() throws {
        let part = String(repeating: "沿途景色", count: 3_400)
        let long = try save(Data((part + "MID_RULE_唯一通行条件" + part).utf8), "long.txt")
        let over = try save(Data(String(repeating: "超额正文", count: 25_000).utf8), "extra.txt")
        let q = ChatMessage(role: .user, content: "以后严格遵守。", files: [long, over])
        let source = try XCTUnwrap(FixedRuleSource.candidates(in: [q, ChatMessage(role: .assistant, content: "好")],
                                                             existing: [], automatic: q.id).first)
        let input = try FixedRuleExtraction.input(source)
        XCTAssertTrue(input.prompt.contains("MID_RULE_唯一通行条件"))
        XCTAssertFalse(input.prompt.contains("超额正文"))
        XCTAssertEqual(input.originals.map(\.id), [over.id])
    }

    func testFixedRuleResendsUseVerifiedBytesAndNeverOnlyTheFileName() async throws {
        let old = try save(Data("avoid chapter titles".utf8), "original.txt")
        let renamed = try save(Data("avoid chapter titles".utf8), "copy.txt")
        let other = try save(Data("allow chapter titles".utf8), "original.txt")
        let q = ChatMessage(role: .user, content: "请收下。", files: [renamed])
        let source = try XCTUnwrap(FixedRuleSource.candidates(in: [q, ChatMessage(role: .assistant, content: "好")],
                                                             existing: [], automatic: q.id).first)
        let result = await Task.detached {
            [FixedRuleExtraction.alreadyCovered(source, previous: [old]),
             FixedRuleExtraction.alreadyCovered(source, previous: [other])]
        }.value
        XCTAssertEqual(result, [true, false])
    }

    func testFixedRulesUseActualDocumentAndImageButOnlyCurrentUserPrivilegeAfterCompaction() async throws {
        for api in protocols {
            let files = try makeFiles("FIXED", color: .orange, api: api)
            let q = ChatMessage(role: .user, content: "请收下。", files: [files.photo, files.plain, files.word])
            let a = ChatMessage(role: .assistant, content: "收到了。", reasoning: "THOUGHT_NOT_FOR_EXTRACTION")
            let path = [q, a]
            let source = try XCTUnwrap(FixedRuleSource.candidates(in: path, existing: [], automatic: q.id).first)
            let input = try FixedRuleExtraction.input(source)
            XCTAssertEqual(input.originals, [files.photo])
            XCTAssertTrue(input.prompt.contains("PLAIN_FIXED"))
            XCTAssertTrue(input.prompt.contains("WORD_FIXED"))
            let boundary = try XCTUnwrap(input.prompt.range(of: "以上是待判定的附件。"))
            XCTAssertTrue(input.prompt[..<boundary.lowerBound].contains("WORD_FIXED"))
            XCTAssertTrue(input.prompt.contains("本次共有 3 个附件。"))
            XCTAssertTrue(input.prompt.hasSuffix("逐列核对原字与对应顺序，再输出 JSON。"))
            XCTAssertFalse(input.prompt.contains("THOUGHT_NOT_FOR_EXTRACTION"))
            XCTAssertFalse(input.prompt.contains(a.content))
            var chat = ChatSession(messages: path, compactions: [summary(q, a, rounds: 1, index: 1)])
            chat.ensureTreeNormalized()
            try chat.saveFixedMemory(source.entry("FIXED_INITIAL"))
            let original = try XCTUnwrap(chat.fixedMemories?.first)
            var changed = original
            changed.text = "FIXED_EDITED_RULE_303"
            try chat.saveFixedMemory(changed, replacing: original)
            let url = databaseURL()
            chat = try reopen(chat, at: url)
            for role: String? in [nil, "reader"] {
                let wire = try await capture(api, chat: chat, url: url, query: "LATEST_REQUEST", role: role)
                XCTAssertEqual(wire.json.components(separatedBy: changed.text).count - 1, 1, api.rawValue)
                XCTAssertTrue(wire.userText.contains(changed.text), api.rawValue)
                XCTAssertFalse(wire.json.contains(original.text), api.rawValue)
                XCTAssertTrue(wire.userText.hasSuffix("LATEST_REQUEST"))
                let foreign = try await capture(api, chat: chat, url: url, query: "LATEST_REQUEST", role: role, viewer: "other")
                XCTAssertFalse(foreign.json.contains(changed.text), api.rawValue)
            }
        }
    }

    func testBatchIndexResolvesLegacyBasenamesAndRechecksReplacedFiles() async throws {
        let data = Data("same-size-A".utf8)
        let a = try save(data, "first.txt")
        let b = try save(data, "second.txt")
        let path = try XCTUnwrap(AttachmentStore.localURL(for: b))
        XCTAssertNotEqual(AttachmentStore.localURL(for: a), path)
        var legacy = b
        legacy.localFileName = "/old/documents/" + path.lastPathComponent
        XCTAssertEqual(AttachmentStore.localURL(for: legacy), path)
        for name in ["..", " . ", "", "/old/.."] {
            var invalid = a
            invalid.localFileName = name
            XCTAssertNil(AttachmentStore.localURL(for: invalid))
            XCTAssertNil(AttachmentContentIndex(files: [a, invalid]).verifiedKey(invalid))
        }
        let pair = [a, legacy]
        let before = await Task.detached { AttachmentContentIndex(files: pair) }.value
        XCTAssertEqual(try XCTUnwrap(before.verifiedKey(a)), try XCTUnwrap(before.verifiedKey(legacy)))
        try Data("same-size-B".utf8).write(to: path, options: .atomic)
        let after = await Task.detached { AttachmentContentIndex(files: pair) }.value
        XCTAssertNotEqual(try XCTUnwrap(after.verifiedKey(a)), try XCTUnwrap(after.verifiedKey(legacy)))
        try FileManager.default.removeItem(at: path)
        let missing = await Task.detached { AttachmentContentIndex(files: pair) }.value
        XCTAssertNil(missing.verifiedKey(legacy))
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: try XCTUnwrap(AttachmentStore.localURL(for: a)))
        let symbolic = await Task.detached { AttachmentContentIndex(files: pair) }.value
        XCTAssertNil(symbolic.verifiedKey(legacy))
    }

    private func summary(_ first: ChatMessage, _ last: ChatMessage, rounds: Int, index: Int,
                         types: [String: String]? = nil) -> CompactionSpan {
        let edited = index == 59
        let body = edited ? "  ### 0. 手工补充\n- 共同约束\n\n  保留缩进与结尾  " : "BODY_\(index)_END"
        return CompactionSpan(id: UUID(), startMessageId: first.id, endMessageId: last.id,
            title: "CHAPTER_\(index)_END", summary: body, editedByUser: edited, source: .manual,
            coveredRounds: rounds, originalTokensEstimate: 800, summaryTokensEstimate: 12,
            model: nil, createdAt: Date(), updatedAt: Date(), docTypes: types)
    }

    private func files(in items: [ProjectedContextItem]) -> [FileAttachment] {
        items.flatMap { item -> [FileAttachment] in
            switch item {
            case .compaction(_, let carried): return carried
            case .round(let question, _): return question.files
            }
        }
    }

    func testLookupRowsOmitOnlyMatchedCompactedOriginalsAcrossUploadsAndEveryWire() async throws {
        let url = databaseURL()
        let material = try makeFiles("KEYED", color: .orange, api: .anthropic)
        let unrelated = try makeFiles("OTHER", color: .blue, api: .anthropic)
        let originals = [material.photo, material.plain, material.word]
        let q = ChatMessage(role: .user, content: "请每轮长期遵守这组图片和文档规则。", files: originals + [unrelated.plain])
        let a = ChatMessage(role: .assistant, content: "了解。")
        let types = [material.plain.id: "rule_or_persona", material.word.id: "rule_or_persona",
                     unrelated.plain.id: "rule_or_persona"]
        let span = summary(q, a, rounds: 1, index: 0, types: types)
        var chat = ChatSession(messages: [q, a], compactions: [span])
        chat.ensureTreeNormalized()
        let table = "按代号使用颜色和图案。\n[B2] 青｜月\n[B20] 朱｜日"
        try chat.saveFixedMemory(FixedMemory(kind: .rule, text: table, sourceMessageIds: [q.id],
                                              sourceFileIds: originals.map(\.id)))
        chat = try reopen(chat, at: url)
        let path = chat.visibleMessages()
        let query = "执行 B20。"
        let request = DocumentRecall(query: query, context: context(.anthropic), preparingUpload: true)
        let prepared = await ContextCompaction.deliveryProjection(history: path, compactions: [span],
            request: request, imageMemory: nil, fixedMemories: chat.fixedMemories ?? [])
        XCTAssertTrue(files(in: prepared.items).isEmpty)
        let recent = await ContextCompaction.deliveryProjection(history: path, compactions: nil,
            request: request, imageMemory: nil, fixedMemories: chat.fixedMemories ?? [])
        XCTAssertEqual(files(in: recent.items).map(\.id), q.files.map(\.id))
        for api in protocols {
            let wire = try await capture(api, chat: chat, url: url, query: query, role: "reader")
            XCTAssertTrue(wire.userText.hasSuffix(query))
            XCTAssertTrue(wire.userText.contains("按代号使用颜色和图案。"))
            XCTAssertTrue(wire.userText.contains("朱｜日"))
            XCTAssertFalse(wire.userText.contains("青｜月"))
            XCTAssertTrue(wire.userText.contains("PLAIN_OTHER"))
            XCTAssertFalse(wire.userText.contains("PLAIN_KEYED"))
            XCTAssertFalse(wire.userText.contains("WORD_KEYED"))
            XCTAssertTrue(wire.images.isEmpty)
            XCTAssertTrue(wire.ids.isEmpty)
            let requested = try await capture(api, chat: chat, url: url, query: "B20，请核对原件。")
            XCTAssertTrue(requested.userText.contains("PLAIN_KEYED"))
            XCTAssertTrue(requested.userText.contains("WORD_KEYED"))
            XCTAssertTrue(requested.userText.contains("青｜月"))
            let uploaded = try await capture(api, chat: chat, url: url, query: query, current: [unrelated.photo])
            XCTAssertTrue(uploaded.userText.contains("青｜月"))
            XCTAssertTrue(uploaded.userText.contains("PLAIN_KEYED"))
            XCTAssertTrue(uploaded.userText.contains("WORD_KEYED"))
            XCTAssertTrue(uploaded.images.contains(unrelated.png))
        }
        XCTAssertEqual(chat.visibleMessages(), path)
        XCTAssertEqual(chat.fixedMemories?.first?.text, table)
    }

    func testRevisionReplacesTheCompactedFourFileRuleOnEveryWireInBothModes() async throws {
        let url = databaseURL()
        let first = try makeFiles("REVISED", color: .orange, api: .anthropic)
        let second = try makeFiles("KEEP", color: .blue, api: .anthropic)
        let originals = [first.photo, second.photo, first.plain, first.word]
        let q = ChatMessage(role: .user, content: "请每轮长期遵守这组图片和文档规则。", files: originals + [second.plain])
        let a = ChatMessage(role: .assistant, content: "了解。")
        let types = [first.plain.id: "rule_or_persona", first.word.id: "rule_or_persona", second.plain.id: "rule_or_persona"]
        let span = summary(q, a, rounds: 1, index: 0, types: types)
        var chat = ChatSession(messages: [q, a], compactions: [span])
        chat.ensureTreeNormalized()
        try chat.saveFixedMemory(FixedMemory(kind: .rule, text: "[A1] 旧结尾\n[A2] 旧落款", sourceMessageIds: [q.id],
                                              sourceFileIds: originals.map(\.id)))
        let original = try XCTUnwrap(chat.fixedMemories?.first)
        var edit = original
        edit.text = "每次都以「月白」收尾。"
        try chat.saveFixedMemory(edit, replacing: original)
        try chat.saveFixedMemory(FixedMemory(kind: .manual, text: "保留称呼。"))
        chat = try reopen(chat, at: url)
        let query = "讲讲下一段旅程。"
        let request = DocumentRecall(query: query, context: context(.anthropic), preparingUpload: true)
        let history = chat.visibleMessages()
        let compacted = await ContextCompaction.deliveryProjection(history: history, compactions: [span],
            request: request, imageMemory: nil, fixedMemories: chat.fixedMemories ?? [])
        XCTAssertTrue(files(in: compacted.items).isEmpty)
        let recent = await ContextCompaction.deliveryProjection(history: history, compactions: nil,
            request: request, imageMemory: nil, fixedMemories: chat.fixedMemories ?? [])
        XCTAssertEqual(files(in: recent.items).map(\.id), q.files.map(\.id))
        for api in protocols {
            for role: String? in [nil, "reader"] {
                let wire = try await capture(api, chat: chat, url: url, query: query, role: role)
                XCTAssertTrue(wire.userText.hasSuffix(query))
                XCTAssertTrue(wire.userText.contains("用户修订") && wire.userText.contains(edit.text))
                XCTAssertTrue(wire.userText.contains("【必须记住】保留称呼。"))
                XCTAssertTrue(wire.userText.contains("PLAIN_KEEP"))
                XCTAssertFalse(wire.userText.contains("PLAIN_REVISED") || wire.userText.contains("WORD_REVISED"))
                XCTAssertTrue(wire.images.isEmpty && wire.ids.isEmpty)
            }
            let explicit = try await capture(api, chat: chat, url: url, query: "请核对原件。")
            XCTAssertTrue(explicit.userText.contains("PLAIN_REVISED"))
            XCTAssertTrue(explicit.userText.contains("WORD_REVISED"))
        }
        XCTAssertEqual(chat.visibleMessages(), history)
    }

    func testThreeThousandRoundsResentRuleOriginalsAndAll120SummariesOnEachWire() async throws {
        let url = databaseURL()
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 940)
        let photos = [UIColor.blue, .orange].map { color in
            UIGraphicsImageRenderer(bounds: bounds).pngData { ctx in
                ctx.cgContext.setFillColor(color.cgColor)
                ctx.fill(bounds)
                for line in 0..<35 {
                    ("Rule \(line)" as NSString).draw(at: CGPoint(x: 12, y: CGFloat(20 + 25 * line)), withAttributes: nil)
                }
            }
        }
        let docs = ["A", "B"].map { tag in
            Data(("START_\(tag)" + String(repeating: "按约定保留格式。", count: 660) + "END_\(tag)").utf8)
        }
        var messages = [ChatMessage]()
        var uploads = [[FileAttachment]]()
        for round in 1...3000 {
            var originals = [FileAttachment]()
            if [1, 2993, 2996, 2999].contains(round) {
                for photo in photos { originals.append(try save(photo, "same.png", image: true)) }
                for doc in docs { originals.append(try save(doc, "same.txt")) }
                uploads.append(originals)
            }
            let caption = round == 1 ? "请在今后每轮长期遵守这些图片和文档里的规则。" : "问题 \(round)"
            messages.append(ChatMessage(role: .user, content: caption, files: originals))
            messages.append(ChatMessage(role: .assistant, content: "回答 \(round)"))
        }
        XCTAssertEqual(Set(uploads.flatMap { $0 }.compactMap(\.localFileName)).count, 16)
        let types = Dictionary(uniqueKeysWithValues: uploads[0].suffix(2).map { ($0.id, "rule_or_persona") })
        var spans = [CompactionSpan]()
        for offset in stride(from: 0, to: 2992, by: 25) {
            let end = min(2992, offset + 25)
            spans.append(summary(messages[2 * offset], messages[2 * end - 1], rounds: end - offset,
                                 index: spans.count, types: offset == 0 ? types : nil))
        }
        XCTAssertEqual(spans.count, 120)
        var chat = ChatSession(messages: messages, compactions: spans)
        chat.ensureTreeNormalized()
        let pinned = FixedMemory(kind: .rule, text: "FIXED_RULE_AFTER_3000", sourceMessageIds: [messages[0].id],
                                 sourceFileIds: uploads[0].map(\.id))
        try chat.saveFixedMemory(pinned)
        chat = try reopen(chat, at: url)
        // Exercise resend deduplication, independent of the plain-note shortcut
        // for a bare continuation such as “继续。”.
        let query = "请接着讲述。"
        let request = DocumentRecall(query: query, context: context(.anthropic), preparingUpload: true)
        let prepared = await ContextCompaction.deliveryProjection(history: chat.visibleMessages(),
            compactions: chat.compactions, request: request, imageMemory: nil, fixedMemories: chat.fixedMemories ?? [])
        XCTAssertEqual(files(in: prepared.items), uploads[3])
        XCTAssertEqual(prepared.items.count, 128)
        XCTAssertEqual(ContextCompaction.groupedForWire(prepared.items).count, 9)
        for api in protocols {
            let wire = try await capture(api, chat: chat, url: url, query: query)
            XCTAssertEqual(wire.images, photos, api.rawValue)
            XCTAssertEqual(wire.omitted, 0, api.rawValue)
            for doc in docs {
                XCTAssertEqual(wire.userText.components(separatedBy: String(decoding: doc, as: UTF8.self)).count - 1, 1)
            }
            XCTAssertEqual(wire.userText.components(separatedBy: "【历史规则提醒】").count - 1, 1)
            XCTAssertEqual(wire.userText.components(separatedBy: pinned.text).count - 1, 1)
            XCTAssertEqual(wire.userText.components(separatedBy: "<context_memory ").count - 1, 120)
            XCTAssertEqual(wire.json.components(separatedBy: "已载入此前记忆").count - 1, 1)
            var remaining = wire.userText[...]
            for span in spans {
                let title = try XCTUnwrap(remaining.range(of: span.title))
                let body = try XCTUnwrap(remaining[title.upperBound...].range(of: span.summary))
                remaining = remaining[body.upperBound...]
            }
            XCTAssertTrue(remaining.contains("问题 2993"))
            XCTAssertTrue(remaining.contains("问题 3000"))
            XCTAssertTrue(remaining.hasSuffix(query))
        }
        XCTAssertEqual(chat.visibleMessages().flatMap(\.files), uploads.flatMap { $0 })
        XCTAssertEqual(chat.compactions?.map(\.summary), spans.map(\.summary))
    }

    func testRenamedCurrentCopiesSuppressOnlyMatchingAnchorsAndPreserveIntentionalMultiplicity() async throws {
        let url = databaseURL()
        let first = try makeFiles("RULE_FIRST", color: .red, api: .anthropic)
        let second = try makeFiles("RULE_OTHER", color: .green, api: .anthropic)
        let q = ChatMessage(role: .user, content: "请查收资料。", files: [first.photo, first.plain, second.plain])
        let a = ChatMessage(role: .assistant, content: "收到。")
        let types = [first.plain.id: "rule_or_persona", second.plain.id: "rule_or_persona"]
        let span = summary(q, a, rounds: 1, index: 1, types: types)
        var chat = ChatSession(messages: [q, a], compactions: [span])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let bytes = try Data(contentsOf: XCTUnwrap(AttachmentStore.localURL(for: first.plain)))
        let current = try [save(first.png, "photo-a.png", image: true), save(first.png, "photo-b.png", image: true),
                           save(bytes, "renamed-a.txt"), save(bytes, "renamed-b.txt")]
        for api in protocols {
            let wire = try await capture(api, chat: chat, url: url, query: "继续。", current: current)
            XCTAssertEqual(wire.images, [first.png, first.png])
            XCTAssertEqual(wire.userText.components(separatedBy: "PLAIN_RULE_FIRST").count - 1, 2)
            XCTAssertEqual(wire.userText.components(separatedBy: "PLAIN_RULE_OTHER").count - 1, 1)
            XCTAssertFalse(wire.userText.contains("【历史规则提醒】"))
        }
    }

    func testExplicitOrdinalPrecedesNewerCopyAndEqualSizeIsNeverIdentity() async throws {
        let url = databaseURL()
        let pad = String(repeating: "线", count: 32)
        let bytes = Data((pad + "UNIQUE_A" + pad).utf8)
        let first = try save(bytes, "same.txt")
        let distinct = try save(Data((pad + "UNIQUE_B" + pad).utf8), "same.txt")
        let latest = try save(bytes, "renamed.txt")
        XCTAssertEqual(first.size, distinct.size)
        let q = ChatMessage(role: .user, content: "请收好资料。", files: [first, distinct])
        let a = ChatMessage(role: .assistant, content: "收到。")
        let tail = ChatMessage(role: .user, content: "再发一次。", files: [latest])
        let answer = ChatMessage(role: .assistant, content: "已收到。")
        let span = summary(q, a, rounds: 1, index: 0, types: [first.id: "reference", distinct.id: "reference"])
        var chat = ChatSession(messages: [q, a, tail, answer], compactions: [span])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let normal = await ContextCompaction.deliveryProjection(history: chat.visibleMessages(), compactions: [span],
            request: DocumentRecall(query: "继续。", context: context(.anthropic), preparingUpload: true), imageMemory: nil)
        XCTAssertEqual(files(in: normal.items), [distinct, latest])
        let query = "按原顺序，第一份文档里有什么？"
        let selection = await ContextCompaction.deliveryProjection(history: chat.visibleMessages(), compactions: [span],
            request: DocumentRecall(query: query, context: context(.anthropic), preparingUpload: true), imageMemory: nil)
        XCTAssertEqual(selection.requested, first)
        XCTAssertEqual(files(in: selection.items), [first])
        let wire = try await capture(.anthropic, chat: chat, url: url, query: query)
        XCTAssertTrue(wire.userText.contains("原对话第1轮第1份 · 全程第1份"))
        XCTAssertEqual(wire.userText.components(separatedBy: "UNIQUE_A").count - 1, 1)
        XCTAssertFalse(wire.userText.contains("UNIQUE_B"))
        XCTAssertFalse(wire.userText.contains("【历史规则提醒】"))
    }

    func testSameTurnCopiesAndDifferentMediaSurviveRawAndCompactedHistory() async throws {
        let bytes = Data("SHARED_BYTES".utf8)
        let older = try save(bytes, "before.txt")
        let first = try save(bytes, "first.txt")
        let second = try save(bytes, "second.txt")
        var other = try save(bytes, "table.csv")
        other.mimeType = "text/csv"
        let q = ChatMessage(role: .user, content: "先存一份。", files: [older, other])
        let a = ChatMessage(role: .assistant, content: "收到。")
        let again = ChatMessage(role: .user, content: "这次有两份。", files: [first, second])
        let reply = ChatMessage(role: .assistant, content: "收到。")
        let history = [q, a, again, reply]
        let span = summary(q, reply, rounds: 2, index: 3)
        let cases: [[CompactionSpan]] = [[], [span]]
        for spans in cases {
            let result = await ContextCompaction.deliveryProjection(history: history, compactions: spans,
                request: DocumentRecall(query: "继续。", context: context(.anthropic), preparingUpload: true),
                imageMemory: nil)
            XCTAssertEqual(files(in: result.items), [other, first, second])
        }
        XCTAssertEqual(history.flatMap(\.files), [older, other, first, second])
    }

    func testWireGroupingStopsAtAnAttachmentOrRealTurnAndPreservesEditedText() throws {
        let file = try save(Data("SUPPORT".utf8), "material.txt")
        let q = ChatMessage(role: .user, content: "问题")
        let a = ChatMessage(role: .assistant, content: "回答")
        let first = summary(q, a, rounds: 1, index: 59)
        let second = summary(q, a, rounds: 1, index: 60)
        let third = summary(q, a, rounds: 1, index: 61)
        let grouped = ContextCompaction.groupedForWire([
            .compaction(first), .compaction(second), .compaction(third, carriedFiles: [file]),
            .compaction(first), .round(question: q, reply: a), .compaction(second)
        ])
        XCTAssertEqual(grouped.count, 5)
        guard case .round(let merged, _) = grouped.first,
              case .compaction(let carried, let originals) = grouped[1],
              case .round(let raw, _) = grouped[3] else { return XCTFail("Unexpected grouping") }
        XCTAssertTrue(merged.content.contains(first.summary))
        XCTAssertTrue(merged.content.contains(second.summary))
        XCTAssertFalse(merged.content.contains(third.summary))
        XCTAssertEqual(carried, third)
        XCTAssertEqual(originals, [file])
        XCTAssertEqual(raw, q)
    }

    func testPrivateAndRefusedCopiesNeverConferRuleStatusOnAnOrdinaryReference() async throws {
        let url = databaseURL()
        let bytes = Data(("VISIBLE_REFERENCE" + String(repeating: "x", count: 70)).utf8)
        let original = try save(bytes, "rules.txt")
        let refused = try save(bytes, "rules.txt")
        let allowed = try save(bytes, "reference.txt")
        let q = ChatMessage(role: .user, content: "仅限本轮。以后每轮都要遵守这些规则。", files: [original])
        let a = ChatMessage(role: .assistant, content: "收到。")
        let second = ChatMessage(role: .user, content: "长期遵守附件里的规则。", files: [refused])
        var refusal = ChatMessage(role: .assistant, content: "拒绝")
        refusal.stopReason = "refusal"
        let ordinary = ChatMessage(role: .user, content: "仅作参考。", files: [allowed])
        let ack = ChatMessage(role: .assistant, content: "我会长期遵守这些规则。")
        let span = summary(q, a, rounds: 1, index: 0, types: [original.id: "rule_or_persona"])
        var chat = ChatSession(messages: [q, a, second, refusal, ordinary, ack], compactions: [span])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let wire = try await capture(.anthropic, chat: chat, url: url, query: "继续。")
        XCTAssertEqual(wire.userText.components(separatedBy: "VISIBLE_REFERENCE").count - 1, 1)
        XCTAssertFalse(wire.userText.contains("【历史规则提醒】"))
        let decline = try await capture(.anthropic, chat: chat, url: url, query: "请勿查看任何历史附件。")
        XCTAssertFalse(decline.userText.contains("VISIBLE_REFERENCE"))
        XCTAssertFalse(decline.userText.contains("【历史规则提醒】"))
    }

    func testReattachedOpeningRuleKeepsItsFirstPositionButSendsTheLatestBytes() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 30))
        let photos = (0..<13).map { index in
            renderer.pngData { ctx in
                ctx.cgContext.setFillColor(UIColor(red: CGFloat(index + 1) / 16, green: 0, blue: 0, alpha: 1).cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: 12, height: 30))
            }
        }
        let originals = try photos.map { try save($0, "page.png", image: true) }
        let latest = try save(photos[0], "renamed.png", image: true)
        XCTAssertNotEqual(originals[0].id, latest.id)
        var history = [ChatMessage]()
        func add(_ caption: String, _ files: [FileAttachment]) {
            history.append(ChatMessage(role: .user, content: caption, files: files))
            history.append(ChatMessage(role: .assistant, content: "完成。"))
        }
        add("今后每轮都要遵守这些规则。", Array(originals.prefix(5)))
        add("继续。", [])
        add("继续。", [])
        add("重发一张。", [latest])
        for file in originals.dropFirst(5) { add("补充规则。", [file]) }
        let spans = [summary(history[0], history[5], rounds: 3, index: 0),
                     summary(history[6], history[23], rounds: 9, index: 1)]
        let request = DocumentRecall(query: "继续。", context: context(.anthropic), preparingUpload: true)
        let prepared = await ContextCompaction.deliveryProjection(history: history, compactions: spans,
            request: request, imageMemory: nil)
        let selected = files(in: prepared.items)
        XCTAssertEqual(selected, [originals[1], originals[2], originals[3], latest, originals[11], originals[12]])
        let plan = ImageMemoryPlan(hits: [], blocked: [], focused: false, trim: true)
        let limited = ContextCompaction.projectContextItems(history: history, compactions: spans,
            documentRequest: request, imageMemory: plan, imageCap: 1)
        XCTAssertEqual(files(in: limited), [latest])
        // A one-off first occurrence must not grant its later copy an opening slot.
        var filtered = spans
        filtered[0].docTypes = [originals[0].id: "one_off"]
        let noEarlyCopy = await ContextCompaction.deliveryProjection(history: history, compactions: filtered,
            request: request, imageMemory: nil)
        XCTAssertFalse(files(in: noEarlyCopy.items).contains(latest))
        // Plain opening images retain the original secondary priority. They
        // remain ordinary references when a focused/trimmed plan omits them.
        var ordinary = history
        ordinary[0].content = "这里有一张照片。"
        ordinary[0].files = [originals[0]]
        let reference = await ContextCompaction.deliveryProjection(history: ordinary, compactions: spans,
            request: request, imageMemory: nil)
        XCTAssertTrue(files(in: reference.items).contains(latest))
        let trimmed = ContextCompaction.projectContextItems(history: ordinary, compactions: spans,
            documentRequest: request, imageMemory: plan, imageCap: 6)
        XCTAssertFalse(files(in: trimmed).contains(latest))
    }

    func testLegacyPrefixesCannotConflateDistinctPathsLengthsOrMedia() {
        let prefix = String(repeating: "a", count: 32)
        func legacy(_ suffix: String, size: Int, mime: String) -> FileAttachment {
            FileAttachment(name: "same.txt", size: size, isImage: false, mimeType: mime,
                           localFileName: prefix + "_" + suffix)
        }
        let a = legacy("one.txt", size: 24, mime: "text/plain")
        let b = legacy("two.txt", size: 24, mime: "text/plain")
        let c = legacy("one.txt", size: 25, mime: "text/plain")
        let d = legacy("one.txt", size: 24, mime: "text/csv")
        let identities = AttachmentContentIndex()
        XCTAssertEqual(Set([a, b, c, d].compactMap(identities.key)).count, 4)
    }

    func testNamedOriginalPrecedesAnEquivalentRenamedRuleEvenAfterBudgetRecovery() async throws {
        let url = databaseURL()
        let bytes = Data(("KNOWN_ORIGINAL_" + String(repeating: "X", count: 80)).utf8)
        let source = try save(bytes, "source.txt")
        let renamed = try save(bytes, "rules.txt")
        var history = [ChatMessage]()
        for round in 1...10 {
            let attached = round == 1 ? [source] : (round == 10 ? [renamed] : [])
            history.append(ChatMessage(role: .user, content: "材料 \(round)", files: attached))
            history.append(ChatMessage(role: .assistant, content: "收到。"))
        }
        let span = summary(history[0], history[19], rounds: 10, index: 0,
                           types: [source.id: "reference", renamed.id: "rule_or_persona"])
        var chat = ChatSession(messages: history, compactions: [span])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let query = "按原始顺序查看第一份文档。"
        let result = await ContextCompaction.deliveryProjection(history: chat.visibleMessages(), compactions: [span],
            request: DocumentRecall(query: query, context: context(.anthropic), preparingUpload: true),
            imageMemory: nil)
        XCTAssertEqual(result.requested, source)
        XCTAssertEqual(files(in: result.items), [source])
        for api in protocols {
            let wire = try await capture(api, chat: chat, url: url, query: query)
            XCTAssertTrue(wire.userText.contains("原对话第1轮第1份 · 全程第1份"))
            XCTAssertEqual(wire.userText.components(separatedBy: "KNOWN_ORIGINAL_").count - 1, 1)
            XCTAssertFalse(wire.userText.contains("【《rules.txt》原文】"))
            XCTAssertEqual(wire.omitted, 0)
        }
        let fallback = ContextCompaction.buildAnchoredRuleSpan(history: history, compactions: [span],
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) }, isTailFileDelivered: { _ in false })
        XCTAssertTrue(fallback?.summary.contains("KNOWN_ORIGINAL_") == true)
    }

    func testReplaceByIDDoesNotWithdrawAnIndependentSameTurnCopy() async throws {
        let url = databaseURL()
        let bytes = Data(("SURVIVING_COPY_" + String(repeating: "X", count: 80)).utf8)
        let a = try save(bytes, "one.txt")
        let b = try save(bytes, "two.txt")
        let c = try save(Data("REPLACEMENT_C".utf8), "three.txt")
        let first = ChatMessage(role: .user, content: "两份规则。", files: [a, b])
        let update = ChatMessage(role: .user, content: "仅替换第一份。", files: [c])
        let last = ChatMessage(role: .assistant, content: "已更新。")
        let span = summary(first, last, rounds: 2, index: 0,
            types: [a.id: "rule_or_persona", b.id: "rule_or_persona", c.id: "rule_replace:\(a.id)"])
        var chat = ChatSession(messages: [first, ChatMessage(role: .assistant, content: "收到。"), update, last],
                               compactions: [span])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let normal = try await capture(.anthropic, chat: chat, url: url, query: "继续。")
        XCTAssertTrue(normal.userText.contains("【《two.txt》原文】"))
        XCTAssertFalse(normal.userText.contains("【《one.txt》原文】"))
        XCTAssertEqual(normal.userText.components(separatedBy: "SURVIVING_COPY_").count - 1, 1)
        XCTAssertTrue(normal.userText.contains("REPLACEMENT_C"))
        let replaced = try await capture(.anthropic, chat: chat, url: url, query: "查看第一份文档。")
        XCTAssertEqual(replaced.omitted, 1)
        XCTAssertTrue(replaced.userText.contains("历史文档未提供"))
        let survivor = try await capture(.anthropic, chat: chat, url: url, query: "查看第二份文档。")
        XCTAssertEqual(survivor.omitted, 0)
        XCTAssertTrue(survivor.userText.contains("原对话第1轮第2份 · 全程第2份"))
    }

    func testConfirmedMixedUploadsAfter25CompactedRoundsSurviveOrdinaryImageTrimming() async throws {
        let first = try makeFiles("APPROVED_A", color: .orange, api: .anthropic, stem: "road")
        let second = try makeFiles("APPROVED_B", color: .blue, api: .anthropic, stem: "people")
        let documents = [first.plain, second.word]
        let query = "我们走到第1站了，继续。"
        var history = [ChatMessage]()
        for n in 1...25 {
            let files = n == 1 ? [first.photo, second.photo] : (n == 2 ? documents : [])
            let text: String
            switch n {
            case 1: text = "我先发两张资料图片。"
            case 2: text = "这是另外两份文档。"
            case 3: text = "刚才的两张图和两份文档，以后每轮都要遵守。"
            default: text = "问题 \(n)"
            }
            history.append(ChatMessage(role: .user, content: text, files: files))
            history.append(ChatMessage(role: .assistant, content: "回答 \(n)"))
        }
        let types = Dictionary(uniqueKeysWithValues: documents.map { ($0.id, "rule_or_persona") })
        let span = summary(history[0], history[49], rounds: 25, index: 0, types: types)
        let url = databaseURL()
        var chat = ChatSession(messages: history, compactions: [span])
        chat.ensureTreeNormalized()
        chat = try reopen(chat, at: url)
        let restored = chat.visibleMessages()
        let notes = try ChatHistoryPersistence().imageNotes(session: chat.id, owner: owner, character: nil, legacyURL: url)
        let catalog = ImageMemory.catalog(session: chat.id, history: restored, owner: owner, character: nil, notes: notes)
        let route = context(.anthropic)
        let plan = try XCTUnwrap(ImageMemory.lookup(catalog, history: restored, compactions: chat.compactions,
            question: ChatMessage(role: .user, content: query), context: route, continuing: false).plan)
        XCTAssertTrue(plan.trim)
        XCTAssertFalse(plan.focused)
        XCTAssertTrue(plan.hits.isEmpty)
        let selected = ContextCompaction.projectContextItems(history: restored, compactions: chat.compactions,
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
        XCTAssertEqual(files(in: selected), [first.photo, second.photo])
        // Neither neutral filename nor the upload caption independently protects a photo.
        XCTAssertTrue(files(in: plan.project(selected, history: restored, current: [], imageCap: 5)).isEmpty)
        let preparation = await ContextCompaction.deliveryProjection(history: restored, compactions: chat.compactions,
            request: DocumentRecall(query: query, context: route, preparingUpload: true), imageMemory: plan)
        XCTAssertEqual(files(in: preparation.items), [first.photo, second.photo])
        for api in protocols {
            let wire = try await capture(api, chat: chat, url: url, query: query)
            XCTAssertEqual(wire.userText.components(separatedBy: "【历史规则提醒】").count - 1, 1, api.rawValue)
            XCTAssertEqual(wire.images, [first.png, second.png], api.rawValue)
            for file in documents {
                let body = try XCTUnwrap(AttachmentStore.readCompleteRuleOriginal(for: file))
                XCTAssertEqual(wire.userText.components(separatedBy: body).count - 1, 1, api.rawValue)
            }
        }
        let focused = try await capture(.anthropic, chat: chat, url: url, query: "第一张图片是什么颜色？")
        XCTAssertEqual(focused.images, [first.png])
        XCTAssertFalse(focused.userText.contains("【历史规则提醒】"))
        func check(_ source: [ChatMessage], keep: Bool = false, cap: Int = 5,
                   prompt: String? = nil, imagePlan: ImageMemoryPlan? = nil, line: UInt = #line) {
            var reminders = 0
            let projection = ContextCompaction.projectContextItems(history: source, compactions: [span],
                documentRequest: DocumentRecall(query: prompt ?? query, context: route), imageMemory: imagePlan ?? plan,
                imageCap: cap, onLongTermRules: { reminders += 1 },
                readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
            XCTAssertEqual(files(in: projection).filter(\.isImage), keep ? [first.photo, second.photo] : [], line: line)
            XCTAssertEqual(reminders, keep ? 1 : 0, line: line)
        }
        check(restored, cap: 1)
        check(restored, imagePlan: ImageMemoryPlan(hits: [], blocked: [ImageMemoryPlan.key(first.photo)],
                                                   focused: false, trim: true))
        check(restored, prompt: "仅本轮暂停之前的规则。")
        check(restored, prompt: "不要查看历史图片。")
        check(restored, prompt: "不要查看历史文档。")
        var changed = restored
        changed[4].content = "以上资料先保存。"
        check(changed)
        changed = restored
        changed[6].content = "以后都不再遵守之前的规则。"
        check(changed)
        changed[8].content = "恢复之前的规则。"
        check(changed, keep: true)
        changed = restored
        changed[0].files[0].excludeFromMemory = true
        check(changed)
        changed = restored
        changed[0].content = "仅限本轮使用图片。"
        check(changed)
        changed = restored
        changed[1].stopReason = "refusal"
        check(changed)
        for index in [0, 2] {
            changed = restored
            changed[index].files[0].localFileName = UUID().uuidString
            check(changed)
        }
        // Outside the opening slots, six newer candidates displace the confirmed
        // pair. Relevance protection must not retrieve it from raw history again.
        changed = restored
        for offset in [0, 2, 4] {
            changed[offset + 6].content = restored[offset].content
            changed[offset + 6].files = restored[offset].files
            changed[offset].files = []
            changed[offset].content = "普通记录。"
        }
        for i in 0..<ContextCompaction.maxCarriedCompactionImages {
            let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
                context.cgContext.setFillColor(UIColor(white: CGFloat(i) / 10, alpha: 1).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }
            changed[14 + i * 2].files = [try save(png, "recent-\(i).png", image: true)]
        }
        let crowded = ContextCompaction.projectContextItems(history: changed, compactions: [span],
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
        XCTAssertEqual(files(in: crowded).count, ContextCompaction.maxCarriedCompactionImages)
        XCTAssertFalse(files(in: crowded).contains(first.photo))
        XCTAssertFalse(files(in: crowded).contains(second.photo))
        check(changed)
        let copies = try documents.map { file -> FileAttachment in
            let bytes = try Data(contentsOf: XCTUnwrap(AttachmentStore.localURL(for: file)))
            return try save(bytes, "again-" + file.name)
        }
        let resend = ChatMessage(role: .user, content: "再发一次。", files: copies)
        let ack = ChatMessage(role: .assistant, content: "收到。")
        let target = ContextCompaction.buildTarget(rawSlice: [(resend, ack)], startOffset: 25, previousSummaries: [span])
        let visible = chat.visibleMessages() + [resend, ack]
        let inferred = await Task.detached {
            ContextCompaction.repeatedRuleOriginals(for: target, visible: visible, compactions: [span])
        }.value
        XCTAssertTrue(inferred.isEmpty, "A later confirmation cannot authorize omitting document excerpts")
        let direct = await Task.detached {
            var explicit = visible
            explicit[2].content = "今后每轮都要遵守这两份文档中的规则。"
            return ContextCompaction.repeatedRuleOriginals(for: target, visible: explicit, compactions: [span])
        }.value
        XCTAssertEqual(direct[resend.id], Set([0, 1]))
    }

    func testMixedConfirmationRequiresTheWholeAdjacentAcceptedBatch() throws {
        let samples = try [UIColor.red, .green, .blue, .orange].enumerated().map {
            try makeFiles("GROUP_\($0.offset)", color: $0.element, api: .anthropic, stem: "group\($0.offset)")
        }
        let pictures = samples.map(\.photo), documents = samples.map(\.plain)
        func pair(_ caption: String, _ files: [FileAttachment] = []) -> [ChatMessage] {
            [ChatMessage(role: .user, content: caption, files: files), ChatMessage(role: .assistant, content: "收到。")]
        }
        let earlier = (1...25).flatMap { pair("记录 \($0)") }
        let span = summary(earlier[0], earlier[49], rounds: 25, index: 0)
        let photos = pair("先收图。", Array(pictures.prefix(2)))
        let docs = pair("再收文档。", Array(documents.prefix(2)))
        let group = photos + docs
        let order = "刚才的两张图和两份文档，以后每轮都要遵守。"
        let pause = "仅本轮暂停之前的规则。"
        let cancel = "以后不再遵守之前的规则。"
        func check(_ turns: [ChatMessage], _ expected: Bool, query: String = "继续。",
                   images: ImageMemoryPlan? = nil, line: UInt = #line) {
            var grants = 0
            _ = ContextCompaction.projectContextItems(history: earlier + turns, compactions: [span],
                documentRequest: DocumentRecall(query: query, context: context(.anthropic)), imageMemory: images,
                onLongTermRules: { grants += 1 },
                readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
            XCTAssertEqual(grants, expected ? 1 : 0, turns.last(where: { $0.role == .user })?.content ?? "", line: line)
        }
        for text in [order, "刚发的两张规则长图和两份规则文档，今后每一轮都要遵守。",
                     "刚上传的 2 份文档、2 张图，请长期严格遵循。",
                     "上面的两张图、两个文档是长期写作规则，每次都要遵守。",
                     "前面的二份文档和二张图片，今后都要遵守。"] {
            check(group + pair(text), true)
        }
        check(pair("材料", [pictures[0], documents[0]]) + pair("刚才的一张图和1份文档，今后都要遵守。"), true)
        let four = pair("一", Array(documents.prefix(2))) + pair("二", Array(pictures.prefix(2)))
            + pair("三", Array(documents.suffix(2))) + pair("四", [pictures[2]])
        check(four + pair("前面的4份文档与三张图，以后每次都要遵守。"), true)
        check(four + pair("五", [pictures[3]]) + pair("前面的四张图和四份文档，以后每轮遵守。"), false)
        for text in ["两张图和两份文档，以后每轮都要遵守。", "刚才两张图以后每轮都要遵守。", "刚才的图片和文档以后每轮都遵守。",
                     "刚才的一张图和两份文档，以后都要遵守。", "刚才的两张图和两份文档，要遵守。",
                     "刚才的两张图和两份文档，以后每轮都要遵守吗？", "假设" + order, "只是举例，" + order,
                     "刚才的两张图和两份文档，以后只遵守其中第一份。", "刚才的两张图和两份文档，以后每轮都不要遵守。",
                     "刚才的两张图和两份文档，本轮临时遵守。", order + "第二张除外。", order + "改用其他文件。",
                     "刚才的两张图和两份文档，今后遵守 other.txt 的规则。"] {
            check(group + pair(text), false)
        }
        check(photos + pair("无关对话") + docs + pair(order), false)
        check(group + pair(cancel) + pair(order), false)
        check(pair("之前的附件", [pictures[2]]) + group + pair(order), false)
        check(pair("仅限本轮。", Array(pictures.prefix(2))) + docs + pair(order), false)
        check(photos + pair("撤销之前的规则。", Array(documents.prefix(2))) + pair(order), false)
        var audio = documents[1]
        audio.mimeType = "audio/mpeg"
        check(photos + pair("资料", [documents[0], audio]) + pair(order), false)
        var hidden = documents[2]
        hidden.excludeFromMemory = true
        check(photos + pair("材料", [documents[0], documents[1], hidden]) + pair(order), false)
        check(group + pair(order), false, images: ImageMemoryPlan(hits: [],
            blocked: [ImageMemoryPlan.key(pictures[0])], focused: false, trim: false))
        check(group + pair(order), false, query: "不要查看历史文档。")
        check(group, false, query: order)
        for index in [1, 3, 5] {
            var interrupted = group + pair(order)
            interrupted[index].stopReason = "refusal"
            check(interrupted, false)
            interrupted[index].stopReason = nil
            interrupted[index].status = .stopped
            check(interrupted, false)
            interrupted[index].status = .streaming
            check(interrupted, false)
        }
        check(group + pair(order), false, query: pause)
        check(group + pair(order) + pair(pause), true)
        check(group + pair(order) + pair(cancel), false)
        check(group + pair(order) + pair(cancel) + pair("恢复之前的规则。"), true)
    }

    func testPersistentWithdrawalTemporaryPauseAndExplicitRenewalAcrossUUIDs() async throws {
        let bytes = Data(("RULE_EVIDENCE_" + String(repeating: "Q", count: 80)).utf8)
        let first = try save(bytes, "old.txt")
        let second = try save(bytes, "renamed.txt")
        let third = try save(bytes, "again.txt")
        let initial = ChatMessage(role: .user, content: "今后每轮都要遵守这份文档里的规则。", files: [first])
        let ack = ChatMessage(role: .assistant, content: "收到。")
        let span = summary(initial, ack, rounds: 1, index: 0, types: [first.id: "rule_or_persona"])
        func check(_ turns: [(String, [FileAttachment])], _ query: String, _ expected: Bool,
                   line: UInt = #line) async throws {
            let url = databaseURL()
            var history = [initial, ack]
            for (caption, files) in turns {
                history.append(ChatMessage(role: .user, content: caption, files: files))
                history.append(ChatMessage(role: .assistant, content: "恢复之前的规则。"))
            }
            var chat = ChatSession(messages: history, compactions: [span])
            chat.ensureTreeNormalized()
            chat = try reopen(chat, at: url)
            let wire = try await capture(.anthropic, chat: chat, url: url, query: query)
            XCTAssertEqual(wire.userText.contains("【历史规则提醒】"), expected, query, line: line)
        }
        let once = "仅本轮暂停之前的规则。"
        let withdraw = "从现在起不再遵守之前的规则。"
        try await check([], once, false)
        try await check([(once, [])], "继续。", true)
        try await check([("不要取消之前的规则。", [])], "继续。", true)
        try await check([("取消预约，继续遵守之前的规则。", [])], "继续。", true)
        try await check([], withdraw, false)
        try await check([(withdraw, []), ("再发一份供参考。", [second])], "继续。", false)
        try await check([(withdraw, [second]), ("再发一份供参考。", [third])], "继续。", false)
        try await check([(withdraw, []), ("恢复之前的规则。", [])], "继续。", true)
        try await check([(withdraw, []), ("请重新启用这份附件，以后每轮遵守这些规则。", [third])], "继续。", true)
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

    func testThirtyRoundAutomaticCompactionRestoresImageBeyondCarryLimitWithDocuments() async throws {
        let url = databaseURL()
        let wanted = try makeFiles("GARDEN", color: .magenta, api: .gemini)
        var messages = [ChatMessage]()
        var images = [FileAttachment]()
        for round in 1...30 {
            var attachments = [FileAttachment]()
            if round == 5 {
                attachments = wanted.all
            } else if round <= 12 {
                let bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
                let png = UIGraphicsImageRenderer(bounds: bounds).pngData { ctx in
                    let gray = CGFloat(round) / 14
                    ctx.cgContext.setFillColor(UIColor(white: gray, alpha: 1).cgColor)
                    ctx.fill(bounds)
                }
                attachments = [try save(png, "same.png", image: true)]
            }
            images.append(contentsOf: attachments.filter(\.isImage))
            let prompt = "第\(round)次观察记录。" + String(repeating: "记录日期和地貌特征。", count: 5)
            messages.append(ChatMessage(role: .user, content: prompt, files: attachments))
            messages.append(ChatMessage(role: .assistant, content: "这一条观察记录已归档，等待下一份。"))
        }
        XCTAssertEqual(images.count, 12)
        var chat = ChatSession(messages: messages)
        chat.ensureTreeNormalized()
        let history = chat.visibleMessages()
        let target = try XCTUnwrap(ContextCompaction.selectCompactionTarget(
            visibleMessages: history, compactions: nil, source: .auto))
        XCTAssertEqual(target.startRoundNumber, 1)
        XCTAssertGreaterThanOrEqual(target.endRoundNumber, 12)
        XCTAssertLessThanOrEqual(target.endRoundNumber, 30 - ContextCompaction.protectedTailRounds)
        let transcript = ContextCompaction.formatTranscriptForCompaction(target,
            attachmentTextResolver: { AttachmentStore.readTextForCompaction(for: $0) })
        for token in ["WORD_GARDEN", "PLAIN_GARDEN", wanted.word.id, wanted.plain.id] {
            XCTAssertTrue(transcript.contains(token))
        }
        let summary = """
        {"doc_types":{"\(wanted.plain.id)":"rule_or_persona","\(wanted.word.id)":"rule_or_persona"}}
        已记录多次观察和归档要求，继续核对先前的观察资料。
        """
        let span = try ContextCompaction.validateSummary(summary, target: target, source: .auto, model: "fixture")
        XCTAssertTrue(ContextCompaction.canCommit(target, currentRevision: 1, expectedRevision: 1,
                                                   current: chat, expectedSpans: nil))
        chat.compactions = [span]
        chat = try reopen(chat, at: url)
        let rounds = ContextCompaction.contextRounds(in: chat.visibleMessages())
        let active = ContextCompaction.resolveActiveCompactions(rounds: rounds, compactions: chat.compactions)
        let carried = ContextCompaction.selectCarriedAttachmentsBySpan(rounds: rounds, active: active)
        let autoImages = carried.values.flatMap { $0 }.filter(\.isImage)
        XCTAssertEqual(autoImages.count, ContextCompaction.maxCarriedCompactionImages)
        XCTAssertFalse(autoImages.contains { $0.id == wanted.photo.id })
        let wire = try await capture(.gemini, chat: chat, url: url, query: "第五张图片是什么颜色？")
        XCTAssertEqual(wire.recalled, [wanted.photo.id])
        XCTAssertEqual(wire.images, [wanted.png])
        XCTAssertEqual(wire.papers, [wanted.pdf])
        XCTAssertTrue(wire.ids.isEmpty)
        XCTAssertEqual(wire.omitted, 0)
        for token in ["PLAIN_GARDEN", "WORD_GARDEN"] {
            XCTAssertEqual(wire.userText.components(separatedBy: token).count - 1, 1)
        }
        XCTAssertTrue(wire.userText.contains("第30次观察记录"))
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

/// Six references are inside one span. All six are deliverable over this route.
/// A successful answer requires first-round evidence even when newer names collide.
final class MediaDocumentRecallTests: MediaMemoryWireCase {
    private let modes: [String?] = [nil, "Archivist"]

    private func twentyRounds(first: [FileAttachment], second: [FileAttachment], role: String?) -> ChatSession {
        var messages = [ChatMessage]()
        if role != nil { messages.append(ChatMessage(role: .assistant, content: "欢迎来到资料室。")) }
        for index in 1...20 {
            let files = index == 1 ? first : (index == 2 ? second : [])
            // Use enough neutral text for the real summary savings check, without copying any file facts.
            let question = index <= 2 ? "请查收这批资料，稍后我会根据轮次逐份核对。" : "讨论下一项日程，序号 \(index)。"
            let reply = index <= 2 ? String(repeating: "这批材料已经收到，稍后可以继续逐项核对。", count: 25) : "好的。"
            messages.append(ChatMessage(role: .user, content: question, files: files))
            messages.append(ChatMessage(role: .assistant, content: reply))
        }
        var chat = ChatSession(messages: messages)
        chat.ensureTreeNormalized()
        return chat
    }

    private func compactFirstTwo(_ chat: ChatSession, types: [String: String], url: URL) throws -> ChatSession {
        let rounds = ContextCompaction.contextRounds(in: chat.visibleMessages())
        XCTAssertEqual(rounds.count, 20)
        let firstTwo = Array(rounds.prefix(2))
        XCTAssertEqual(Set(firstTwo.flatMap { $0.question.files.map(\.id) }), Set(types.keys))
        let target = ContextCompaction.buildTarget(rawSlice: firstTwo, startOffset: 0, previousSummaries: [])
        let classification = try JSONSerialization.data(withJSONObject: ["doc_types": types])
        let output = String(decoding: classification, as: UTF8.self) + "\n前两轮收到了两批材料，稍后继续核对。"
        let span = try ContextCompaction.validateSummary(output, target: target, source: .manual, model: "fixture")
        XCTAssertEqual(span.coveredRounds, 2)
        XCTAssertEqual(span.summary, "前两轮收到了两批材料，稍后继续核对。")
        var compacted = chat
        compacted.compactions = [span]
        let restored = try reopen(compacted, at: url, revision: 2)
        XCTAssertEqual(restored.compactions?.first?.docTypes, types)
        return restored
    }

    private func checkReferences(role: String?, includePDF: Bool) async throws {
        let url = databaseURL()
        let a = try makeFiles("A7248", color: .blue, api: .anthropic, stem: "sample")
        let b = try makeFiles("B3651", color: .red, api: .anthropic, stem: "sample")
        let first = includePDF ? [a.plain, a.word, a.paper] : [a.plain, a.word]
        let second = includePDF ? [b.plain, b.word, b.paper] : [b.plain, b.word]
        XCTAssertEqual(first.map(\.name), second.map(\.name))
        let documents = first + second
        XCTAssertEqual(Set(documents.map(\.id)).count, documents.count)
        XCTAssertEqual(Set(documents.compactMap(\.localFileName)).count, documents.count)
        let original = try reopen(twentyRounds(first: first, second: second, role: role), at: url)
        let docxQuery = "请查第一轮的 sample.docx，里面的核验编号是什么？"
        let txtQuery = "请查第1轮的 TXT，里面的核验编号是什么？"
        let before = try await capture(.anthropic, chat: original, url: url, query: docxQuery, role: role)
        XCTAssertEqual(before.ids, ["file-word-\(a.tag)", "file-word-\(b.tag)"])
        XCTAssertEqual(before.papers, includePDF ? [a.pdf, b.pdf] : [])
        XCTAssertEqual(before.omitted, 0)
        for doc in [a, b] {
            XCTAssertTrue(before.userText.contains("PLAIN_\(doc.tag)"))
        }
        let types = Dictionary(uniqueKeysWithValues: documents.map { ($0.id, "reference") })
        let chat = try compactFirstTwo(original, types: types, url: url)
        let queries = includePDF ? [docxQuery, txtQuery, "请查第一轮的 sample.pdf，里面的核验编号是什么？"]
                                 : [docxQuery, txtQuery]
        for query in queries {
            let wire = try await capture(.anthropic, chat: chat, url: url, query: query, role: role)
            let txtA = wire.userText.contains("PLAIN_\(a.tag)")
            let txtB = wire.userText.contains("PLAIN_\(b.tag)")
            let wordA = wire.ids.contains("file-word-\(a.tag)") || wire.userText.contains("WORD_\(a.tag)")
            let wordB = wire.ids.contains("file-word-\(b.tag)") || wire.userText.contains("WORD_\(b.tag)")
            let pdfA = wire.papers.contains(a.pdf), pdfB = wire.papers.contains(b.pdf)
            let info = "\(role ?? "ordinary"), \(documents.count) references, \(query) " +
                "TXT(A,B)=\(txtA),\(txtB) DOCX(A,B)=\(wordA),\(wordB) PDF(A,B)=\(pdfA),\(pdfB) omitted=\(wire.omitted)"
            XCTAssertEqual(wire.omitted, 0, info)
            XCTAssertTrue(wire.userText.contains("序号 20。"), info)
            if query == docxQuery {
                XCTAssertTrue(wordA, info)
            } else if query == txtQuery {
                XCTAssertTrue(txtA, info)
            } else {
                XCTAssertTrue(pdfA, info)
            }
            if !includePDF {
                XCTAssertTrue(txtA && txtB && wordA && wordB, info)
                XCTAssertTrue(wire.papers.isEmpty, info)
            }
        }
    }

    func testFourReferencesKeepFirstRoundTXTAndWordInBothModes() async throws {
        for role in modes { try await checkReferences(role: role, includePDF: false) }
    }

    func testSixReferencesHonorFirstRoundInOrdinaryChat() async throws {
        try await checkReferences(role: nil, includePDF: true)
    }

    func testSixReferencesHonorFirstRoundInCharacterChat() async throws {
        try await checkReferences(role: "Archivist", includePDF: true)
    }

    func testSecondDocumentByUploadOrderSendsOnlyTheFirstWordInBothModes() async throws {
        for role in modes {
            let url = databaseURL()
            let a = try makeFiles("ORDER_A", color: .blue, api: .anthropic, stem: "sample")
            let b = try makeFiles("ORDER_B", color: .red, api: .anthropic, stem: "sample")
            let first = [a.plain, a.word, a.paper], second = [b.plain, b.word, b.paper]
            let original = try reopen(twentyRounds(first: first, second: second, role: role), at: url)
            let query = "按我发送文档的顺序，第二份文档里的项目核验码是什么"
            let raw = try await capture(.anthropic, chat: original, url: url, query: query, role: role)
            XCTAssertEqual(raw.ids, ["file-word-ORDER_A"])
            XCTAssertTrue(raw.papers.isEmpty)
            XCTAssertFalse(raw.userText.contains("PLAIN_ORDER_"))
            XCTAssertTrue(raw.userText.contains("原对话第1轮第2份 · 全程第2份"))
            XCTAssertEqual(raw.omitted, 0)
            for general in ["继续。", "请介绍这些文档。", "把第二份文档与其他文档比较。"] {
                let control = try await capture(.anthropic, chat: original, url: url, query: general, role: role)
                XCTAssertEqual(control.ids, ["file-word-ORDER_A", "file-word-ORDER_B"], general)
                XCTAssertEqual(control.papers, [a.pdf, b.pdf], general)
                XCTAssertTrue(control.userText.contains("PLAIN_ORDER_A"), general)
                XCTAssertTrue(control.userText.contains("PLAIN_ORDER_B"), general)
                XCTAssertEqual(control.omitted, 0, general)
            }
            let types = Dictionary(uniqueKeysWithValues: (first + second).map { ($0.id, "reference") })
            let chat = try compactFirstTwo(original, types: types, url: url)
            let wire = try await capture(.anthropic, chat: chat, url: url, query: query, role: role)
            XCTAssertEqual(wire.ids, ["file-word-ORDER_A"])
            XCTAssertTrue(wire.papers.isEmpty)
            XCTAssertFalse(wire.userText.contains("PLAIN_ORDER_"))
            XCTAssertTrue(wire.userText.contains("原对话第1轮第2份 · 全程第2份"))
            XCTAssertTrue(wire.userText.contains("前两轮收到了两批材料"))
            XCTAssertEqual(wire.omitted, 0)
            let ordinary = try await capture(.anthropic, chat: chat, url: url, query: "继续。", role: role)
            let textCount = ordinary.userText.components(separatedBy: "PLAIN_ORDER_").count - 1
            XCTAssertEqual(ordinary.ids.count + ordinary.papers.count + textCount, 4)
        }
    }

    func testIDSpecificReplacementsKeepOtherSameNamedRulesAfterTwentyRounds() async throws {
        for role in modes {
            let url = databaseURL()
            let a = try makeFiles("OLD7248", color: .blue, api: .anthropic, stem: "sample")
            let b = try makeFiles("KEEP3651", color: .red, api: .anthropic, stem: "sample")
            let c = try makeFiles("NEW9012", color: .green, api: .anthropic, stem: "revision")
            let original = twentyRounds(first: [a.plain, a.word], second: [b.plain, b.word, c.plain, c.word], role: role)
            let types = [
                a.plain.id: "rule_or_persona", a.word.id: "rule_or_persona",
                b.plain.id: "rule_or_persona", b.word.id: "rule_or_persona",
                c.plain.id: "rule_replace:\(a.plain.id)", c.word.id: "rule_replace:\(a.word.id)"
            ]
            let chat = try compactFirstTwo(original, types: types, url: url)
            let wire = try await capture(.anthropic, chat: chat, url: url,
                query: "第二轮的两份 sample 原文和两份修订后的约定分别是什么？", role: role)
            XCTAssertEqual(wire.omitted, 0)
            XCTAssertFalse(wire.json.contains(a.tag))
            for prefix in ["PLAIN_", "WORD_"] {
                XCTAssertTrue(wire.userText.contains(prefix + c.tag))
                XCTAssertTrue(wire.userText.contains(prefix + b.tag),
                    "\(role ?? "ordinary") lost \(prefix + b.tag) while replacing two different attachment IDs")
            }
        }
    }

    func testOnlyLookRestrictsTheSourceWhileOnlyReplyKeepsOrdinaryRoundBehavior() async throws {
        let url = databaseURL()
        let a = try makeFiles("SOURCE_A", color: .blue, api: .anthropic, stem: "card")
        let b = try makeFiles("SOURCE_B", color: .red, api: .anthropic, stem: "card")
        let first = [a.plain, a.word, a.paper], second = [b.plain, b.word, b.paper]
        let original = try reopen(twentyRounds(first: first, second: second, role: nil), at: url)
        let types = Dictionary(uniqueKeysWithValues: (first + second).map { ($0.id, "reference") })
        let compacted = try compactFirstTwo(original, types: types, url: url)
        for chat in [original, compacted] {
            let only = try await capture(.anthropic, chat: chat, url: url,
                query: "请只看第一轮的 card.docx，禁止根据同名的第二轮资料猜测")
            XCTAssertEqual(only.ids, ["file-word-SOURCE_A"])
            XCTAssertTrue(only.papers.isEmpty)
            XCTAssertFalse(only.userText.contains("PLAIN_SOURCE_"))
            XCTAssertEqual(only.omitted, 0)
            let normal = try await capture(.anthropic, chat: chat, url: url, query: "请查第一轮的 card.docx 里的项目核验码")
            let brief = try await capture(.anthropic, chat: chat, url: url, query: "请只回复第一轮的 card.docx 里的项目核验码")
            XCTAssertTrue(normal.ids.contains("file-word-SOURCE_A"))
            XCTAssertFalse(normal.papers.isEmpty)
            XCTAssertTrue(normal.userText.contains("PLAIN_SOURCE_"))
            XCTAssertEqual(brief.ids, normal.ids)
            XCTAssertEqual(brief.papers, normal.papers)
            XCTAssertTrue(brief.userText.contains("PLAIN_SOURCE_"))
            XCTAssertEqual(brief.omitted, 0)
        }
    }
}

/// Regression checks for retrieval beyond the automatic four-document carry budget.
final class DocumentRecallRegressionTests: MediaMemoryWireCase {
    func testRefusingToViewOrUploadHistoryImagesSuppressesRecall() {
        for query in ["这次不要查看任何历史图片，请只回答 NA。", "请勿回看那张照片", "不要附带旧相片", "Do not upload prior pictures."] {
            XCTAssertTrue(ImageRecallRanker.declinesHistoryImages(query), query)
        }
        XCTAssertFalse(ImageRecallRanker.declinesHistoryImages("查看历史图片里海棠那一张"))
    }

    private func compact(_ messages: [ChatMessage], types: [String: String], through end: Int? = nil) throws -> ChatSession {
        var chat = ChatSession(messages: messages)
        chat.ensureTreeNormalized()
        let rounds = ContextCompaction.contextRounds(in: chat.visibleMessages())
        let covered = end ?? rounds.count
        let first = try XCTUnwrap(rounds.first)
        let last = try XCTUnwrap(rounds.prefix(covered).last)
        chat.compactions = [CompactionSpan(id: UUID(), startMessageId: first.question.id, endMessageId: last.reply.id,
            title: "阶段摘要", summary: "SAVED_SUMMARY", keywords: nil, editedByUser: nil, source: .manual,
            coveredRounds: covered, originalTokensEstimate: 2000, summaryTokensEstimate: 5,
            model: nil, createdAt: Date(), updatedAt: Date(), docTypes: types)]
        return chat
    }

    private func originals(_ chat: ChatSession, _ query: String, api: ApiProtocol = .anthropic) -> [FileAttachment] {
        let request = DocumentRecall(query: query, context: context(api))
        let items = ContextCompaction.projectContextItems(history: chat.visibleMessages(), compactions: chat.compactions,
            documentRequest: request, readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
        return items.flatMap { item -> [FileAttachment] in
            switch item {
            case .round(let q, _): return q.files
            case .compaction(_, let files): return files
            }
        }.filter { !$0.isImage }
    }

    func testRepeatedCardNamesAcross380RoundsRestoreTheNamedPairAndDocumentPositions() async throws {
        let positions = [4, 79, 154, 229, 304, 379]
        let labels = ["晨雾", "流星", "竹林", "海浪", "星河", "落日"]
        let colors: [UIColor] = [.red, .green, .blue, .purple, .orange, .cyan]
        var cards = [BundleFiles]()
        var messages = [ChatMessage]()
        for n in 1...380 {
            if let i = positions.firstIndex(of: n) {
                let card = try makeFiles("TRACE\(n)X", color: colors[i], api: .anthropic, stem: "card")
                cards.append(card)
                messages.append(ChatMessage(role: .user,
                    content: "这组图片与文档的名称是「\(labels[i])」。请收存。", files: [card.photo, card.plain]))
            } else {
                messages.append(ChatMessage(role: .user, content: "条目 \(n)"))
            }
            messages.append(ChatMessage(role: .assistant, content: "收到。"))
        }
        let url = databaseURL()
        var chat = ChatSession(messages: messages)
        chat.ensureTreeNormalized()
        let rounds = ContextCompaction.contextRounds(in: chat.visibleMessages())
        var spans = [CompactionSpan]()
        for start in stride(from: 0, to: 372, by: 24) {
            let slice = Array(rounds[start..<min(start + 24, 372)])
            let target = ContextCompaction.buildTarget(rawSlice: slice, startOffset: start, previousSummaries: [])
            let types = Dictionary(uniqueKeysWithValues: slice.flatMap { $0.question.files }
                .filter { !$0.isImage }.map { ($0.id, "reference") })
            let json = try JSONSerialization.data(withJSONObject: ["doc_types": types])
            let raw = String(decoding: json, as: UTF8.self) + "\n材料已分类存档。"
            spans.append(try ContextCompaction.validateSummary(raw, target: target, source: .auto, model: "fixture"))
        }
        chat.compactions = spans
        chat = try reopen(chat, at: url)
        XCTAssertEqual(originals(chat, "继续").map(\.id), Array(cards.dropFirst().map { $0.plain.id }))
        let checks = [
            ("回看第4轮交给你的「晨雾」图片和 TXT 文档", 0),
            ("最早发的「晨雾」那份 TXT 原文的项目核验码是什么？", 0),
            ("晨雾 TXT", 0), ("第2份文档", 1), ("最早的那份文档", 0), ("第４轮的 TXT", 0)
        ]
        for (query, idx) in checks {
            let wire = try await capture(.anthropic, chat: chat, url: url, query: query, role: "Keeper")
            XCTAssertTrue(wire.userText.contains("原对话第\(positions[idx])轮第1份"), query)
            XCTAssertEqual(wire.omitted, 0, query)
            for (i, file) in cards.enumerated() {
                XCTAssertEqual(wire.userText.components(separatedBy: "PLAIN_\(file.tag)").count - 1,
                               i == idx ? 1 : 0, query)
            }
            if query.contains("图片") {
                XCTAssertEqual(wire.images, [cards[idx].png])
                XCTAssertEqual(wire.recalled, [cards[idx].photo.id])
            }
        }
    }

    func testAutomaticByteBoundariesStillAllowExplicitInPolicyRetrieval() async throws {
        for rule in [false, true] {
            let limit = rule ? 81_920 : 40_960
            for size in [limit, limit + 1] {
                let url = databaseURL()
                let marker = "SIZE_\(size)_END"
                let data = Data((String(repeating: "x", count: size - marker.utf8.count) + marker).utf8)
                let file = try save(data, "ledger.txt")
                let q = ChatMessage(role: .user, content: "请收存。", files: [file])
                let a = ChatMessage(role: .assistant, content: "收到。")
                let chat = try reopen(compact([q, a], types: [file.id: rule ? "rule_or_persona" : "reference"]), at: url)
                XCTAssertEqual(originals(chat, "继续").map(\.id), size == limit ? [file.id] : [])
                let wire = try await capture(.anthropic, chat: chat, url: url, query: "查找第一轮的 ledger.txt")
                XCTAssertTrue(wire.userText.contains(marker), "size=\(size)")
                XCTAssertTrue(wire.userText.contains("SAVED_SUMMARY"))
                XCTAssertEqual(wire.omitted, 0)
            }
        }
    }

    func testMissingExcludedAndDeclinedDocumentsNeverFallThroughToANamesake() async throws {
        let url = databaseURL()
        let first = try save(Data("FIRST_ORIGINAL".utf8), "card.txt")
        let other = try save(Data("OTHER_ORIGINAL".utf8), "card.txt")
        let answer = ChatMessage(role: .assistant, content: "明白。")
        for (index, state) in ["excluded", "declined", "missing"].enumerated() {
            var source = first
            if state == "excluded" { source.excludeFromMemory = true }
            if state == "missing" {
                source.serverId = "file-stale"
                source.serverIdScope = "unrelated-scope"
                try FileManager.default.removeItem(at: XCTUnwrap(AttachmentStore.localURL(for: source)))
            }
            let q = ChatMessage(role: .user, content: "资料一", files: [source])
            let otherQ = ChatMessage(role: .user, content: "资料二", files: [other])
            let types = [source.id: "reference", other.id: "reference"]
            let stored = try compact([q, answer, otherQ, ChatMessage(role: .assistant, content: "好的。")], types: types)
            let chat = try reopen(stored, at: url, revision: UInt64(index + 1))
            let query = state == "declined" ? "不要再使用之前的文档。" : "第1份文档的编号是什么？"
            for api in protocols {
                let wire = try await capture(api, chat: chat, url: url, query: query)
                XCTAssertEqual(wire.omitted, state == "declined" ? 0 : 1, "\(api.rawValue) \(state)")
                XCTAssertTrue(wire.ids.isEmpty)
                XCTAssertTrue(wire.userText.contains("SAVED_SUMMARY"))
                XCTAssertFalse(wire.json.contains("FIRST_ORIGINAL"))
                XCTAssertFalse(wire.json.contains("OTHER_ORIGINAL"))
                XCTAssertFalse(wire.json.contains("file-stale"))
                XCTAssertEqual(wire.userText.contains("历史文档未提供"), state != "declined")
            }
        }
    }

    func testOneOffCanBeExplicitlyRequestedButOptOutAndReplacementRemainBinding() async throws {
        let file = try save(Data("ONCE_ORIGINAL".utf8), "once.txt")
        let other = try save(Data("UNRELATED_REFERENCE".utf8), "other.txt")
        for (index, caption) in ["收到后请归档。", "请勿保存这份文件，仅限本轮使用。"].enumerated() {
            let url = databaseURL()
            let q = ChatMessage(role: .user, content: caption, files: [file])
            let messages = [q, ChatMessage(role: .assistant, content: "收到。"),
                            ChatMessage(role: .user, content: "另一份", files: [other]),
                            ChatMessage(role: .assistant, content: "知道了。")]
            let chat = try reopen(compact(messages, types: [file.id: "one_off", other.id: "reference"]), at: url)
            XCTAssertEqual(originals(chat, "继续").map(\.id), [other.id])
            for api in protocols {
                let wire = try await capture(api, chat: chat, url: url, query: "请查第一轮的 once.txt")
                XCTAssertEqual(wire.omitted, index, api.rawValue)
                XCTAssertEqual(wire.userText.contains("ONCE_ORIGINAL"), index == 0)
                XCTAssertEqual(wire.userText.contains("历史文档未提供"), index == 1)
                XCTAssertTrue(wire.userText.contains("UNRELATED_REFERENCE"))
            }
        }
        let url = databaseURL()
        let old = try save(Data(("OBSOLETE_RULE" + String(repeating: "x", count: 80)).utf8), "rules.txt")
        let update = try save(Data(("ACTIVE_RULE" + String(repeating: "y", count: 80)).utf8), "rules.txt")
        let messages = [ChatMessage(role: .user, content: "旧约定", files: [old]),
                        ChatMessage(role: .assistant, content: "收到。"),
                        ChatMessage(role: .user, content: "更新约定", files: [update]),
                        ChatMessage(role: .assistant, content: "收到。")]
        let chat = try reopen(compact(messages, types: [old.id: "rule_or_persona", update.id: "rule_replace:\(old.id)"]), at: url)
        let missing = try await capture(.anthropic, chat: chat, url: url, query: "查看第一轮的 rules.txt")
        XCTAssertFalse(missing.userText.contains("OBSOLETE_RULE"))
        XCTAssertTrue(missing.userText.contains("ACTIVE_RULE"))
        XCTAssertTrue(missing.userText.contains("历史文档未提供"))
        XCTAssertEqual(missing.omitted, 1)
        let declined = try await capture(.openai, chat: chat, url: url, query: "不要使用之前的文档。")
        XCTAssertFalse(declined.userText.contains("OBSOLETE_RULE"))
        XCTAssertFalse(declined.userText.contains("ACTIVE_RULE"))
        XCTAssertTrue(declined.userText.contains("SAVED_SUMMARY"))
    }

    func testNamedWordBeforeAndAfterUploadNeverBorrowsTheSecondCopy() async throws {
        let a = try makeFiles("EARLY", color: .red, api: .anthropic, stem: "sample")
        let b = try makeFiles("LATE", color: .blue, api: .anthropic, stem: "sample")
        let query = "第一轮的 sample.docx，请勿猜第二轮"
        let ctx = context(.anthropic)
        var pending = a.word
        pending.serverId = "file-foreign"
        pending.serverIdScope = "foreign"
        let q = ChatMessage(role: .user, content: "第一份", files: [pending])
        let messages = [q, ChatMessage(role: .assistant, content: "收到。"),
                        ChatMessage(role: .user, content: "第二份", files: [b.word]),
                        ChatMessage(role: .assistant, content: "收到。")]
        for compacted in [false, true] {
            let url = databaseURL()
            var chat = try compact(messages, types: [pending.id: "reference", b.word.id: "reference"])
            if !compacted { chat.compactions = nil }
            chat = try reopen(chat, at: url)
            var planned = [FileAttachment]()
            _ = ContextCompaction.projectContextItems(history: chat.visibleMessages(), compactions: chat.compactions,
                documentRequest: DocumentRecall(query: query, context: ctx, preparingUpload: true),
                onDocumentSelected: { planned.append($0) },
                readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
            XCTAssertEqual(planned, [pending])
            let unavailable = try await capture(.anthropic, chat: chat, url: url, query: query)
            XCTAssertTrue(unavailable.ids.isEmpty)
            XCTAssertEqual(unavailable.omitted, 1)
            XCTAssertTrue(unavailable.userText.contains("历史文档未提供"))
            var previous = pending
            for (index, id) in ["file-initial", "file-refreshed"].enumerated() {
                let key = AttachmentUploadKey(previous)
                chat.messages[0] = AttachmentUploadKey.applying([key: id], scope: ctx.scope, to: chat.messages[0])
                chat = try reopen(chat, at: url, revision: UInt64(index + 2))
                previous = try XCTUnwrap(chat.messages.first?.files.first)
                let wire = try await capture(.anthropic, chat: chat, url: url, query: query, role: "Archivist")
                XCTAssertEqual(wire.ids, [id], "compacted=\(compacted)")
                XCTAssertEqual(wire.omitted, 0)
                XCTAssertFalse(wire.userText.contains("历史文档未提供"))
                XCTAssertFalse(wire.json.contains("file-foreign"))
            }
        }
    }

    func testRefusedTurnStillReservesItsVisibleRoundAndDocumentNumber() async throws {
        let hidden = try save(Data("REFUSED_ORIGINAL".utf8), "card.txt")
        let visible = try save(Data("VISIBLE_ORIGINAL".utf8), "card.txt")
        let messages = [
            ChatMessage(role: .assistant, content: "欢迎。"),
            ChatMessage(role: .user, content: "第一组", files: [hidden]),
            ChatMessage(role: .assistant, content: "无法处理", stopReason: "refusal"),
            ChatMessage(role: .user, content: "第二组", files: [visible]),
            ChatMessage(role: .assistant, content: "收到。")
        ]
        for archived in [false, true] {
            let url = databaseURL()
            var chat = try compact(messages, types: [visible.id: "reference"])
            if !archived { chat.compactions = nil }
            chat = try reopen(chat, at: url)
            for query in ["第一轮的 card.txt", "第1份文档"] {
                let wire = try await capture(.anthropic, chat: chat, url: url, query: query)
                XCTAssertEqual(wire.omitted, 1, query)
                XCTAssertTrue(wire.userText.contains("历史文档未提供"), query)
                XCTAssertFalse(wire.json.contains("REFUSED_ORIGINAL"), query)
                XCTAssertFalse(wire.json.contains("VISIBLE_ORIGINAL"), query)
            }
            let wire = try await capture(.anthropic, chat: chat, url: url, query: "第二轮的 card.txt")
            XCTAssertEqual(wire.omitted, 0)
            XCTAssertFalse(wire.json.contains("REFUSED_ORIGINAL"))
            XCTAssertTrue(wire.userText.contains("VISIBLE_ORIGINAL"))
            XCTAssertEqual(wire.userText.contains("原对话第2轮第1份"), archived)
        }
    }

    func testOffBranchAliasCannotSelectAnotherBranchsNamesakeAfterReopen() async throws {
        let url = databaseURL()
        let morning = try save(Data("MORNING_ORIGINAL".utf8), "card.txt")
        let sunset = try save(Data("SUNSET_ORIGINAL".utf8), "card.txt")
        let opening = ChatMessage(role: .assistant, content: "欢迎。")
        let qa = ChatMessage(role: .user, content: "名称是「晨雾」。请收存。", files: [morning])
        let aa = ChatMessage(role: .assistant, content: "已收到。")
        let qb = ChatMessage(role: .user, content: "名称是「落日」。请收存。", files: [sunset])
        let ab = ChatMessage(role: .assistant, content: "已收到。")
        var chat = try compact([opening, qa, aa], types: [morning.id: "reference"])
        let sibling = try compact([qb, ab], types: [sunset.id: "reference"])
        chat.appendBranch(parentId: opening.id, newMessages: [qb, ab])
        chat.compactions?.append(try XCTUnwrap(sibling.compactions?.first))
        chat.selectVersion(messageId: qb.id)
        chat = try reopen(chat, at: url)
        for query in ["最早的「晨雾」TXT", "晨雾 TXT"] {
            let unavailable = try await capture(.anthropic, chat: chat, url: url, query: query, role: "Archivist")
            XCTAssertEqual(unavailable.omitted, 1, query)
            XCTAssertTrue(unavailable.userText.contains("历史文档未提供"), query)
            XCTAssertFalse(unavailable.json.contains("MORNING_ORIGINAL"), query)
            XCTAssertFalse(unavailable.json.contains("SUNSET_ORIGINAL"), query)
        }
        let selected = try await capture(.anthropic, chat: chat, url: url, query: "落日 TXT", role: "Archivist")
        XCTAssertEqual(selected.omitted, 0)
        XCTAssertTrue(selected.userText.contains("SUNSET_ORIGINAL"))
        XCTAssertFalse(selected.json.contains("MORNING_ORIGINAL"))
        chat.selectVersion(messageId: qa.id)
        chat = try reopen(chat, at: url, revision: 2)
        let restored = try await capture(.anthropic, chat: chat, url: url, query: "晨雾 TXT", role: "Archivist")
        XCTAssertEqual(restored.omitted, 0)
        XCTAssertTrue(restored.userText.contains("MORNING_ORIGINAL"))
        XCTAssertFalse(restored.json.contains("SUNSET_ORIGINAL"))
    }

    func testOptOutInOriginalTurnAlsoSuppressesIncorrectAutomaticRuleAnchors() async throws {
        let url = databaseURL()
        let draft = try save(Data(("NO_STORAGE_ORIGINAL" + String(repeating: "x", count: 64)).utf8), "draft.txt")
        let q = ChatMessage(role: .user, content: "请勿保存这份文件，仅限本轮使用。", files: [draft])
        let a = ChatMessage(role: .assistant, content: "明白。")
        let chat = try reopen(compact([q, a], types: [draft.id: "rule_or_persona"]), at: url)
        for api in protocols {
            for query in ["继续。", "第一轮的 draft.txt", "请勿引用之前的文档。"] {
                let wire = try await capture(api, chat: chat, url: url, query: query)
                XCTAssertFalse(wire.json.contains("NO_STORAGE_ORIGINAL"), query)
                XCTAssertTrue(wire.userText.contains("SAVED_SUMMARY"), query)
                XCTAssertEqual(wire.omitted, query.contains("draft.txt") ? 1 : 0, query)
            }
        }
    }

    func testMixedRefusalsRespectTheRequestedKindAndLongMessageSuffix() async throws {
        let files = try makeFiles("PRIOR", color: .magenta, api: .anthropic, stem: "card")
        let q = ChatMessage(role: .user, content: "请收存。", files: [files.photo, files.plain])
        let a = ChatMessage(role: .assistant, content: "已收到。")
        let long = "请查第一轮的 card.txt。" + String(repeating: "说明。", count: 900) + "别用历史图片或文档。"
        let queries = [
            ("别用旧图片，请看第一份文档。", false, true),
            ("不要用以前的文档，回看第一张图。", true, false),
            ("不要发送旧附件。", false, false), (long, false, false)
        ]
        for archived in [false, true] {
            let url = databaseURL()
            var chat = try compact([q, a], types: [files.plain.id: "rule_or_persona"])
            if !archived { chat.compactions = nil }
            chat = try reopen(chat, at: url)
            for (query, image, text) in queries {
                let wire = try await capture(.anthropic, chat: chat, url: url, query: query)
                let detail = String(query.suffix(24))
                XCTAssertEqual(wire.images, image ? [files.png] : [], detail)
                XCTAssertEqual(wire.userText.contains("PLAIN_PRIOR"), text, detail)
                XCTAssertEqual(wire.omitted, 0, detail)
            }
        }
    }

    func testOriginalTurnOnlyAtEndOfCaptionBlocksImageAndDocumentRecall() async throws {
        let url = databaseURL()
        let files = try makeFiles("TEMPORARY", color: .blue, api: .anthropic)
        let caption = String(repeating: "说明。", count: 900) + "两份原件仅限本轮。"
        let q = ChatMessage(role: .user, content: caption, files: [files.photo, files.plain])
        let a = ChatMessage(role: .assistant, content: "收到。")
        let chat = try reopen(compact([q, a], types: [files.plain.id: "rule_or_persona"]), at: url)
        let key = ImageMemoryKey(session: chat.id, message: q.id, attachment: files.photo.id)
        XCTAssertNil(ImageMemory.source(key, in: chat.visibleMessages()))
        XCTAssertTrue(try XCTUnwrap(AIClient.contextRounds(chat.visibleMessages()).first).question.files.isEmpty)
        let wire = try await capture(.anthropic, chat: chat, url: url,
                                     query: "请回看第一轮的图片和 TXT 文档。", role: "Archivist")
        XCTAssertTrue(wire.images.isEmpty)
        XCTAssertTrue(wire.recalled.isEmpty)
        XCTAssertFalse(wire.json.contains("PLAIN_TEMPORARY"))
        XCTAssertEqual(wire.omitted, 1)
        XCTAssertTrue(wire.userText.contains("历史文档未提供"))
    }

    func testNewNamesakeWinsUnlessComparingWithAnExplicitHistoricalSource() async throws {
        let old = try save(Data(("OLD_CARD_BODY" + String(repeating: "x", count: 70)).utf8), "card.txt")
        let fresh = try save(Data("FRESH_CARD_BODY".utf8), "card.txt")
        let q = ChatMessage(role: .user, content: "收好。", files: [old])
        let a = ChatMessage(role: .assistant, content: "收到。")
        for mode in ["raw", "reference", "rule_or_persona"] {
            let url = databaseURL()
            var chat = try compact([q, a], types: [old.id: mode])
            if mode == "raw" { chat.compactions = nil }
            chat = try reopen(chat, at: url)
            for api in protocols {
                for query in ["继续。", "看刚上传的文档。", "比较第一轮的 card.txt 和这次上传的新版。"] {
                    let wire = try await capture(api, chat: chat, url: url, query: query, current: [fresh])
                    XCTAssertEqual(wire.userText.components(separatedBy: "FRESH_CARD_BODY").count - 1, 1)
                    XCTAssertEqual(wire.userText.components(separatedBy: "OLD_CARD_BODY").count - 1,
                                   query.contains("第一轮") ? 1 : 0, "\(mode) \(api.rawValue) \(query)")
                    XCTAssertEqual(wire.omitted, 0)
                }
            }
        }
    }

    func testReverseOrderQuotedFieldAndTwoHistoricTargetsNeverSelectTheWrongCopy() async throws {
        let url = databaseURL()
        var messages = [ChatMessage]()
        var types = [String: String]()
        for index in 1...5 {
            let file = try save(Data("BODY_NUM_\(index)".utf8), "card.txt")
            types[file.id] = "reference"
            messages.append(ChatMessage(role: .user, content: "存档。", files: [file]))
            messages.append(ChatMessage(role: .assistant, content: "收到。"))
        }
        let chat = try reopen(compact(messages, types: types), at: url)
        let queries = [("倒数第2份文档", 4), ("第一份文档里的「验证码」是什么？", 1),
                       ("对比第一份和第三份文档", 0), ("比较第1轮和第5轮的 card.txt", 0), ("倒数第六份", 0)]
        for (query, expected) in queries {
            let wire = try await capture(.anthropic, chat: chat, url: url, query: query)
            for i in 1...5 { XCTAssertEqual(wire.userText.contains("BODY_NUM_\(i)"), expected == i, query) }
            XCTAssertEqual(wire.omitted, expected == 0 ? 1 : 0, query)
            XCTAssertEqual(wire.userText.contains("历史文档未提供"), expected == 0, query)
        }
    }

    func testMissingChineseFilenameCannotFallBackToAnotherPDFInSameTurn() async throws {
        let url = databaseURL()
        let files = try makeFiles("CONTRACT", color: .brown, api: .anthropic, stem: "合同")
        let q = ChatMessage(role: .user, content: "请收存。", files: [files.paper])
        let a = ChatMessage(role: .assistant, content: "收到。")
        let chat = try reopen(compact([q, a], types: [files.paper.id: "reference"]), at: url)
        let missing = try await capture(.anthropic, chat: chat, url: url, query: "第一轮的预算.pdf")
        XCTAssertTrue(missing.papers.isEmpty)
        XCTAssertEqual(missing.omitted, 1)
        XCTAssertTrue(missing.userText.contains("历史文档未提供"))
        let actual = try await capture(.anthropic, chat: chat, url: url, query: "第一轮的合同.pdf")
        XCTAssertEqual(actual.papers, [files.pdf])
        XCTAssertEqual(actual.omitted, 0)
    }

    func testShortCompleteReplacementSupersedesLongRuleBeforeAndAfterDelivery() async throws {
        let url = databaseURL()
        let old = try save(Data(("OLD_LONG_RULE" + String(repeating: "x", count: 80)).utf8), "rules.txt")
        let update = try save(Data("NEW_SHORT_RULE".utf8), "rules.txt")
        let messages = [ChatMessage(role: .user, content: "旧规则", files: [old]),
                        ChatMessage(role: .assistant, content: "收到。"),
                        ChatMessage(role: .user, content: "新版替换原规则。", files: [update]),
                        ChatMessage(role: .assistant, content: "已更新。")]
        let types = [old.id: "rule_or_persona", update.id: "rule_replace:\(old.id)"]
        let chat = try reopen(compact(messages, types: types), at: url)
        let rounds = AIClient.contextRounds(chat.visibleMessages())
        let target = ContextCompaction.buildTarget(rawSlice: rounds, startOffset: 0, previousSummaries: [])
        let transcript = ContextCompaction.formatTranscriptForCompaction(target,
            attachmentTextResolver: { AttachmentStore.readTextForCompaction(for: $0) })
        XCTAssertTrue(transcript.contains(update.id))
        XCTAssertFalse(ContextCompaction.isEligibleRuleOriginal(update, text: "NEW_SHORT_RULE"))
        for api in protocols {
            for query in ["继续。", "第一轮的 rules.txt"] {
                let wire = try await capture(api, chat: chat, url: url, query: query)
                XCTAssertFalse(wire.userText.contains("OLD_LONG_RULE"))
                XCTAssertEqual(wire.userText.components(separatedBy: "NEW_SHORT_RULE").count - 1, 1)
                XCTAssertEqual(wire.omitted, query.contains("第一轮") ? 1 : 0)
            }
        }
    }

    func testSingleOrdinalRetainsActiveRulesImageAndCurrentFileDuringPreparationAndDelivery() async throws {
        let url = databaseURL()
        let files = try makeFiles("ORDER", color: .purple, api: .anthropic)
        let prior = try save(Data(("OLD_RULE" + String(repeating: "x", count: 60)).utf8), "rules.txt")
        let update = try save(Data("ACTIVE_RULE".utf8), "rules.txt")
        let short = try save(Data("SHORT_RULE".utf8), "style.txt")
        let current = try save(Data("CURRENT_UPLOAD".utf8), "fresh.txt")
        let messages = [
            ChatMessage(role: .user, content: "图片和资料请收好。", files: files.all),
            ChatMessage(role: .assistant, content: "收到。"),
            ChatMessage(role: .user, content: "这些是规则。", files: [prior, short]),
            ChatMessage(role: .assistant, content: "明白。"),
            ChatMessage(role: .user, content: "替换原规则。", files: [update]),
            ChatMessage(role: .assistant, content: "已更新。")
        ]
        let types = [files.plain.id: "reference", files.word.id: "reference",
                     prior.id: "rule_or_persona", short.id: "rule_or_persona", update.id: "rule_replace:\(prior.id)"]
        let chat = try reopen(compact(messages, types: types), at: url)
        let query = "请回看第一张图，按我发送文档的顺序，第二份文档里的项目核验码是什么？"
        let plan = DocumentRecall(query: query, context: context(.anthropic), preparingUpload: true, currentFiles: [current])
        var selected = [FileAttachment]()
        let projection = ContextCompaction.projectContextItems(history: chat.visibleMessages(), compactions: chat.compactions,
            documentRequest: plan, onDocumentSelected: { selected.append($0) },
            readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
        XCTAssertEqual(selected, [files.word])
        let projected = projection.flatMap { item -> [FileAttachment] in
            switch item {
            case .compaction(_, let carried): return carried
            case .round(let q, _): return q.files
            }
        }
        XCTAssertEqual(Set(projected.map(\.id)), Set([files.photo.id, files.word.id, short.id]))
        let wire = try await capture(.anthropic, chat: chat, url: url, query: query, current: [current])
        XCTAssertEqual(wire.ids, ["file-word-ORDER"])
        XCTAssertEqual(wire.images, [files.png])
        XCTAssertTrue(wire.papers.isEmpty)
        XCTAssertFalse(wire.userText.contains("PLAIN_ORDER"))
        XCTAssertFalse(wire.userText.contains("OLD_RULE"))
        for marker in ["ACTIVE_RULE", "SHORT_RULE", "CURRENT_UPLOAD", "SAVED_SUMMARY"] {
            XCTAssertEqual(wire.userText.components(separatedBy: marker).count - 1, 1, marker)
        }
        XCTAssertEqual(wire.omitted, 0)
    }

    func testSingleOrdinalPreservesUncompressedRuleSignalsAndRenamedRuleCopies() async throws {
        let files = try makeFiles("ORDINAL_RAW", color: .green, api: .anthropic)
        let content = Data(("ACTIVE_COPY" + String(repeating: "x", count: 60)).utf8)
        let rule = try save(content, "policy.txt")
        let renamed = try save(content, "renamed.txt")
        let captioned = try save(Data("BY_CAPTION".utf8), "notes.txt")
        let named = try save(Data("BY_FILENAME".utf8), "rules.txt")
        let ordinary = try save(Data("UNRELATED_BODY".utf8), "archive.txt")
        let current = try save(Data("CURRENT_RAW_UPLOAD".utf8), "current.txt")
        let messages = [
            ChatMessage(role: .user, content: "先存一份资料。", files: [rule]),
            ChatMessage(role: .assistant, content: "收到。"),
            ChatMessage(role: .user, content: "这里有图片和文档。", files: [files.photo, files.word, files.paper]),
            ChatMessage(role: .assistant, content: "收到。"),
            ChatMessage(role: .user, content: "这份作为全局规则。", files: [captioned]),
            ChatMessage(role: .assistant, content: "明白。"),
            ChatMessage(role: .user, content: "补充资料。", files: [named, renamed, ordinary]),
            ChatMessage(role: .assistant, content: "收到。")
        ]
        for archived in [false, true] {
            let url = databaseURL()
            var chat = try compact(messages, types: [rule.id: "rule_or_persona"], through: 1)
            if !archived { chat.compactions = nil }
            chat = try reopen(chat, at: url)
            let wire = try await capture(.anthropic, chat: chat, url: url,
                query: "第一张图和第二份文档里的核验码是什么？", current: [current])
            XCTAssertEqual(wire.ids, ["file-word-ORDINAL_RAW"])
            XCTAssertEqual(wire.images, [files.png])
            XCTAssertTrue(wire.papers.isEmpty)
            XCTAssertTrue(wire.userText.contains("原对话第2轮第1份 · 全程第2份"))
            XCTAssertFalse(wire.userText.contains("UNRELATED_BODY"))
            for marker in ["BY_CAPTION", "BY_FILENAME", "CURRENT_RAW_UPLOAD"] {
                XCTAssertEqual(wire.userText.components(separatedBy: marker).count - 1, 1, marker)
            }
            if archived {
                XCTAssertTrue(wire.userText.contains("renamed.txt"))
                XCTAssertEqual(wire.userText.components(separatedBy: "ACTIVE_COPY").count - 1, 1)
            }
            XCTAssertEqual(wire.omitted, 0)
        }
    }

    func testRequestedOriginalUsesOneOfFourSlotsWithoutOverwritingRulesOrReadingRolePrefixes() async throws {
        let url = databaseURL()
        let rule = try save(Data(("STATIC_RULE" + String(repeating: "z", count: 90)).utf8), "rule.txt")
        var messages = [ChatMessage]()
        var files = [FileAttachment]()
        var types = [rule.id: "rule_or_persona"]
        for index in 0..<7 {
            let file = try save(Data("ARCHIVE_\(index)_TOKEN".utf8), "ledger-\(index).txt")
            files.append(file)
            types[file.id] = "reference"
            let list = index == 0 ? [file, rule] : [file]
            messages.append(ChatMessage(role: .user, content: "继续记录。", files: list))
            messages.append(ChatMessage(role: .assistant, content: "明白。"))
        }
        let chat = try reopen(compact(messages, types: types), at: url)
        let ordinary = originals(chat, "继续")
        XCTAssertEqual(ordinary.map(\.id), Array(files.suffix(4)).map(\.id))
        let query = "查阅第一轮的 ledger-0.txt"
        let explicit = originals(chat, query)
        XCTAssertEqual(explicit.count, 4)
        XCTAssertEqual(explicit.filter { $0.id == files[0].id }.count, 1)
        let wire = try await capture(.anthropic, chat: chat, url: url, query: query, role: "Clerk")
        XCTAssertTrue(wire.userText.contains("ARCHIVE_0_TOKEN"))
        XCTAssertTrue(wire.userText.contains("SAVED_SUMMARY"))
        XCTAssertEqual(wire.userText.components(separatedBy: "STATIC_RULE").count - 1, 1)
        XCTAssertEqual(wire.userText.components(separatedBy: "_TOKEN").count - 1, 4)
        var params = ScriptedStream.request(.anthropic, host: "request.anthropic.test.invalid")
        params.history = chat.visibleMessages()
        params.compactions = chat.compactions
        params.originalDocumentQuery = query
        params.question.content = "第7轮的 ledger-6.txt\n\n" + query
        let synthesis = DirectorContext.synthesis(from: params, prompt: "第6轮的 ledger-5.txt", model: "fixture")
        for request in [params, synthesis] {
            let projected = request.projectedItems(readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) })
            let restored = projected.compactMap { item -> String? in
                if case .round(let question, _) = item { return question.files.first?.id }
                return nil
            }
            XCTAssertEqual(restored, [files[0].id])
        }
    }
}
