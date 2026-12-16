import Foundation
import XCTest
@testable import Nuwa

final class StudioEditorIntegrityTests: XCTestCase {
    private func databaseURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("editor.sqlite3")
    }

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
