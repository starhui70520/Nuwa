//
//  StudioGovernanceTests.swift
//  NuwaTests
//
//  模块职责：验证角色工坊与会话/草稿系统的端到端协同治理：记忆提取成对成功轮次过滤、导演计划与角色别名严格唯一匹配、
//           写事务内记忆与绑定乐观重验、派生分叉会话企划继承与调用流水隔离、绑定写库失败零副作用、抽屉快照双源失效同步、
//           NFC/NFD 标识符原始字节保留、绑定表不可用与普通对话显式区分、旧卡片表单保存不复活已删记忆，以及交接/选图/文件读取对草稿快速发送的门控。
//  调用链与依赖：StudioGovernanceTests -> CharacterCreationService / KnowledgeDatabase / CharacterStudioStore /
//              SessionListStore / ChatStore / DraftStore / AIClient / AttachmentRequestContext。
//  核心约束：
//  1. 自动记忆提取输入仅限相邻且均成功正常结束的非拒答、非截断、非模板、非空问答对；落盘事务内若原记忆或会话绑定已变更则立即中止防覆盖手改；
//  2. 绑定表读取失败时必须标记 `bindingsAvailable == false` 并拒绝解析现有会话角色，防止将角色/企划对话误作普通无角色对话发送；
//  3. 相册选图批次在途、存在失败图片或任意异步文件读取尚未结束时，对应会话严禁放行 `canSend`，但绝不阻塞其他独立会话或新建草稿。
//

import Foundation
import SQLite3
import XCTest
@testable import Nuwa

/// 角色工坊记忆提取事务保护、会话绑定生命周期、抽屉缓存同步与草稿文件门控治理测试套件。
final class StudioGovernanceTests: XCTestCase {
    /// 验证角色记忆提取严格剔除无回复提问、错误/停止/流中/拒答/截断/模板/空白回复及失败提问，仅保留相邻成功的完整对话轮。
    func testMemoryExtractionKeepsOnlyAdjacentSuccessfulDialoguePairs() {
        var turns = [ChatMessage(role: .user, content: "unanswered")]
        let invalid = [
            ChatMessage(role: .assistant, content: "failed", status: .error),
            ChatMessage(role: .assistant, content: "stopped", status: .stopped),
            ChatMessage(role: .assistant, content: "partial", status: .streaming),
            ChatMessage(role: .assistant, content: "refused", stopReason: "refusal"),
            ChatMessage(role: .assistant, content: "truncated", stopReason: "max_tokens"),
            ChatMessage(role: .assistant, content: "template", blocks: [
                .text(id: UUID(), text: "template", citations: [], isTemplate: true)
            ]),
            ChatMessage(role: .assistant, content: "  \n")
        ]
        for reply in invalid {
            turns += [ChatMessage(role: .user, content: "skip \(reply.content)"), reply]
        }
        turns += [
            ChatMessage(role: .user, content: "failed question", status: .error),
            ChatMessage(role: .assistant, content: "orphan answer"),
            ChatMessage(role: .user, content: "question 1"),
            ChatMessage(role: .assistant, content: "answer 1", stopReason: "end_turn"),
            ChatMessage(role: .user, content: "question 2"),
            ChatMessage(role: .assistant, content: "answer 2"),
            ChatMessage(role: .user, content: "trailing question")
        ]
        XCTAssertEqual(CharacterCreationService.memoryMessages(turns).map(\.content),
                       ["question 1", "answer 1", "question 2", "answer 2"])
    }

    /// 验证导演计划拒绝未闭合或无名标签、综合正文拒绝空文本或残留 `<call_character>`，且阵容角色匹配对重名别名、未知名称或前缀缩写一律返回 `nil`。
    func testDirectorRejectsIncompleteCallsAmbiguousNamesAndEmptySynthesis() throws {
        let first = #"<call_character name="A"><prompt>One</prompt></call_character>"#
        let second = #"<call_character name="B"><prompt>Two</prompt></call_character>"#
        let plan = try CharacterCreationService.completedDirectorPlan("Intro\n" + first + "\n" + second)
        XCTAssertEqual(plan.preText, "Intro")
        XCTAssertEqual(plan.calls.map(\.characterName), ["A", "B"])
        XCTAssertThrowsError(try CharacterCreationService.completedDirectorPlan(first + "<call_character"))
        XCTAssertThrowsError(try CharacterCreationService.completedDirectorPlan("<call_character></call_character>"))
        XCTAssertThrowsError(try CharacterCreationService.completedNarrative("\n  "))
        XCTAssertThrowsError(try CharacterCreationService.completedNarrative("intro " + second))
        XCTAssertEqual(try CharacterCreationService.completedNarrative(" finished "), "finished")
        var a = CharacterCard(name: "Aaron", persona: "A")
        a.aliases = ["A"]
        var b = CharacterCard(name: "Betty", persona: "B")
        b.aliases = ["A"]
        XCTAssertEqual(CharacterCreationService.matchCharacterInCast("A", cast: [a]), a)
        XCTAssertNil(CharacterCreationService.matchCharacterInCast("A", cast: [a, b]))
        XCTAssertNil(CharacterCreationService.matchCharacterInCast("unknown", cast: [a, b]))
        XCTAssertNil(CharacterCreationService.matchCharacterInCast("Aar", cast: [a]))
    }

    /// 创建临时目录中的隔离 SQLite 知识库文件路径并注册自动清理。
    private func temporaryDatabase() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("studio.db")
    }

    /// 验证后台提取记忆在写事务内部二次核验原记忆快照与会话绑定：一旦期间发生手工修改、记忆删除或绑定移除即刻拒绝覆盖，而无绑定的普通对话显式提取仍允许写入。
    func testExtractionRechecksMemoriesAndBindingInsideTheWriteTransaction() throws {
        let db = KnowledgeDatabase(url: try temporaryDatabase())
        let card = CharacterCard(name: "A", persona: "role")
        let binding = SessionCreationBinding(sessionId: UUID().uuidString, mode: .characterChat, characterId: card.id)
        try db.upsertCharacter(card)
        try db.saveSessionBinding(binding)
        var memory = CharacterMemoryEntry(characterId: card.id, content: "old", slotKey: "relationship")
        try db.upsertCharacterMemories([memory], source: .init(card: card, binding: binding))
        let snapshot = try XCTUnwrap(db.loadAllCharacters().first)
        let source = KnowledgeDatabase.ExtractionSource(card: snapshot, binding: binding)
        memory.content = "manual edit"
        try db.upsertCharacterMemory(memory)
        var extracted = memory
        extracted.content = "outdated model result"
        XCTAssertThrowsError(try db.upsertCharacterMemories([extracted], source: source))
        XCTAssertEqual(db.loadAllCharacters().first?.memories.first?.content, "manual edit")
        try db.deleteCharacterMemory(characterId: card.id, memoryId: memory.id)
        XCTAssertThrowsError(try db.upsertCharacterMemories([extracted], source: source))
        XCTAssertTrue(try XCTUnwrap(db.loadAllCharacters().first).memories.isEmpty)
        try db.deleteSessionBindings([binding.sessionId])
        XCTAssertThrowsError(try db.upsertCharacterMemories([extracted], source: .init(card: card, binding: binding)))
        XCTAssertTrue(try XCTUnwrap(db.loadAllCharacters().first).memories.isEmpty)
        // Explicit extraction from an ordinary chat has no studio binding.
        try db.upsertCharacterMemories([memory], source: .init(card: card, binding: nil))
        XCTAssertEqual(db.loadAllCharacters().first?.memories.first?.content, "manual edit")
    }

    /// 在指定 SQLite 文件上执行原始 SQL（用于注入触发器故障、预埋旧格式记录或模拟表丢失）。
    private func sql(_ statement: String, at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK,
              sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    /// 验证从企划会话派生新会话时完整继承企划绑定与导演专属世界书设定，但不复制源会话的子角色调用记录，也不误消费待定的新角色会话草稿。
    @MainActor
    func testDerivedSessionInheritsProjectWithoutCopyingInvocationOrConsumingAnotherDraft() async throws {
        let url = try temporaryDatabase()
        let db = KnowledgeDatabase(url: url)
        let sourceId = UUID()
        let targetId = UUID()
        let original = SessionCreationBinding(sessionId: sourceId.uuidString, mode: .creationSession, groupId: "group")
        let card = CharacterCard(id: "character", name: "项目中的角色", persona: "角色的独立设定")
        let group = CreationGroup(id: "group", name: "测试中的分组", characterIds: [card.id])
        let pinned = WorldbookEntry(groupId: group.id, title: "固定规则", content: "仅在这个项目中启用",
                                    activationMode: .always, visibilityScope: .directorOnly)
        try db.upsertCharacter(card)
        try db.upsertCreationGroup(group)
        try db.upsertWorldbookEntry(pinned)
        try db.saveSessionBinding(original)
        try db.upsertCharacterCall(CharacterInvocationRecord(
            sessionId: sourceId.uuidString, assistantMessageId: "reply", characterId: "character", characterName: "test",
            injectedKnowledge: "sample", promptToCharacter: "prompt", characterReply: "answer"
        ))
        let store = CharacterStudioStore(knowledgeDb: db)
        await store.waitForInitialLoad()
        XCTAssertTrue(store.bindingsAvailable)
        var missingCast = group
        missingCast.characterIds = ["missing"]
        XCTAssertTrue(store.cast(for: missingCast).isEmpty)
        missingCast.characterIds = []
        XCTAssertEqual(store.cast(for: missingCast).map(\.id), [card.id])
        let stoppedId = UUID()
        let running = CharacterInvocationRecord(
            sessionId: sourceId.uuidString, assistantMessageId: stoppedId.uuidString, characterId: card.id, characterName: card.name,
            injectedKnowledge: "", promptToCharacter: "prompt", characterReply: "partial", status: .streaming
        )
        store.publishInvocations(messageId: stoppedId.uuidString, records: [running])
        store.stopInvocations(for: stoppedId)
        XCTAssertEqual(store.invocationsByMessageId[stoppedId.uuidString]?.first?.status, .error)
        store.setPendingCharacterChat(characterId: "another")
        let pending = store.pendingNewSessionBinding
        let source = try XCTUnwrap(store.activeBinding(for: sourceId))
        let derived = try await store.persistBinding(targetId, from: source)
        XCTAssertNil(store.activeBinding(for: targetId))
        store.publishBinding(derived, consumePending: false)
        XCTAssertEqual(store.activeBinding(for: targetId)?.mode, .creationSession)
        XCTAssertEqual(store.activeBinding(for: targetId)?.groupId, original.groupId)
        XCTAssertEqual(store.pendingNewSessionBinding, pending)
        let reopened = KnowledgeDatabase(url: url)
        XCTAssertEqual(try reopened.loadAllSessionBindings()[targetId.uuidString], derived)
        XCTAssertTrue(try reopened.loadCharacterCalls(sessionId: targetId.uuidString).isEmpty)
        XCTAssertFalse(try reopened.loadCharacterCalls(sessionId: sourceId.uuidString).isEmpty)
        let restored = CharacterStudioStore(knowledgeDb: reopened)
        await restored.waitForInitialLoad()
        let binding = try XCTUnwrap(restored.activeBinding(for: targetId))
        let project = try XCTUnwrap(restored.groupById(binding.groupId))
        let cast = project.characterIds.compactMap { restored.characterById($0) }
        let lore = try XCTUnwrap(restored.worldbookByGroupId[project.id])
        let director = reopened.retrieveKnowledge(queryText: "继续", groupEntries: lore)
        let prompt = CharacterCreationService.buildCreationDirectorSystemPrompt(
            baseSystemPrompt: "", group: project, cast: cast, pinnedDirectorLore: director.pinnedLore
        )
        XCTAssertTrue(prompt.contains(group.name))
        XCTAssertTrue(prompt.contains(card.name))
        XCTAssertTrue(prompt.contains(pinned.content))
        let character = reopened.retrieveKnowledge(queryText: "继续", groupEntries: lore, forCharacter: card)
        XCTAssertTrue(character.pinnedLore.isEmpty)
        store.forgetSessions([targetId])
        try await store.removePersistedSessions([targetId])
        XCTAssertNil(try reopened.loadAllSessionBindings()[targetId.uuidString])
        XCTAssertNotNil(try reopened.loadAllSessionBindings()[sourceId.uuidString])
    }

    /// 验证会话绑定持久化或带内嵌世界书的角色卡保存因数据库故障抛错时，不发布内存态脏数据、不弹出成功 Toast 且保留待定会话选择。
    @MainActor
    func testFailedBindingAndPackageNeverPublishOrConsumePendingSelection() async throws {
        let url = try temporaryDatabase()
        let db = KnowledgeDatabase(url: url)
        let store = CharacterStudioStore(knowledgeDb: db)
        await store.waitForInitialLoad()
        store.setPendingCreationSession(groupId: "group")
        let pending = try XCTUnwrap(store.pendingNewSessionBinding)
        let targetId = UUID()
        try sql("""
            CREATE TRIGGER fail_bind BEFORE INSERT ON session_creation_bindings
            BEGIN SELECT RAISE(ABORT, 'test'); END;
            CREATE TRIGGER fail_lore BEFORE INSERT ON worldbook_entries
            BEGIN SELECT RAISE(ABORT, 'test'); END;
            """, at: url)
        do {
            _ = try await store.persistBinding(targetId, from: pending)
            XCTFail("Failed writes must throw")
        } catch is KnowledgeWriteError {}
        XCTAssertEqual(store.pendingNewSessionBinding, pending)
        XCTAssertNil(store.activeBinding(for: targetId))
        let card = CharacterCard(id: "card", name: "sample", persona: "sample")
        let lore = WorldbookEntry(id: "item", groupId: "group", title: "sample", content: "sample")
        var toasted = false
        do {
            try await store.saveCharacter(card, embeddedWorldbook: [lore]) { _ in toasted = true }
            XCTFail("Failed import must throw")
        } catch is KnowledgeWriteError {}
        XCTAssertFalse(toasted)
        XCTAssertTrue(store.characters.isEmpty)
        XCTAssertTrue(store.creationGroups.isEmpty)
        XCTAssertTrue(store.worldbookByGroupId.isEmpty)
        try sql("DROP TRIGGER fail_lore", at: url)
        try await store.saveCharacter(card, embeddedWorldbook: [lore]) { _ in toasted = true }
        XCTAssertTrue(toasted)
        XCTAssertEqual(store.characters.map(\.id), [card.id])
        XCTAssertEqual(store.creationGroups.count, 1)
        XCTAssertEqual(store.worldbookByGroupId.values.flatMap { $0 }.map(\.id), [lore.id])
    }

    /// 验证抽屉快照随会话目录与工坊绑定的遗忘、导入放行及改绑实时失效重建，且旧版本不可变快照仍保留各自时间点的准确视图。
    @MainActor
    func testDrawerInvalidationFollowsCatalogAndBindingChangesWithoutReusingStaleRows() async throws {
        let db = KnowledgeDatabase(url: try temporaryDatabase())
        let direct = ChatSession(title: "role")
        let other = ChatSession(title: "other")
        let list = SessionListStore()
        list.applySnapshot(SessionListStore.buildSnapshot(from: [direct, other]))
        let role = SessionCreationBinding(sessionId: direct.id.uuidString, mode: .characterChat, characterId: "role")
        try db.saveSessionBinding(role)
        let studio = CharacterStudioStore(knowledgeDb: db)
        // Leave the row in the database to simulate a deletion during the read.
        studio.forgetSessions([direct.id])
        await studio.waitForInitialLoad()
        XCTAssertNil(studio.activeBinding(for: direct.id))
        XCTAssertEqual(list.drawerSnapshot(for: studio)?.ordinaryCount, 2)

        studio.allowImportedSessions([direct.id])
        studio.loadAsync()
        await studio.waitForInitialLoad()
        XCTAssertEqual(studio.activeBinding(for: direct.id), role)
        XCTAssertNil(list.drawerSnapshot(for: studio))
        XCTAssertEqual(list.characterSessionId(for: "role", studio: studio), direct.id)
        await list.prepareDrawer(for: studio)
        let first = try XCTUnwrap(list.drawerSnapshot(for: studio))
        XCTAssertEqual(first.ordinaryCount, 1)
        XCTAssertEqual(list.characterSessionId(for: "role", studio: studio), direct.id)
        studio.setPendingCreationSession(groupId: "draft")
        XCTAssertEqual(list.drawerSnapshot(for: studio)?.revision, first.revision)

        let project = SessionCreationBinding(sessionId: direct.id.uuidString, mode: .creationSession, groupId: "project")
        try db.saveSessionBinding(project)
        studio.publishBinding(project, consumePending: false)
        XCTAssertNil(list.drawerSnapshot(for: studio))
        XCTAssertNil(list.characterSessionId(for: "role", studio: studio))
        await list.prepareDrawer(for: studio)
        let second = try XCTUnwrap(list.drawerSnapshot(for: studio))
        XCTAssertNotEqual(first.revision, second.revision)
        XCTAssertEqual(second.projectCount("project"), 1)
        XCTAssertEqual(first.existingCharacterSessionId(for: "role"), direct.id)
        XCTAssertEqual(studio.pendingNewSessionBinding?.groupId, "draft")

        list.applySnapshot(SessionListStore.buildSnapshot(from: [other]))
        XCTAssertNil(list.drawerSnapshot(for: studio))
        await list.prepareDrawer(for: studio)
        let final = try XCTUnwrap(list.drawerSnapshot(for: studio))
        XCTAssertEqual(final.ordinaryCount, 1)
        XCTAssertEqual(final.projectCount("project"), 0)
        XCTAssertEqual(second.projectRows("project", in: 0..<120).first?.id, direct.id)
        XCTAssertEqual(try db.loadAllSessionBindings()[direct.id.uuidString], project)
    }

    /// 验证会话绑定表精确保留 NFC 与 NFD 不同 UTF-8 字节序列的长标识符，并兼容首尾带空白或旧版未知模式字符串的平稳回退。
    func testSharedBindingIdentifiersPreserveLegacyBytesAndRoleFallbacks() throws {
        let url = try temporaryDatabase()
        let db = KnowledgeDatabase(url: url)
        let first = "identifier-\u{00e9}-long-enough-to-share"
        let second = "identifier-e\u{0301}-long-enough-to-share"
        let role = SessionCreationBinding(
            sessionId: "first", mode: .characterChat, groupId: first, characterId: second, createdAt: 1
        )
        try db.saveSessionBinding(role)
        try sql("""
            INSERT INTO session_creation_bindings VALUES
            ('second','  character_chat  ','\(second)','\(first)',2),
            ('third','legacy-mode',NULL,'',3);
            """, at: url)
        let result = try db.loadAllSessionBindings()
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result["first"], role)
        let other = try XCTUnwrap(result["second"])
        XCTAssertEqual(other.mode, .characterChat)
        XCTAssertEqual(Array(try XCTUnwrap(other.groupId).utf8), Array(second.utf8))
        XCTAssertEqual(Array(try XCTUnwrap(other.characterId).utf8), Array(first.utf8))
        XCTAssertEqual(result["third"]?.mode, .creationSession)
        XCTAssertNil(result["third"]?.groupId)
        XCTAssertEqual(result["third"]?.characterId, "")
    }

    /// 验证当 `session_creation_bindings` 表损坏缺失时，`CharacterStudioStore` 明确标记绑定不可用并阻断既有会话角色判定，避免误降级为普通对话。
    @MainActor
    func testFailedBindingReadIsDistinguishableFromAnOrdinaryConversation() async throws {
        let url = try temporaryDatabase()
        let db = KnowledgeDatabase(url: url)
        try db.requireAvailable()
        try sql("DROP TABLE session_creation_bindings", at: url)
        let store = CharacterStudioStore(knowledgeDb: db)
        await store.waitForInitialLoad()
        XCTAssertFalse(store.bindingsAvailable)
        XCTAssertFalse(store.canResolveRole(for: UUID()))
        XCTAssertTrue(store.canResolveRole(for: nil))
        XCTAssertThrowsError(try db.loadAllSessionBindings())
    }

    /// 验证保存较早打开的角色卡编辑表单（如仅改名）时，不会复活期间已被删除的记忆，也不会回滚期间新编辑的记忆内容。
    @MainActor
    func testSavingAnOlderCardFormCannotRestoreDeletedMemoriesOrUndoNewerEdits() async throws {
        let url = try temporaryDatabase()
        let store = CharacterStudioStore(knowledgeDb: KnowledgeDatabase(url: url))
        await store.waitForInitialLoad()
        let removed = CharacterMemoryEntry(characterId: "role", content: "removed memory")
        var updated = CharacterMemoryEntry(characterId: "role", content: "original memory")
        var form = CharacterCard(id: "role", name: "original", persona: "sample", memories: [removed, updated])
        try await store.saveCharacter(form)
        XCTAssertEqual(store.characterById(form.id)?.memories.count, 2)
        store.deleteCharacterMemory(characterId: form.id, memoryId: removed.id)
        updated.content = "newer memory"
        store.saveCharacterMemory(updated)
        form.name = "renamed"
        try await store.saveCharacter(form)
        let reloaded = try XCTUnwrap(KnowledgeDatabase(url: url).loadAllCharacters().first)
        XCTAssertEqual(reloaded.name, form.name)
        XCTAssertEqual(reloaded.memories.map(\.id), [updated.id])
        XCTAssertEqual(reloaded.memories.first?.content, updated.content)
        XCTAssertEqual(store.characterById(form.id)?.memories, reloaded.memories)
    }

    /// 验证外部分享交接（`stageHandoff`）在继承源企划绑定创建新草稿时，完全隔离新建页已有草稿、附件、进行中的文件读取及待定角色选择，且绑定写库失败时不产生孤立交接。
    @MainActor
    func testHandoffKeepsTheOtherDraftItsAttachmentAndPendingSelectionIndependent() async throws {
        let url = try temporaryDatabase()
        let db = KnowledgeDatabase(url: url)
        let source = UUID()
        try db.upsertCreationGroup(CreationGroup(id: "group", name: "Project"))
        try db.saveSessionBinding(SessionCreationBinding(sessionId: source.uuidString, mode: .creationSession, groupId: "group"))
        let studio = CharacterStudioStore(knowledgeDb: db)
        await studio.waitForInitialLoad()
        studio.setPendingCharacterChat(characterId: "unrelated")
        let pending = studio.pendingNewSessionBinding
        let drafts = DraftStore()
        let file = FileAttachment(name: "unrelated.pdf", size: 4, isImage: false)
        let before = DraftEntry(text: "keep this", attachments: [DraftAttachment(id: file.id, file: file, status: .done)])
        drafts.drafts["new"] = before
        let reading = drafts.beginFileRead(for: nil)
        let target = try await ChatStore.stageHandoff(text: "handoff", source: source, drafts: drafts, studio: studio) { true }
        let id = try XCTUnwrap(target?.id)
        XCTAssertNotEqual(id, source)
        XCTAssertEqual(drafts.draft(for: id), DraftEntry(text: "handoff"))
        XCTAssertTrue(drafts.canSend(for: id, isBusy: false))
        XCTAssertEqual(drafts.draft(for: nil), before)
        XCTAssertTrue(drafts.isReading(reading))
        XCTAssertEqual(studio.pendingNewSessionBinding, pending)
        XCTAssertEqual(try db.loadAllSessionBindings()[id.uuidString]?.groupId, "group")
        drafts.finishFileRead(reading)
        try sql("CREATE TRIGGER fail_handoff BEFORE INSERT ON session_creation_bindings BEGIN SELECT RAISE(ABORT, 'test'); END;", at: url)
        do {
            _ = try await ChatStore.stageHandoff(text: "other", source: source, drafts: drafts, studio: studio) { true }
            XCTFail("Binding failure should not publish an unbound handoff")
        } catch is KnowledgeWriteError {}
        XCTAssertEqual(drafts.drafts.count, 2)
        XCTAssertEqual(drafts.draft(for: nil), before)
        XCTAssertEqual(studio.pendingNewSessionBinding, pending)
    }

    /// 验证相册选图在批次未结束或含读取失败照片时锁定该会话发送按钮（不影响其他草稿），移除失败项后恢复可发，且草稿被清空后迟到的照片回调被彻底丢弃。
    @MainActor
    func testPhotoSelectionLocksTheWholeBatchAndMissingPhotosBlockQuickSend() async throws {
        let drafts = DraftStore()
        let sid = UUID()
        drafts.setText("question", for: sid)
        drafts.setText("another", for: nil)
        var copies = 0
        var notices: [String] = []
        let batch = drafts.beginPhotoSelection(for: sid, onToast: { notices.append($0) }) { _, _, _ in
            copies += 1
            return Task { true }
        }
        XCTAssertFalse(drafts.canSend(for: sid, isBusy: false))
        XCTAssertTrue(drafts.canSend(for: nil, isBusy: false))
        await batch.receive(Data([1]), "one.jpg", nil)
        XCTAssertFalse(drafts.canSend(for: sid, isBusy: false))
        batch.failed("missing.jpg")
        batch.finish()
        XCTAssertFalse(drafts.hasPendingFiles(for: sid))
        XCTAssertFalse(drafts.canSend(for: sid, isBusy: false))
        XCTAssertTrue(notices.first?.contains("missing.jpg") == true)
        let missing = try XCTUnwrap(drafts.draft(for: sid).attachments.first)
        drafts.removeAttachment(fileId: missing.id, for: sid)
        XCTAssertTrue(drafts.canSend(for: sid, isBusy: false))
        let cancelled = drafts.beginPhotoSelection(for: sid, onToast: { notices.append($0) }) { _, _, _ in
            copies += 1
            return Task { true }
        }
        drafts.removeDraft(for: sid)
        await cancelled.receive(Data([2]), "late.jpg", nil)
        cancelled.failed("removed.jpg")
        cancelled.finish()
        XCTAssertEqual(copies, 1)
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(drafts.draft(for: sid), DraftEntry())
    }

    /// 验证 Gemini 准备发送缺失本地原件的草稿时抛错并保留原草稿，且发送失败后的 `restoreIfUnchanged` 不会在有新文件读取在途或用户已改写新草稿时覆盖用户状态。
    @MainActor
    func testMissingGeminiFileLeavesTextAndAttachmentsAndNeverOverwritesANewerDraft() async throws {
        let session = UUID()
        let file = FileAttachment(name: "missing.pdf", size: 13, isImage: false, mimeType: "application/pdf")
        let original = DraftEntry(text: "question", attachments: [DraftAttachment(id: file.id, file: file, status: .done)])
        let drafts = DraftStore()
        drafts.drafts[session.uuidString] = original
        XCTAssertTrue(drafts.canSend(for: session, isBusy: false))
        let nonce = UUID().uuidString
        let context = AttachmentRequestContext(apiProtocol: .gemini, useAccount: false, baseURL: "https://gemini.test.invalid",
                                               secret: nonce, model: "fixture")
        do {
            _ = try await AIClient.prepareDraft(drafts.draft(for: session), context: context, secret: nonce)
            XCTFail("A missing current attachment must not be silently dropped")
        } catch let error as AttachmentDeliveryError {
            XCTAssertEqual(error.fileName, file.name)
        }
        XCTAssertEqual(drafts.draft(for: session), original)
        _ = drafts.consumeDraft(for: session)
        let pending = drafts.beginFileRead(for: session)
        drafts.restoreIfUnchanged(original, for: session)
        XCTAssertEqual(drafts.draft(for: session), DraftEntry())
        drafts.finishFileRead(pending)
        drafts.restoreIfUnchanged(original, for: session)
        XCTAssertEqual(drafts.draft(for: session), original)
        drafts.setText("newer draft", for: session)
        drafts.restoreIfUnchanged(original, for: session)
        XCTAssertEqual(drafts.draft(for: session).text, "newer draft")
    }

    /// 验证草稿快速发送必须等待该会话名下全部并发文件读取票据完结后才解锁（不阻塞其他会话），并支持按会话显式作废在途读取。
    @MainActor
    func testQuickSendWaitsForAllProviderReadsOnOnlyTheSelectedDraft() async {
        let drafts = DraftStore()
        let target = UUID()
        drafts.setText("ready", for: target)
        drafts.setText("another chat", for: nil)
        let selection = drafts.beginFileRead(for: target)
        let localCopy = drafts.beginFileRead(for: target)
        XCTAssertFalse(drafts.canSend(for: target, isBusy: false))
        XCTAssertTrue(drafts.canSend(for: nil, isBusy: false))
        drafts.finishFileRead(selection)
        XCTAssertFalse(drafts.canSend(for: target, isBusy: false))
        drafts.finishFileRead(localCopy)
        XCTAssertTrue(drafts.canSend(for: target, isBusy: false))
        let stale = drafts.beginFileRead(for: target)
        drafts.invalidateFileReads(for: [target], clearAll: false)
        XCTAssertFalse(drafts.isReading(stale))
    }

    /// 验证写入小写 UUID 的会话绑定与子角色调用均规范化为大写主键，且删除大写 UUID 时按 `COLLATE NOCASE` 彻底清理存量小写行不再重启复活。
    func testLowercaseUUIDSessionBindingsAndCharacterCallsCanonicalizeAndDeleteCleanly() throws {
        let url = try temporaryDatabase()
        let db = KnowledgeDatabase(url: url)
        let sessionId = UUID()
        let lowerSession = sessionId.uuidString.lowercased()
        let messageId = UUID()
        let lowerMessage = messageId.uuidString.lowercased()

        try db.saveSessionBinding(SessionCreationBinding(sessionId: lowerSession, mode: .creationSession, groupId: "group-1"))
        try db.upsertCharacterCall(CharacterInvocationRecord(
            sessionId: lowerSession,
            assistantMessageId: lowerMessage,
            characterId: "char-1",
            characterName: "Role A",
            injectedKnowledge: "lore",
            promptToCharacter: "prompt",
            characterReply: "reply"
        ))

        let savedBindings = try db.loadAllSessionBindings()
        XCTAssertNotNil(savedBindings[sessionId.uuidString])
        XCTAssertNil(savedBindings[lowerSession])
        let savedCalls = try db.loadCharacterCalls(sessionId: sessionId.uuidString)
        let canonicalCall = try XCTUnwrap(savedCalls[messageId.uuidString]?.first)
        XCTAssertEqual(canonicalCall.sessionId, sessionId.uuidString)
        XCTAssertEqual(canonicalCall.assistantMessageId, messageId.uuidString)

        // 模拟历史存量库里直接存在小写 UUID 行
        let legacyId = UUID()
        let legacyLower = legacyId.uuidString.lowercased()
        let legacyMsgLower = UUID().uuidString.lowercased()
        try sql("""
            INSERT INTO session_creation_bindings (session_id, mode, group_id, character_id, created_at)
            VALUES ('\(legacyLower)', 'creation_session', 'group-legacy', NULL, 100);
            INSERT INTO message_character_calls
            (id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri,
             injected_knowledge, prompt_to_character, character_reply, recalled_memories_used,
             triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at)
            VALUES ('legacy-call', '\(legacyLower)', '\(legacyMsgLower)', 'char-1', 'Role A', 'ink', NULL,
                    '', 'prompt', 'reply', 0, '[]', 'done', 10, 0, 100);
            """, at: url)

        let beforeDelete = KnowledgeDatabase(url: url)
        XCTAssertNotNil(try beforeDelete.loadAllSessionBindings()[legacyLower])
        XCTAssertFalse(try beforeDelete.loadCharacterCalls(sessionId: legacyId.uuidString).isEmpty)

        try beforeDelete.deleteSessionBindings([legacyId.uuidString])
        let reopened = KnowledgeDatabase(url: url)
        XCTAssertNil(try reopened.loadAllSessionBindings()[legacyLower])
        XCTAssertNil(try reopened.loadAllSessionBindings()[legacyId.uuidString])
        XCTAssertTrue(try reopened.loadCharacterCalls(sessionId: legacyId.uuidString).isEmpty)
    }
}
