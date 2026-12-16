import XCTest
@testable import Nuwa

final class CompactionIntegrityTests: XCTestCase {
    typealias Round = (question: ChatMessage, reply: ChatMessage)

    private func rounds(_ count: Int) -> [Round] {
        (0..<count).map { i in
            (ChatMessage(role: .user, content: "q \(i)"), ChatMessage(role: .assistant, content: "answer \(i)"))
        }
    }

    private func span(_ rows: [Round], keywords: [String] = []) -> CompactionSpan {
        CompactionSpan(id: UUID(), startMessageId: rows[0].question.id, endMessageId: rows[rows.count - 1].reply.id,
                       title: "memo", summary: "earlier", keywords: keywords, editedByUser: false,
                       source: .manual, coveredRounds: rows.count, originalTokensEstimate: 200,
                       summaryTokensEstimate: 5, model: nil, createdAt: Date(), updatedAt: Date())
    }

    func testIndexedChineseAndMultiwordEnglishTriggerOnlyOnWholePhrases() {
        var rows = rounds(4)
        rows[0].question.content = "记录海棠书院的时间线"
        rows[1].reply.content = "We met for Project Maple."
        let previous = span(Array(rows.prefix(3)), keywords: ["海棠书院", "Project Maple"])
        func recalled(_ query: String) -> RecalledMemoryResult? {
            ContextCompaction.recallRelevantHistory(
                queryText: query, history: rows.flatMap { [$0.question, $0.reply] }, compactions: [previous]
            )
        }
        XCTAssertEqual(recalled("写下海棠书院的门牌")?.roundNumbers, [1])
        XCTAssertEqual(recalled("PROJECT   Maple?")?.roundNumbers, [2])
        XCTAssertNil(recalled("Project Mapleton"))
        XCTAssertNil(recalled("Subproject Maple"))
        rows[3].question.content = "Project Maple"
        XCTAssertNil(recalled("Project Maple"))
    }

    func testDocumentHeadAndTailSurviveBothExtractionAndTranscriptBudget() throws {
        let name = UUID().uuidString + ".txt"
        let url = AttachmentStore.filesDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: url) }
        let content = "开篇规则" + String(repeating: "内容", count: 24_000) + "结尾约束"
        try Data(content.utf8).write(to: url)
        var file = FileAttachment(name: "规则.txt", size: content.utf8.count, isImage: false, localFileName: name)
        let extracted = try XCTUnwrap(AttachmentStore.readTextForCompaction(for: file, maxChars: 300))
        XCTAssertTrue(extracted.hasPrefix("开篇规则"))
        XCTAssertTrue(extracted.hasSuffix("结尾约束"))
        XCTAssertLessThanOrEqual(extracted.count, 300)
        let xml = "<w:p><w:r><w:t>\(content)</w:t></w:r></w:p>"
        let word = try XCTUnwrap(AttachmentStore.extractPlainTextFromWordXml(xml, maxChars: 100))
        XCTAssertTrue(word.hasPrefix("开篇规则"))
        XCTAssertTrue(word.hasSuffix("结尾约束"))
        var rows = rounds(2)
        rows[0].question.files = [file]
        let target = ContextCompaction.buildTarget(rawSlice: rows, startOffset: 0, previousSummaries: [])
        let transcript = ContextCompaction.formatTranscriptForCompaction(target) { _ in content }
        XCTAssertTrue(transcript.contains("开篇规则"))
        XCTAssertTrue(transcript.contains("结尾约束"))
        XCTAssertLessThan(transcript.count, 12_000)
        file.excludeFromMemory = true
        XCTAssertNil(AttachmentStore.readTextForCompaction(for: file))
    }

    func testCompressedOfficeFileProtectsLongModeInCurrentRawAndCompactedTurns() {
        let doc = FileAttachment(name: "rules.DOCX", size: 4_600, isImage: false)
        let rows = rounds(2)
        func release(_ items: [ProjectedContextItem], _ files: [FileAttachment] = []) -> Bool {
            ContextCompaction.shouldRelease1MMode(effectiveTokens: 18_000, questionTokens: 400, projectedItems: items, currentFiles: files)
        }
        XCTAssertFalse(release([], [doc]))
        XCTAssertFalse(release([.round(question: ChatMessage(role: .user, content: "", files: [doc]), reply: rows[0].reply)]))
        XCTAssertFalse(release([.compaction(span(rows), carriedFiles: [doc])]))
        let pic = FileAttachment(name: "rules.png", size: 200_000, isImage: true)
        XCTAssertTrue(release([.compaction(span(rows), carriedFiles: [pic])]))
    }

    func testOpeningRuleImageSurvivesSixNewerRulesAndTextNeedsSeparateApproval() {
        var rows = rounds(8)
        for i in rows.indices {
            rows[i].question.files = [FileAttachment(name: "规则\(i).png", size: 1024, isImage: true)]
        }
        rows[7].question.files[0].excludeFromMemory = true
        let previous = span(rows)
        let visible = rows.flatMap { [$0.question, $0.reply] }
        let projected = ContextCompaction.projectContextItems(history: visible, compactions: [previous])
        guard case .compaction(_, let files) = projected.first else { return XCTFail("No summary") }
        XCTAssertEqual(files.count, 6)
        XCTAssertTrue(files.contains { $0.name == "规则0.png" })
        XCTAssertFalse(files.contains { $0.name == "规则7.png" })
        let target = ContextCompaction.buildTarget(rawSlice: rows, startOffset: 0, previousSummaries: [])
        let standard = ContextCompaction.formatTranscriptForCompaction(target) { _ in XCTFail("Unexpected OCR"); return nil }
        XCTAssertFalse(standard.contains("规则7.png"))
        let allowed = ContextCompaction.formatTranscriptForCompaction(target, includeImageText: true) { file in
            XCTAssertNotEqual(file.excludeFromMemory, true)
            return "recognized"
        }
        XCTAssertTrue(allowed.contains("recognized"))
        XCTAssertFalse(allowed.contains("规则7.png"))
        XCTAssertNil(CompactionRules.imageText(rows[0].question.files[0], approved: false))
    }

    func testBatchBalancesShortFinalBlockAndBothSplitHalvesKeepEarlierRules() throws {
        let rows = rounds(50)
        let targets = ContextCompaction.selectBatchCompactionTargets(
            visibleMessages: rows.flatMap { [$0.question, $0.reply] }, compactions: nil
        )
        XCTAssertEqual(targets.map { $0.rounds.count }, [36, 6])
        guard targets.count == 2 else { return }
        XCTAssertEqual(targets[0].endRoundNumber + 1, targets[1].startRoundNumber)
        var target = targets[0]
        let earlier = span(rows)
        target.previousSummaries = [earlier]
        let split = try XCTUnwrap(ContextCompaction.splitCompactionTarget(target))
        XCTAssertEqual(split.0.previousSummaries, [earlier])
        XCTAssertEqual(split.1.previousSummaries, [earlier])
        XCTAssertEqual(split.0.rounds.count + split.1.rounds.count, target.rounds.count)
    }

    func testModernWritingAndSupportiveConversationKeepVoiceWithoutInferringIdentity() {
        for sample in ["请续写这一篇现代文学散文", "我很难过，陪我聊一会儿吧"] {
            var rows = rounds(2)
            rows[0].question.content = sample
            let target = ContextCompaction.buildTarget(rawSlice: rows, startOffset: 0, previousSummaries: [])
            XCTAssertEqual(target.scene, .creative)
            let prompt = ContextCompaction.formatTranscriptForCompaction(target)
            XCTAssertTrue(prompt.contains("原文语气"))
            XCTAssertTrue(ContextCompaction.systemPrompt(for: target.scene).contains("不擅自设定人物性别"))
        }
        XCTAssertEqual(ContextCompaction.detectConversationScene(rounds(2)), .general)
    }
}
