//
//  StudioIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证角色工坊数据包导入的归属重映射与冲突消解、全量备份头像与阵容保留、跨企划 FTS 检索窗口公平性以及角色头像文件（`AvatarFiles`）防符号链接与引用计数回收。
//  调用链与依赖：StudioIntegrityTests -> KnowledgeDatabase / KnowledgeWriteTransaction / StudioPackageCodec / AvatarFiles。
//  核心约束：
//  1. 指定目标企划导入（`overrideGroupId`）遇到同 ID 冲突时必须派生新角色/记忆/世界书 ID 并同步更新 `allowedCharacterIds`，剥离不可信外部 `avatarUri` 且重复导入幂等；
//  2. 导入含重复角色、多企划或引用外部既有角色的非法目标包必须在发布绑定前整事务中止；纯世界书数组导入自动分配开放阵容宿主企划；
//  3. FTS 检索按所属企划独立开窗，防止外部企划高频词挤占当前企划召回名额，且未入索引的内存条目仍由兜底扫描召回（严守 `directorOnly` 迷雾）；
//  4. 头像路径重定基严禁穿越外部目录或跟随符号链接；仍在未提交编辑器、其他共享角色卡或历史调用流水中被引用的头像文件严禁被 `reclaim` 误删。
//

import Foundation
import SQLite3
import XCTest
@testable import Nuwa

/// 角色工坊导入冲突重映射、跨企划 FTS 召回公平性与角色头像文件引用计数安全测试套件。
final class StudioIntegrityTests: XCTestCase {
    private var root: URL!
    private var url: URL { root.appendingPathComponent("studio.sqlite") }

    /// 创建每个测试用例独立的临时根目录。
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// 删除临时根目录。
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    /// 向测试知识库注入原始 SQL（如故障触发器）。
    private func fault(_ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else { throw KnowledgeWriteError(code: SQLITE_CANTOPEN) }
        defer { sqlite3_close_v2(handle) }
        try KnowledgeWriteTransaction(db: handle).execute(sql)
    }

    /// 验证导入到指定目标企划时自动重映射冲突角色/记忆/世界书与可见白名单 ID、剥离不可信外部头像路径，保护本地原有数据并在二次重放时保持幂等。
    func testTargetImportResolvesEveryOwnerAndReplaysWithoutLosingLocalData() throws {
        let db = KnowledgeDatabase(url: url)
        let originalMemory = CharacterMemoryEntry(id: "m", characterId: "role", content: "local memory")
        let original = CharacterCard(id: "role", name: "local", avatarUri: "avatar.jpg", persona: "local",
                                     memories: [originalMemory])
        let project = CreationGroup(id: "target", name: "original", description: "keep this", characterIds: [original.id])
        let localLore = WorldbookEntry(id: "lore", groupId: project.id, title: "local", content: "unique")
        try db.upsertCharacter(original, syncMemories: true)
        try db.upsertCreationGroup(project)
        try db.upsertWorldbookEntry(localLore)

        let incoming = CharacterCard(id: "role", name: "new", avatarUri: "/untrusted/avatar.jpg", persona: "new",
                                     memories: [CharacterMemoryEntry(id: "m", characterId: "role", content: "incoming")])
        let group = CreationGroup(id: "other", name: "foreign", description: "different", characterIds: [incoming.id])
        let secret = WorldbookEntry(id: "lore", groupId: group.id, title: "new", content: "other",
                                    visibilityScope: .specificCharacters, allowedCharacterIds: [incoming.id])
        let body = StudioPackageCodec.exportProjectPackageJson(group: group, characters: [incoming], worldbook: [secret])
        let payload = try XCTUnwrap(StudioPackageCodec.importProjectOrWorldbookJson(body, targetGroupId: project.id))
        let saved = try db.importStudioPackage(payload, overrideGroupId: project.id).resolved
        let newID = try XCTUnwrap(saved.characters.first?.id)
        XCTAssertNotEqual(newID, original.id)
        XCTAssertNotEqual(saved.worldbook.first?.id, localLore.id)
        XCTAssertEqual(saved.worldbook.first?.allowedCharacterIds, [newID])
        XCTAssertNil(saved.characters.first?.avatarUri)
        let reopened = KnowledgeDatabase(url: url)
        let replay = try XCTUnwrap(StudioPackageCodec.importProjectOrWorldbookJson(body, targetGroupId: project.id))
        _ = try reopened.importStudioPackage(replay, overrideGroupId: project.id)
        let cards = reopened.loadAllCharacters()
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(cards.first(where: { $0.id == original.id }), original)
        let added = try XCTUnwrap(cards.first(where: { $0.id == newID }))
        XCTAssertEqual(added.memories.first?.characterId, added.id)
        XCTAssertNotEqual(added.memories.first?.id, originalMemory.id)
        var expected = project
        expected.characterIds.append(newID)
        XCTAssertEqual(reopened.loadAllCreationGroups(), [expected])
        let lore = try XCTUnwrap(reopened.loadAllWorldbookEntriesByGroup()[project.id])
        XCTAssertEqual(lore.count, 2)
        XCTAssertTrue(lore.contains(localLore))
    }

    /// 验证工坊全量备份在无冲突重放时完整保留角色头像与企划阵容，当角色发生修改冲突时安全分叉出新企划与新角色组合且再次重放幂等。
    func testFullBackupKeepsAvatarAndPrivateRosterDuringReplayAndConflicts() throws {
        let db = KnowledgeDatabase(url: url)
        let card = CharacterCard(id: "same", name: "name", avatarUri: "avatar.jpg", personality: "p1", persona: "p2")
        let group = CreationGroup(id: "g", name: "original", characterIds: [card.id])
        try db.upsertCharacter(card)
        try db.upsertCreationGroup(group)
        let body = StudioPackageCodec.exportAllStudioDataJson(groups: [group], characters: [card], worldbookByGroupId: [:])
        var payload = try XCTUnwrap(StudioPackageCodec.importProjectOrWorldbookJson(body))
        try db.importStudioPackage(payload)
        XCTAssertEqual(db.loadAllCharacters(), [card])
        XCTAssertEqual(db.loadAllCreationGroups(), [group])
        payload.characters[0].name = "other"
        let sibling = try db.importStudioPackage(payload).resolved
        XCTAssertNotEqual(sibling.group?.id, group.id)
        XCTAssertEqual(sibling.group?.characterIds, sibling.characters.map(\.id))
        try db.importStudioPackage(payload)
        XCTAssertEqual(db.loadAllCreationGroups().count, 2)
        XCTAssertEqual(db.loadAllCharacters().count, 2)
        XCTAssertTrue(db.loadAllCharacters().contains(card))
    }

    /// 验证目标企划导入在世界书写入失败、目标企划不存在、包内角色重复、含多企划或企划越权引用本地既有角色 ID 时均在发布前原子中止。
    func testTargetImportAbortsBeforePublishingBindingsOrReusingForeignReferences() throws {
        let db = KnowledgeDatabase(url: url)
        let local = CreationGroup(id: "local", name: "original", characterIds: ["existing"])
        let card = CharacterCard(id: "incoming", name: "new", persona: "incoming")
        try db.upsertCreationGroup(local)
        let lore = WorldbookEntry(id: "lore", groupId: "other", title: "world", content: "trigger")
        let payload = StudioPackagePayload(characters: [card], worldbook: [lore])
        try fault("""
            CREATE TRIGGER reject_new BEFORE INSERT ON worldbook_entries BEGIN SELECT RAISE(ABORT, 'test'); END;
            """)
        XCTAssertThrowsError(try db.importStudioPackage(payload, overrideGroupId: local.id))
        let restarted = KnowledgeDatabase(url: url)
        XCTAssertTrue(restarted.loadAllCharacters().isEmpty)
        XCTAssertEqual(restarted.loadAllCreationGroups(), [local])
        XCTAssertTrue(restarted.loadAllWorldbookEntriesByGroup().isEmpty)
        try fault("DROP TRIGGER reject_new")
        XCTAssertThrowsError(try db.importStudioPackage(payload, overrideGroupId: "removed"))
        var duplicate = payload
        duplicate.characters.append(card)
        XCTAssertThrowsError(try db.importStudioPackage(duplicate, overrideGroupId: local.id))
        var multi = payload
        multi.groups = [local, CreationGroup(name: "second")]
        XCTAssertThrowsError(try db.importStudioPackage(multi, overrideGroupId: local.id))
        let foreign = StudioPackagePayload(group: CreationGroup(name: "foreign", characterIds: ["existing"]))
        XCTAssertThrowsError(try db.importStudioPackage(foreign, overrideGroupId: local.id))
        XCTAssertEqual(restarted.loadAllCreationGroups(), [local])
        try restarted.importStudioPackage(payload, overrideGroupId: local.id)
        XCTAssertEqual(db.loadAllCreationGroups().first?.characterIds, ["existing", card.id])
    }

    /// 验证单独导入纯世界书 JSON 数组时自动创建开放阵容（空 `characterIds`）宿主企划，且后续追加角色到该企划不会意外锁死开放阵容。
    func testStandaloneLoreGetsAnOwnerAndOpenRosterStaysOpen() throws {
        let db = KnowledgeDatabase(url: url)
        let payload = try XCTUnwrap(StudioPackageCodec.importProjectOrWorldbookJson(#"[{"content":"lore"}]"#))
        let project = try XCTUnwrap(db.importStudioPackage(payload).resolved.group)
        XCTAssertEqual(db.loadAllWorldbookEntriesByGroup()[project.id]?.count, 1)
        let card = CharacterCard(id: "c", name: "new", persona: "example")
        try db.importStudioPackage(StudioPackagePayload(characters: [card]), overrideGroupId: project.id)
        XCTAssertEqual(db.loadAllCreationGroups(), [project])
    }

    /// 验证其他企划的百余条高频同词噪音不会饿死目标企划的 FTS 候选窗口，且尚未建立 FTS 索引的内存世界书条目不会丢失可见召回（同时严格屏蔽导演机密）。
    func testOwnerWindowsDoNotStarveOtherProjectsAndPartialIndexCannotHideVisibleLore() throws {
        let db = KnowledgeDatabase(url: url)
        let noise = (0..<105).map {
            WorldbookEntry(id: "outside\($0)", groupId: "outside", title: "noise", content: "nebula")
        }
        let a = WorldbookEntry(id: "a", groupId: "first", title: "entry one", content: "nebula")
        let b = WorldbookEntry(id: "b", groupId: "second", title: "entry two", content: "nebula")
        let secret = WorldbookEntry(id: "secret", groupId: "second", title: "classified", content: "nebula",
                                    visibilityScope: .directorOnly)
        for groupID in ["outside", "first", "second"] {
            try db.upsertCreationGroup(CreationGroup(id: groupID, name: groupID))
        }
        try db.upsertCharacter(CharacterCard(id: "c", name: "actor", persona: "test"))
        try db.upsertWorldbookEntries(noise + [a, b, secret])
        let memory = CharacterMemoryEntry(id: "mine", characterId: "c", content: "nebula")
        try db.upsertCharacterMemory(memory)
        let hits = db.queryFtsCandidates(rawQueryText: "nebula", groupIds: [a.groupId, b.groupId], characterId: "c")
        XCTAssertEqual(hits.0, [a.id, b.id, secret.id])
        XCTAssertEqual(hits.1, [memory.id])
        let unindexed = WorldbookEntry(id: "third", groupId: "third", title: "entry three", content: "nebula")
        let unrelated = (0..<26).map { WorldbookEntry(groupId: "first", title: "\($0)", content: "ocean") }
        let visible = db.retrieveKnowledge(queryText: "nebula", groupEntries: unrelated + [a, b, unindexed, secret],
                                           forCharacter: CharacterCard(id: "c", name: "actor", persona: "test"))
        XCTAssertEqual(Set(visible.ftsRecalledLore.map(\.id)), [a.id, b.id, unindexed.id])
    }

    /// 验证头像文件管理器仅允许重定基旧沙盒 `character_avatars` 目录下的纯文件名，拒绝外部路径、`..` 穿越与符号链接，并在编辑器释放暂存权前保护未提交新头像不被回收。
    func testAvatarRebasingCodeNeverFollowsExternalPathsOrSymlinks() throws {
        let dir = root.appendingPathComponent("character_avatars", isDirectory: true)
        let files = AvatarFiles(directory: dir)
        let name = try files.stageJPEG(Data([1, 2, 3]))
        XCTAssertFalse(name.contains("/"))
        let old = "/old/container/Nuwa/character_avatars/\(name)"
        XCTAssertEqual(try files.existingURL(old).map { try Data(contentsOf: $0) }, Data([1, 2, 3]))
        XCTAssertNil(files.existingURL("/other/\(name)"))
        XCTAssertNil(files.existingURL("../\(name)"))
        XCTAssertNil(files.existingURL("/root/../character_avatars/\(name)"))
        let link = "avatar_\(UUID().uuidString).jpg"
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(link), withDestinationURL: dir.appendingPathComponent(name))
        XCTAssertNil(files.existingURL(link))
        try files.reclaim(references: [])
        XCTAssertNotNil(files.existingURL(name), "An uncommitted editor still owns this photo")
        files.relinquish([name])
        try files.reclaim(references: [])
        XCTAssertNil(files.existingURL(name))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dir.appendingPathComponent(link).path),
                       dir.appendingPathComponent(name).path)
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        XCTAssertThrowsError(try AvatarFiles(directory: blocked).stageJPEG(Data([1])))
    }

    /// 验证角色头像在卡片保存失败、多角色卡共享、历史子角色调用记录存续期间均受引用保护，直至最后一处引用删除后才精确回收，且支持冷启动清理无主崩溃残留文件。
    func testAvatarRetainedAcrossFailedEditSharedCardsHistoricalCallsAndLastDelete() throws {
        let db = KnowledgeDatabase(url: url)
        let files = AvatarFiles(directory: root.appendingPathComponent("character_avatars", isDirectory: true))
        let original = try files.stageJPEG(Data([1]))
        let legacy = "/former/character_avatars/\(original)"
        var card = CharacterCard(id: "a", name: "one", avatarUri: legacy, persona: "a")
        let other = CharacterCard(id: "b", name: "two", avatarUri: original, persona: "b")
        try db.upsertCharacter(card)
        try db.upsertCharacter(other)
        try db.upsertCharacterCall(CharacterInvocationRecord(
            sessionId: "episode", assistantMessageId: "message", characterId: card.id, characterName: card.name, avatarUri: legacy
        ))
        let replacement = try files.stageJPEG(Data([2]))
        card.avatarUri = replacement
        try fault("CREATE TRIGGER reject_edit BEFORE INSERT ON characters BEGIN SELECT RAISE(ABORT,'edit'); END;")
        XCTAssertThrowsError(try db.saveCharacterEdit(StudioPackagePayload(characters: [card]), target: nil))
        XCTAssertNotNil(files.existingURL(legacy))
        try fault("DROP TRIGGER reject_edit")
        _ = try db.saveCharacterEdit(StudioPackagePayload(characters: [card]), target: nil)
        XCTAssertNotNil(files.existingURL(original))
        try db.deleteCharacter(characterId: other.id)
        XCTAssertNotNil(files.existingURL(legacy))
        try db.deleteSessionBindings(["episode"])
        XCTAssertNil(files.existingURL(original))
        XCTAssertNotNil(files.existingURL(replacement))
        try db.deleteCharacter(characterId: card.id)
        XCTAssertNil(files.existingURL(replacement))
        // Simulate an interruption after file creation, before a card committed.
        let orphan = "avatar_\(UUID().uuidString).jpg"
        try Data([3]).write(to: files.directory.appendingPathComponent(orphan))
        KnowledgeDatabase(url: url).reclaimAvatars()
        XCTAssertNil(files.existingURL(orphan))
    }
}
