import Foundation
import UIKit
import XCTest
@testable import Nuwa

final class ImageMemoryTests: XCTestCase {
    private func fixture(_ name: String) -> FileAttachment {
        FileAttachment(id: name, name: name + ".png", size: 100, isImage: true, mimeType: "image/png", localFileName: name + ".png")
    }

    private func context(_ api: ApiProtocol = .openai) -> AttachmentRequestContext {
        AttachmentRequestContext(apiProtocol: api, useAccount: false, baseURL: "https://fixture.test.invalid",
                                 secret: "fixture", model: "test")
    }

    func testNamesPositionsComparisonsAndTiesAreBoundedToTheAuthorizedPool() {
        let rows: [ImageRecallRanker.Entry] = [
            .init(key: 1, round: 4, ordinal: 1, slot: 0, caption: "这张图叫紫藤花架，请只回收到。", fileName: "a.png"),
            .init(key: 2, round: 8, ordinal: 2, slot: 0, caption: "把照片命名为「海边栈桥」", fileName: "b.png"),
            .init(key: 3, round: 8, ordinal: 3, slot: 1, caption: "隧道出口", fileName: "c.png"),
            .init(key: 4, round: 20, ordinal: 4, slot: 0, caption: "Call this image Pine Cabin, just say received.", fileName: "d.png"),
            .init(key: 5, round: 0, ordinal: 0, slot: 0, caption: "", fileName: "", aliases: ["异乡灯塔"], local: false)
        ]
        let checks: [(String, [Int])] = [
            ("还记得紫藤花架吗？", [1]), ("the fourth image", [4]), ("第４张照片", [4]),
            ("第8轮第二张图片", [3]), ("倒数第二张图", [3]), ("上一张图", [4]), ("Round #4 photo", [1]),
            ("比较第四张和第一张图片", [4, 1]), ("Compare the first and fourth images", [1, 4]),
            ("对比紫藤花架和海边栈桥", [1, 2]), ("最近两张图的区别是什么？", [3, 4]),
            ("还记得异乡灯塔那张图吗", [5]), ("第9轮的照片", []), ("不要看之前的图片", []),
            ("生成一张图", []), ("只回复收到", []), ("第4轮我们聊了什么？", []),
            ("请找那张火山喷发的照片", []), ("Please read the number on the PINE CABIN picture.", [4])
        ]
        for (query, result) in checks {
            XCTAssertEqual(ImageRecallRanker.rank(query, entries: rows).keys, result, query)
        }
        XCTAssertTrue(ImageRecallRanker.rank("第八轮的图片", entries: rows).ambiguous)
        var duplicate = rows[1]
        duplicate.aliases = ["紫藤花架"]
        XCTAssertTrue(ImageRecallRanker.rank("还记得紫藤花架吗？", entries: [rows[0], duplicate]).ambiguous)
        XCTAssertEqual(ImageRecallRanker.labelsForBatch("分别叫「紫藤花架」和「海边栈桥」，请只回收到。", count: 2), ["紫藤花架", "海边栈桥"])
        XCTAssertEqual(ImageRecallRanker.labelsForBatch("第二张叫海边栈桥，第一张叫紫藤花架。", count: 2), ["紫藤花架", "海边栈桥"])
        XCTAssertTrue(ImageRecallRanker.labelsForBatch("这两张都是紫藤花架", count: 2).isEmpty)
    }

    func testUnrelatedPromptsAndLocalPositionsAvoidOpeningOtherChats() {
        for query in ["继续上一段", "给我写首诗", "第八轮第二张图", "第一张照片是什么", "不要使用之前的图片"] {
            XCTAssertFalse(ImageRecallRanker.mayNeedSharedSources(query, hasNewPicture: false), query)
        }
        for query in ["还记得银月森林吗？", "对比紫藤花架和海边栈桥", "哪张照片上有紫色头发？", "还记得异乡灯塔那张图吗"] {
            XCTAssertTrue(ImageRecallRanker.mayNeedSharedSources(query, hasNewPicture: false), query)
        }
        XCTAssertFalse(ImageRecallRanker.mayNeedSharedSources("这张图片是什么？", hasNewPicture: true))
    }

    func testVisualDescriptionAndOcrRespectWholeTokensAndNewUploads() throws {
        let rows: [ImageRecallRanker.Entry] = [
            .init(key: 1, round: 2, ordinal: 1, slot: 0, caption: "", fileName: "a.png", description: "白色衣服，银色长发，编号５７９６"),
            .init(key: 2, round: 4, ordinal: 2, slot: 0, caption: "", fileName: "b.png", description: "黑衣，银色长发，157960")
        ]
        XCTAssertEqual(ImageRecallRanker.rank("哪张图片上写着5796？", entries: rows).keys, [1])
        XCTAssertEqual(ImageRecallRanker.rank("请找那张白衣长银发的照片", entries: rows).keys, [1])
        let first = ChatMessage(role: .user, content: "旧图", files: [fixture("a")])
        let history = [first, ChatMessage(role: .assistant, content: "收到")]
        let catalog = ImageMemory.catalog(session: UUID(), history: history, owner: "A", character: nil, notes: [], isReadable: { _ in true })
        let question = ChatMessage(role: .user, content: "这张图是什么？", files: [fixture("b")])
        let result = ImageMemory.lookup(catalog, history: history, compactions: nil, question: question, context: context(), continuing: false)
        let standard = ContextCompaction.projectContextItems(history: history, compactions: nil)
        let projected = try XCTUnwrap(result.plan).project(standard, history: history, current: question.files, imageCap: 8)
        guard case .round(let previous, _) = projected.first else { return XCTFail("Expected history") }
        XCTAssertTrue(previous.files.isEmpty)
        XCTAssertEqual(question.files.map(\.id), ["b"])
    }

    func testOwnerAndCharacterIsolationDoNotImportSourceTextOrReasoning() throws {
        let original = UUID(), destination = UUID()
        let file = fixture("shared")
        let question = ChatMessage(role: .user, content: "source-only", files: [file])
        let key = ImageMemoryKey(session: original, message: question.id, attachment: file.id)
        let owner = ImageMemory.owner(mode: .rankaiFree, api: .openai, endpoint: "https://accounts.test.invalid/", identity: "test-id")
        let other = ImageMemory.owner(mode: .rankaiFree, api: .openai, endpoint: "https://accounts.test.invalid", identity: "other")
        XCTAssertNotEqual(owner, other)
        XCTAssertFalse(owner.contains("test-id"))
        XCTAssertEqual(owner, ImageMemory.owner(mode: .rankaiFree, api: .openai, endpoint: "https://accounts.test.invalid", identity: "test-id"))
        var note = ImageMemoryNote(key: key, owner: owner, localName: file.localFileName, alias: "银月森林", character: "role", visibility: .character)
        XCTAssertTrue(note.mayShare(owner: owner, character: "role", sourceCharacter: "role"))
        XCTAssertFalse(note.mayShare(owner: other, character: "role", sourceCharacter: "role"))
        XCTAssertFalse(note.mayShare(owner: owner, character: "other", sourceCharacter: "role"))
        XCTAssertFalse(note.mayShare(owner: owner, character: "role", sourceCharacter: nil))
        let foreign = ImageMemory.catalog(session: original, history: [question], owner: other, character: nil, notes: [note])
        XCTAssertTrue(foreign.rows.isEmpty)
        XCTAssertTrue(foreign.blocked.contains(ImageMemoryPlan.key(file)))
        let catalog = ImageMemory.catalog(session: destination, history: [], owner: owner, character: "role",
                                          notes: [note], shared: [key: file], isReadable: { _ in true })
        let hit = ImageMemory.lookup(catalog, history: [], compactions: nil,
            question: ChatMessage(role: .user, content: "还记得银月森林那张图片吗？"), context: context(), continuing: false)
        let projected = try XCTUnwrap(hit.plan).project([], history: [], current: [], imageCap: 5)
        guard case .round(let prompt, let reply) = projected.first else { return XCTFail("Shared image missing") }
        XCTAssertEqual(prompt.files.count, 1)
        XCTAssertTrue(prompt.content.contains("银月森林"))
        XCTAssertFalse(prompt.content.contains("source-only"))
        XCTAssertTrue(reply.reasoning.isEmpty)
        note.visibility = .session
        XCTAssertFalse(note.mayShare(owner: owner, character: "role", sourceCharacter: "role"))
        let refused = [question, ChatMessage(role: .assistant, content: "blocked", stopReason: "refusal")]
        XCTAssertNil(ImageMemory.source(key, in: refused))
        for viewer in [owner, other] {
            let hidden = ImageMemory.catalog(session: original, history: refused, owner: viewer, character: nil,
                                             notes: [note], isReadable: { _ in true })
            XCTAssertTrue(hidden.rows.isEmpty)
            XCTAssertTrue(hidden.blocked.contains(ImageMemoryPlan.key(file)))
            let filtered = ImageMemoryPlan.excluding(hidden.blocked, from: refused)
            XCTAssertEqual(filtered.first?.files.first?.excludeFromMemory, true)
            XCTAssertNotEqual(refused.first?.files.first?.excludeFromMemory, true)
        }
    }

    func testDurabilityRevocationStaleCallbackAndDeletionInSourceTransaction() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sessions.json")
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: url)
        let question = ChatMessage(role: .user, content: "private conversation", files: [fixture("a")])
        var chat = ChatSession(messages: [question, ChatMessage(role: .assistant, content: "OK")])
        chat.ensureTreeNormalized()
        try db.save([chat], revisions: [chat.id: 1], legacyURL: url)
        try db.claimImages(question, session: chat.id, owner: "A", legacyURL: url)
        XCTAssertThrowsError(try db.claimImages(question, session: chat.id, owner: "B", legacyURL: url))
        func row(_ database: ChatHistoryPersistence) throws -> ImageMemoryRow {
            let notes = try database.imageNotes(session: chat.id, owner: "A", character: nil, legacyURL: url)
            return try XCTUnwrap(ImageMemory.catalog(session: chat.id, history: chat.visibleMessages(), owner: "A",
                                                     character: nil, notes: notes, isReadable: { _ in true }).rows.first)
        }
        let before = try row(db)
        XCTAssertThrowsError(try db.saveImageNote(before, owner: "A", character: nil, alias: "", visibility: .user, legacyURL: url))
        try db.saveImageNote(before, owner: "A", character: nil, alias: "private alias", visibility: .user, legacyURL: url)
        let reopened = ChatHistoryPersistence()
        _ = try reopened.load(legacyURL: url)
        let shared = try row(reopened)
        XCTAssertEqual(shared.visibility, .user)
        XCTAssertEqual(shared.alias, "private alias")
        XCTAssertFalse(try XCTUnwrap(ChatHistoryPersistence.readRawSessionJSON(chat.id, legacyURL: url)).contains("private alias"))
        XCTAssertEqual(try reopened.imageNotes(session: UUID(), owner: "A", character: nil, legacyURL: url).count, 1)
        XCTAssertTrue(try reopened.imageNotes(session: UUID(), owner: "B", character: nil, legacyURL: url).isEmpty)
        try reopened.saveImageNote(shared, owner: "A", character: nil, alias: "", visibility: .off, legacyURL: url)
        XCTAssertThrowsError(try reopened.saveImageNote(shared, owner: "A", character: nil, alias: "", visibility: .user,
                                                       generated: "late description", legacyURL: url))
        let disabled = try row(reopened)
        XCTAssertTrue(disabled.alias.isEmpty && disabled.description.isEmpty)
        XCTAssertTrue(try reopened.imageNotes(session: UUID(), owner: "A", character: nil, legacyURL: url).isEmpty)
        chat.messages[0].files = []
        try reopened.save([chat], revisions: [chat.id: 2], legacyURL: url)
        XCTAssertTrue(try reopened.imageNotes(session: chat.id, owner: "A", character: nil, legacyURL: url).isEmpty)
        XCTAssertThrowsError(try reopened.saveImageNote(disabled, owner: "A", character: nil, alias: "", visibility: .session, legacyURL: url))
    }

    func testCloningPreservesOwnershipAndDoesNotDuplicateACharacterGrant() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sessions.json")
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: url)
        let first = fixture("one")
        let second = fixture("two")
        let question = ChatMessage(role: .user, content: "两张图分别叫蓝莓和草莓", files: [first, second])
        var source = ChatSession(messages: [question, ChatMessage(role: .assistant, content: "OK")])
        source.ensureTreeNormalized()
        try db.save([source], revisions: [source.id: 1], legacyURL: url)
        try db.claimImages(question, session: source.id, owner: "owner", legacyURL: url)
        let initial = try db.imageNotes(session: source.id, owner: "", character: nil, legacyURL: url)
        let rows = ImageMemory.catalog(session: source.id, history: source.visibleMessages(), owner: "owner",
            character: "alice", notes: initial, isReadable: { _ in true }).rows
        let shared = try XCTUnwrap(rows.first(where: { $0.file.id == first.id }))
        let disabled = try XCTUnwrap(rows.first(where: { $0.file.id == second.id }))
        try db.saveImageNote(shared, owner: "owner", character: "alice", alias: "蓝莓", visibility: .character, legacyURL: url)
        try db.saveImageNote(disabled, owner: "owner", character: "alice", alias: "", visibility: .off, legacyURL: url)
        let updated = try db.imageNotes(session: source.id, owner: "", character: nil, legacyURL: url)
        let branch = source.clonedAsBranch(existingTitles: [], untitledFallback: "Test", branchSuffix: " copy")
        let copies = ImageMemoryNote.inherited(from: source, by: branch, notes: updated)
        XCTAssertEqual(copies.count, 2)
        XCTAssertTrue(copies.allSatisfy { $0.owner == "owner" && !$0.visibility.shared })
        try db.save([branch, source], revisions: [source.id: 1, branch.id: 1],
                    inheritedImages: [branch.id: copies], legacyURL: url)
        let reopened = ChatHistoryPersistence()
        _ = try reopened.load(legacyURL: url)
        let local = try reopened.imageNotes(session: branch.id, owner: "", character: nil, legacyURL: url)
        XCTAssertEqual(local.first(where: { $0.key.attachment == first.id })?.visibility, .session)
        XCTAssertEqual(local.first(where: { $0.key.attachment == second.id })?.visibility, .off)
        let foreign = ImageMemory.catalog(session: branch.id, history: branch.visibleMessages(), owner: "other",
                                          character: "alice", notes: local, isReadable: { _ in true })
        XCTAssertTrue(foreign.rows.isEmpty)
        XCTAssertEqual(foreign.blocked.count, 2)
        let impossible = try XCTUnwrap(branch.visibleMessages().first)
        XCTAssertThrowsError(try reopened.claimImages(impossible, session: branch.id, owner: "other", legacyURL: url))
        XCTAssertTrue(try reopened.imageNotes(session: UUID(), owner: "owner", character: "bob", legacyURL: url).isEmpty)
        XCTAssertEqual(try reopened.imageNotes(session: UUID(), owner: "owner", character: "alice", legacyURL: url).count, 1)
        try reopened.save([branch], revisions: [branch.id: 1], legacyURL: url)
        XCTAssertTrue(try reopened.imageNotes(session: UUID(), owner: "owner", character: "alice", legacyURL: url).isEmpty)
    }

    func testCompactedOriginalIsSentExactlyOnceOnAllThreeProtocols() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedStream.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { renderer in
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let name = UUID().uuidString + ".png"
        let local = AttachmentStore.filesDirectory.appendingPathComponent(name)
        try image.write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        let file = FileAttachment(name: name, size: image.count, isImage: true, mimeType: "image/png", localFileName: name)
        let q = ChatMessage(role: .user, content: "这张图叫银月森林", files: [file])
        let a = ChatMessage(role: .assistant, content: "收到", reasoning: "hidden")
        let span = CompactionSpan(id: UUID(), startMessageId: q.id, endMessageId: a.id, title: "Summary",
            summary: "A short summary", keywords: nil, editedByUser: nil, source: .manual, coveredRounds: 1,
            originalTokensEstimate: 100, summaryTokensEstimate: 10, model: nil, createdAt: Date(), updatedAt: Date())
        let catalog = ImageMemory.catalog(session: UUID(), history: [q, a], owner: "A", character: nil, notes: [])
        for api in [ApiProtocol.openai, .anthropic, .gemini] {
            let host = "capture." + UUID().uuidString.lowercased() + ".test.invalid"
            var request = ScriptedStream.request(api, host: host)
            request.question.content = "第一张图是什么颜色？"
            request.history = [q, a]
            request.compactions = [span]
            let lookup = ImageMemory.lookup(catalog, history: request.history, compactions: request.compactions,
                question: request.question, context: context(api), continuing: false)
            request.imageMemory = try XCTUnwrap(lookup.plan)
            request.openAIForceInlineFallback = api == .openai
            XCTAssertEqual(lookup.rounds, [1])
            XCTAssertTrue(request.projectedItems().contains { if case .compaction = $0 { return true }; return false })
            ScriptedStream.replies.withLock { $0[host] = .init(status: 200, body: ScriptedStream.complete(api)) }
            defer { ScriptedStream.replies.withLock { $0[host] = nil } }
            let params = request
            try await AIClient.$streamSession.withValue(session) {
                for try await _ in AIClient.streamChat(params) {}
            }
            let result = try XCTUnwrap(ScriptedStream.replies.withLock { $0[host] })
            XCTAssertEqual(result.calls, 1)
            XCTAssertEqual(result.observations.first?.files, ["inline"], api.rawValue)
            XCTAssertEqual(request.history, [q, a])
        }
    }
}
