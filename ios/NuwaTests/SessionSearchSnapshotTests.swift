import Foundation
import XCTest
@testable import Nuwa

final class SessionSearchSnapshotTests: XCTestCase {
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

    func testCancelledGroupingDoesNotPublishPartialRows() async {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return SessionSearchSnapshot.build(query: "x", revision: 0, summaries: [], bodyHits: [:])
        }
        let result = await task.value
        XCTAssertNil(result)
    }
}
