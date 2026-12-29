//
//  CompactionIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证上下文压缩的语义召回与内容保真不变量：中英文完整短语关键词召回、超长文档首尾双向保留截断、
//           Office 压缩文档对 1M 长窗口模式的保护、首轮规则图片免淘洗与 OCR 文本独立授权、批量压缩均衡切分及文学/陪伴场景语气中性约束。
//  调用链与依赖：CompactionIntegrityTests -> ContextCompaction / AttachmentStore / CompactionRules。
//  核心约束：
//  1. 历史关键词召回仅在整词/完整短语匹配且未压缩尾部尚未出现该词时触发，避免子串误触发与重复注入；
//  2. 超长 TXT 与 DOCX 提取及转写预算裁剪必须同时保留文档开头规则与结尾约束，且严格遵守 `excludeFromMemory`；
//  3. 携带压缩格式 Office 文档（如 `.DOCX`）时禁止提前退出 1M 模式；规则图片上限为 6 张且优先保住开篇规则图，图片 OCR 文字送检须显式获批。
//

import XCTest
@testable import Nuwa

/// 上下文压缩短语召回、文档首尾保真、1M 模式保护、规则图片配额与场景提示词测试套件。
final class CompactionIntegrityTests: XCTestCase {
    typealias Round = (question: ChatMessage, reply: ChatMessage)

    /// 构造指定轮数的基础问答轮次数组。
    private func rounds(_ count: Int) -> [Round] {
        (0..<count).map { i in
            (ChatMessage(role: .user, content: "q \(i)"), ChatMessage(role: .assistant, content: "answer \(i)"))
        }
    }

    /// 为给定问答轮次切片构造覆盖全区间的测试 `CompactionSpan`。
    private func span(_ rows: [Round], keywords: [String] = []) -> CompactionSpan {
        CompactionSpan(id: UUID(), startMessageId: rows[0].question.id, endMessageId: rows[rows.count - 1].reply.id,
                       title: "memo", summary: "earlier", keywords: keywords, editedByUser: false,
                       source: .manual, coveredRounds: rows.count, originalTokensEstimate: 200,
                       summaryTokensEstimate: 5, model: nil, createdAt: Date(), updatedAt: Date())
    }

    /// 验证中文词组与多词英文短语仅在完整词边界匹配时触发历史轮次召回（忽略大小写与多余空白），且当未压缩尾部已含该短语时不重复召回。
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

    /// 验证超长纯文本与 Word XML 在文本提取及压缩转写预算截断后均同时保留首部开篇规则与尾部约束，并对标记 `excludeFromMemory` 的文件返回 `nil`。
    func testWordRuleExtractionKeepsUnicodeEntitiesAndParagraphBoundaries() throws {
        let xml = "<w:t>👩🏽‍🚀 &#x1F387; &amp; &#xA;é</w:t><w:tab/><w:t>终点</w:t></w:p><w:br/><w:br/>尾声 &unknown;"
        let expected = "👩🏽‍🚀 🎇 & \né\t终点\n\n尾声 &unknown;"
        let parsed = try XCTUnwrap(AttachmentStore.extractPlainTextFromWordXmlWithCompleteness(xml, maxChars: expected.count))
        XCTAssertTrue(parsed.complete)
        XCTAssertEqual(parsed.text, expected)
        let small = try XCTUnwrap(AttachmentStore.extractPlainTextFromWordXmlWithCompleteness(xml, maxChars: 8))
        XCTAssertFalse(small.complete)
        XCTAssertTrue(small.text.hasPrefix("👩🏽‍🚀") && small.text.hasSuffix(";"))
        XCTAssertLessThanOrEqual(small.text.count, 8)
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

    /// 验证超过旧切片字节上限的 GB18030 与带 BOM 的 UTF-16LE/BE 规则文档均按完整原文正确解码，不再先被 UTF-8 裁剪规则破坏或回退为乱码。
    func testLegacyEncodedCompactionDocumentsDecodeWholeWithoutSliceCorruption() throws {
        let source = "开篇规则" + String(repeating: "规则内容", count: 3_100) + "结尾约束"
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        let gbData = try XCTUnwrap(source.data(using: gbEncoding))
        XCTAssertGreaterThan(gbData.count, 24_000)
        let gbName = UUID().uuidString + ".txt"
        let gbURL = AttachmentStore.filesDirectory.appendingPathComponent(gbName)
        try gbData.write(to: gbURL)
        defer { try? FileManager.default.removeItem(at: gbURL) }
        let gbFile = FileAttachment(name: "规则.txt", size: gbData.count, isImage: false, localFileName: gbName)
        let gbExtracted = try XCTUnwrap(AttachmentStore.readTextForCompaction(for: gbFile))
        XCTAssertTrue(gbExtracted.hasPrefix("开篇规则"))
        XCTAssertTrue(gbExtracted.hasSuffix("结尾约束"))
        XCTAssertFalse(gbExtracted.contains("\u{FFFD}"))

        let leData = try XCTUnwrap(source.data(using: .utf16))
        let beData = Data([0xFE, 0xFF]) + (try XCTUnwrap(source.data(using: .utf16BigEndian)))
        for (suffix, data) in [("le", leData), ("be", beData)] {
            XCTAssertGreaterThan(data.count, 24_000)
            let name = UUID().uuidString + suffix + ".txt"
            let url = AttachmentStore.filesDirectory.appendingPathComponent(name)
            try data.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = FileAttachment(name: "规则\(suffix).txt", size: data.count, isImage: false, localFileName: name)
            let extracted = try XCTUnwrap(AttachmentStore.readTextForCompaction(for: file))
            XCTAssertTrue(extracted.hasPrefix("开篇规则"))
            XCTAssertTrue(extracted.hasSuffix("结尾约束"))
            XCTAssertFalse(extracted.contains("\u{FFFD}"))
        }
    }

    /// 验证只要当前轮、原始未压缩轮或压缩携带文件中存在压缩容器类 Office 文档（如 `.DOCX`），即使估算 Token 较低也不释放 1M 长窗口模式。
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

    /// 验证跨压缩保留规则图片上限为 6 张且首轮开篇规则图不会被后续 6 张新规则图挤出，同时排除 `excludeFromMemory` 图片且 OCR 文本注入须经单独授权。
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

    /// 验证 50 轮对话批量压缩会将尾部过短分块均衡调整为 `[36, 6]` 连续区间，且对半拆分重试目标时两个子块均保留前置历史摘要上下文。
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

    /// 验证现代文学续写与情感陪伴对话均归入创作场景（保留原文语气且系统提示词严禁擅自揣测设定人物性别），普通问答则归入通用场景。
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

    /// 构造仅包含单个未压缩 `word/document.xml` 条目的最小合法 `.docx` ZIP 字节流（用于规则原文完整度单测）。
    private func makeStoredDocx(xml: String) -> Data {
        func appendUInt16(_ value: UInt16, to data: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt32(_ value: UInt32, to data: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        let name = Data("word/document.xml".utf8)
        let payload = Data(xml.utf8)
        var out = Data()
        appendUInt32(0x0403_4B50, to: &out)
        appendUInt16(20, to: &out)
        appendUInt16(0, to: &out)
        appendUInt16(0, to: &out)
        appendUInt32(0, to: &out)
        appendUInt32(0, to: &out)
        appendUInt32(UInt32(payload.count), to: &out)
        appendUInt32(UInt32(payload.count), to: &out)
        appendUInt16(UInt16(name.count), to: &out)
        appendUInt16(0, to: &out)
        out.append(name)
        out.append(payload)

        let cdOffset = UInt32(out.count)
        var cd = Data()
        appendUInt32(0x0201_4B50, to: &cd)
        appendUInt16(20, to: &cd)
        appendUInt16(20, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt32(0, to: &cd)
        appendUInt32(0, to: &cd)
        appendUInt32(UInt32(payload.count), to: &cd)
        appendUInt32(UInt32(payload.count), to: &cd)
        appendUInt16(UInt16(name.count), to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt32(0, to: &cd)
        appendUInt32(0, to: &cd)
        cd.append(name)
        out.append(cd)

        appendUInt32(0x0605_4B50, to: &out)
        appendUInt16(0, to: &out)
        appendUInt16(0, to: &out)
        appendUInt16(1, to: &out)
        appendUInt16(1, to: &out)
        appendUInt32(UInt32(cd.count), to: &out)
        appendUInt32(cdOffset, to: &out)
        appendUInt16(0, to: &out)
        return out
    }

    /// 验证 5,999 / 6,001 / 8,000 字纯文本与 `.docx` 规则均按 16,000 字完整度上限保留中段并锚定顶部，18,000 字截断文档严禁冒充完整原文而回退保留原实体附件。
    func testRuleOriginalAnchoringPreservesMiddleUpTo15kAndFallsBackWhenTruncated() throws {
        for length in [5_999, 6_001, 8_000, 18_000] {
            let marker = "MIDDLE_RULE_TOKEN_\(length)"
            let side = max(1, (length - marker.count) / 2)
            let body = String(repeating: "规", count: side) + marker + String(repeating: "则", count: length - side - marker.count)
            XCTAssertEqual(body.count, length)

            let txtLocal = UUID().uuidString + ".txt"
            let txtURL = AttachmentStore.filesDirectory.appendingPathComponent(txtLocal)
            try Data(body.utf8).write(to: txtURL)
            defer { try? FileManager.default.removeItem(at: txtURL) }
            let txtFile = FileAttachment(id: "txt-\(length)", name: "rule_\(length).txt", size: body.utf8.count, isImage: false, localFileName: txtLocal)

            let docxData = makeStoredDocx(xml: "<w:document><w:body><w:p><w:r><w:t>\(body)</w:t></w:r></w:p></w:body></w:document>")
            let docxLocal = UUID().uuidString + ".docx"
            let docxURL = AttachmentStore.filesDirectory.appendingPathComponent(docxLocal)
            try docxData.write(to: docxURL)
            defer { try? FileManager.default.removeItem(at: docxURL) }
            let docxFile = FileAttachment(id: "docx-\(length)", name: "rule_\(length).docx", size: docxData.count, isImage: false, localFileName: docxLocal)

            for file in [txtFile, docxFile] {
                let read = try XCTUnwrap(AttachmentStore.readRuleOriginal(for: file))
                let expectComplete = length <= 15_000
                XCTAssertEqual(read.complete, expectComplete, "Completeness mismatch for \(file.name)")
                if expectComplete {
                    XCTAssertTrue(read.text.contains(marker), "Middle lost for \(file.name)")
                    XCTAssertEqual(AttachmentStore.readCompleteRuleOriginal(for: file), read.text)
                } else {
                    XCTAssertNil(AttachmentStore.readCompleteRuleOriginal(for: file))
                }

                var rows = rounds(2)
                rows[0].question.files = [file]
                var s = span([rows[0]])
                s.docTypes = [file.id: "rule_or_persona"]
                let visible = rows.flatMap { [$0.question, $0.reply] }
                let projected = ContextCompaction.projectContextItems(
                    history: visible,
                    compactions: [s],
                    readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) }
                )
                let anchorSpan = projected.compactMap { item -> CompactionSpan? in
                    guard case .compaction(let sp, _) = item, sp.title == "全局规则与设定原文锚定" else { return nil }
                    return sp
                }.first
                let carriedIds = projected.flatMap { item -> [String] in
                    guard case .compaction(_, let files) = item else { return [] }
                    return files.map(\.id)
                }
                if expectComplete {
                    let anchor = try XCTUnwrap(anchorSpan, "Expected anchor for \(file.name)")
                    XCTAssertTrue(anchor.summary.contains(marker))
                    XCTAssertFalse(carriedIds.contains(file.id))
                } else {
                    XCTAssertNil(anchorSpan, "Truncated rule must not anchor for \(file.name)")
                    XCTAssertTrue(carriedIds.contains(file.id), "Truncated rule must fall back to carried entity attachment for \(file.name)")
                }
            }
        }

        let probe = FileAttachment(id: "probe", name: "rules.txt", size: 500, isImage: false)
        let pad = String(repeating: "规", count: 80)
        XCTAssertFalse(ContextCompaction.isEligibleRuleOriginal(probe, text: pad + "\n…[中间已省略]…\n" + pad))
        XCTAssertFalse(ContextCompaction.isEligibleRuleOriginal(probe, text: pad + "\n...[中间内容已省略，原文件共 20 KB]...\n" + pad))
        XCTAssertFalse(ContextCompaction.isEligibleRuleOriginal(probe, text: pad + "...[已截断]"))
    }

    /// 验证 `rule_replace` 在同一次替换计算中同步从顶部原文锚定与压缩携带实体附件中移除旧规则 A，尾部重发新版 B 时仍废止旧规则 A，且新版 B 不可用或被排除记忆时不误删唯一可用旧规则 A。
    func testRuleReplacementDropsSupersededCarriedAttachmentAndHandlesTailReattach() {
        let textA = "RULE_A_BODY_" + String(repeating: "甲", count: 80)
        let textB = "RULE_B_BODY_" + String(repeating: "乙", count: 80)
        let fileA = FileAttachment(id: "rule-a", name: "rules_v1.txt", size: 400, isImage: false)
        let fileB = FileAttachment(id: "rule-b", name: "rules_v2.txt", size: 400, isImage: false)

        func makeSession(tailFiles: [FileAttachment] = [], excludeB: Bool = false) -> (history: [ChatMessage], spans: [CompactionSpan]) {
            var rows = rounds(3)
            rows[0].question.files = [fileA]
            var b = fileB
            if excludeB { b.excludeFromMemory = true }
            rows[1].question.files = [b]
            rows[2].question.files = tailFiles
            var s0 = span([rows[0]])
            s0.docTypes = [fileA.id: "rule_or_persona"]
            var s1 = span([rows[1]])
            s1.docTypes = [fileB.id: "rule_replace:\(fileA.id)"]
            return (rows.flatMap { [$0.question, $0.reply] }, [s0, s1])
        }

        // 1. A 与 B 均可读：顶部仅锚定 B，且实体携带列表既无 A 也无 B
        let standard = makeSession()
        let projected1 = ContextCompaction.projectContextItems(
            history: standard.history,
            compactions: standard.spans,
            readRuleText: { $0.id == fileA.id ? textA : ($0.id == fileB.id ? textB : nil) }
        )
        let anchor1 = projected1.compactMap { item -> String? in
            guard case .compaction(let sp, _) = item, sp.title == "全局规则与设定原文锚定" else { return nil }
            return sp.summary
        }.first
        XCTAssertEqual(anchor1?.contains("RULE_B_BODY"), true)
        XCTAssertEqual(anchor1?.contains("RULE_A_BODY"), false)
        let carried1 = projected1.flatMap { item -> [String] in
            guard case .compaction(_, let files) = item else { return [] }
            return files.map(\.id)
        }
        XCTAssertFalse(carried1.contains(fileA.id))
        XCTAssertFalse(carried1.contains(fileB.id))

        // 2. 未压缩尾部原样重发同 ID 的 B：不重复锚定 B，且旧规则 A 不得复活进入锚定或携带附件
        let tailSameId = makeSession(tailFiles: [fileB])
        let projected2 = ContextCompaction.projectContextItems(
            history: tailSameId.history,
            compactions: tailSameId.spans,
            readRuleText: { $0.id == fileA.id ? textA : ($0.id == fileB.id ? textB : nil) }
        )
        XCTAssertFalse(projected2.contains { if case .compaction(let sp, _) = $0 { return sp.title == "全局规则与设定原文锚定" }; return false })
        let carried2 = projected2.flatMap { item -> [String] in
            guard case .compaction(_, let files) = item else { return [] }
            return files.map(\.id)
        }
        XCTAssertFalse(carried2.contains(fileA.id))

        // 3. 未压缩尾部换新 ID 重发同内容 B：仍废止旧规则 A，且不重复锚定/携带 B
        let fileBReattach = FileAttachment(id: "rule-b-new", name: "rules_v2.txt", size: 400, isImage: false)
        let tailNewId = makeSession(tailFiles: [fileBReattach])
        let projected3 = ContextCompaction.projectContextItems(
            history: tailNewId.history,
            compactions: tailNewId.spans,
            readRuleText: { $0.id == fileA.id ? textA : (($0.id == fileB.id || $0.id == fileBReattach.id) ? textB : nil) }
        )
        XCTAssertFalse(projected3.contains { if case .compaction(let sp, _) = $0 { return sp.title == "全局规则与设定原文锚定" }; return false })
        let carried3 = projected3.flatMap { item -> [String] in
            guard case .compaction(_, let files) = item else { return [] }
            return files.map(\.id)
        }
        XCTAssertFalse(carried3.contains(fileA.id))
        XCTAssertFalse(carried3.contains(fileB.id))

        // 4. 新版 B 缺失或被标记 excludeFromMemory 时，不误删唯一可用的旧规则 A
        let missingB = ContextCompaction.projectContextItems(
            history: standard.history,
            compactions: standard.spans,
            readRuleText: { $0.id == fileA.id ? textA : nil }
        )
        let anchorMissingB = missingB.compactMap { item -> String? in
            guard case .compaction(let sp, _) = item, sp.title == "全局规则与设定原文锚定" else { return nil }
            return sp.summary
        }.first
        XCTAssertEqual(anchorMissingB?.contains("RULE_A_BODY"), true)

        let excluded = makeSession(excludeB: true)
        let excludedB = ContextCompaction.projectContextItems(
            history: excluded.history,
            compactions: excluded.spans,
            readRuleText: { $0.id == fileA.id ? textA : ($0.id == fileB.id ? textB : nil) }
        )
        let anchorExcludedB = excludedB.compactMap { item -> String? in
            guard case .compaction(let sp, _) = item, sp.title == "全局规则与设定原文锚定" else { return nil }
            return sp.summary
        }.first
        XCTAssertEqual(anchorExcludedB?.contains("RULE_A_BODY"), true)
    }
}
