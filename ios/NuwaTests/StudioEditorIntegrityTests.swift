//
//  StudioEditorIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证角色工坊（Studio）编辑器与数据库层的归属权一致性与异步表单提交状态机（`StudioSubmission`）：
//           已删企划拒收迟到世界书、跨企划条目碰撞整批回滚、角色记忆归属绑定、保存失败保留草稿可重试，以及表单二次编辑防旧回调误关窗或擦除新改动。
//  调用链与依赖：StudioEditorIntegrityTests -> KnowledgeDatabase / KnowledgeWriteTransaction /
//              CharacterStudioStore / StudioSubmission / StudioLoreDraft / StudioMemoryDraft / StudioProjectDraft。
//  核心约束：
//  1. 世界书条目与角色记忆必须绑定实际存在且未变更的原始父企划/父角色，跨归属覆写或错配父 ID 删除一律报错回滚且不破坏既有 FTS 索引；
//  2. `StudioSubmission` 在提交在途期间阻止重复提交同一草稿快照；若等待数据库回调期间用户继续修改了正文、关键词、分类、置顶、阵容或标签页，`committed` 必须返回 `false` 以阻止旧完成回调关闭弹窗或覆盖新内容。
//

import Foundation
import XCTest
@testable import Nuwa

/// 角色工坊数据库归属权约束、跨企划碰撞原子回滚与异步编辑器表单防覆盖状态机测试套件。
final class StudioEditorIntegrityTests: XCTestCase {
    /// 创建每个测试用例独立的临时 SQLite 数据库文件路径并注册自动销毁。
    private func databaseURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("editor.sqlite3")
    }

    /// 验证企划删除后拒绝旧条目重存或迟到的新世界书条目写入（抛出 `OwnerChanged`），且冷重开后实体与 FTS 索引均彻底清空。
    func testDeletedProjectRejectsNewAndLateEntriesAcrossReopen() throws {
        let path = try databaseURL()
        let db = KnowledgeDatabase(url: path)
        let group = CreationGroup(name: "project")
        try db.upsertCreationGroup(group)
        let original = WorldbookEntry(groupId: group.id, title: "lore", content: "nebula")
        try db.upsertWorldbookEntry(original)
        try db.deleteCreationGroup(groupId: group.id)
        for entry in [original, WorldbookEntry(groupId: group.id, title: "late", content: "nebula")] {
            XCTAssertThrowsError(try db.upsertWorldbookEntry(entry)) {
                XCTAssertTrue($0 is KnowledgeWriteTransaction.OwnerChanged)
            }
        }
        let fresh = KnowledgeDatabase(url: path)
        XCTAssertTrue(fresh.loadAllCreationGroups().isEmpty)
        XCTAssertTrue(fresh.loadAllWorldbookEntriesByGroup().isEmpty)
        XCTAssertTrue(fresh.queryFtsCandidates(rawQueryText: "nebula", groupIds: [group.id], characterId: nil).0.isEmpty)
    }

    /// 验证批量写入世界书时若其中一条与另一企划既有条目 ID 冲突则整批回滚，且以错误的企划 ID 删除条目会报错并保持原企划数据与 FTS 索引完好。
    func testCrossProjectCollisionRollsBackTheBatchAndWrongDeleteLeavesIndexIntact() throws {
        let path = try databaseURL()
        let db = KnowledgeDatabase(url: path)
        let a = CreationGroup(name: "first"), b = CreationGroup(name: "second")
        try db.upsertCreationGroup(a)
        try db.upsertCreationGroup(b)
        var original = WorldbookEntry(groupId: a.id, title: "local", content: "old")
        try db.upsertWorldbookEntry(original)
        original.content = "nebula"
        try db.upsertWorldbookEntry(original)
        let unrelated = WorldbookEntry(groupId: b.id, title: "temporary", content: "nebula")
        let conflict = WorldbookEntry(id: original.id, groupId: b.id, title: "duplicate", content: "other")
        XCTAssertThrowsError(try db.upsertWorldbookEntries([unrelated, conflict]))
        XCTAssertThrowsError(try db.deleteWorldbookEntry(groupId: b.id, entryId: original.id))
        let fresh = KnowledgeDatabase(url: path)
        let all = fresh.loadAllWorldbookEntriesByGroup()
        XCTAssertEqual(all[a.id], [original])
        XCTAssertNil(all[b.id])
        XCTAssertEqual(fresh.queryFtsCandidates(rawQueryText: "nebula", groupIds: [a.id], characterId: nil).0, [original.id])
        XCTAssertTrue(fresh.queryFtsCandidates(rawQueryText: "nebula", groupIds: [b.id], characterId: nil).0.isEmpty)
        try fresh.deleteWorldbookEntry(groupId: a.id, entryId: original.id)
        XCTAssertTrue(fresh.loadAllWorldbookEntriesByGroup().isEmpty)
    }

    /// 验证角色记忆禁止跨角色篡改归属或以非拥有者角色 ID 越权删除，且当所属角色被删除后拒绝写入孤儿记忆并同步清空该角色 FTS 索引。
    func testMemoryRequiresAnExistingCharacterAndTheOriginalOwner() throws {
        let path = try databaseURL()
        let db = KnowledgeDatabase(url: path)
        let a = CharacterCard(name: "first", persona: "one"), b = CharacterCard(name: "second", persona: "two")
        try db.upsertCharacter(a)
        try db.upsertCharacter(b)
        let memory = CharacterMemoryEntry(characterId: a.id, content: "nebula")
        try db.upsertCharacterMemory(memory)
        let conflict = CharacterMemoryEntry(id: memory.id, characterId: b.id, content: "other")
        XCTAssertThrowsError(try db.upsertCharacterMemory(conflict))
        XCTAssertThrowsError(try db.deleteCharacterMemory(characterId: b.id, memoryId: memory.id))
        let fresh = KnowledgeDatabase(url: path)
        XCTAssertEqual(fresh.loadAllCharacters().first(where: { $0.id == a.id })?.memories, [memory])
        XCTAssertEqual(fresh.queryFtsCandidates(rawQueryText: "nebula", groupIds: [], characterId: a.id).1, [memory.id])
        try fresh.deleteCharacter(characterId: a.id)
        XCTAssertThrowsError(try fresh.upsertCharacterMemory(memory))
        XCTAssertTrue(fresh.queryFtsCandidates(rawQueryText: "nebula", groupIds: [], characterId: a.id).1.isEmpty)
    }

    /// 验证父企划尚未创建时保存世界书失败会保留草稿表单原文与票据可重试性，待补建父企划后重新提交即可成功落盘并解析顿号分隔关键词。
    @MainActor
    func testFailedWorldbookCommitKeepsDraftAndAllowsRetryAfterCreatingParent() async throws {
        let store = CharacterStudioStore(knowledgeDb: KnowledgeDatabase(url: try databaseURL()))
        await store.waitForInitialLoad()
        let group = CreationGroup(name: "project")
        var form = StudioLoreDraft(owner: group.id)
        form.title = "draft"
        form.content = "original"
        form.keywords = "alpha、beta"
        var submission = StudioSubmission<StudioLoreDraft>()
        let ticket = try XCTUnwrap(submission.begin(form))
        let saved: Bool = await withCheckedContinuation { result in
            store.saveWorldbookEntry(form.entry, onFailure: { result.resume(returning: false) },
                                     onCommit: { result.resume(returning: true) })
        }
        XCTAssertFalse(saved)
        submission.failed(ticket)
        XCTAssertEqual(form.content, "original")
        XCTAssertTrue(store.worldbookByGroupId.isEmpty)
        let created: Bool = await withCheckedContinuation { result in
            store.saveCreationGroup(group, onFailure: { result.resume(returning: false) },
                                    onCommit: { result.resume(returning: true) })
        }
        XCTAssertTrue(created)
        let retry = try XCTUnwrap(submission.begin(form))
        let success: Bool = await withCheckedContinuation { result in
            store.saveWorldbookEntry(form.entry, onFailure: { result.resume(returning: false) },
                                     onCommit: { result.resume(returning: true) })
        }
        XCTAssertTrue(success)
        XCTAssertTrue(submission.committed(retry, current: form))
        XCTAssertEqual(store.worldbookByGroupId[group.id]?.map(\.id), [form.entryID])
        XCTAssertEqual(store.worldbookByGroupId[group.id]?.first?.keywords, ["alpha", "beta"])
    }

    /// 验证世界书表单提交在途期间禁止重复提交同一状态，且若用户继续编辑正文或切换到重新打开的表单，迟到的旧提交成功/失败回调均不能误关当前草稿。
    func testLateWorldbookSuccessCannotCloseAnotherDraftOrEraseFurtherEdits() throws {
        let sample = WorldbookEntry(groupId: "a", title: "entry", content: "text")
        var values = StudioSubmission<StudioLoreDraft>()
        var form = StudioLoreDraft(owner: "a", entry: sample)
        let first = try XCTUnwrap(values.begin(form))
        XCTAssertNil(values.begin(form))
        form.content += " changed"
        XCTAssertFalse(values.committed(first, current: form))
        XCTAssertEqual(form.entry.id, sample.id)
        let second = try XCTUnwrap(values.begin(form))
        let reopened = StudioLoreDraft(owner: "a", entry: form.entry)
        XCTAssertFalse(values.committed(second, current: reopened))
        let newest = try XCTUnwrap(values.begin(reopened))
        values.failed(second)
        XCTAssertTrue(values.committed(newest, current: reopened))
        XCTAssertFalse(values.committed(newest, current: reopened))
    }

    /// 验证记忆草稿（关键词、置顶、分类变更及 `clearSavedText` 保留分类/置顶）与企划草稿（ID、简介、角色阵容、当前页签变更）均能精确拦截过期的提交完成票据。
    func testLateMemoryAndProjectCallbacksRespectNewKeywordsRolesAndCast() throws {
        var memory = StudioMemoryDraft(content: "same", keywords: "old")
        var saves = StudioSubmission<StudioMemoryDraft>()
        let old = try XCTUnwrap(saves.begin(memory))
        memory.keywords = "new"
        XCTAssertFalse(saves.committed(old, current: memory))
        memory.pinned = true
        let newer = try XCTUnwrap(saves.begin(memory))
        memory.category = "new category"
        let final = try XCTUnwrap(saves.begin(memory))
        XCTAssertFalse(saves.committed(newer, current: memory))
        XCTAssertTrue(saves.committed(final, current: memory))
        memory.clearSavedText()
        XCTAssertEqual(memory.category, "new category")
        XCTAssertTrue(memory.pinned)
        let original = StudioProjectDraft(id: "a", name: "title", description: "intro", cast: ["one"], tab: 0)
        var project = StudioSubmission<StudioProjectDraft>()
        for changed in [
            StudioProjectDraft(id: "b", name: "title", description: "intro", cast: ["one"], tab: 0),
            StudioProjectDraft(id: "a", name: "title", description: "new", cast: ["one"], tab: 0),
            StudioProjectDraft(id: "a", name: "title", description: "intro", cast: ["two"], tab: 0),
            StudioProjectDraft(id: "a", name: "title", description: "intro", cast: ["one"], tab: 1)
        ] {
            let pending = try XCTUnwrap(project.begin(original))
            XCTAssertFalse(project.committed(pending, current: changed))
        }
    }
}
