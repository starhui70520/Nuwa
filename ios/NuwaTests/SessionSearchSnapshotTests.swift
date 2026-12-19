//
//  SessionSearchSnapshotTests.swift
//  NuwaTests
//
//  模块职责：验证侧边栏搜索快照（`SessionSearchSnapshot`）的标题字节扫描与分词器等价性、300,000 行大规模标题命中顺序可达性、
//           置顶与日期分组下的正文命中优先合并分页、源列表变更快照不可变性以及任务取消防半成品发布。
//  调用链与依赖：SessionSearchSnapshotTests -> SearchTokenizer / SessionSearchSnapshot / SessionListStore。
//  核心约束：
//  1. 抽屉快速标题字节扫描在短标题、超 32 字节重复串、空字节、CRLF、全角字符、组合重音符及 Emoji 下必须与 `SearchTokenizer.matchesAllClauses` 完全一致；
//  2. 300,000 条全量命中按 120 行窗口逐页读取不得跳行、重行或乱序；同一会话同时命中标题与正文时，正文摘要与消息跳转锚点优先；
//  3. 已构建快照与原输入数组的后续反转或删除解耦；构建任务被取消时必须返回 `nil`。
//

import Foundation
import XCTest
@testable import Nuwa

/// 会话搜索快照字节级标题匹配等价性、30 万行分页可达性、正文优先高亮与不可变性测试套件。
final class SessionSearchSnapshotTests: XCTestCase {
    /// 验证抽屉快速标题扫描器在 18 种多语种/特殊符号/超长重复查询词下与标准分词子句匹配结果逐项吻合。
    func testDrawerByteScanMatchesTokenizerForShortLongAndMixedTitles() throws {
        let now = Date()
        let repeated = String(repeating: "A", count: 33)
        let titles = [
            "", "Atlas 2", "ATLAS", "aaaTLas", "atlasatlas", "atlas\u{0}end", "a\r\nb",
            "ＡＴＬＡＳ ２", "平行 Atlas 项目", "A\u{301}tlas", "🌱", "e\u{301}", "é",
            repeated, repeated + "b", repeated + "c", "!#$%'\\[]^~ 123", "not a match"
        ] + (0..<256).map { "Item \($0)" }
        let items = titles.map { SessionSummaryItem(id: UUID(), title: $0, updatedAt: now, isPinned: false, pinnedAt: nil) }
        let queries = ["atlas", "LaS", "ATLAs 2", "a", "aT", "123", "5", "Ｍ", "ＡＴＬＡＳ", "平行",
                       "é", "🌱", "[]^~", "b", "EnD", "not a", String(repeated.prefix(32)), repeated + "B"]
        for query in queries {
            let clauses = try XCTUnwrap(SearchTokenizer.parseQuery(query)).clauses
            let expected = items.filter { SearchTokenizer.matchesAllClauses($0.title, clauses: clauses) }
            let snapshot = try XCTUnwrap(SessionSearchSnapshot.build(
                query: query, revision: 1, summaries: items, bodyHits: [:], now: now
            ))
            let found = snapshot.rows(in: 0..<Int.max).flatMap { Array($0) }
            XCTAssertEqual(found, expected, query)
        }
    }

    /// 规模压测：验证公共标题词命中全部 300,000 条会话时，按 120 行窗口分页遍历与原目录顺序 100% 一致且首尾命中元数据准确。
    func testCommonTitleKeepsAll300kRowsReachableInCatalogOrder() throws {
        let now = Date()
        var items: [SessionSummaryItem] = []
        items.reserveCapacity(300_000)
        for index in 0..<300_000 {
            items.append(SessionSummaryItem(
                id: UUID(), title: "Atlas \(index)", updatedAt: now, isPinned: false, pinnedAt: nil
            ))
        }
        let snapshot = try XCTUnwrap(SessionSearchSnapshot.build(
            query: "atlas", revision: 1, summaries: items, bodyHits: [:], now: now
        ))
        XCTAssertEqual(snapshot.count, items.count)
        var seen = 0
        for offset in stride(from: 0, to: items.count, by: 120) {
            for section in snapshot.rows(in: offset..<(offset + 120)) {
                for row in section {
                    guard seen < items.count, items[seen].id == row.id else {
                        return XCTFail("A search row was skipped, repeated or reordered at \(seen)")
                    }
                    seen += 1
                }
            }
        }
        XCTAssertEqual(seen, 300_000)
        let last = try XCTUnwrap(snapshot.rows(in: 0..<seen).last?.last)
        let hit = try XCTUnwrap(snapshot.hit(for: last))
        XCTAssertEqual(hit.snippet, "Atlas 299999")
        XCTAssertTrue(hit.isTitleHit)
        XCTAssertNil(hit.messageId)
    }

    /// 验证跨置顶区与多个日期分桶的分页搜索结果与全量急切分组完全等价，且同时命中标题与正文时优先采信带 `messageId` 跳转目标的正文命中。
    func testPagedRowsMatchEagerCatalogAcrossPinnedAndDateGroups() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let query = "atlas 试"
        let clauses = try XCTUnwrap(SearchTokenizer.parseQuery(query)).clauses
        var items: [SessionSummaryItem] = []
        for i in 0..<1_003 {
            let title = i.isMultiple(of: 3) ? "ＡＴＬＡＳ 试验 \(i)" : "Atlas \(i)"
            let updatedAt = now.addingTimeInterval(-Double(i) * 7_200.0)
            let pinnedAt: Date? = i < 7 ? now.addingTimeInterval(-Double(i)) : nil
            items.append(SessionSummaryItem(
                id: UUID(), title: title, updatedAt: updatedAt, isPinned: i < 7, pinnedAt: pinnedAt
            ))
        }
        // One body hit also matches the title. The body and its jump target win.
        var bodyHits: [UUID: SearchHit] = [:]
        for item in [items[3], items[499]] {
            bodyHits[item.id] = SearchHit(
                sessionId: item.id, messageId: UUID(), roundNum: 8, isTitleHit: false,
                snippet: "Atlas 试验", highlightStart: 0, highlightEnd: 5,
                updatedAt: item.updatedAt.timeIntervalSince1970
            )
        }
        let snapshot = try XCTUnwrap(SessionSearchSnapshot.build(
            query: query, revision: 42, summaries: items, bodyHits: bodyHits, now: now
        ))
        XCTAssertEqual(snapshot.revision, 42)
        XCTAssertEqual(snapshot.query, query)
        let eager = items.filter {
            bodyHits[$0.id] != nil || SearchTokenizer.extractSnippet($0.title, clauses: clauses) != nil
        }
        let expected = SessionListStore.groupSummaries(eager, now: now)
        XCTAssertEqual(snapshot.count, eager.count)
        let groups = snapshot.rows(in: 0..<Int.max)
        XCTAssertEqual(groups.map(\.kind), expected.map(\.kind))
        XCTAssertEqual(groups.map { Array($0) }, expected.map(\.sessions))
        var pages: [SessionSummaryItem] = []
        for offset in stride(from: 0, to: snapshot.count, by: 120) {
            let window = snapshot.rows(in: offset..<(offset + 120))
            pages.append(contentsOf: window.flatMap { Array($0) })
        }
        XCTAssertEqual(pages, eager)
        XCTAssertEqual(snapshot.hit(for: items[3]), bodyHits[items[3].id])
        XCTAssertEqual(snapshot.hit(for: items[499]), bodyHits[items[499].id])
        let title = try XCTUnwrap(snapshot.hit(for: items[0]))
        XCTAssertTrue(title.isTitleHit)
        XCTAssertEqual(title.highlightStart, 0)
        XCTAssertEqual(title.highlightEnd, 5)
        XCTAssertNil(snapshot.hit(for: items[1]))
        XCTAssertTrue(snapshot.rows(in: snapshot.count..<(snapshot.count + 1)).isEmpty)
        XCTAssertEqual(snapshot.rows(in: -10..<2).flatMap { Array($0) }, Array(eager.prefix(2)))
    }

    /// 验证调用方在构建快照后对原会话摘要数组执行逆序或删减不会污染旧版本快照，且纯空白查询词返回空结果集。
    func testSnapshotStaysBoundToOriginalListAfterReorderOrDelete() throws {
        let now = Date()
        var items = (0..<250).map {
            SessionSummaryItem(id: UUID(), title: "atlas \($0)", updatedAt: now, isPinned: false, pinnedAt: nil)
        }
        let old = try XCTUnwrap(SessionSearchSnapshot.build(
            query: "Atlas", revision: 8, summaries: items, bodyHits: [:]
        ))
        items.reverse()
        items.removeFirst(20)
        let new = try XCTUnwrap(SessionSearchSnapshot.build(
            query: "Atlas", revision: 9, summaries: items, bodyHits: [:]
        ))
        XCTAssertEqual(old.count, 250)
        XCTAssertEqual(old.rows(in: 240..<360).last?.last?.title, "atlas 249")
        XCTAssertEqual(new.count, 230)
        XCTAssertEqual(new.rows(in: 0..<120).first?.first?.title, "atlas 229")
        XCTAssertNotEqual(old.revision, new.revision)
        let empty = try XCTUnwrap(SessionSearchSnapshot.build(
            query: "   ", revision: 9, summaries: items, bodyHits: [:]
        ))
        XCTAssertEqual(empty.count, 0)
        XCTAssertTrue(empty.rows(in: 0..<120).isEmpty)
    }

    /// 验证后台分组任务在预取消状态下执行 `SessionSearchSnapshot.build` 时立即返回 `nil`，不发布不完整的搜索行。
    func testCancelledGroupingDoesNotPublishPartialRows() async {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return SessionSearchSnapshot.build(query: "x", revision: 0, summaries: [], bodyHits: [:])
        }
        let result = await task.value
        XCTAssertNil(result)
    }
}
