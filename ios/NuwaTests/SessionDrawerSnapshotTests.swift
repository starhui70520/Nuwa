//
//  SessionDrawerSnapshotTests.swift
//  NuwaTests
//
//  模块职责：验证侧边栏抽屉快照（`SessionDrawerSnapshot`）在普通会话、创作企划会话与直聊角色会话混合绑定场景下的分桶路由、
//           大小写精确目录键与孤儿绑定过滤、跨日历分桶分页稳定性、300,000 行超大规模分页顺序可达性及任务取消零半成品语义。
//  调用链与依赖：SessionDrawerSnapshotTests -> SessionListStore / SessionDrawerSnapshot / SessionSearchSnapshot。
//  核心约束：
//  1. 绑定了有效 `groupId` 的创作会话与群内角色会话按更新时间归入对应企划页；无企划的直聊角色会话不混入普通列表但可通过 `existingCharacterSessionId` 定位最新会话；
//  2. 绑定表中的孤儿键或大小写不一致的键不得隐藏真实目录中的普通会话行；全局搜索（`SessionSearchSnapshot`）仍须跨所有绑定类型统一检索；
//  3. 300,000 条会话（30,000 普通 + 270,000 企划）按每页 120 条遍历时必须 100% 保持原相对顺序无遗漏，且后台准备任务被取消时必须返回 `nil`。
//

import Foundation
import XCTest
@testable import Nuwa

/// 侧边栏会话抽屉分桶路由、30 万级超大规模分页顺序稳定性与异步取消原子性测试套件。
final class SessionDrawerSnapshotTests: XCTestCase {
    private let revision = SessionDrawerSnapshot.Revision(list: 3, bindings: 8)

    /// 验证混合绑定下普通置顶/普通分桶、企划内时间倒序分页、直聊角色最新会话路由以及全局搜索跨绑定可见性。
    func testMixedBindingsPreserveOrdinaryBucketsProjectOrderAndDirectCharacterRouting() async throws {
        let now = Date()
        func session(_ name: String, _ age: TimeInterval, pin: TimeInterval? = nil) -> ChatSession {
            ChatSession(title: name, updatedAt: now.addingTimeInterval(-age),
                        isPinned: pin != nil, pinnedAt: pin.map { now.addingTimeInterval(-$0) })
        }
        let ordinaryPin = session("ordinary pin", 300, pin: 1)
        let ordinary = session("ordinary", 0)
        let oldProject = session("project pin", 200, pin: 0)
        let newProject = session("project", 20)
        let cast = session("character in project", 1)
        let oldDirect = session("character pin", 400, pin: 4)
        let direct = session("direct", 30)
        let unresolved = session("missing character", 15)
        let list = SessionListStore.buildSnapshot(from: [
            oldDirect, oldProject, ordinary, newProject, ordinaryPin, direct, cast, unresolved
        ])
        var bindings: [String: SessionCreationBinding] = [:]
        func bind(_ id: UUID, group: String? = nil, character: String? = nil) {
            bindings[id.uuidString] = SessionCreationBinding(
                sessionId: id.uuidString, mode: character == nil ? .creationSession : .characterChat,
                groupId: group, characterId: character
            )
        }
        bind(oldProject.id, group: "group")
        bind(newProject.id, group: "group")
        bind(cast.id, group: "group", character: "role")
        bind(oldDirect.id, character: "role")
        bind(direct.id, group: "", character: "role")
        bind(unresolved.id, character: "missing")
        bind(UUID(), group: "group")
        bind(UUID(), character: "role")
        let result = await SessionDrawerSnapshot.prepare(
            revision: revision, summaries: list.summaries, slices: list.slices, bindings: bindings
        )
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.revision, revision)
        XCTAssertEqual(snapshot.ordinaryCount, 2)
        let ordinaryRows = snapshot.ordinaryRows(in: -5..<120)
        XCTAssertEqual(ordinaryRows.first?.kind, .pinned)
        XCTAssertEqual(ordinaryRows.flatMap { $0.map(\.id) }, [ordinaryPin.id, ordinary.id])
        XCTAssertTrue(snapshot.ordinaryRows(in: 2..<6).isEmpty)
        XCTAssertEqual(snapshot.projectCount("group"), 3)
        XCTAssertEqual(snapshot.projectRows("group", in: -5..<120).map(\.id), [cast.id, newProject.id, oldProject.id])
        XCTAssertEqual(snapshot.projectRows("group", in: 1..<2).first?.id, newProject.id)
        XCTAssertTrue(snapshot.projectRows("group", in: 3..<100).isEmpty)
        XCTAssertTrue(snapshot.projectRows("missing", in: 0..<1).isEmpty)
        XCTAssertEqual(snapshot.existingCharacterSessionId(for: "role"), direct.id)
        XCTAssertNil(snapshot.existingCharacterSessionId(for: "unknown"))
        // Global search continues to include every binding type.
        let search = try XCTUnwrap(SessionSearchSnapshot.build(
            query: "project", revision: revision.list, summaries: list.summaries, bodyHits: [:]
        ))
        XCTAssertEqual(search.rows(in: 0..<120).flatMap { $0.map(\.id) }, [oldProject.id, cast.id, newProject.id])
    }

    /// 验证稀疏绑定使用精确目录 UUID 字符串匹配，小写变体或悬空孤儿绑定键不会导致真实普通会话行被误隐藏。
    func testSparseBindingsPreserveExactCatalogKeysAndDoNotHideRowsForOrphans() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "FACE0000-CAFE-4000-A000-000000000001"))
        var items = (0..<512).map {
            SessionSummaryItem(id: UUID(), title: String($0), updatedAt: Date(), isPinned: false, pinnedAt: nil)
        }
        items[0] = SessionSummaryItem(id: id, title: "first", updatedAt: Date(), isPinned: false, pinnedAt: nil)
        let keys = [id.uuidString.lowercased(), items[1].id.uuidString, "legacy", UUID().uuidString]
        let bindings = Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, SessionCreationBinding(sessionId: key, mode: .creationSession, groupId: "project"))
        })
        let result = await SessionDrawerSnapshot.prepare(
            revision: revision, summaries: items,
            slices: [SessionBucketSlice(kind: .today, range: items.indices)], bindings: bindings
        )
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.ordinaryCount, 511)
        XCTAssertEqual(snapshot.ordinaryRows(in: 0..<2).flatMap { $0.map(\.id) }, [id, items[2].id])
        XCTAssertEqual(snapshot.ordinaryRows(in: 510..<600).last?.last?.id, items.last?.id)
        XCTAssertEqual(snapshot.projectRows("project", in: 0..<120).map(\.id), [items[1].id])
    }

    /// 验证高密度企划绑定（90% 企划会话）跨越多个日历时间分桶与 120 行分页边界时普通与企划列表顺序均稳定无漂移。
    func testDenseBindingsRemainStableAcrossPageBoundariesAndCalendarBuckets() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var items: [SessionSummaryItem] = []
        var bindings: [String: SessionCreationBinding] = [:]
        for i in 0..<512 {
            let id = try XCTUnwrap(UUID(uuidString: String(format: "FACADE00-CAFE-4000-A000-%012X", i)))
            items.append(SessionSummaryItem(id: id, title: String(i), updatedAt: now.addingTimeInterval(-Double(i) * 3600),
                                           isPinned: false, pinnedAt: nil))
            if !i.isMultiple(of: 10) {
                bindings[id.uuidString] = SessionCreationBinding(sessionId: id.uuidString, mode: .creationSession, groupId: "group")
            }
        }
        let result = await SessionDrawerSnapshot.prepare(
            revision: revision, summaries: items, slices: SessionListStore.computeBucketSlices(items, now: now), bindings: bindings
        )
        let snapshot = try XCTUnwrap(result)
        let ordinary = items.indices.filter { $0.isMultiple(of: 10) }.map { items[$0].id }
        let grouped = items.indices.filter { !$0.isMultiple(of: 10) }.map { items[$0].id }
        XCTAssertEqual(snapshot.ordinaryRows(in: 0..<120).flatMap { $0.map(\.id) }, ordinary)
        let groupedPages = stride(from: 0, to: grouped.count, by: 120).flatMap {
            snapshot.projectRows("group", in: $0..<($0 + 120)).map(\.id)
        }
        XCTAssertEqual(groupedPages, grouped)
    }

    /// 规模压测：验证 300,000 条会话（30,000 普通行与 270,000 企划行）逐页遍历全部可达且严格保持输入顺序。
    func testAll300kRowsRemainReachableAcrossOrdinaryAndProjectPages() async throws {
        let count = 300_000
        var items = [SessionSummaryItem]()
        var bindings = [String: SessionCreationBinding](minimumCapacity: 270_000)
        let now = Date()
        items.reserveCapacity(count)
        for index in 0..<count {
            let id = UUID()
            items.append(SessionSummaryItem(
                id: id, title: "", updatedAt: now.addingTimeInterval(-Double(index)), isPinned: false, pinnedAt: nil
            ))
            if !index.isMultiple(of: 10) {
                let key = id.uuidString
                bindings[key] = SessionCreationBinding(
                    sessionId: key, mode: .creationSession, groupId: "large", createdAt: Int64(index)
                )
            }
        }
        let result = await SessionDrawerSnapshot.prepare(
            revision: revision, summaries: items, slices: SessionListStore.computeBucketSlices(items, now: now),
            bindings: bindings
        )
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.ordinaryCount, 30_000)
        XCTAssertEqual(snapshot.projectCount("large"), 270_000)
        for start in stride(from: 0, to: snapshot.ordinaryCount, by: 120) {
            var expected = start
            for bucket in snapshot.ordinaryRows(in: start..<(start + 120)) {
                for item in bucket {
                    guard expected < start + 120, item.id == items[expected * 10].id else {
                        return XCTFail("Ordinary page lost order at row \(expected)")
                    }
                    expected += 1
                }
            }
            XCTAssertEqual(expected, start + 120)
        }
        for start in stride(from: 0, to: snapshot.projectCount("large"), by: 120) {
            let page = snapshot.projectRows("large", in: start..<(start + 120))
            XCTAssertEqual(page.count, 120)
            for (n, item) in page.enumerated() {
                let row = start + n
                guard item.id == items[row + row / 9 + 1].id else {
                    return XCTFail("Project page lost order at row \(row)")
                }
            }
        }
    }

    /// 验证处于已取消任务上下文中的 `SessionDrawerSnapshot.prepare` 立即中止并返回 `nil`，绝不产出残缺快照。
    func testCancelledPreparationDoesNotReturnPartialResults() async {
        let revision = self.revision
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return await SessionDrawerSnapshot.prepare(revision: revision, summaries: [], slices: [], bindings: [:])
        }
        let result = await task.value
        XCTAssertNil(result)
    }
}
