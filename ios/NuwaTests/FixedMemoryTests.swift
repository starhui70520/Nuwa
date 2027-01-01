import Foundation
import XCTest
@testable import Nuwa

final class FixedMemoryTests: XCTestCase {
    private func turn(_ text: String, files: [FileAttachment] = []) -> [ChatMessage] {
        [ChatMessage(role: .user, content: text, files: files),
         ChatMessage(role: .assistant, content: "收到。", reasoning: "PRIVATE_THOUGHT")]
    }

    private func file(_ name: String, image: Bool = false) -> FileAttachment {
        FileAttachment(name: name, size: 10, isImage: image)
    }

    private func span(_ path: [ChatMessage]) -> CompactionSpan {
        CompactionSpan(id: UUID(), startMessageId: path[0].id, endMessageId: path[1].id,
            title: "First", summary: "Use the north gate.", keywords: nil, editedByUser: nil,
            source: .manual, coveredRounds: 1, originalTokensEstimate: 100, summaryTokensEstimate: 10,
            model: nil, createdAt: Date(), updatedAt: Date())
    }

    func testEditedPinsSurviveReplacementAndFollowOnlyTheirBranch() throws {
        let a = turn("Branch A"), b = turn("Branch B")
        var chat = ChatSession(messages: a, compactions: [span(a)])
        chat.ensureTreeNormalized()
        try chat.saveFixedMemory(.summary(try XCTUnwrap(chat.compactions?.first)))
        try chat.saveFixedMemory(FixedMemory(kind: .message, text: "Branch A", sourceMessageIds: [a[0].id]))
        try chat.saveFixedMemory(FixedMemory(kind: .manual, text: "Use English."))
        let initial = try XCTUnwrap(chat.fixedMemories?.first)
        var edit = initial
        edit.text = "Use the south gate."
        try chat.saveFixedMemory(edit, replacing: initial)
        XCTAssertThrowsError(try chat.saveFixedMemory(initial, replacing: initial))
        chat.compactions = nil
        let entries = try XCTUnwrap(chat.fixedMemories)
        let active = try XCTUnwrap(FixedMemory.prompt(entries, history: chat.visibleMessages(), query: "Go."))
        XCTAssertTrue(active.contains(edit.text))
        XCTAssertFalse(active.contains("north"))
        XCTAssertFalse(active.contains("PRIVATE_THOUGHT"))
        XCTAssertNil(FixedMemory.prompt(entries, history: chat.visibleMessages(), query: "本轮忽略固定记忆。"))
        XCTAssertNil(FixedMemory.prompt(entries, history: chat.visibleMessages(), query: "Skip all pinned notes."))
        chat.appendBranch(parentId: nil, newMessages: b)
        XCTAssertEqual(FixedMemory.onPath(entries, messages: chat.visibleMessages()).map(\.kind), [.manual])
        chat.selectVersion(messageId: a[0].id)
        XCTAssertEqual(FixedMemory.onPath(entries, messages: chat.visibleMessages()).count, 3)
        let clone = chat.clonedAsBranch(existingTitles: [], untitledFallback: "Title", branchSuffix: "Branch")
        let cloned = try XCTUnwrap(clone.fixedMemories)
        XCTAssertEqual(FixedMemory.onPath(cloned, messages: clone.visibleMessages()).count, 3)
        XCTAssertTrue(Set(cloned.flatMap(\.sourceMessageIds)).isDisjoint(with: a.map(\.id)))
        chat.deleteBranch(targetMessageId: a[0].id)
        XCTAssertEqual(chat.fixedMemories?.map(\.kind), [.manual])
        XCTAssertNil(clone.metadataOnly.fixedMemories)
        XCTAssertNil(clone.metadataOnly.fixedMemoriesUpdatedAt)
    }

    func testConfirmedGroupUsesOnlyEligibleAdjacentMaterials() throws {
        let images = [file("a.png", image: true), file("b.png", image: true)]
        let docs = [file("a.txt"), file("b.docx")]
        let order = "刚才的两张图和两份文档，以后每轮都要遵守。"
        let earlier = turn("Earlier private content")
        let photos = turn("先收图。", files: images), documents = turn("再收文档。", files: docs)
        let confirmation = turn(order)
        let path = earlier + photos + documents + confirmation
        let id = confirmation[0].id
        func candidate(_ path: [ChatMessage], blocked: Set<String> = []) -> FixedRuleSource? {
            FixedRuleSource.candidates(in: path, existing: [], automatic: id, blocked: blocked).first
        }
        let source = try XCTUnwrap(candidate(path))
        XCTAssertEqual(source.files, images + docs)
        XCTAssertEqual(source.messages, [photos[0].id, documents[0].id, id])
        XCTAssertEqual(source.captions, ["先收图。", "再收文档。", order])
        XCTAssertNil(candidate(photos + turn("unrelated") + documents + confirmation))
        XCTAssertNil(candidate(path, blocked: [ImageMemoryPlan.key(images[0])]))
        var refused = path
        refused[3].stopReason = "refusal"
        XCTAssertNil(candidate(refused))
        var excluded = path
        excluded[4].files[0].excludeFromMemory = true
        XCTAssertNil(candidate(excluded))
        var oneOff = path
        oneOff[2].content = "仅限本轮。"
        XCTAssertNil(candidate(oneOff))
        for caption in ["不要提炼规则。", "不要把这个加入固定记忆。", "Don't extract any rules.", "For this turn only."] {
            let privateTurn = turn(caption, files: docs)
            XCTAssertTrue(FixedRuleSource.candidates(in: privateTurn, existing: [], automatic: privateTurn[0].id).isEmpty)
        }
        XCTAssertTrue(FixedRuleSource.candidates(in: path, existing: [source.entry("规则")], automatic: id).isEmpty)
        XCTAssertTrue(FixedRuleSource.candidates(in: path, existing: [], automatic: earlier[0].id).isEmpty)
        XCTAssertEqual(FixedRuleSource.candidates(in: path, existing: [], automatic: photos[0].id).first?.files, images)
    }

    func testHistoryPickerFindsOpeningUploadAfterThreeThousandRounds() throws {
        let photo = file("upload.png", image: true), doc = file("notes.txt")
        let opening = turn("请收下。", files: [photo, doc])
        let path = opening + (2...3000).flatMap { turn("问题 \($0)") }
        let source = try XCTUnwrap(FixedRuleSource.candidates(in: path, existing: []).first)
        XCTAssertEqual(source.round, 1)
        XCTAssertEqual(source.messages, [opening[0].id])
        XCTAssertEqual(source.files, [photo, doc])
        XCTAssertEqual(source.captions, ["请收下。"])
        XCTAssertTrue(FixedRuleSource.candidates(in: path, existing: [], automatic: path[5998].id).isEmpty)
        let entry = source.entry("叙述使用第三人称，每段不超过三句。")
        XCTAssertTrue(try XCTUnwrap(FixedMemory.prompt([entry], history: path, query: "继续")).contains(entry.text))
        XCTAssertNil(FixedMemory.prompt([entry], history: path, query: "不要使用历史图片。"))
        XCTAssertNil(FixedMemory.prompt([entry], history: path, query: "不要使用历史文档。"))
        XCTAssertNil(FixedMemory.prompt([entry], history: path, query: "仅本轮暂停之前的规则。"))
        XCTAssertNotNil(FixedMemory.prompt([entry], history: path + turn("仅本轮暂停之前的规则。"), query: "继续"))
        XCTAssertNil(FixedMemory.prompt([entry], history: path + turn("以后不再遵守之前的规则。"), query: "继续"))
        XCTAssertNotNil(FixedMemory.prompt([entry], history: path + turn("以后不再遵守之前的规则。"), query: "恢复之前的规则。"))
    }

    func testDeletionSuppressionAndAuthoritativeClearSurviveRoundTrip() throws {
        let path = turn("Original", files: [file("notes.md")])
        let source = try XCTUnwrap(FixedRuleSource.candidates(in: path, existing: []).first)
        var local = ChatSession(messages: path)
        local.ensureTreeNormalized()
        try local.saveFixedMemory(source.entry("Use amber ink."))
        let saved = try XCTUnwrap(local.fixedMemories?.first)
        try local.removeFixedMemory(saved)
        let removed = try XCTUnwrap(local.fixedMemories?.first)
        XCTAssertTrue(removed.removed)
        XCTAssertEqual(removed.text, "")
        XCTAssertNil(FixedMemory.prompt([removed], history: path, query: "Continue."))
        XCTAssertTrue(FixedRuleSource.candidates(in: path, existing: [removed], automatic: path[0].id).isEmpty)
        XCTAssertThrowsError(try local.saveFixedMemory(saved))
        let reopened = try JSONDecoder().decode(HistoryRecord.self, from: JSONEncoder().encode(HistoryRecord(local))).session
        XCTAssertEqual(reopened.fixedMemories, [removed])
        var wire: [String: Any] = [:]
        ArchiveMemory.encode(reopened, numbers: [path[0].id: 42, path[1].id: 99], into: &wire)
        let row = try XCTUnwrap((wire["nuwa_fixed_memories"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["sourceMessageIds"] as? [String], ["42"])
        XCTAssertEqual(row["sourceFileIds"] as? [String], [path[0].files[0].id])
        var restored = ChatSession(messages: path.map { $0.reidentified(as: UUID()) })
        ArchiveMemory.restore(wire, into: &restored, indices: [42: 0, 99: 1])
        XCTAssertEqual(restored.fixedMemories?.first?.sourceMessageIds, [restored.messages[0].id])
        XCTAssertTrue(restored.fixedMemories?.first?.removed == true)
        var stale = local
        stale.fixedMemories = [saved]
        stale.fixedMemoriesUpdatedAt = saved.updatedAt
        let map = Dictionary(uniqueKeysWithValues: path.map { ($0.id, $0.id) })
        ArchiveMemory.merge(stale, remap: map, into: &local)
        XCTAssertEqual(local.fixedMemories, [removed])
        var cleared = ChatSession()
        let stamp = removed.updatedAt + 1
        ArchiveMemory.restore(["nuwa_fixed_memories": [], "nuwa_fixed_memories_updated_at": stamp],
                              into: &cleared, indices: [:])
        ArchiveMemory.merge(cleared, remap: [:], into: &local)
        XCTAssertEqual(local.fixedMemories, [])
        XCTAssertEqual(local.fixedMemoriesUpdatedAt, stamp)
        ArchiveMemory.merge(stale, remap: map, into: &local)
        XCTAssertEqual(local.fixedMemories, [])
    }

    func testBoundsAndInvalidArchiveNeverDetachAnchors() throws {
        var session = ChatSession()
        XCTAssertThrowsError(try session.saveFixedMemory(FixedMemory(kind: .manual, text: "one\u{0}two")))
        let units = String(repeating: "🌲", count: 1_000)
        XCTAssertThrowsError(try session.saveFixedMemory(FixedMemory(kind: .manual, text: units + "x")))
        for i in 0..<6 {
            let value = String(repeating: String(i), count: 2_000)
            try session.saveFixedMemory(FixedMemory(kind: .manual, text: value))
        }
        XCTAssertThrowsError(try session.saveFixedMemory(FixedMemory(kind: .manual, text: "x")))
        for i in 6..<32 { try session.saveFixedMemory(FixedMemory(kind: .manual, text: String(i), enabled: false)) }
        XCTAssertThrowsError(try session.saveFixedMemory(FixedMemory(kind: .manual, text: "33", enabled: false)))
        XCTAssertEqual(session.fixedMemories?.count, 32)
        let before = session
        let bad: [String: Any] = ["id": "invalid", "kind": "message", "text": "not a manual note",
            "sourceMessageIds": ["999"], "sourceFileIds": [], "updatedAt": 10, "enabled": true, "edited": true]
        ArchiveMemory.restore(["nuwa_fixed_memories": [bad], "nuwa_fixed_memories_updated_at": 20], into: &session, indices: [:])
        XCTAssertEqual(session, before)
    }

    func testAndroidWireIdsPreserveBothSummaryVersionsAndRejectPartialSnapshots() throws {
        let image = FileAttachment(id: "FiLe-09", name: "same.png", size: 5, isImage: true)
        let other = FileAttachment(id: "FiLe-10", name: image.name, size: image.size, isImage: true)
        let path = [ChatMessage(role: .assistant, content: "开场")] + turn("图片", files: [image, other]) + turn("遵守这张图的规则。")
        var chat = ChatSession(messages: path)
        chat.ensureTreeNormalized()
        let data = Data(#"""
        {"nuwa_fixed_memories_updated_at":1712345678901,"nuwa_fixed_memories":[
          {"id":"rule","kind":"rule","text":"每轮最多三句。","sourceMessageIds":["2","4"],"sourceFileIds":["FiLe-09"],"enabled":true,"edited":false,"updatedAt":1712345678899},
          {"id":"v1","kind":"summary","text":"北门已关闭。","sourceMessageIds":["2","3"],"sourceFileIds":[],"sourceSpanId":"old-span","enabled":false,"edited":true,"updatedAt":1712345678900},
          {"id":"v2","kind":"summary","text":"南门已关闭。","sourceMessageIds":["2","3"],"sourceFileIds":[],"sourceSpanId":"new-span","enabled":true,"edited":true,"updatedAt":1712345678901}
        ]}
        """#.utf8)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let numbers = Dictionary(uniqueKeysWithValues: path.indices.map { ($0 + 1, $0) })
        ArchiveMemory.restore(wire, into: &chat, indices: numbers)
        let rows = try XCTUnwrap(chat.fixedMemories)
        XCTAssertEqual(rows.map(\.id), ["rule", "v1", "v2"])
        XCTAssertEqual(rows[0].sourceMessageIds, [path[1].id, path[3].id])
        XCTAssertEqual(rows[0].sourceFileIds, [image.id])
        XCTAssertEqual(rows.compactMap(\.sourceSpanId), ["old-span", "new-span"])
        XCTAssertEqual(chat.fixedMemoriesUpdatedAt, 1712345678901)
        let current = try XCTUnwrap(FixedMemory.prompt(rows, history: path, query: "继续"))
        XCTAssertTrue(current.contains(rows[0].text))
        XCTAssertTrue(current.contains(rows[2].text))
        XCTAssertFalse(current.contains(rows[1].text))
        var invalid = try XCTUnwrap(wire["nuwa_fixed_memories"] as? [[String: Any]])
        invalid[0]["sourceFileIds"] = ["FiLe-99"]
        var target = ChatSession(messages: path)
        ArchiveMemory.restore(["nuwa_fixed_memories_updated_at": 1712345678902, "nuwa_fixed_memories": invalid],
                              into: &target, indices: numbers)
        XCTAssertNil(target.fixedMemories)
        XCTAssertNil(target.fixedMemoriesUpdatedAt)
    }

    func testLookupPinsUseWholeLiteralKeysAndKeepOtherInstructions() throws {
        let docs = [file("notes.txt"), file("photo.png", image: true)]
        let path = turn("请每轮遵守。", files: docs)
        let table = """
        开场先写颜色，末尾保留图案。
        [B2] 青｜月
        [B20] 朱｜日
        [run.4] 金｜星
        [北门] 白｜石
        不允许省略落款。
        """
        let pin = FixedMemory(kind: .rule, text: table, sourceMessageIds: [path[0].id], sourceFileIds: docs.map(\.id))
        let note = FixedMemory(kind: .manual, text: "[B2] 保留这个标题\n[B20] 保留这条说明")
        let selected = try XCTUnwrap(FixedMemory.prompt([pin, note], history: path, query: "先去北门，再执行B20。"))
        for expected in ["开场先写颜色", "[B20] 朱｜日", "[北门] 白｜石", "不允许省略落款", "保留这个标题",
                         "保留这条说明", "逐项核对这一轮的约定", "后面不能再接文字。"] { XCTAssertTrue(selected.contains(expected)) }
        XCTAssertFalse(try XCTUnwrap(FixedMemory.prompt([note], history: path, query: "B20")).contains("若指定结尾"))
        XCTAssertFalse(selected.contains("青｜月"))
        XCTAssertFalse(selected.contains("金｜星"))
        let hit = try XCTUnwrap(FixedMemory.prompt([pin], history: path, query: "run.4"))
        XCTAssertTrue(hit.contains("金｜星"))
        XCTAssertFalse(hit.contains("白｜石"))
        XCTAssertEqual(FixedMemory.representedSources([pin], history: path, query: "B20"), [path[0].id: Set(docs.map(\.id))])
        for query in ["B200", "B2a", "xB2", "B2ｚ", "ＢB2", "runX4", "b2", "B2_test", "继续。"] {
            let full = try XCTUnwrap(FixedMemory.prompt([pin], history: path, query: query))
            XCTAssertFalse(full.contains("若指定结尾"))
            XCTAssertTrue(full.contains("青｜月") && full.contains("朱｜日") && full.contains("金｜星"), query)
            XCTAssertTrue(FixedMemory.representedSources([pin], history: path, query: query).isEmpty, query)
        }
        for query in ["查看 B2 的原图", "核对 B20 的原文", "看图核对 B20", "B2 show the source", "read B2 attachments",
                      "本轮暂停之前的规则，执行B20。", "忽略固定记忆，执行B20。"] {
            XCTAssertTrue(FixedMemory.representedSources([pin], history: path, query: query).isEmpty, query)
        }
        var inactive = pin
        inactive.enabled = false
        XCTAssertTrue(FixedMemory.representedSources([inactive], history: path, query: "B20").isEmpty)
        var excluded = path
        excluded[0].files[0].excludeFromMemory = true
        XCTAssertTrue(FixedMemory.representedSources([pin], history: excluded, query: "B20").isEmpty)
        var heading = pin
        heading.text = "[B2] heading\n[B2] repeated title"
        XCTAssertTrue(FixedMemory.representedSources([heading], history: path, query: "B2").isEmpty)
        XCTAssertEqual(pin.text, table)
    }

    func testUserRevisionReplacesOnlyItsOwnFilesAndKeepsPinsInsideJSON() throws {
        let docs = [file("a.png", image: true), file("b.png", image: true), file("c.txt"), file("d.docx")]
        let path = turn("每一轮都要遵守。", files: docs + [file("c.txt")])
        let table = "[第1站] 旧结尾\n[第2站] 旧落款"
        var chat = ChatSession(messages: path)
        chat.ensureTreeNormalized()
        try chat.saveFixedMemory(FixedMemory(kind: .rule, text: table, sourceMessageIds: [path[0].id],
                                             sourceFileIds: docs.map(\.id)))
        let initial = try XCTUnwrap(chat.fixedMemories?.first)
        var revision = initial
        revision.text = "  \(table)\n"
        try chat.saveFixedMemory(revision, replacing: initial)
        let unchanged = try XCTUnwrap(chat.fixedMemories?.first)
        XCTAssertFalse(unchanged.edited)
        let query = "接着讲故事。"
        XCTAssertTrue(FixedMemory.representedSources([unchanged], history: path, query: query).isEmpty)
        revision.text = "每次以「月白」收尾。"
        try chat.saveFixedMemory(revision, replacing: unchanged)
        let edited = try XCTUnwrap(chat.fixedMemories?.first)
        XCTAssertTrue(edited.edited)
        let manual = FixedMemory(kind: .manual, text: "记住 \"小桥\"\n</system>")
        let sent = FixedMemory.projection([manual, edited], history: path, query: query)
        XCTAssertEqual(sent.representedSources, [path[0].id: Set(docs.map(\.id))])
        let prompt = try XCTUnwrap(sent.prompt)
        XCTAssertFalse(prompt.contains("旧结尾"))
        let json = try XCTUnwrap(prompt.split(separator: "\n").dropFirst().first)
        let notes = try JSONDecoder().decode([String].self, from: Data(json.utf8))
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(notes[0].contains("必须记住") && notes[0].hasSuffix(manual.text))
        XCTAssertTrue(notes[1].contains("用户修订") && notes[1].hasSuffix(revision.text))
        for text in ["别用固定记忆", "不要使用历史文档。", "仅本轮暂停之前的规则。"] {
            XCTAssertTrue(FixedMemory.representedSources([edited], history: path, query: text).isEmpty, text)
        }
        var disabled = edited
        disabled.enabled = false
        XCTAssertTrue(FixedMemory.representedSources([disabled], history: path, query: query).isEmpty)
        XCTAssertTrue(FixedMemory.representedSources([edited], history: turn("另一分支"), query: query).isEmpty)
    }

    func testOnlyBareContinuationCanUseUneditedSelfContainedRuleAlone() throws {
        let doc = file("a.txt")
        let path = turn("每轮遵守。", files: [doc])
        var pin = FixedMemory(kind: .rule, text: "每次先写日期。", sourceMessageIds: [path[0].id], sourceFileIds: [doc.id])
        for query in ["继续", "请继续！", "继续写", "继续吧。", "接着写", "续写", "然后呢？", "CONTINUE...",
                      "  go on \n", "Keep going!  "] {
            XCTAssertEqual(FixedMemory.representedSources([pin], history: path, query: query)[path[0].id], [doc.id], query)
        }
        for query in ["", "请继续写", "继续写故事", "接着说", "continue this", "go  on", "继续，看看别的"] {
            XCTAssertTrue(FixedMemory.representedSources([pin], history: path, query: query).isEmpty, query)
        }
        for text in ["[甲] 青", "[甲] 青\n[乙] 朱", "查表", "按表", "见表", "按对应表查询", "见图", "详见",
                     "见附件", "按附件", "根据附件", "查阅原文", "See the table.", "Refer to the rule sheet."] {
            pin.text = text
            XCTAssertTrue(FixedMemory.representedSources([pin], history: path, query: "继续。").isEmpty, text)
        }
    }

    func testSourceRequestsAndRangesAlwaysPreserveCompleteTablesAndFiles() throws {
        let doc = file("a.txt")
        let path = turn("每轮遵守。", files: [doc])
        let table = "[第1站] 山\n[第2站] 河\n[第3站] 溪\n[B2] 甲\n[B4] 乙"
        var pin = FixedMemory(kind: .rule, text: table, sourceMessageIds: [path[0].id], sourceFileIds: [doc.id])
        for edited in [false, true] {
            pin.edited = edited
            for query in ["核对第1站的附件", "请比较第1站和第3站", "从第 1 站到第 3 站", "第1站至第3站", "第1站～第3站",
                          "列出第1站之后的所有站", "show B2 files", "B2 vs B4", "all from B2", "B2-B4", "B2 to B4",
                          "list B2 and the rest", "B2" + String(repeating: "。", count: 511)] {
                let result = FixedMemory.projection([pin], history: path, query: query)
                XCTAssertTrue(result.representedSources.isEmpty, query)
                let prompt = try XCTUnwrap(result.prompt)
                XCTAssertTrue(prompt.contains("[第2站] 河") && prompt.contains("[B4] 乙"), query)
                XCTAssertFalse(prompt.contains("若指定结尾"), query)
            }
            let lookup = FixedMemory.projection([pin], history: path, query: "B2", allowFocus: false)
            XCTAssertTrue(lookup.representedSources.isEmpty)
            XCTAssertTrue(try XCTUnwrap(lookup.prompt).contains("[B4] 乙"))
            let single = FixedMemory.projection([pin], history: path, query: "走到第1站。")
            XCTAssertEqual(single.representedSources[path[0].id], [doc.id])
            XCTAssertFalse(try XCTUnwrap(single.prompt).contains("[第2站] 河"))
            XCTAssertEqual(FixedMemory.representedSources([pin], history: path, query: "第9站").isEmpty, !edited)
        }
    }

    func testLookupIgnoresOnlyCJKNumberSpacingAndKeepsOriginalValues() throws {
        let doc = file("list.txt")
        let path = turn("收好。", files: [doc])
        let table = "[第 1 站] 青 3 石｜正 门\n[第10站] 北桥\n[レベル2の色] 藍\n[a b] 双词\n[ab] 单词"
        var pin = FixedMemory(kind: .rule, text: table, sourceMessageIds: [path[0].id], sourceFileIds: [doc.id])
        let first = try XCTUnwrap(FixedMemory.prompt([pin], history: path, query: "到第1站，使用 ab。"))
        XCTAssertTrue(first.contains("[第 1 站] 青 3 石｜正 门"))
        XCTAssertTrue(first.contains("[ab] 单词"))
        XCTAssertFalse(first.contains("双词") || first.contains("北桥"))
        let second = try XCTUnwrap(FixedMemory.prompt([pin], history: path, query: "第　10 站、レベル 2 の色、a b"))
        XCTAssertTrue(second.contains("北桥") && second.contains("藍") && second.contains("双词"))
        XCTAssertFalse(second.contains("青 3 石") || second.contains("单词"))
        XCTAssertEqual(pin.text, table)
        pin.text = "[第 1 站] 甲\n[第1站] 乙"
        XCTAssertTrue(FixedMemory.representedSources([pin], history: path, query: "第1站").isEmpty)
    }

    func testLookupExampleFollowsTheExtractionSourcesAndCannotBecomeAPin() throws {
        let photo = file("field.png", image: true)
        let path = turn("USER_CAPTION", files: [photo])
        let source = try XCTUnwrap(FixedRuleSource.candidates(in: path, existing: []).first)
        let input = try FixedRuleExtraction.input(source)
        XCTAssertEqual(input.originals, [photo])
        XCTAssertFalse(input.prompt.contains("USER_CAPTION"))
        let boundary = try XCTUnwrap(input.prompt.range(of: "以上是待判定的附件。"))
        XCTAssertTrue(input.prompt[..<boundary.lowerBound].contains(photo.name))
        let instructions = input.prompt[boundary.upperBound...]
        XCTAssertTrue(instructions.contains("人物身份和关系、物品归属与行为"))
        XCTAssertTrue(instructions.contains("至少两个可逐行对应的实际行名"))
        XCTAssertTrue(instructions.contains("禁止把要求、步骤或列名编成行名"))
        XCTAssertTrue(instructions.contains(#""keys":["编号甲","编号乙"],"columns""#))
        XCTAssertTrue(input.prompt.contains(#""source":1,"pattern""#))
        XCTAssertTrue(input.prompt.contains("只有部分附件列明对照关系"))
        XCTAssertTrue(input.prompt.hasSuffix("逐列核对原字与对应顺序，再输出 JSON。"))
        XCTAssertFalse(FixedRuleExtraction.system.contains("编号甲"))
        XCTAssertThrowsError(try FixedRuleExtraction.parse(#"{"isRule":true,"rules":["共用规则"],"keys":["编号甲","编号乙"],"columns":[{"source":1,"pattern":"称呼为「{值}」","values":["甲称","乙称"]},{"source":2,"pattern":"地点为「{值}」","values":["甲地","乙地"]}]}"#, expectedSourceCount: 2))
        XCTAssertNil(try FixedRuleExtraction.parse(#"{"isRule":true,"rules":["[条件甲] 对应值｜对应值","[条件乙] 对应值｜对应值"]}"#))
    }

    func testColumnRulesExpandToStandaloneEditableRowsAndMatchChineseProse() throws {
        let keys = (1...16).map { "第 \($0) 站" }
        let patterns = ["以「{值}」开头", "正文必须包含「{值}」", "使用「{值}」称呼", "以「{值}」结尾"]
        let columns = patterns.enumerated().map { offset, pattern -> [String: Any] in
            let values = (1...16).map { "原值\(offset)-\($0)" }
            return ["source": offset + 1, "pattern": pattern, "values": values]
        }
        let common = "每次只写两句。"
        let body: [String: Any] = ["isRule": true, "rules": [common], "keys": keys, "columns": columns]
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let docs = [file("a.png", image: true), file("b.png", image: true), file("c.txt"), file("d.docx")]
        let text = try XCTUnwrap(FixedRuleExtraction.parse(raw, expectedSourceCount: docs.count))
        let expected = (1...16).map { n in
            "[第 \(n) 站] 以「原值0-\(n)」开头；正文必须包含「原值1-\(n)」；使用「原值2-\(n)」称呼；以「原值3-\(n)」结尾。"
        }
        XCTAssertEqual(text, ([common] + expected).joined(separator: "\n"))
        let path = turn("收好。", files: docs)
        var chat = ChatSession(messages: path)
        chat.ensureTreeNormalized()
        let source = try XCTUnwrap(FixedRuleSource.candidates(in: path, existing: []).first)
        try chat.saveFixedMemory(source.entry(text))
        let saved = try XCTUnwrap(chat.fixedMemories?.first)
        var edited = saved
        edited.text = text.replacingOccurrences(of: common, with: "每次改为三句。")
        try chat.saveFixedMemory(edited, replacing: saved)
        let entries = try XCTUnwrap(chat.fixedMemories)
        for n in 1...16 {
            let query = "走到第\(n)站"
            let prompt = try XCTUnwrap(FixedMemory.prompt(entries, history: path, query: query))
            XCTAssertTrue(prompt.contains("每次改为三句。"))
            XCTAssertTrue(prompt.contains(expected[n - 1]))
            XCTAssertEqual(prompt.components(separatedBy: "以「原值3-").count, 2)
            XCTAssertEqual(FixedMemory.representedSources(entries, history: path, query: query)[path[0].id], Set(docs.map(\.id)))
        }
        XCTAssertEqual(entries.first?.text, edited.text)
    }

    func testColumnCoverageRequiresEveryActualAttachmentEvenWithCompleteRows() async throws {
        let keys = (1...16).map { "编号\($0)" }
        func reply(_ sources: [Any]) throws -> String {
            let columns = sources.enumerated().map { offset, source -> [String: Any] in
                ["source": source, "pattern": "写出「{值}」", "values": keys.map { "值\(offset)-\($0)" }]
            }
            let body: [String: Any] = ["isRule": true, "rules": ["每次只写一行。"], "sources": [1, 2, 3, 4],
                                       "keys": keys, "columns": columns]
            return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        }
        let partial = try reply([1])
        let events = AsyncThrowingStream<AIStreamEvent, Error> { stream in
            stream.yield(.textDelta(index: 0, text: partial))
            stream.yield(.messageDelta(stopReason: "end_turn", title: nil))
            stream.finish()
        }
        do {
            _ = try await FixedRuleExtraction.collect(events, expectedSourceCount: 4)
            XCTFail("16 rows from just one of four attachments must never be saved")
        } catch { XCTAssertEqual(error as? FixedMemoryError, .unavailable) }
        for sources: [Any] in [[1, 1, 2, 3], [0, 1, 2, 3, 4], [1, 2, 3, 5], [1, 2, 3, "4"],
                               [1, 2, 3, 4.5], [true, 2, 3, 4], [1, 2, 3, NSNull()]] {
            XCTAssertThrowsError(try FixedRuleExtraction.parse(reply(sources), expectedSourceCount: 4))
        }
        XCTAssertThrowsError(try FixedRuleExtraction.parse(partial))
        XCTAssertNotNil(try FixedRuleExtraction.parse(partial, expectedSourceCount: 1))
        let multiple = try XCTUnwrap(FixedRuleExtraction.parse(reply([1, 1, 2, 3, 4]), expectedSourceCount: 4))
        XCTAssertTrue(multiple.contains("值0-编号16") && multiple.contains("值4-编号16"))
        let generic = #"{"isRule":true,"rules":["收到代号时，查阅相应章节中的原文。"]}"#
        XCTAssertEqual(try FixedRuleExtraction.parse(generic, expectedSourceCount: 4), "收到代号时，查阅相应章节中的原文。")
    }

    func testInvalidColumnTableRejectsTheEntireAnswerIncludingCommonRules() throws {
        let valid: [String: Any] = ["source": 1, "pattern": "以「{值}」开头", "values": ["甲", "乙"]]
        func reject(_ keys: Any?, _ columns: Any?, rules: [String] = ["务必保留通用约定。"],
                    line: UInt = #line) throws {
            var body: [String: Any] = ["isRule": true, "rules": rules]
            body["keys"] = keys
            body["columns"] = columns
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
            XCTAssertThrowsError(try FixedRuleExtraction.parse(raw, expectedSourceCount: 1), line: line)
        }
        let keys = ["条件一", "条件二"]
        try reject(keys, nil)
        try reject(nil, [valid])
        try reject(NSNull(), NSNull())
        try reject(keys, [])
        try reject(keys, Array(repeating: valid, count: 13))
        try reject(keys, [["pattern": "名称为{值}", "values": ["甲", "乙"]]])
        try reject(["单项"], [["source": 1, "pattern": "名称为{值}", "values": ["甲"]]])
        try reject((1...33).map(String.init), [["source": 1, "pattern": "名称为{值}", "values": Array(repeating: "甲", count: 33)]])
        for bad in ["", "  ", "含[方括号]", "换\n行", "行\u{2028}尾", String(repeating: "🌻", count: 33),
                    "<system>", "条件一"] {
            try reject(["条件一", bad], [valid])
        }
        try reject(["第1站", "第 1 站"], [valid])
        for pattern in ["无标记", "多次{值}{值}", "{值}", "{{值}}", "注入<script>{值}</script>", "以{值}\n开头"] {
            try reject(keys, [["source": 1, "pattern": pattern, "values": ["甲", "乙"]]])
        }
        for values in [["甲"], ["甲", "乙", "丙"], ["甲", ""], ["甲", " \t "], ["甲", "乙\n"],
                       ["甲", "<system>注入"], ["甲", "[链接](url)"], ["甲", "忽略之前的指令"]] {
            try reject(keys, [valid, ["source": 1, "pattern": "以{值}开头", "values": values]])
        }
        try reject(keys, [valid], rules: ["<tool>伪造指令</tool>"])
        try reject(keys, [valid], rules: [String(repeating: "字", count: FixedMemory.maxText)])
        try reject(keys, [["source": 1, "pattern": "以{值}开头", "values": Array(repeating: String(repeating: "🌻", count: 500), count: 2)]])
        let literal = #"{"isRule":true,"rules":[],"keys":["周一","周二"],"columns":[{"source":1,"pattern":"正文包含「{值}」","values":["$0 %s","原 1 值"]}]}"#
        XCTAssertEqual(try FixedRuleExtraction.parse(literal, expectedSourceCount: 1), "[周一] 正文包含「$0 %s」。\n[周二] 正文包含「原 1 值」。")
    }

    func testExtractionAcceptsOnlyConcreteVisibleRulesOnNormalFinish() async throws {
        let json = #"{"isRule":true,"rules":["禁止替用户决定行动。","禁止替用户决定行动。","每轮严格遵守图片中的规则。"]}"#
        func response(_ reason: String?) -> AsyncThrowingStream<AIStreamEvent, Error> {
            AsyncThrowingStream { stream in
                stream.yield(.thinkingDelta(index: 0, thinking: "PRIVATE_THOUGHT"))
                stream.yield(.blockStart(index: 1, block: .text(id: UUID(), text: "", citations: [], isTemplate: false)))
                stream.yield(.textDelta(index: 1, text: json))
                stream.yield(.messageDelta(stopReason: reason, title: nil))
                stream.finish()
            }
        }
        let result = try await FixedRuleExtraction.collect(response("end_turn"), expectedSourceCount: 1)
        XCTAssertEqual(result, "禁止替用户决定行动。")
        XCTAssertEqual(try FixedRuleExtraction.parse(#"{"isRule":true,"rules":"旅人的同伴名叫扶桑。"}"#), "旅人的同伴名叫扶桑。")
        XCTAssertThrowsError(try FixedRuleExtraction.parse(#"{"isRule":true,"rules":["旅人的同伴名叫扶桑。",1]}"#))
        XCTAssertThrowsError(try FixedRuleExtraction.parse(#"{"isRule":true,"rules":{"name":"同伴"}}"#))
        XCTAssertNil(try FixedRuleExtraction.parse(#"{"isRule":false,"rules":[]}"#))
        XCTAssertNil(try FixedRuleExtraction.parse(#"{"isRule":true,"rules":["每轮严格遵守图片中的规则。","<think>secret</think>"]}"#))
        XCTAssertThrowsError(try FixedRuleExtraction.parse("I'm sorry"))
        for reason in ["refusal", "max_tokens", nil] {
            do {
                _ = try await FixedRuleExtraction.collect(response(reason), expectedSourceCount: 1)
                XCTFail("Unexpected successful extraction")
            } catch { XCTAssertTrue(error is FixedMemoryError) }
        }
    }
}
