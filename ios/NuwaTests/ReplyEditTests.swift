import Foundation
import XCTest
@testable import Nuwa

final class ReplyEditTests: XCTestCase {
    private func conversation() -> ChatSession {
        var chat = ChatSession(messages: [
            ChatMessage(role: .user, content: "名字？"),
            ChatMessage(role: .assistant, content: "旧文字", reasoning: "thinking", blocks: [
                .thinking(id: UUID(), text: "thinking", signature: "sig", startedAt: nil, endedAt: nil, elapsedSeconds: 1),
                .text(id: UUID(), text: "沈", citations: [], isTemplate: false),
                .text(id: UUID(), text: "枝\n\n你好", citations: [], isTemplate: false)
            ], stopReason: "stop", usage: MessageTokenUsage(inputTokens: 42, outputTokens: 7), model: "test"),
            ChatMessage(role: .user, content: "继续"),
            ChatMessage(role: .assistant, content: "后续剧情")
        ])
        chat.ensureTreeNormalized()
        return chat
    }

    func testLocalEditRestoresFirstBodyAndPreservesThinkingUsageAndHistory() throws {
        var chat = conversation()
        let old = chat.messages[1]
        let tail = Array(chat.messages.suffix(2))
        let fixed = FixedMemory(kind: .message, text: "精简记忆", sourceMessageIds: [old.id])
        chat.fixedMemories = [fixed]
        let first = try chat.replyEditDraft(old.id, character: true)
        XCTAssertTrue(first.fixed)
        XCTAssertEqual(first.text, "沈枝\n\n你好")
        try chat.saveReplyEdit(first, replacement: "沈栀\n\n你好")
        try chat.saveReplyEdit(chat.replyEditDraft(old.id, character: true), replacement: "沈栀\n\n下午好")
        let encoded = try JSONEncoder().encode(HistoryRecord(chat))
        var reopened = try JSONDecoder().decode(HistoryRecord.self, from: encoded).session
        let reply = reopened.messages[1]
        XCTAssertEqual(reply.id, old.id)
        XCTAssertEqual(reply.model, old.model)
        XCTAssertEqual(reply.createdAt, old.createdAt)
        XCTAssertEqual(reply.usage, old.usage)
        XCTAssertEqual(reply.blocks.first, old.blocks.first)
        XCTAssertEqual(reply.content, "沈栀\n\n下午好")
        XCTAssertEqual(reply.historySearchText, reply.content)
        XCTAssertEqual(reply.fullThinkingContent, "thinking")
        XCTAssertEqual(reply.fullTextContent, reply.content)
        XCTAssertEqual(ReplyPresentation(reply).copyAnswer, reply.content)
        XCTAssertEqual(AIClient.contextRounds(reopened.visibleMessages()).first?.reply.fullTextContent, reply.content)
        XCTAssertEqual(reply.replyEdit?.original, first.text)
        XCTAssertEqual(reopened.fixedMemories, [fixed])
        XCTAssertEqual(Array(reopened.messages.suffix(2)), tail)
        XCTAssertThrowsError(try reopened.saveReplyEdit(first, replacement: "stale"))
        try reopened.saveReplyEdit(reopened.replyEditDraft(old.id, character: true), replacement: nil)
        XCTAssertNil(reopened.messages[1].replyEdit)
        XCTAssertEqual(reopened.messages[1].fullTextContent, first.text)
        XCTAssertEqual(reopened.messages[1].content, first.text)
    }

    func testSummaryOnSiblingBranchBlocksSharedAncestorThenOnlyDiscardItsDisabledSummary() throws {
        var chat = conversation()
        let shared = chat.messages[1]
        let oldLeaf = chat.messages[3]
        let span = CompactionSpan(id: UUID(), startMessageId: chat.messages[0].id, endMessageId: oldLeaf.id,
            title: "覆盖", summary: "旧剧情", source: .manual, coveredRounds: 2, originalTokensEstimate: 200,
            summaryTokensEstimate: 25, model: nil, createdAt: Date(), updatedAt: Date())
        chat.appendBranch(parentId: shared.id, newMessages: [
            ChatMessage(role: .user, content: "另一问"), ChatMessage(role: .assistant, content: "另一答")
        ])
        let before = try chat.replyEditDraft(shared.id, character: false)
        XCTAssertTrue(before.shared)
        XCTAssertThrowsError(try chat.replyEditDraft(oldLeaf.id, character: false))
        chat.compactions = [span]
        XCTAssertThrowsError(try chat.saveReplyEdit(before, replacement: "new"))
        XCTAssertThrowsError(try chat.replyEditDraft(shared.id, character: false)) {
            guard case ReplyEditError.summarized = $0 else { return XCTFail("Expected summary protection") }
        }
        chat.compactions?[0].disabled = true
        let draft = try chat.replyEditDraft(shared.id, character: false)
        XCTAssertEqual(draft.obsoleteSummaries, [span.id])
        try chat.saveReplyEdit(draft, replacement: "corrected")
        XCTAssertTrue(chat.compactions?.isEmpty == true)
        chat.selectVersion(messageId: chat.messages[2].id)
        XCTAssertEqual(chat.visibleMessages()[1].fullTextContent, "corrected")
        XCTAssertEqual(chat.visibleMessages().last, oldLeaf)
    }

    func testEditsPurgeStaleRecallInBothBranchesButRetainBilledUsage() throws {
        var chat = conversation()
        let shared = chat.messages[1].id
        chat.appendBranch(parentId: shared, newMessages: [
            ChatMessage(role: .user, content: "continue"), ChatMessage(role: .assistant, content: "second branch")
        ])
        let targets = chat.messages.indices.filter { chat.messages[$0].role == .assistant && chat.messages[$0].id != shared }
        XCTAssertEqual(targets.count, 2)
        for replacement in ["new" as String?, nil] {
            for index in targets {
                chat.messages[index].recalledMemory = RecalledMemory(roundNumbers: [1], spanTitles: [], blockText: "stale")
                chat.messages[index].usage = MessageTokenUsage(inputTokens: 320, outputTokens: 12)
            }
            let draft = try chat.replyEditDraft(shared, character: false)
            try chat.saveReplyEdit(draft, replacement: replacement)
            for index in targets {
                XCTAssertNil(chat.messages[index].recalledMemory)
                XCTAssertEqual(chat.messages[index].usage?.inputTokens, 320)
                XCTAssertEqual(chat.messages[index].usage?.outputTokens, 12)
                XCTAssertNil(chat.messages[index].usage?.measuredInput)
            }
        }
    }

    func testOnlyCompletePlainRepliesAndBoundedUTF16Revisions() throws {
        var chat = conversation()
        let base = chat.messages[1]
        let draft = try chat.replyEditDraft(base.id, character: false)
        for status in [ReplyStatus.error, .pending, .streaming, .stopped] {
            var copy = base
            copy.status = status
            XCTAssertFalse(copy.canEditReply)
        }
        var copy = base
        copy.stopReason = "stop_sequence"
        XCTAssertTrue(copy.canEditReply)
        copy.parentId = nil
        XCTAssertFalse(copy.canEditReply)
        for reason in ["max_tokens", "refusal", "tool_use", "length"] {
            copy = base
            copy.stopReason = reason
            XCTAssertFalse(copy.canEditReply)
        }
        let citation = TextCitation(url: "https://example.test", title: nil, citedText: nil)
        for block in [
            ReplyBlock.text(id: UUID(), text: "quoted", citations: [citation], isTemplate: false),
            .text(id: UUID(), text: "template", citations: [], isTemplate: true),
            .webSearchResult(id: UUID(), toolUseId: "tool", kind: "search", items: [], errorCode: nil)
        ] {
            copy = base
            copy.blocks.append(block)
            XCTAssertFalse(copy.canEditReply)
        }
        let maximum = String(repeating: "🌱", count: 16_384)
        XCTAssertThrowsError(try chat.saveReplyEdit(draft, replacement: " \n "))
        XCTAssertThrowsError(try chat.saveReplyEdit(draft, replacement: maximum + "a"))
        try chat.saveReplyEdit(draft, replacement: maximum)
        XCTAssertEqual(chat.messages[1].content, maximum)
    }

    func testLongHistoryAndInvalidWireEditMetadata() throws {
        var chat = ChatSession(messages: (0..<3_000).flatMap { index in [
            ChatMessage(role: .user, content: "Q\(index)"), ChatMessage(role: .assistant, content: "A\(index)")
        ] })
        chat.ensureTreeNormalized()
        let target = chat.messages[1].id
        let draft = try chat.replyEditDraft(target, character: false)
        try chat.saveReplyEdit(draft, replacement: "改正")
        XCTAssertEqual(chat.visibleMessages().count, 6_000)
        XCTAssertEqual(chat.messages[1].content, "改正")
        XCTAssertEqual(chat.messages.last?.content, "A2999")
        for invalid in [true, 0, -1, "123", 1.5] as [Any] {
            XCTAssertNil(ReplyEdit.fromArchive(["edited_at": invalid, "original": "hidden"]))
        }
        XCTAssertNil(ReplyEdit.fromArchive(["edited_at": Int64(1), "original": " "])?.original)
        let wire = try JSONSerialization.jsonObject(with: Data(#"{"edited_at":1700000000000,"original":"原文"}"#.utf8))
        XCTAssertEqual(ReplyEdit.fromArchive(wire), ReplyEdit(editedAt: 1_700_000_000_000, original: "原文"))
        let mark = try XCTUnwrap(ReplyEdit.fromArchive(["edited_at": Int64(5)]))
        chat.messages[1].replyEdit = mark
        try chat.saveReplyEdit(chat.replyEditDraft(target, character: false), replacement: "再次编辑")
        XCTAssertNil(chat.messages[1].replyEdit?.original)
    }

    func testArchiveAndMarkdownShareOnlyExposeRevisedTextAndMarker() throws {
        var chat = conversation()
        let draft = try chat.replyEditDraft(chat.messages[1].id, character: false)
        try chat.saveReplyEdit(draft, replacement: "沈栀")
        func roundTrip(_ privateData: Bool) throws -> ChatSession {
            let bytes = try DeepSeekZipExporter.exportSessionsToZip([chat], includePrivateData: privateData)
            let batch = try DeepSeekZipImporter.prepareArchive(bytes)
            return try XCTUnwrap(batch.staging).open().materialize(XCTUnwrap(batch.records.first))
        }
        let shared = try roundTrip(false)
        XCTAssertNotNil(shared.messages[1].replyEdit)
        XCTAssertNil(shared.messages[1].replyEdit?.original)
        XCTAssertEqual(shared.messages[1].fullTextContent, "沈栀")
        XCTAssertTrue(shared.messages[1].fullThinkingContent.isEmpty)
        let backup = try roundTrip(true)
        XCTAssertEqual(backup.messages[1].replyEdit, chat.messages[1].replyEdit)
        XCTAssertEqual(backup.messages[1].fullThinkingContent, "thinking")
        guard case .extended(let enriched) = SessionTreeMerge.compare(local: shared, incoming: backup) else {
            return XCTFail("Private backup should supply the missing original")
        }
        XCTAssertEqual(enriched.messages[1].replyEdit?.original, draft.text)
        XCTAssertEqual(enriched.messages[1].id, shared.messages[1].id)
        XCTAssertEqual(enriched.messages[1].fullThinkingContent, "thinking")
        XCTAssertEqual(enriched.messages[1].historySearchText, "沈栀")
        guard case .identical = SessionTreeMerge.compare(local: enriched, incoming: shared) else {
            return XCTFail("A later public share must preserve the private original")
        }
        var newer = shared
        newer.messages[1].replyEdit = ReplyEdit(editedAt: 123, original: nil)
        guard case .identical = SessionTreeMerge.compare(local: newer, incoming: backup) else {
            return XCTFail("Same body at a different timestamp is not the same revision")
        }
        let md = DeepSeekZipExporter.markdownDocument(title: "share", rounds: AIClient.contextRounds(chat.visibleMessages()))
        XCTAssertTrue(md.contains("用户已编辑"))
        XCTAssertTrue(md.contains("沈栀"))
        XCTAssertFalse(md.contains("沈枝"))
        XCTAssertFalse(md.contains("thinking"))
    }

    func testMergeCannotAttachAnOriginalToAnUneditedOrDifferentReply() throws {
        var chat = ChatSession(messages: [
            ChatMessage(role: .user, content: "Q"), ChatMessage(role: .assistant, content: "A\nB")
        ])
        chat.ensureTreeNormalized()
        var backup = chat
        backup.messages[1].replyEdit = ReplyEdit(editedAt: 123, original: "private")
        backup.messages[1].reasoning = "hidden"
        guard case .identical = SessionTreeMerge.compare(local: chat, incoming: backup) else {
            return XCTFail("An unedited answer cannot inherit a private revision")
        }
        chat.messages[1].replyEdit = ReplyEdit(editedAt: 124, original: nil)
        guard case .identical = SessionTreeMerge.compare(local: chat, incoming: backup) else {
            return XCTFail("The current revision must match")
        }
        // The tree matcher joins adjacent blocks with a newline, the editor does not.
        chat.messages[1].replyEdit = ReplyEdit(editedAt: 123, original: nil)
        chat.messages[1].blocks = [
            .text(id: UUID(), text: "A", citations: [], isTemplate: false),
            .text(id: UUID(), text: "B", citations: [], isTemplate: false)
        ]
        XCTAssertNotEqual(chat.messages[1].fullTextContent, backup.messages[1].fullTextContent)
        guard case .identical = SessionTreeMerge.compare(local: chat, incoming: backup) else {
            return XCTFail("Matching structural keys must not override different displayed text")
        }
    }

    func testMergeSkipsPrivateDataUnderRepeatedAnswersOrAncestorsEvenWhenIDsMatch() throws {
        for duplicateRoot in [false, true] {
            var local = ChatSession(messages: [
                ChatMessage(role: .user, content: "Q"), ChatMessage(role: .assistant, content: "A")
            ])
            local.ensureTreeNormalized()
            local.messages[1].replyEdit = ReplyEdit(editedAt: 123, original: nil)
            var shorter = local
            let duplicate = ChatMessage(role: .assistant, content: "A")
            if duplicateRoot {
                local.appendBranch(parentId: nil, newMessages: [ChatMessage(role: .user, content: "Q"), duplicate])
            } else {
                local.appendBranch(parentId: local.messages[0].id, newMessages: [duplicate])
            }
            var incoming = local
            incoming.messages[1].replyEdit = ReplyEdit(editedAt: 123, original: "another draft")
            incoming.messages[1].reasoning = "private thought"
            guard case .identical = SessionTreeMerge.compare(local: local, incoming: incoming) else {
                return XCTFail("A repeated path must not supply an original")
            }
            guard case .divergent = SessionTreeMerge.compare(local: shorter, incoming: incoming) else {
                return XCTFail("A new ambiguous sibling must remain a separate tree")
            }
            shorter.messages[1] = incoming.messages[1]
            guard case .localAhead = SessionTreeMerge.compare(local: local, incoming: shorter) else {
                return XCTFail("A shorter backup must not enrich a repeated local path")
            }
            incoming.appendBranch(parentId: incoming.messages[1].id, newMessages: [
                ChatMessage(role: .user, content: "more"), ChatMessage(role: .assistant, content: "continued")
            ])
            guard case .extended(let result) = SessionTreeMerge.compare(local: local, incoming: incoming) else {
                return XCTFail("A distinct continuation should still be added")
            }
            XCTAssertEqual(result.messages[1].replyEdit, local.messages[1].replyEdit)
            XCTAssertTrue(result.messages[1].fullThinkingContent.isEmpty)
        }
    }

    func testFTSReplacesPreviousTextUnderSameID() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sessions.json")
        let persistence = ChatHistoryPersistence()
        _ = try persistence.load(legacyURL: url)
        let index = SearchIndexStore(legacyURL: url)
        var chat = conversation()
        chat.messages[3].reasoning = "后续剧情里的疏漏"
        let id = chat.messages[3].id
        func match(_ text: String) -> UUID? {
            index.search(query: text, titleBySessionId: [:], cancellation: SearchCancellationToken())[chat.id]?.messageId
        }
        try persistence.save([chat], revisions: [chat.id: 1], legacyURL: url)
        _ = try index.indexSessionsIncrementalSync([chat])
        XCTAssertEqual(match("后续剧情"), id)
        XCTAssertEqual(match("疏漏"), id)
        try chat.saveReplyEdit(chat.replyEditDraft(id, character: false), replacement: "晴朗天气")
        try persistence.save([chat], revisions: [chat.id: 2], legacyURL: url)
        _ = try index.indexSessionsIncrementalSync([chat])
        XCTAssertNil(match("后续剧情"))
        XCTAssertNil(match("疏漏"))
        XCTAssertEqual(match("晴朗天气"), id)
        let raw = String(decoding: try JSONEncoder().encode(HistoryRecord(chat)), as: UTF8.self)
        XCTAssertEqual(SearchTokenizer.extractMessageText(fromSessionJSON: raw, messageId: id), "晴朗天气")
        chat = try ChatHistoryPersistence().loadSession(chat.id, revision: 3, legacyURL: url)
        try chat.saveReplyEdit(chat.replyEditDraft(id, character: false), replacement: nil)
        try persistence.save([chat], revisions: [chat.id: 3], legacyURL: url)
        _ = try index.indexSessionsIncrementalSync([chat])
        XCTAssertEqual(match("后续剧情"), id)
        XCTAssertEqual(match("疏漏"), id)
        XCTAssertNil(match("晴朗天气"))
    }
}
