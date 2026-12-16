import Foundation
import SQLite3

/// Local lightweight SQLite3 + FTS4 + IDF knowledge database for Character Studio & Creation Projects on iOS.
/// Thread-safe via internal NSLock (also invoked on CharacterStudioStore's serial IO queue).
final class KnowledgeDatabase: @unchecked Sendable {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let kindLore = "lore"
    private static let kindMemory = "memory"

    private let dbURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?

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

    func requireAvailable() throws {
        lock.lock()
        defer { lock.unlock() }
        try openLocked()
    }

    private func transaction(_ body: (KnowledgeWriteTransaction) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try openLocked()
        guard let db else { throw KnowledgeWriteError(code: SQLITE_CANTOPEN) }
        try KnowledgeWriteTransaction(db: db).commit(body)
    }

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

    // The database sits next to character_avatars, including in isolated stores.
    // If the database is unavailable or a read fails, leave the files untouched.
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

    func checkpointWalPassive() {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
    }

    // MARK: - Characters & Dual-Track Memories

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
        }
        reclaimAvatars()
    }

    func upsertCharacterMemory(_ entry: CharacterMemoryEntry) throws {
        try upsertCharacterMemories([entry])
    }

    struct ExtractionSource: Sendable {
        let card: CharacterCard
        let binding: SessionCreationBinding?
    }

    struct ExtractionSourceChanged: LocalizedError {
        var errorDescription: String? { "角色、记忆或所属会话已变更，这次提炼结果未写入" }
    }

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
                    try tx.rows("""
                        SELECT 1 FROM session_creation_bindings WHERE session_id = ? AND mode = ?
                            AND group_id IS ? AND character_id IS ? AND created_at = ?
                        """, [.text(binding.sessionId), .text(binding.mode.rawValue), .text(binding.groupId),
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

    func deleteCharacterMemory(characterId: String, memoryId: String) throws {
        try transaction { tx in
            try tx.requireOwner(.memory, entryID: memoryId, ownerID: characterId)
            try tx.run("DELETE FROM character_memories WHERE id = ? AND character_id = ?",
                       [.text(memoryId), .text(characterId)], requireChange: true)
            try deactivateFtsDocLocked(kind: Self.kindMemory, entityId: memoryId, tx: tx)
        }
    }

    // MARK: - Creation Groups & Worldbook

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

    func deleteCreationGroup(groupId: String) throws {
        try transaction { tx in
            try tx.run("DELETE FROM creation_groups WHERE id = ?", [.text(groupId)])
            try tx.run("DELETE FROM worldbook_entries WHERE group_id = ?", [.text(groupId)])
            try tx.run("UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = 'lore' AND owner_id = ?", [.text(groupId)])
            try tx.run("DELETE FROM session_creation_bindings WHERE group_id = ?", [.text(groupId)])
        }
    }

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

    func upsertWorldbookEntry(_ entry: WorldbookEntry) throws {
        try upsertWorldbookEntries([entry])
    }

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

    func deleteWorldbookEntry(groupId: String, entryId: String) throws {
        try transaction { tx in
            try tx.requireOwner(.lore, entryID: entryId, ownerID: groupId)
            try tx.run("DELETE FROM worldbook_entries WHERE id = ? AND group_id = ?",
                       [.text(entryId), .text(groupId)], requireChange: true)
            try deactivateFtsDocLocked(kind: Self.kindLore, entityId: entryId, tx: tx)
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

    func saveSessionBinding(_ binding: SessionCreationBinding) throws {
        try transaction { tx in
            try tx.run("""
                INSERT OR REPLACE INTO session_creation_bindings
                (session_id, mode, group_id, character_id, created_at)
                VALUES (?, ?, ?, ?, ?)
                """, [
                    .text(binding.sessionId), .text(binding.mode.rawValue), .text(binding.groupId),
                    .text(binding.characterId), .integer(binding.createdAt)
                ], requireChange: true)
        }
    }

    func deleteSessionBindings(_ sessionIds: Set<String>, clearAll: Bool = false) throws {
        guard clearAll || !sessionIds.isEmpty else { return }
        try transaction { tx in
            if clearAll {
                try tx.execute("DELETE FROM session_creation_bindings")
                try tx.execute("DELETE FROM message_character_calls")
                return
            }
            for id in sessionIds {
                try tx.run("DELETE FROM session_creation_bindings WHERE session_id = ?", [.text(id)])
                try tx.run("DELETE FROM message_character_calls WHERE session_id = ?", [.text(id)])
            }
        }
        reclaimAvatars()
    }

    func loadCharacterCalls(sessionId: String) -> [String: [CharacterInvocationRecord]] {
        lock.lock()
        defer { lock.unlock() }
        try? openLocked()
        guard let db else { return [:] }
        var map: [String: [CharacterInvocationRecord]] = [:]
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri,
                   injected_knowledge, prompt_to_character, character_reply, recalled_memories_used,
                   triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at
            FROM message_character_calls
            WHERE session_id = ?
            ORDER BY seq_order ASC, created_at ASC
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sessionId)
            while sqlite3_step(stmt) == SQLITE_ROW {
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
        }
        return map
    }

    func upsertCharacterCall(_ record: CharacterInvocationRecord) throws {
        try transaction { tx in
            try tx.run("""
                INSERT OR REPLACE INTO message_character_calls
                (id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri,
                 injected_knowledge, prompt_to_character, character_reply, recalled_memories_used,
                 triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [
                    .text(record.id), .text(record.sessionId), .text(record.assistantMessageId),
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

    @discardableResult
    func importStudioPackage(_ payload: StudioPackagePayload, overrideGroupId: String? = nil) throws -> StudioWriteResult {
        try writeStudioPackage(payload, target: overrideGroupId, editing: false)
    }

    func saveCharacterEdit(_ payload: StudioPackagePayload, target: String?) throws -> StudioWriteResult {
        try writeStudioPackage(payload, target: target, editing: true)
    }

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
                    ($0.activationMode == .keyword || (forCharacter == nil && $0.activationMode == .manualOnly))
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

    private func indexFtsDocLocked(
        kind: String, entityId: String, ownerId: String, rawText: String, tx: KnowledgeWriteTransaction
    ) throws {
        try deactivateFtsDocLocked(kind: kind, entityId: entityId, tx: tx)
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
        let sql = """
            SELECT d.entity_id
            FROM knowledge_fts f
            JOIN knowledge_fts_docs d ON d.doc_id = f.docid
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

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        _ = value.withCString { cstr in
            sqlite3_bind_text(stmt, index, cstr, -1, Self.sqliteTransient)
        }
    }

    private func colText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cstr)
    }

    private func colOptText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cstr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cstr)
    }

    static func encodeStringList(_ list: [String]) -> String {
        var seen = Set<String>()
        let clean = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard let data = try? JSONSerialization.data(withJSONObject: clean),
              let str = String(data: data, encoding: .utf8) else { return "[]" }
        return str
    }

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
