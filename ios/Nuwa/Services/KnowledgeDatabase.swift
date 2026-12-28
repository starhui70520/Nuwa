import Foundation
import SQLite3

/// 模块职责：iOS 端角色工坊（Character Studio）与创作项目的本地轻量级 SQLite3 + FTS4 + IDF 混合知识库引擎。
/// 调用链与依赖：上游由 `CharacterStudioStore`、`CharacterCreationService` 及聊天上下文组装流程调用；下游依赖系统 `SQLite3`、`KnowledgeWriteTransaction`、`StudioImportPlan`、`AvatarFiles`、`SearchTokenizer` 与 `ContextCompaction`。
/// 核心约束：
/// 1. 线程安全：内部通过 `NSLock` + `SQLITE_OPEN_FULLMUTEX` 互斥保护连接生命周期与所有事务（`@unchecked Sendable`）。
/// 2. 事务一致性：所有写操作必须经由 `KnowledgeWriteTransaction`（`BEGIN IMMEDIATE`）保证主表与 `knowledge_fts_docs` / `knowledge_fts` 原子提交或回滚。
/// 3. 检索延迟与信息迷雾：三层检索（常驻核心 + 关键词与一跳联想触发 + FTS4/IDF 混合召回）受 `maxTokenBudget` 硬预算约束，并严格按角色可见性过滤机密设定（记录 `blockedSecretTitles`）。
final class KnowledgeDatabase: @unchecked Sendable {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let kindLore = "lore"
    private static let kindMemory = "memory"
    /// 失效 FTS 映射累计到该阈值后重建倒排表，确保 contentless FTS4 中的死词元不会无限增长。
    private static let ftsTombstoneCompactThreshold = 64

    private let dbURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?

    /// 默认知识库 SQLite 文件路径（`Application Support/Nuwa/nuwa_knowledge.sqlite3`，压测编译宏下指向 `StudioScaleFixture`）。
    static var defaultDatabaseURL: URL {
#if NUWA_STUDIO_LAB
        return StudioScaleFixture.knowledgeURL
#else
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Nuwa", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("nuwa_knowledge.sqlite3")
#endif
    }

    /// 初始化知识库实例并在锁保护下尝试建库与迁移 Schema（若首次打开失败则延迟至后续读写重试）。
    init(url: URL = KnowledgeDatabase.defaultDatabaseURL) {
        self.dbURL = url
        lock.lock()
        defer { lock.unlock() }
        try? openLocked()
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
        lock.unlock()
    }

    /// 在已持锁状态下打开 SQLite 连接，启用 WAL 模式、5000ms busy_timeout 并初始化全部表与索引。
    private func openLocked() throws {
        if db != nil { return }
        let dir = dbURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let code = sqlite3_open_v2(dbURL.path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw KnowledgeWriteError(code: code)
        }
        do {
            let tx = KnowledgeWriteTransaction(db: handle)
            try tx.execute("PRAGMA busy_timeout = 5000")
            try tx.execute("PRAGMA journal_mode = WAL")
            try tx.execute("PRAGMA synchronous = NORMAL")
            try tx.commit { try createSchemaLocked($0) }
            db = handle
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
    }

    /// 显式校验数据库可用性；若尚未打开则尝试打开并抛出一手 `KnowledgeWriteError`。
    func requireAvailable() throws {
        lock.lock()
        defer { lock.unlock() }
        try openLocked()
    }

    /// 在互斥锁与 `BEGIN IMMEDIATE` 写事务内执行闭包，异常时自动回滚。
    private func transaction(_ body: (KnowledgeWriteTransaction) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try openLocked()
        guard let db else { throw KnowledgeWriteError(code: SQLITE_CANTOPEN) }
        try KnowledgeWriteTransaction(db: db).commit(body)
    }

    /// 创建角色卡、双轨角色记忆、创作项目组、世界书、会话绑定、角色调用追踪及 FTS4 倒排索引表结构。
    private func createSchemaLocked(_ tx: KnowledgeWriteTransaction) throws {
        let tables: [String] = [
            """
            CREATE TABLE IF NOT EXISTS characters (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                aliases_json TEXT NOT NULL DEFAULT '[]',
                avatar_preset TEXT NOT NULL DEFAULT 'ink_sword',
                avatar_uri TEXT,
                personality TEXT NOT NULL DEFAULT '',
                persona TEXT NOT NULL DEFAULT '',
                opening_greeting TEXT NOT NULL DEFAULT '',
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS character_memories (
                id TEXT PRIMARY KEY,
                character_id TEXT NOT NULL,
                content TEXT NOT NULL,
                keywords_json TEXT NOT NULL DEFAULT '[]',
                category TEXT NOT NULL DEFAULT '事件',
                slot_key TEXT NOT NULL DEFAULT '',
                is_pinned INTEGER NOT NULL DEFAULT 0,
                source_session_id TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS creation_groups (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                character_ids_json TEXT NOT NULL DEFAULT '[]',
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS worldbook_entries (
                id TEXT PRIMARY KEY,
                group_id TEXT NOT NULL,
                title TEXT NOT NULL,
                category TEXT NOT NULL DEFAULT '设定',
                content TEXT NOT NULL,
                keywords_json TEXT NOT NULL DEFAULT '[]',
                activation_mode TEXT NOT NULL DEFAULT 'keyword',
                visibility_scope TEXT NOT NULL DEFAULT 'all',
                allowed_character_ids_json TEXT NOT NULL DEFAULT '[]',
                priority INTEGER NOT NULL DEFAULT 50,
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS session_creation_bindings (
                session_id TEXT PRIMARY KEY,
                mode TEXT NOT NULL,
                group_id TEXT,
                character_id TEXT,
                created_at INTEGER NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS message_character_calls (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                assistant_message_id TEXT NOT NULL,
                character_id TEXT NOT NULL,
                character_name TEXT NOT NULL,
                avatar_preset TEXT NOT NULL,
                avatar_uri TEXT,
                injected_knowledge TEXT NOT NULL DEFAULT '',
                prompt_to_character TEXT NOT NULL DEFAULT '',
                character_reply TEXT NOT NULL DEFAULT '',
                recalled_memories_used INTEGER NOT NULL DEFAULT 0,
                triggered_lore_titles_json TEXT NOT NULL DEFAULT '[]',
                status TEXT NOT NULL DEFAULT 'done',
                elapsed_ms INTEGER,
                seq_order INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS knowledge_fts_docs (
                doc_id INTEGER PRIMARY KEY AUTOINCREMENT,
                doc_kind TEXT NOT NULL,
                entity_id TEXT NOT NULL,
                owner_id TEXT NOT NULL,
                active INTEGER NOT NULL DEFAULT 1
            )
            """,
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS knowledge_fts USING fts4(
                tokens,
                content="",
                tokenize=simple,
                order=desc
            )
            """,
        ]
        for sql in tables { try tx.execute(sql) }

        let indexes: [String] = [
            "CREATE INDEX IF NOT EXISTS idx_char_mem_cid ON character_memories(character_id, updated_at DESC)",
            "CREATE INDEX IF NOT EXISTS idx_char_mem_slot ON character_memories(character_id, slot_key)",
            "CREATE INDEX IF NOT EXISTS idx_worldbook_gid ON worldbook_entries(group_id, priority DESC)",
            "CREATE INDEX IF NOT EXISTS idx_char_calls_session ON message_character_calls(session_id, seq_order ASC)",
            "CREATE INDEX IF NOT EXISTS idx_kfts_entity ON knowledge_fts_docs(doc_kind, entity_id) WHERE active = 1",
        ]
        for sql in indexes { try tx.execute(sql) }
    }

    /// 扫描 `characters` 与 `message_character_calls` 中仍在引用的头像路径，回收孤立本地头像文件。
    /// 若数据库不可用或查询失败，则保持磁盘文件不动以防误删。
    func reclaimAvatars(releasing pending: [String?] = []) {
        let files = AvatarFiles(directory: dbURL.deletingLastPathComponent()
            .appendingPathComponent("character_avatars", isDirectory: true))
        files.relinquish(pending)
        try? transaction { tx in
            var references = Set<String>()
            try tx.rows("""
                SELECT avatar_uri FROM characters WHERE avatar_uri IS NOT NULL
                UNION SELECT avatar_uri FROM message_character_calls WHERE avatar_uri IS NOT NULL
                """, []) { references.insert(colText($0, 0)) }
            try files.reclaim(references: references)
        }
    }

    /// 执行被动 WAL 检查点（`SQLITE_CHECKPOINT_PASSIVE`），不阻塞并发读写地回收 WAL 日志页。
    func checkpointWalPassive() {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
    }

    // MARK: - Characters & Dual-Track Memories

    /// 将 `character_memories` 查询结果行反序列化为 `CharacterMemoryEntry`。
    private func memoryRow(_ stmt: OpaquePointer) -> CharacterMemoryEntry {
        CharacterMemoryEntry(
            id: colText(stmt, 0),
            characterId: colText(stmt, 1),
            content: colText(stmt, 2),
            keywords: Self.decodeStringList(colText(stmt, 3)),
            category: colText(stmt, 4).nonEmptyFallback(CharacterMemoryEntry.defaultCategory),
            slotKey: colText(stmt, 5),
            isPinned: sqlite3_column_int(stmt, 6) != 0,
            sourceSessionId: colOptText(stmt, 7),
            createdAt: sqlite3_column_int64(stmt, 8),
            updatedAt: sqlite3_column_int64(stmt, 9)
        )
    }

    /// 加载全部角色卡及其关联的双轨记忆列表（按置顶与更新时间降序排列）。
    func loadAllCharacters() -> [CharacterCard] {
        lock.lock()
        defer { lock.unlock() }
        do {
            try openLocked()
            guard let db else { return [] }
            return try loadAllCharactersLocked(KnowledgeWriteTransaction(db: db))
        } catch { return [] }
    }

    private func loadAllCharactersLocked(_ tx: KnowledgeWriteTransaction) throws -> [CharacterCard] {

        var memoriesByChar: [String: [CharacterMemoryEntry]] = [:]
        let mSql = """
            SELECT id, character_id, content, keywords_json, category, slot_key, is_pinned, source_session_id, created_at, updated_at
            FROM character_memories
            ORDER BY is_pinned DESC, updated_at DESC
            """
        try tx.rows(mSql, []) { mStmt in
            let entry = memoryRow(mStmt)
            memoriesByChar[entry.characterId, default: []].append(entry)
        }

        var result: [CharacterCard] = []
        let cSql = """
            SELECT id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, opening_greeting, created_at, updated_at
            FROM characters
            ORDER BY updated_at DESC, created_at DESC
            """
        try tx.rows(cSql, []) { cStmt in
            let cid = colText(cStmt, 0)
            result.append(
                CharacterCard(
                    id: cid,
                    name: colText(cStmt, 1),
                    aliases: Self.decodeStringList(colText(cStmt, 2)),
                    avatarPreset: CharacterAvatarPreset.fromKey(colText(cStmt, 3)),
                    avatarUri: colOptText(cStmt, 4),
                    personality: colText(cStmt, 5),
                    persona: colText(cStmt, 6),
                    openingGreeting: colText(cStmt, 7),
                    memories: memoriesByChar[cid] ?? [],
                    createdAt: sqlite3_column_int64(cStmt, 8),
                    updatedAt: sqlite3_column_int64(cStmt, 9)
                )
            )
        }
        return result
    }

    /// 新增或更新角色卡；当 `syncMemories` 为 `true` 时在同一事务内同步写入随附的角色记忆，并在提交后清理孤立头像。
    func upsertCharacter(_ card: CharacterCard, syncMemories: Bool = false) throws {
        try transaction { try upsertCharacterLocked(card, syncMemories: syncMemories, tx: $0) }
        reclaimAvatars()
    }

    private func upsertCharacterLocked(_ card: CharacterCard, syncMemories: Bool, tx: KnowledgeWriteTransaction) throws {
        try tx.run("""
            INSERT OR REPLACE INTO characters
            (id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, opening_greeting, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .text(card.id), .text(card.name.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(Self.encodeStringList(card.aliases)), .text(card.avatarPreset.rawValue), .text(card.avatarUri),
                .text(card.personality.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(card.persona.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(card.openingGreeting.trimmingCharacters(in: .whitespacesAndNewlines)),
                .integer(card.createdAt), .integer(card.updatedAt)
            ], requireChange: true)
        if syncMemories {
            for var memory in card.memories {
                memory.characterId = card.id
                try upsertMemoryLocked(memory, tx: tx)
            }
        }
    }

    /// 删除指定角色及其记忆、会话绑定、FTS 活跃标记，并从创作项目成员与世界书允许角色列表中移除该角色 ID。世界书词条本身保留。
    func deleteCharacter(characterId: String) throws {
        try transaction { tx in
            try tx.run("DELETE FROM characters WHERE id = ?", [.text(characterId)])
            try tx.run("DELETE FROM character_memories WHERE character_id = ?", [.text(characterId)])
            try tx.run("UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = 'memory' AND owner_id = ?", [.text(characterId)])
            try tx.run("DELETE FROM session_creation_bindings WHERE character_id = ?", [.text(characterId)])
            var groupsToUpdate: [(String, [String])] = []
            try tx.rows("SELECT id, character_ids_json FROM creation_groups", []) { stmt in
                let ids = Self.decodeStringList(colText(stmt, 1))
                if ids.contains(characterId) {
                    groupsToUpdate.append((colText(stmt, 0), ids.filter { $0 != characterId }))
                }
            }
            for (gid, newIds) in groupsToUpdate {
                try tx.run("UPDATE creation_groups SET character_ids_json = ? WHERE id = ?",
                           [.text(Self.encodeStringList(newIds)), .text(gid)], requireChange: true)
            }
            var loreUpdates: [(String, String)] = []
            try tx.rows("SELECT id, allowed_character_ids_json FROM worldbook_entries", []) { stmt in
                let ids = Self.decodeStringList(colText(stmt, 1))
                if ids.contains(characterId) {
                    loreUpdates.append((colText(stmt, 0), Self.encodeStringList(ids.filter { $0 != characterId })))
                }
            }
            for (entryId, json) in loreUpdates {
                try tx.run("UPDATE worldbook_entries SET allowed_character_ids_json = ? WHERE id = ?",
                           [.text(json), .text(entryId)], requireChange: true)
            }
            try compactFtsTombstonesIfNeededLocked(tx: tx)
        }
        reclaimAvatars()
    }

    /// 写入单条角色记忆并更新 FTS4 倒排索引。
    func upsertCharacterMemory(_ entry: CharacterMemoryEntry) throws {
        try upsertCharacterMemories([entry])
    }

    /// 自动记忆提炼任务的乐观并发校验快照（记录提炼发起时的角色卡与会话绑定状态）。
    struct ExtractionSource: Sendable {
        let card: CharacterCard
        let binding: SessionCreationBinding?
    }

    /// 当后台记忆提炼落库前发现角色卡、已有记忆集合或会话绑定已被用户并发修改时抛出的冲突错误。
    struct ExtractionSourceChanged: LocalizedError {
        var errorDescription: String? { "角色、记忆或所属会话已变更，这次提炼结果未写入" }
    }

    /// 批量写入角色记忆；若传入 `source` 快照则在 `BEGIN IMMEDIATE` 事务内执行乐观并发重校验，防止覆盖用户并发编辑。
    func upsertCharacterMemories(_ entries: [CharacterMemoryEntry], source: ExtractionSource? = nil) throws {
        try transaction { tx in
            // Recheck inside the write transaction. A user's pending delete/edit can
            // already be ahead of extraction on the I/O queue but not yet visible in the UI.
            if let source {
                let card = source.card
                var matches = false
                try tx.rows("SELECT 1 FROM characters WHERE id = ? AND updated_at = ?",
                            [.text(card.id), .integer(card.updatedAt)]) { _ in matches = true }
                guard matches, entries.allSatisfy({ $0.characterId == card.id }) else { throw ExtractionSourceChanged() }
                if let binding = source.binding {
                    matches = false
                    let canonicalSessionId = CharacterStudioStore.canonicalUUIDKey(binding.sessionId)
                    try tx.rows("""
                        SELECT 1 FROM session_creation_bindings WHERE session_id = ? COLLATE NOCASE AND mode = ?
                            AND group_id IS ? AND character_id IS ? AND created_at = ?
                        """, [.text(canonicalSessionId), .text(binding.mode.rawValue), .text(binding.groupId),
                              .text(binding.characterId), .integer(binding.createdAt)]) { _ in matches = true }
                    guard matches else { throw ExtractionSourceChanged() }
                }
                var stored: [CharacterMemoryEntry] = []
                try tx.rows("""
                    SELECT id, character_id, content, keywords_json, category, slot_key, is_pinned, source_session_id, created_at, updated_at
                    FROM character_memories WHERE character_id = ? ORDER BY id
                    """, [.text(card.id)]) { stored.append(memoryRow($0)) }
                guard stored == card.memories.sorted(by: { $0.id < $1.id }) else { throw ExtractionSourceChanged() }
            }
            for entry in entries { try upsertMemoryLocked(entry, tx: tx) }
        }
    }

    /// 在持锁事务内写入单条角色记忆：对非空 `slotKey` 进行同槽位去重合并（状态槽位强制取消 `isPinned`），并重建 FTS 索引。
    private func upsertMemoryLocked(_ rawEntry: CharacterMemoryEntry, tx: KnowledgeWriteTransaction) throws {
        try tx.requireOwner(.memory, entryID: rawEntry.id, ownerID: rawEntry.characterId)
        var entry = rawEntry
        let normalizedSlot = CharacterCreationService.normalizeSlotKey(entry.slotKey)
        entry.slotKey = normalizedSlot
        if !normalizedSlot.isEmpty {
            var existingId: String?
            try tx.rows("SELECT id, slot_key FROM character_memories WHERE character_id = ? AND slot_key != ''",
                        [.text(entry.characterId)]) { stmt in
                if existingId == nil, CharacterCreationService.slotsMatch(colText(stmt, 1), normalizedSlot) {
                    existingId = colText(stmt, 0)
                }
            }
            if let existingId { entry.id = existingId }
            entry.isPinned = false
        }
        try tx.run("""
            INSERT OR REPLACE INTO character_memories
            (id, character_id, content, keywords_json, category, slot_key, is_pinned, source_session_id, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .text(entry.id), .text(entry.characterId), .text(entry.content.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(Self.encodeStringList(entry.keywords)), .text(entry.category.nonEmptyFallback(CharacterMemoryEntry.defaultCategory)),
                .text(entry.slotKey), .integer(entry.isPinned ? 1 : 0), .text(entry.sourceSessionId),
                .integer(entry.createdAt), .integer(entry.updatedAt)
            ], requireChange: true)
        try indexFtsDocLocked(
            kind: Self.kindMemory, entityId: entry.id, ownerId: entry.characterId,
            rawText: "\(entry.category) \(entry.slotKey) \(entry.keywords.joined(separator: " "))\n\(entry.content)", tx: tx
        )
    }

    /// 校验归属权后删除单条角色记忆，并将对应 FTS 文档置为非活跃。
    func deleteCharacterMemory(characterId: String, memoryId: String) throws {
        try transaction { tx in
            try tx.requireOwner(.memory, entryID: memoryId, ownerID: characterId)
            try tx.run("DELETE FROM character_memories WHERE id = ? AND character_id = ?",
                       [.text(memoryId), .text(characterId)], requireChange: true)
            try deactivateFtsDocLocked(kind: Self.kindMemory, entityId: memoryId, tx: tx)
            try compactFtsTombstonesIfNeededLocked(tx: tx)
        }
    }

    // MARK: - Creation Groups & Worldbook

    /// 加载全部创作项目组（按更新时间降序）。
    func loadAllCreationGroups() -> [CreationGroup] {
        lock.lock()
        defer { lock.unlock() }
        do {
            try openLocked()
            guard let db else { return [] }
            return try loadAllCreationGroupsLocked(KnowledgeWriteTransaction(db: db))
        } catch { return [] }
    }

    private func loadAllCreationGroupsLocked(_ tx: KnowledgeWriteTransaction) throws -> [CreationGroup] {
        var out: [CreationGroup] = []
        let sql = "SELECT id, name, description, character_ids_json, created_at, updated_at FROM creation_groups ORDER BY updated_at DESC, created_at DESC"
        try tx.rows(sql, []) { stmt in
            out.append(
                CreationGroup(
                    id: colText(stmt, 0),
                    name: colText(stmt, 1),
                    description: colText(stmt, 2),
                    characterIds: Self.decodeStringList(colText(stmt, 3)),
                    createdAt: sqlite3_column_int64(stmt, 4),
                    updatedAt: sqlite3_column_int64(stmt, 5)
                )
            )
        }
        return out
    }

    /// 新增或更新单个创作项目组。
    func upsertCreationGroup(_ group: CreationGroup) throws {
        try transaction { try upsertGroupLocked(group, tx: $0) }
    }

    private func upsertGroupLocked(_ group: CreationGroup, tx: KnowledgeWriteTransaction) throws {
        try tx.run("""
            INSERT OR REPLACE INTO creation_groups
            (id, name, description, character_ids_json, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """, [
                .text(group.id), .text(group.name.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(group.description.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(Self.encodeStringList(group.characterIds)), .integer(group.createdAt), .integer(group.updatedAt)
            ], requireChange: true)
    }

    /// 删除指定创作项目组，同时级联删除其世界书条目、会话绑定并将所属世界书 FTS 文档置为非活跃。
    func deleteCreationGroup(groupId: String) throws {
        try transaction { tx in
            try tx.run("DELETE FROM creation_groups WHERE id = ?", [.text(groupId)])
            try tx.run("DELETE FROM worldbook_entries WHERE group_id = ?", [.text(groupId)])
            try tx.run("UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = 'lore' AND owner_id = ?", [.text(groupId)])
            try tx.run("DELETE FROM session_creation_bindings WHERE group_id = ?", [.text(groupId)])
            try compactFtsTombstonesIfNeededLocked(tx: tx)
        }
    }

    /// 按项目组 ID 分组加载全部世界书条目（组内按优先级与更新时间降序）。
    func loadAllWorldbookEntriesByGroup() -> [String: [WorldbookEntry]] {
        lock.lock()
        defer { lock.unlock() }
        do {
            try openLocked()
            guard let db else { return [:] }
            return try loadAllWorldbookEntriesByGroupLocked(KnowledgeWriteTransaction(db: db))
        } catch { return [:] }
    }

    private func loadAllWorldbookEntriesByGroupLocked(_ tx: KnowledgeWriteTransaction) throws -> [String: [WorldbookEntry]] {
        var map: [String: [WorldbookEntry]] = [:]
        let sql = """
            SELECT id, group_id, title, category, content, keywords_json, activation_mode, visibility_scope,
                   allowed_character_ids_json, priority, enabled, created_at, updated_at
            FROM worldbook_entries
            ORDER BY priority DESC, updated_at DESC
            """
        try tx.rows(sql, []) { stmt in
            let gid = colText(stmt, 1)
            let entry = WorldbookEntry(
                id: colText(stmt, 0),
                groupId: gid,
                title: colText(stmt, 2),
                category: colText(stmt, 3).nonEmptyFallback("设定"),
                content: colText(stmt, 4),
                keywords: Self.decodeStringList(colText(stmt, 5)),
                activationMode: LoreActivationMode.fromKey(colText(stmt, 6)),
                visibilityScope: LoreVisibilityScope.fromKey(colText(stmt, 7)),
                allowedCharacterIds: Self.decodeStringList(colText(stmt, 8)),
                priority: Int(sqlite3_column_int(stmt, 9)),
                enabled: sqlite3_column_int(stmt, 10) != 0,
                createdAt: sqlite3_column_int64(stmt, 11),
                updatedAt: sqlite3_column_int64(stmt, 12)
            )
            map[gid, default: []].append(entry)
        }
        return map
    }

    /// 写入单条世界书设定条目并同步 FTS4 索引。
    func upsertWorldbookEntry(_ entry: WorldbookEntry) throws {
        try upsertWorldbookEntries([entry])
    }

    /// 在同一事务内批量写入世界书设定条目并同步 FTS4 索引。
    func upsertWorldbookEntries(_ entries: [WorldbookEntry]) throws {
        guard !entries.isEmpty else { return }
        try transaction { tx in
            for entry in entries { try upsertWorldbookLocked(entry, tx: tx) }
        }
    }

    private func upsertWorldbookLocked(_ entry: WorldbookEntry, tx: KnowledgeWriteTransaction) throws {
        try tx.requireOwner(.lore, entryID: entry.id, ownerID: entry.groupId)
        try tx.run("""
            INSERT OR REPLACE INTO worldbook_entries
            (id, group_id, title, category, content, keywords_json, activation_mode, visibility_scope,
             allowed_character_ids_json, priority, enabled, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .text(entry.id), .text(entry.groupId), .text(entry.title.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(entry.category.nonEmptyFallback("设定")), .text(entry.content.trimmingCharacters(in: .whitespacesAndNewlines)),
                .text(Self.encodeStringList(entry.keywords)), .text(entry.activationMode.rawValue), .text(entry.visibilityScope.rawValue),
                .text(Self.encodeStringList(entry.allowedCharacterIds)), .integer(Int64(entry.priority)), .integer(entry.enabled ? 1 : 0),
                .integer(entry.createdAt), .integer(entry.updatedAt)
            ], requireChange: true)
        try indexFtsDocLocked(
            kind: Self.kindLore, entityId: entry.id, ownerId: entry.groupId,
            rawText: "\(entry.title) \(entry.category) \(entry.keywords.joined(separator: " "))\n\(entry.content)", tx: tx
        )
    }

    /// 校验项目归属权后删除单条世界书设定，并停用其 FTS 索引记录。
    func deleteWorldbookEntry(groupId: String, entryId: String) throws {
        try transaction { tx in
            try tx.requireOwner(.lore, entryID: entryId, ownerID: groupId)
            try tx.run("DELETE FROM worldbook_entries WHERE id = ? AND group_id = ?",
                       [.text(entryId), .text(groupId)], requireChange: true)
            try deactivateFtsDocLocked(kind: Self.kindLore, entityId: entryId, tx: tx)
            try compactFtsTombstonesIfNeededLocked(tx: tx)
        }
    }

    // MARK: - Session Bindings & Character Invocation Records

#if NUWA_STUDIO_LAB
    /// Seed one isolated transaction before using the normal binding reader.
    /// Cold reopen must observe the very same file without repairing or reseeding it.
    func prepareStudioScaleIfNeeded() throws {
        guard dbURL == StudioScaleFixture.knowledgeURL else { throw CocoaError(.fileWriteNoPermission) }
        guard !ProcessInfo.processInfo.arguments.contains("-NUWA_SCALE_REOPEN") else { return }
        try transaction { tx in
            let role = StudioScaleFixture.characterID
            try upsertCharacterLocked(CharacterCard(id: role, name: "Orbit", persona: "Lab"),
                                      syncMemories: false, tx: tx)
            for group in 0..<32 {
                let item = CreationGroup(id: StudioScaleFixture.projectID(group), name: "Shelf \(group)",
                                         characterIds: [role], updatedAt: 1_730_000_000_000 - Int64(group))
                try upsertGroupLocked(item, tx: tx)
            }
            try tx.run("""
                WITH RECURSIVE seq(i) AS (VALUES(0) UNION ALL SELECT i + 1 FROM seq WHERE i < 299999)
                INSERT INTO session_creation_bindings(session_id, mode, group_id, character_id, created_at)
                SELECT printf('00000000-0000-4000-8000-%012X', i),
                       CASE WHEN i % 10 IN (0,8) THEN 'character_chat' ELSE 'creation_session' END,
                       CASE WHEN i % 10 < 8 THEN printf('00000000-0000-4000-A000-%012X', (i / 10) % 32) END,
                       CASE WHEN i % 10 IN (0,8) THEN ? END, 1730000000000 - i * 1000
                FROM seq WHERE i % 10 <> 9
                """, [.text(role)], requireChange: false)
            guard sqlite3_changes(tx.db) == 270_000 else { throw CocoaError(.fileWriteUnknown) }
        }
    }
#endif

    /// 加载全部会话与创作项目/角色的绑定字典，使用容量上限 4096 的 UTF-8 精确字节驻留池去重共享 ID 以降低大规模历史下的内存占用。
    func loadAllSessionBindings() throws -> [String: SessionCreationBinding] {
        lock.lock()
        defer { lock.unlock() }
        try openLocked()
        guard let db else { throw KnowledgeWriteError(code: SQLITE_CANTOPEN) }
        var map: [String: SessionCreationBinding] = [:]
        let tx = KnowledgeWriteTransaction(db: db)
        // Projects and characters share long identifiers across many bindings.
        // Bound the cache for imports with mostly distinct IDs. Preserve exact
        // bytes even if Swift considers two Unicode spellings equivalent.
        var sharedIDs = Set<String>()
        func sharedID(_ value: String?) -> String? {
            guard let value else { return nil }
            if let index = sharedIDs.firstIndex(of: value) {
                let prior = sharedIDs[index]
                return prior.utf8.elementsEqual(value.utf8) ? prior : value
            }
            if sharedIDs.count < 4096 { sharedIDs.insert(value) }
            return value
        }
        let sql = "SELECT session_id, mode, group_id, character_id, created_at FROM session_creation_bindings"
        try tx.rows(sql, []) { stmt in
            let sid = colText(stmt, 0)
            let mode = colText(stmt, 1)
            map[sid] = SessionCreationBinding(
                sessionId: sid,
                mode: SessionRoleMode(rawValue: mode) ?? SessionRoleMode.fromKey(mode),
                groupId: sharedID(colOptText(stmt, 2)),
                characterId: sharedID(colOptText(stmt, 3)),
                createdAt: sqlite3_column_int64(stmt, 4)
            )
        }
        return map
    }

    /// 保存或覆盖单个会话的角色/创作项目绑定关系（统一规范 UUID 键为大写并清理同 ID 异大小写旧行）。
    func saveSessionBinding(_ binding: SessionCreationBinding) throws {
        let canonicalSessionId = CharacterStudioStore.canonicalUUIDKey(binding.sessionId)
        try transaction { tx in
            try tx.run(
                "DELETE FROM session_creation_bindings WHERE session_id = ? COLLATE NOCASE AND session_id != ?",
                [.text(canonicalSessionId), .text(canonicalSessionId)]
            )
            try tx.run("""
                INSERT OR REPLACE INTO session_creation_bindings
                (session_id, mode, group_id, character_id, created_at)
                VALUES (?, ?, ?, ?, ?)
                """, [
                    .text(canonicalSessionId), .text(binding.mode.rawValue), .text(binding.groupId),
                    .text(binding.characterId), .integer(binding.createdAt)
                ], requireChange: true)
        }
    }

    /// 批量删除指定会话（或清空全部会话）的绑定关系与角色子调用日志（按 `COLLATE NOCASE` 兼容历史存量小写 UUID 行），随后触发头像文件回收。
    func deleteSessionBindings(_ sessionIds: Set<String>, clearAll: Bool = false) throws {
        guard clearAll || !sessionIds.isEmpty else { return }
        try transaction { tx in
            if clearAll {
                try tx.execute("DELETE FROM session_creation_bindings")
                try tx.execute("DELETE FROM message_character_calls")
                return
            }
            for id in sessionIds {
                let canonicalId = CharacterStudioStore.canonicalUUIDKey(id)
                try tx.run("DELETE FROM session_creation_bindings WHERE session_id = ? COLLATE NOCASE", [.text(canonicalId)])
                try tx.run("DELETE FROM message_character_calls WHERE session_id = ? COLLATE NOCASE", [.text(canonicalId)])
            }
        }
        reclaimAvatars()
    }

    /// 加载指定会话下按助手消息 ID 分组的全部角色子调用记录（按 `seq_order` 与创建时间升序）；预编译、绑定或单步失败时抛错，绝不把损坏的半截结果伪装为空。
    func loadCharacterCalls(sessionId: String) throws -> [String: [CharacterInvocationRecord]] {
        lock.lock()
        defer { lock.unlock() }
        try openLocked()
        guard let db else { throw KnowledgeWriteError(code: SQLITE_CANTOPEN) }
        var map: [String: [CharacterInvocationRecord]] = [:]
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri,
                   injected_knowledge, prompt_to_character, character_reply, recalled_memories_used,
                   triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at
            FROM message_character_calls
            WHERE session_id = ? COLLATE NOCASE
            ORDER BY seq_order ASC, created_at ASC
            """
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw KnowledgeWriteError(code: prepared == SQLITE_OK ? SQLITE_ERROR : prepared)
        }
        defer { sqlite3_finalize(stmt) }
        let bound = sessionId.withCString { cstr in
            sqlite3_bind_text(stmt, 1, cstr, -1, Self.sqliteTransient)
        }
        guard bound == SQLITE_OK else { throw KnowledgeWriteError(code: bound) }
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw KnowledgeWriteError(code: code) }
            let msgId = colText(stmt, 2)
            let elapsed: Int64? = sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 13)
            let rec = CharacterInvocationRecord(
                id: colText(stmt, 0),
                sessionId: colText(stmt, 1),
                assistantMessageId: msgId,
                characterId: colText(stmt, 3),
                characterName: colText(stmt, 4),
                avatarPreset: CharacterAvatarPreset.fromKey(colText(stmt, 5)),
                avatarUri: colOptText(stmt, 6),
                injectedKnowledge: colText(stmt, 7),
                promptToCharacter: colText(stmt, 8),
                characterReply: colText(stmt, 9),
                recalledMemoriesUsed: Int(sqlite3_column_int(stmt, 10)),
                triggeredLoreTitles: Self.decodeStringList(colText(stmt, 11)),
                status: CharacterCallStatus.fromKey(colText(stmt, 12)),
                elapsedMs: elapsed,
                seqOrder: Int(sqlite3_column_int(stmt, 14)),
                createdAt: sqlite3_column_int64(stmt, 15)
            )
            map[msgId, default: []].append(rec)
            }
        return map
    }

    /// 新增或更新单条角色子调用追踪记录（规范 `session_id` 与 `assistant_message_id` 为大写 UUID 键）。
    func upsertCharacterCall(_ record: CharacterInvocationRecord) throws {
        let canonicalSessionId = CharacterStudioStore.canonicalUUIDKey(record.sessionId)
        let canonicalMessageId = CharacterStudioStore.canonicalUUIDKey(record.assistantMessageId)
        try transaction { tx in
            try tx.run("""
                INSERT OR REPLACE INTO message_character_calls
                (id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri,
                 injected_knowledge, prompt_to_character, character_reply, recalled_memories_used,
                 triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [
                    .text(record.id), .text(canonicalSessionId), .text(canonicalMessageId),
                    .text(record.characterId), .text(record.characterName), .text(record.avatarPreset.rawValue),
                    .text(record.avatarUri), .text(record.injectedKnowledge), .text(record.promptToCharacter),
                    .text(record.characterReply), .integer(Int64(record.recalledMemoriesUsed)),
                    .text(Self.encodeStringList(record.triggeredLoreTitles)), .text(record.status.rawValue),
                    .integer(record.elapsedMs), .integer(Int64(record.seqOrder)), .integer(record.createdAt)
                ], requireChange: true)
        }
    }

    private func studioSnapshotLocked(_ tx: KnowledgeWriteTransaction) throws -> StudioPackagePayload {
        StudioPackagePayload(
            groups: try loadAllCreationGroupsLocked(tx),
            characters: try loadAllCharactersLocked(tx),
            worldbook: try loadAllWorldbookEntriesByGroupLocked(tx).values.flatMap { $0 }
        )
    }

    /// 导入外部工坊资源包（处理 ID 冲突消解与记忆 ID 预留），原子落库并返回最新全量快照。
    @discardableResult
    func importStudioPackage(_ payload: StudioPackagePayload, overrideGroupId: String? = nil) throws -> StudioWriteResult {
        try writeStudioPackage(payload, target: overrideGroupId, editing: false)
    }

    /// 保存本地角色/项目编辑变更，原子落库并在成功后回收已解绑的旧头像文件。
    func saveCharacterEdit(_ payload: StudioPackagePayload, target: String?) throws -> StudioWriteResult {
        try writeStudioPackage(payload, target: target, editing: true)
    }

    /// 统一处理工坊资源包导入或本地编辑事务；若快照回读失败则整体回滚，防止向 UI 发布空库状态。
    private func writeStudioPackage(_ payload: StudioPackagePayload, target: String?, editing: Bool) throws -> StudioWriteResult {
        var result: StudioWriteResult?
        try transaction { tx in
            let local = try studioSnapshotLocked(tx)
            let changes: StudioPackagePayload
            let resolved: StudioPackagePayload
            if editing {
                changes = try StudioImportPlan.localEdit(payload, target: target, local: local)
                resolved = changes
            } else {
                var reserved = Set<String>()
                try tx.rows("SELECT id FROM character_memories", []) { reserved.insert(colText($0, 0)) }
                let plan = try StudioImportPlan(payload, target: target, local: local, reservedMemoryIDs: reserved)
                changes = plan.changes
                resolved = plan.resolved
            }
            for card in changes.characters { try upsertCharacterLocked(card, syncMemories: true, tx: tx) }
            for group in changes.groups { try upsertGroupLocked(group, tx: tx) }
            for entry in changes.worldbook { try upsertWorldbookLocked(entry, tx: tx) }
            // A failed snapshot read must roll back rather than publish an empty library.
            result = StudioWriteResult(resolved: resolved, snapshot: try studioSnapshotLocked(tx))
        }
        guard let result else { throw KnowledgeWriteError(code: SQLITE_ABORT) }
        if editing { reclaimAvatars() }
        return result
    }

    // MARK: - 3-Tier Lightweight Local Knowledge Engine (<2ms, FTS4 + Lorebook + Information Fog)

    /// 执行三层本地知识检索引擎（目标耗时 <2ms）：
    /// - Tier 1：常驻核心（`always` 世界书 + 置顶无槽位核心记忆 + 最近 8 个活跃状态槽位）。
    /// - Tier 2：确定性关键词/标题触发 + 1 跳关联扩展（`triggeredLore` 内容再次匹配候选关键词）。
    /// - Tier 3：SQLite FTS4 倒排候选召回 + 本地平滑 IDF 加权精排（兼顾角色信息迷雾隔离与 `maxTokenBudget` 上限）。
    func retrieveKnowledge(
        queryText: String,
        recentContextText: String = "",
        groupEntries: [WorldbookEntry] = [],
        forCharacter: CharacterCard? = nil,
        maxTokenBudget: Int = 2800
    ) -> KnowledgeRetrievalResult {
        let combinedScanLower = "\(queryText)\n\(recentContextText)".lowercased() as NSString
        let enabledEntries = groupEntries.filter(\.enabled)

        var blockedSecrets: [String] = []
        let allowedLore: [WorldbookEntry]
        if let char = forCharacter {
            allowedLore = enabledEntries.filter { entry in
                let allowed = entry.isVisibleToCharacter(char.id)
                if !allowed && Self.matchesLoreTriggers(entry, scanLower: combinedScanLower) {
                    blockedSecrets.append(entry.title)
                }
                return allowed
            }
        } else {
            allowedLore = enabledEntries
        }

        // Tier 1: Pinned Core (Always-active Worldbook rules + Pinned Core Memories + Active State Slots)
        var usedTokens = 0
        var pinnedLore: [WorldbookEntry] = []
        for entry in allowedLore.filter({ $0.activationMode == .always }).sorted(by: { $0.priority > $1.priority }) {
            let tok = ContextCompaction.estimateTextTokens("\(entry.title)\n\(entry.content)")
            if usedTokens + tok <= maxTokenBudget {
                pinnedLore.append(entry)
                usedTokens += tok
            }
        }

        var pinnedMemories: [CharacterMemoryEntry] = []
        var activeStateMemories: [CharacterMemoryEntry] = []
        if let char = forCharacter {
            for mem in char.memories where mem.isPinned && mem.slotKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let tok = ContextCompaction.estimateTextTokens(mem.content)
                if usedTokens + tok <= maxTokenBudget {
                    pinnedMemories.append(mem)
                    usedTokens += tok
                }
            }
            let stateMems = char.memories
                .filter { !$0.slotKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(8)
            for mem in stateMems {
                let tok = ContextCompaction.estimateTextTokens("\(mem.slotKey) \(mem.content)")
                if usedTokens + tok <= maxTokenBudget {
                    activeStateMemories.append(mem)
                    usedTokens += tok
                }
            }
        }

        var usedLoreIds = Set(pinnedLore.map(\.id))
        var usedMemIds = Set(pinnedMemories.map(\.id) + activeStateMemories.map(\.id))

        // Tier 2: Deterministic Lorebook Trigger Matcher + 1-hop Associative Expansion
        var triggeredLore: [WorldbookEntry] = []
        let keywordCandidates = allowedLore
            .filter { !usedLoreIds.contains($0.id) && $0.activationMode == .keyword }
            .sorted { $0.priority > $1.priority }

        for entry in keywordCandidates {
            if usedTokens >= maxTokenBudget - 32 { break }
            if Self.matchesLoreTriggers(entry, scanLower: combinedScanLower) {
                let tok = ContextCompaction.estimateTextTokens("\(entry.title)\n\(entry.content)")
                if usedTokens + tok <= maxTokenBudget {
                    triggeredLore.append(entry)
                    usedLoreIds.insert(entry.id)
                    usedTokens += tok
                }
            }
        }
        if !triggeredLore.isEmpty && usedTokens < maxTokenBudget - 32 {
            let firstHopLower = triggeredLore.map(\.content).joined(separator: "\n").lowercased() as NSString
            for entry in keywordCandidates where !usedLoreIds.contains(entry.id) {
                if usedTokens >= maxTokenBudget - 32 { break }
                if Self.matchesLoreTriggers(entry, scanLower: firstHopLower) {
                    let tok = ContextCompaction.estimateTextTokens("\(entry.title)\n\(entry.content)")
                    if usedTokens + tok <= maxTokenBudget {
                        triggeredLore.append(entry)
                        usedLoreIds.insert(entry.id)
                        usedTokens += tok
                    }
                }
            }
        }

        // Tier 3: SQLite FTS4 Inverted Index + IDF Hybrid Retrieval
        var ftsRecalledLore: [WorldbookEntry] = []
        var recalledMemories: [CharacterMemoryEntry] = []
        let queryTerms = Self.extractKnowledgeTerms(queryText)

        if !queryTerms.isEmpty && usedTokens < maxTokenBudget {
            let remainingLore = allowedLore.filter {
                !usedLoreIds.contains($0.id) &&
                    $0.activationMode == .keyword
            }
            let unpinnedMems = forCharacter?.memories.filter { !usedMemIds.contains($0.id) } ?? []
            let ftsCandidates: (Set<String>, Set<String>)
            if !remainingLore.isEmpty || !unpinnedMems.isEmpty {
                ftsCandidates = queryFtsCandidates(
                    rawQueryText: queryText,
                    groupIds: Set(remainingLore.map(\.groupId)),
                    characterId: unpinnedMems.isEmpty ? nil : forCharacter?.id
                )
            } else {
                ftsCandidates = ([], [])
            }

            if !remainingLore.isEmpty {
                let ranked = Self.scoreDocumentsByIdf(
                    docs: remainingLore,
                    terms: queryTerms,
                    ftsBoostIds: ftsCandidates.0,
                    textOf: { "\($0.title) \($0.keywords.joined(separator: " "))\n\($0.content)" },
                    keywordsOf: { $0.keywords + [$0.title] },
                    idOf: \.id
                )
                for (entry, _) in ranked.prefix(3) {
                    let tok = ContextCompaction.estimateTextTokens("\(entry.title)\n\(entry.content)")
                    if usedTokens + tok <= maxTokenBudget {
                        ftsRecalledLore.append(entry)
                        usedLoreIds.insert(entry.id)
                        usedTokens += tok
                    }
                }
            }

            if forCharacter != nil && !unpinnedMems.isEmpty {
                for mem in unpinnedMems {
                    let matchedKw = mem.keywords.contains { kw in
                        let c = kw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        return c.count >= 2 && Self.fastContains(combinedScanLower, c)
                    }
                    if matchedKw {
                        let tok = ContextCompaction.estimateTextTokens(mem.content)
                        if usedTokens + tok <= maxTokenBudget {
                            recalledMemories.append(mem)
                            usedMemIds.insert(mem.id)
                            usedTokens += tok
                        }
                    }
                }
                let leftForIdf = unpinnedMems.filter { !usedMemIds.contains($0.id) }
                if !leftForIdf.isEmpty {
                    let rankedMems = Self.scoreDocumentsByIdf(
                        docs: leftForIdf,
                        terms: queryTerms,
                        ftsBoostIds: ftsCandidates.1,
                        textOf: { "\($0.keywords.joined(separator: " "))\n\($0.content)" },
                        keywordsOf: \.keywords,
                        idOf: \.id
                    )
                    for (mem, _) in rankedMems.prefix(4) {
                        let tok = ContextCompaction.estimateTextTokens(mem.content)
                        if usedTokens + tok <= maxTokenBudget {
                            recalledMemories.append(mem)
                            usedMemIds.insert(mem.id)
                            usedTokens += tok
                        }
                    }
                }
            }
        }

        var seenBlocked = Set<String>()
        let uniqueBlocked = blockedSecrets.filter { seenBlocked.insert($0).inserted }
        return KnowledgeRetrievalResult(
            pinnedLore: pinnedLore,
            triggeredLore: triggeredLore,
            ftsRecalledLore: ftsRecalledLore,
            pinnedMemories: pinnedMemories,
            activeStateMemories: activeStateMemories,
            recalledMemories: recalledMemories,
            blockedSecretTitles: uniqueBlocked
        )
    }

    // MARK: - FTS4 Helpers (Fault-Isolated)

    /// 在写事务内停用实体旧 FTS 映射并插入新分词文档（空分词跳过索引），随后按墓碑阈值回收失效倒排数据。
    private func indexFtsDocLocked(
        kind: String, entityId: String, ownerId: String, rawText: String, tx: KnowledgeWriteTransaction
    ) throws {
        try deactivateFtsDocLocked(kind: kind, entityId: entityId, tx: tx)
        try insertFtsDocLocked(kind: kind, entityId: entityId, ownerId: ownerId, rawText: rawText, tx: tx)
        try compactFtsTombstonesIfNeededLocked(tx: tx)
    }

    /// 为已确认存在的活跃映射写入分词文档及 contentless FTS4 词元，不执行旧映射停用或墓碑回收。
    private func insertFtsDocLocked(
        kind: String, entityId: String, ownerId: String, rawText: String, tx: KnowledgeWriteTransaction
    ) throws {
        let tokens = SearchTokenizer.tokenizeForIndex(rawText)
        guard !tokens.isEmpty else { return }
        try tx.run("INSERT INTO knowledge_fts_docs (doc_kind, entity_id, owner_id, active) VALUES (?, ?, ?, 1)",
                   [.text(kind), .text(entityId), .text(ownerId)], requireChange: true)
        let docId = sqlite3_last_insert_rowid(tx.db)
        try tx.run("INSERT INTO knowledge_fts (docid, tokens) VALUES (?, ?)",
                   [.integer(docId), .text(tokens)], requireChange: true)
    }

    private func deactivateFtsDocLocked(kind: String, entityId: String, tx: KnowledgeWriteTransaction) throws {
        try tx.run("UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = ? AND entity_id = ? AND active = 1",
                   [.text(kind), .text(entityId)])
    }

    /// 失效映射达到阈值时重建全部活跃记忆/世界书索引。contentless FTS4 不支持原地压缩删除，必须丢弃旧倒排表及墓碑后按主表重建。
    private func compactFtsTombstonesIfNeededLocked(tx: KnowledgeWriteTransaction) throws {
        var tombstones = 0
        try tx.rows("SELECT COUNT(*) FROM knowledge_fts_docs WHERE active = 0", []) { stmt in
            tombstones = Int(sqlite3_column_int64(stmt, 0))
        }
        guard tombstones >= Self.ftsTombstoneCompactThreshold else { return }
        var memoryDocs: [(id: String, ownerId: String, rawText: String)] = []
        try tx.rows("SELECT id, character_id, category, slot_key, keywords_json, content FROM character_memories", []) { stmt in
            let keywords = Self.decodeStringList(colText(stmt, 4)).joined(separator: " ")
            memoryDocs.append((id: colText(stmt, 0), ownerId: colText(stmt, 1),
                               rawText: "\(colText(stmt, 2)) \(colText(stmt, 3)) \(keywords)\n\(colText(stmt, 5))"))
        }
        var loreDocs: [(id: String, ownerId: String, rawText: String)] = []
        try tx.rows("SELECT id, group_id, title, category, keywords_json, content FROM worldbook_entries", []) { stmt in
            let keywords = Self.decodeStringList(colText(stmt, 4)).joined(separator: " ")
            loreDocs.append((id: colText(stmt, 0), ownerId: colText(stmt, 1),
                             rawText: "\(colText(stmt, 2)) \(colText(stmt, 3)) \(keywords)\n\(colText(stmt, 5))"))
        }
        try tx.execute("DROP TABLE IF EXISTS knowledge_fts")
        try tx.execute("DELETE FROM knowledge_fts_docs")
        try tx.execute("""
            CREATE VIRTUAL TABLE knowledge_fts USING fts4(
                tokens,
                content="",
                tokenize=simple,
                order=desc
            )
            """)
        for doc in memoryDocs {
            try insertFtsDocLocked(kind: Self.kindMemory, entityId: doc.id, ownerId: doc.ownerId, rawText: doc.rawText, tx: tx)
        }
        for doc in loreDocs {
            try insertFtsDocLocked(kind: Self.kindLore, entityId: doc.id, ownerId: doc.ownerId, rawText: doc.rawText, tx: tx)
        }
    }

    /// 从查询文本前 300 字符提取最多 12 个非停用词 Token，按项目/角色独立配额窗口（各 `LIMIT 96`）执行 FTS4 `OR` 召回。
    func queryFtsCandidates(rawQueryText: String, groupIds: Set<String>, characterId: String?) -> (Set<String>, Set<String>) {
        guard !groupIds.isEmpty || characterId != nil else { return ([], []) }
        let sample = rawQueryText.count > 300 ? String(rawQueryText.prefix(300)) : rawQueryText
        let tokStr = SearchTokenizer.tokenizeForIndex(sample)
        var ftsTokens: [String] = []
        var seen = Set<String>()
        for piece in tokStr.split(separator: " ") {
            let s = String(piece)
            if s.count >= 2 && !Self.stopWords.contains(s) && seen.insert(s).inserted {
                ftsTokens.append(s)
                if ftsTokens.count >= 12 { break }
            }
        }
        guard !ftsTokens.isEmpty else { return ([], []) }
        let matchExpr = ftsTokens.joined(separator: " OR ")

        lock.lock()
        defer { lock.unlock() }
        try? openLocked()
        guard let db else { return ([], []) }

        var loreHits = Set<String>()
        var memHits = Set<String>()
        let tx = KnowledgeWriteTransaction(db: db)
        // Keep MATCH as the outer loop. A regular JOIN can pick idx_kfts_entity
        // first, rerunning the FTS query once per active document of this kind.
        // The inner lookup is by INTEGER PRIMARY KEY. Scope still precedes LIMIT.
        let sql = """
            SELECT d.entity_id
            FROM knowledge_fts f
            CROSS JOIN knowledge_fts_docs d ON d.doc_id = f.docid
            WHERE f.tokens MATCH ? AND d.active = 1 AND d.doc_kind = ? AND d.owner_id = ?
            LIMIT 96
            """
        // Independent candidate windows keep other projects and characters
        // out of each owner's quota. Scoring still sees the full visible set.
        do {
            for groupId in groupIds {
                try tx.rows(sql, [.text(matchExpr), .text(Self.kindLore), .text(groupId)]) {
                    loreHits.insert(colText($0, 0))
                }
            }
            if let characterId {
                try tx.rows(sql, [.text(matchExpr), .text(Self.kindMemory), .text(characterId)]) {
                    memHits.insert(colText($0, 0))
                }
            }
        } catch { return ([], []) }
        return (loreHits, memHits)
    }

    // MARK: - Deterministic Lore Trigger & IDF Scorer

    private static let titleStripCharset = CharacterSet(charactersIn: "【】[]《》()（）")
    private static let stopWords: Set<String> = [
        "什么", "怎么", "为什么", "不是", "没有", "可以", "这个", "那个", "一个", "我们", "你们", "他们", "她们",
        "自己", "知道", "觉得", "现在", "时候", "因为", "所以", "但是", "如果", "就是", "还是", "已经", "一下",
        "一点", "这样", "那样", "这里", "那里", "其实", "应该", "需要", "可能", "一定", "非常", "然后", "继续",
    ]

    @inline(__always)
    private static func fastContains(_ haystack: NSString, _ needle: String) -> Bool {
        haystack.range(of: needle, options: .literal).location != NSNotFound
    }

    private static func cleanLoreTitle(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for s in raw.unicodeScalars {
            switch s {
            case "【", "】", "[", "]", "《", "》", "(", ")", "（", "）":
                scalars.append(" ")
            default:
                scalars.append(s)
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 判断单条世界书是否被扫描文本触发（清洗括号后的紧凑短标题命中，或任一长度 ≥2 的关键词字面量命中）。
    private static func matchesLoreTriggers(_ entry: WorldbookEntry, scanLower: NSString) -> Bool {
        let titleClean = cleanLoreTitle(entry.title)
        if titleClean.count >= 2 && titleClean.count <= 16 && !titleClean.contains(" ") && fastContains(scanLower, titleClean) {
            return true
        }
        for kw in entry.keywords {
            let c = kw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if c.count >= 2 && fastContains(scanLower, c) {
                return true
            }
        }
        return false
    }

    /// 基于集合内文档频率（DF）计算平滑 IDF 得分，叠加长词权重、关键词域命中加权（1.65x）及 FTS 命中加权（1.2x），过滤低于动态阈值的噪声文档。
    private static func scoreDocumentsByIdf<T>(
        docs: [T],
        terms: [String],
        ftsBoostIds: Set<String>,
        textOf: (T) -> String,
        keywordsOf: (T) -> [String],
        idOf: (T) -> String
    ) -> [(T, Double)] {
        guard !docs.isEmpty, !terms.isEmpty else { return [] }
        let totalN = docs.count
        let pool = docs
        let m = pool.count
        let lowerTexts: [NSString] = pool.map { textOf($0).lowercased() as NSString }
        var scores = [Double](repeating: 0.0, count: m)
        var hitIndices = [Int](repeating: 0, count: m)
        var anyHit = false

        for term in terms {
            var df = 0
            for idx in 0..<m where fastContains(lowerTexts[idx], term) {
                hitIndices[df] = idx
                df += 1
            }
            if df > 0 {
                anyHit = true
                let idf = log((Double(totalN) + 1.5) / (Double(df) + 0.5)) + 0.6
                let lenMul = term.count >= 3 ? 1.6 : 1.0
                let weight = idf * lenMul
                for h in 0..<df {
                    let idx = hitIndices[h]
                    let kws = keywordsOf(pool[idx])
                    let kwHit = kws.contains { fastContains($0.lowercased() as NSString, term) }
                    scores[idx] += kwHit ? weight * 1.65 : weight
                }
            }
        }
        guard anyHit else { return [] }

        let minScore = totalN <= 6 ? 1.3 : 1.75
        var scored: [(T, Double)] = []
        for idx in 0..<m {
            var s = scores[idx]
            if s <= 0 { continue }
            let doc = pool[idx]
            if ftsBoostIds.contains(idOf(doc)) {
                s *= 1.2
            }
            if s >= minScore {
                scored.append((doc, s))
            }
        }
        return scored.sorted { $0.1 > $1.1 }
    }

    private static let quotedRegex = try? NSRegularExpression(pattern: #"[「『“"]([^「『“"」』”]{2,16})[」』”"]"#)
    private static let asciiRegex = try? NSRegularExpression(pattern: #"[A-Za-z0-9][A-Za-z0-9._-]{1,}"#)
    private static let cjkRegex = try? NSRegularExpression(pattern: #"[\u4e00-\u9fff]{2,}"#)

    /// 从输入文本（超 600 字时取首 360 + 尾 240 字）提取引号专名、ASCII 标识符及中文 3-gram/2-gram 检索词（上限 36 项）。
    private static func extractKnowledgeTerms(_ rawQuery: String) -> [String] {
        let sample = rawQuery.count > 600
            ? "\(rawQuery.prefix(360))\n\(rawQuery.suffix(240))"
            : rawQuery
        var out: [String] = []
        var seen = Set<String>()
        let nsRange = NSRange(sample.startIndex..., in: sample)

        if let matches = quotedRegex?.matches(in: sample, range: nsRange) {
            for m in matches where m.numberOfRanges >= 2 {
                if let r = Range(m.range(at: 1), in: sample) {
                    let inner = String(sample[r]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if inner.count >= 2 && inner.count <= 16 && !stopWords.contains(inner) && seen.insert(inner).inserted {
                        out.append(inner)
                    }
                }
            }
        }
        if let matches = asciiRegex?.matches(in: sample, range: nsRange) {
            for m in matches {
                if out.count >= 36 { break }
                if let r = Range(m.range, in: sample) {
                    let val = String(sample[r]).lowercased()
                    if seen.insert(val).inserted { out.append(val) }
                }
            }
        }
        if let matches = cjkRegex?.matches(in: sample, range: nsRange) {
            for m in matches {
                if out.count >= 36 { break }
                if let r = Range(m.range, in: sample) {
                    let chars = Array(sample[r])
                    for len in stride(from: 3, through: 2, by: -1) {
                        if chars.count < len { continue }
                        for i in 0...(chars.count - len) {
                            if out.count >= 36 { break }
                            let sub = String(chars[i..<(i + len)])
                            if !stopWords.contains(sub) && seen.insert(sub).inserted {
                                out.append(sub)
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    // MARK: - Low-Level SQLite Helpers

    private func colText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cstr)
    }

    private func colOptText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cstr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cstr)
    }

    /// 去重并裁剪空白后将字符串数组序列化为 JSON 数组文本。
    static func encodeStringList(_ list: [String]) -> String {
        var seen = Set<String>()
        let clean = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard let data = try? JSONSerialization.data(withJSONObject: clean),
              let str = String(data: data, encoding: .utf8) else { return "[]" }
        return str
    }

    /// 将 JSON 数组文本安全反序列化为非空去空白字符串列表，异常输入回退为空数组。
    static func decodeStringList(_ json: String?) -> [String] {
        guard let json, !json.isEmpty,
              let data = json.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any]
        else { return [] }
        return arr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

private extension String {
    func nonEmptyFallback(_ fallback: String) -> String {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? fallback : t
    }
}
