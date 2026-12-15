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
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Nuwa", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("nuwa_knowledge.sqlite3")
    }

    init(url: URL = KnowledgeDatabase.defaultDatabaseURL) {
        self.dbURL = url
        lock.lock()
        defer { lock.unlock() }
        openLocked()
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
        lock.unlock()
    }

    private func openLocked() {
        if db != nil { return }
        let dir = dbURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return
        }
        db = handle
        execLocked("PRAGMA journal_mode = WAL")
        execLocked("PRAGMA synchronous = NORMAL")
        execLocked("PRAGMA busy_timeout = 5000")
        createSchemaLocked()
    }

    private func createSchemaLocked() {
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
        for sql in tables { execLocked(sql) }

        let indexes: [String] = [
            "CREATE INDEX IF NOT EXISTS idx_char_mem_cid ON character_memories(character_id, updated_at DESC)",
            "CREATE INDEX IF NOT EXISTS idx_char_mem_slot ON character_memories(character_id, slot_key)",
            "CREATE INDEX IF NOT EXISTS idx_worldbook_gid ON worldbook_entries(group_id, priority DESC)",
            "CREATE INDEX IF NOT EXISTS idx_char_calls_session ON message_character_calls(session_id, seq_order ASC)",
            "CREATE INDEX IF NOT EXISTS idx_kfts_entity ON knowledge_fts_docs(doc_kind, entity_id) WHERE active = 1",
        ]
        for sql in indexes { execLocked(sql) }
    }

    func checkpointWalPassive() {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
    }

    // MARK: - Characters & Dual-Track Memories

    func loadAllCharacters() -> [CharacterCard] {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return [] }

        var memoriesByChar: [String: [CharacterMemoryEntry]] = [:]
        var mStmt: OpaquePointer?
        let mSql = """
            SELECT id, character_id, content, keywords_json, category, slot_key, is_pinned, source_session_id, created_at, updated_at
            FROM character_memories
            ORDER BY is_pinned DESC, updated_at DESC
            """
        if sqlite3_prepare_v2(db, mSql, -1, &mStmt, nil) == SQLITE_OK, let mStmt {
            defer { sqlite3_finalize(mStmt) }
            while sqlite3_step(mStmt) == SQLITE_ROW {
                let cid = colText(mStmt, 1)
                let entry = CharacterMemoryEntry(
                    id: colText(mStmt, 0),
                    characterId: cid,
                    content: colText(mStmt, 2),
                    keywords: Self.decodeStringList(colText(mStmt, 3)),
                    category: colText(mStmt, 4).nonEmptyFallback(CharacterMemoryEntry.defaultCategory),
                    slotKey: colText(mStmt, 5),
                    isPinned: sqlite3_column_int(mStmt, 6) != 0,
                    sourceSessionId: colOptText(mStmt, 7),
                    createdAt: sqlite3_column_int64(mStmt, 8),
                    updatedAt: sqlite3_column_int64(mStmt, 9)
                )
                memoriesByChar[cid, default: []].append(entry)
            }
        }

        var result: [CharacterCard] = []
        var cStmt: OpaquePointer?
        let cSql = """
            SELECT id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, opening_greeting, created_at, updated_at
            FROM characters
            ORDER BY updated_at DESC, created_at DESC
            """
        if sqlite3_prepare_v2(db, cSql, -1, &cStmt, nil) == SQLITE_OK, let cStmt {
            defer { sqlite3_finalize(cStmt) }
            while sqlite3_step(cStmt) == SQLITE_ROW {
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
        }
        return result
    }

    func upsertCharacter(_ card: CharacterCard, syncMemories: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return }

        beginTxLocked()
        defer { commitTxLocked() }

        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO characters
            (id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, opening_greeting, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, card.id)
            bindText(stmt, 2, card.name.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 3, Self.encodeStringList(card.aliases))
            bindText(stmt, 4, card.avatarPreset.rawValue)
            bindOptText(stmt, 5, card.avatarUri)
            bindText(stmt, 6, card.personality.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 7, card.persona.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 8, card.openingGreeting.trimmingCharacters(in: .whitespacesAndNewlines))
            sqlite3_bind_int64(stmt, 9, card.createdAt)
            sqlite3_bind_int64(stmt, 10, card.updatedAt)
            _ = sqlite3_step(stmt)
        }

        if syncMemories {
            for mem in card.memories {
                var copy = mem
                copy.characterId = card.id
                upsertMemoryLocked(copy)
            }
        }
    }

    func deleteCharacter(characterId: String) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return }

        beginTxLocked()
        defer { commitTxLocked() }

        // Remove character & memories & FTS docs
        runSingleParamLocked("DELETE FROM characters WHERE id = ?", value: characterId)
        runSingleParamLocked("DELETE FROM character_memories WHERE character_id = ?", value: characterId)
        runSingleParamLocked("UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = 'memory' AND owner_id = ?", value: characterId)
        runSingleParamLocked("DELETE FROM session_creation_bindings WHERE character_id = ?", value: characterId)

        // Clean orphan references from creation_groups
        var groupsToUpdate: [(String, [String])] = []
        var gStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id, character_ids_json FROM creation_groups", -1, &gStmt, nil) == SQLITE_OK, let gStmt {
            defer { sqlite3_finalize(gStmt) }
            while sqlite3_step(gStmt) == SQLITE_ROW {
                let gid = colText(gStmt, 0)
                let ids = Self.decodeStringList(colText(gStmt, 1))
                if ids.contains(characterId) {
                    groupsToUpdate.append((gid, ids.filter { $0 != characterId }))
                }
            }
        }
        for (gid, newIds) in groupsToUpdate {
            var uStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "UPDATE creation_groups SET character_ids_json = ? WHERE id = ?", -1, &uStmt, nil) == SQLITE_OK, let uStmt {
                defer { sqlite3_finalize(uStmt) }
                bindText(uStmt, 1, Self.encodeStringList(newIds))
                bindText(uStmt, 2, gid)
                _ = sqlite3_step(uStmt)
            }
        }
    }

    func upsertCharacterMemory(_ entry: CharacterMemoryEntry) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        beginTxLocked()
        defer { commitTxLocked() }
        upsertMemoryLocked(entry)
    }

    private func upsertMemoryLocked(_ rawEntry: CharacterMemoryEntry) {
        guard let db else { return }
        var entry = rawEntry
        let normalizedSlot = CharacterCreationService.normalizeSlotKey(entry.slotKey)
        entry.slotKey = normalizedSlot
        if !normalizedSlot.isEmpty {
            // Slot-keyed mutable states overwrite any existing row with the same canonical slotKey
            var existingId: String?
            var sStmt: OpaquePointer?
            let sSql = "SELECT id, slot_key FROM character_memories WHERE character_id = ? AND slot_key != ''"
            if sqlite3_prepare_v2(db, sSql, -1, &sStmt, nil) == SQLITE_OK, let sStmt {
                defer { sqlite3_finalize(sStmt) }
                bindText(sStmt, 1, entry.characterId)
                while sqlite3_step(sStmt) == SQLITE_ROW {
                    let rowId = colText(sStmt, 0)
                    let rowSlot = colText(sStmt, 1)
                    if CharacterCreationService.slotsMatch(rowSlot, normalizedSlot) {
                        existingId = rowId
                        break
                    }
                }
            }
            if let existingId, existingId != entry.id {
                entry.id = existingId
            }
            entry.isPinned = false
        }

        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO character_memories
            (id, character_id, content, keywords_json, category, slot_key, is_pinned, source_session_id, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.id)
            bindText(stmt, 2, entry.characterId)
            bindText(stmt, 3, entry.content.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 4, Self.encodeStringList(entry.keywords))
            bindText(stmt, 5, entry.category.nonEmptyFallback(CharacterMemoryEntry.defaultCategory))
            bindText(stmt, 6, entry.slotKey)
            sqlite3_bind_int(stmt, 7, entry.isPinned ? 1 : 0)
            bindOptText(stmt, 8, entry.sourceSessionId)
            sqlite3_bind_int64(stmt, 9, entry.createdAt)
            sqlite3_bind_int64(stmt, 10, entry.updatedAt)
            _ = sqlite3_step(stmt)
        }

        indexFtsDocLocked(
            kind: Self.kindMemory,
            entityId: entry.id,
            ownerId: entry.characterId,
            rawText: "\(entry.category) \(entry.slotKey) \(entry.keywords.joined(separator: " "))\n\(entry.content)"
        )
    }

    func deleteCharacterMemory(memoryId: String) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        beginTxLocked()
        defer { commitTxLocked() }
        runSingleParamLocked("DELETE FROM character_memories WHERE id = ?", value: memoryId)
        deactivateFtsDocLocked(kind: Self.kindMemory, entityId: memoryId)
    }

    // MARK: - Creation Groups & Worldbook

    func loadAllCreationGroups() -> [CreationGroup] {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return [] }
        var out: [CreationGroup] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, name, description, character_ids_json, created_at, updated_at FROM creation_groups ORDER BY updated_at DESC, created_at DESC"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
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
        }
        return out
    }

    func upsertCreationGroup(_ group: CreationGroup) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO creation_groups
            (id, name, description, character_ids_json, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, group.id)
            bindText(stmt, 2, group.name.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 3, group.description.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 4, Self.encodeStringList(group.characterIds))
            sqlite3_bind_int64(stmt, 5, group.createdAt)
            sqlite3_bind_int64(stmt, 6, group.updatedAt)
            _ = sqlite3_step(stmt)
        }
    }

    func deleteCreationGroup(groupId: String) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        beginTxLocked()
        defer { commitTxLocked() }
        runSingleParamLocked("DELETE FROM creation_groups WHERE id = ?", value: groupId)
        runSingleParamLocked("DELETE FROM worldbook_entries WHERE group_id = ?", value: groupId)
        runSingleParamLocked("UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = 'lore' AND owner_id = ?", value: groupId)
        runSingleParamLocked("DELETE FROM session_creation_bindings WHERE group_id = ?", value: groupId)
    }

    func loadAllWorldbookEntriesByGroup() -> [String: [WorldbookEntry]] {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return [:] }
        var map: [String: [WorldbookEntry]] = [:]
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, group_id, title, category, content, keywords_json, activation_mode, visibility_scope,
                   allowed_character_ids_json, priority, enabled, created_at, updated_at
            FROM worldbook_entries
            ORDER BY priority DESC, updated_at DESC
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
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
        }
        return map
    }

    func upsertWorldbookEntry(_ entry: WorldbookEntry) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        beginTxLocked()
        defer { commitTxLocked() }
        upsertWorldbookLocked(entry)
    }

    func upsertWorldbookEntries(_ entries: [WorldbookEntry]) {
        guard !entries.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        beginTxLocked()
        defer { commitTxLocked() }
        for entry in entries {
            upsertWorldbookLocked(entry)
        }
    }

    private func upsertWorldbookLocked(_ entry: WorldbookEntry) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO worldbook_entries
            (id, group_id, title, category, content, keywords_json, activation_mode, visibility_scope,
             allowed_character_ids_json, priority, enabled, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.id)
            bindText(stmt, 2, entry.groupId)
            bindText(stmt, 3, entry.title.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 4, entry.category.nonEmptyFallback("设定"))
            bindText(stmt, 5, entry.content.trimmingCharacters(in: .whitespacesAndNewlines))
            bindText(stmt, 6, Self.encodeStringList(entry.keywords))
            bindText(stmt, 7, entry.activationMode.rawValue)
            bindText(stmt, 8, entry.visibilityScope.rawValue)
            bindText(stmt, 9, Self.encodeStringList(entry.allowedCharacterIds))
            sqlite3_bind_int(stmt, 10, Int32(entry.priority))
            sqlite3_bind_int(stmt, 11, entry.enabled ? 1 : 0)
            sqlite3_bind_int64(stmt, 12, entry.createdAt)
            sqlite3_bind_int64(stmt, 13, entry.updatedAt)
            _ = sqlite3_step(stmt)
        }
        indexFtsDocLocked(
            kind: Self.kindLore,
            entityId: entry.id,
            ownerId: entry.groupId,
            rawText: "\(entry.title) \(entry.category) \(entry.keywords.joined(separator: " "))\n\(entry.content)"
        )
    }

    func deleteWorldbookEntry(entryId: String) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        beginTxLocked()
        defer { commitTxLocked() }
        runSingleParamLocked("DELETE FROM worldbook_entries WHERE id = ?", value: entryId)
        deactivateFtsDocLocked(kind: Self.kindLore, entityId: entryId)
    }

    // MARK: - Session Bindings & Character Invocation Records

    func loadAllSessionBindings() -> [String: SessionCreationBinding] {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return [:] }
        var map: [String: SessionCreationBinding] = [:]
        var stmt: OpaquePointer?
        let sql = "SELECT session_id, mode, group_id, character_id, created_at FROM session_creation_bindings"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let sid = colText(stmt, 0)
                map[sid] = SessionCreationBinding(
                    sessionId: sid,
                    mode: SessionRoleMode.fromKey(colText(stmt, 1)),
                    groupId: colOptText(stmt, 2),
                    characterId: colOptText(stmt, 3),
                    createdAt: sqlite3_column_int64(stmt, 4)
                )
            }
        }
        return map
    }

    func saveSessionBinding(_ binding: SessionCreationBinding) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO session_creation_bindings
            (session_id, mode, group_id, character_id, created_at)
            VALUES (?, ?, ?, ?, ?)
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, binding.sessionId)
            bindText(stmt, 2, binding.mode.rawValue)
            bindOptText(stmt, 3, binding.groupId)
            bindOptText(stmt, 4, binding.characterId)
            sqlite3_bind_int64(stmt, 5, binding.createdAt)
            _ = sqlite3_step(stmt)
        }
    }

    func deleteSessionBinding(sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        beginTxLocked()
        defer { commitTxLocked() }
        runSingleParamLocked("DELETE FROM session_creation_bindings WHERE session_id = ?", value: sessionId)
        runSingleParamLocked("DELETE FROM message_character_calls WHERE session_id = ?", value: sessionId)
    }

    func loadCharacterCalls(sessionId: String) -> [String: [CharacterInvocationRecord]] {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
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

    func upsertCharacterCall(_ record: CharacterInvocationRecord) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO message_character_calls
            (id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri,
             injected_knowledge, prompt_to_character, character_reply, recalled_memories_used,
             triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, record.id)
            bindText(stmt, 2, record.sessionId)
            bindText(stmt, 3, record.assistantMessageId)
            bindText(stmt, 4, record.characterId)
            bindText(stmt, 5, record.characterName)
            bindText(stmt, 6, record.avatarPreset.rawValue)
            bindOptText(stmt, 7, record.avatarUri)
            bindText(stmt, 8, record.injectedKnowledge)
            bindText(stmt, 9, record.promptToCharacter)
            bindText(stmt, 10, record.characterReply)
            sqlite3_bind_int(stmt, 11, Int32(record.recalledMemoriesUsed))
            bindText(stmt, 12, Self.encodeStringList(record.triggeredLoreTitles))
            bindText(stmt, 13, record.status.rawValue)
            if let ms = record.elapsedMs {
                sqlite3_bind_int64(stmt, 14, ms)
            } else {
                sqlite3_bind_null(stmt, 14)
            }
            sqlite3_bind_int(stmt, 15, Int32(record.seqOrder))
            sqlite3_bind_int64(stmt, 16, record.createdAt)
            _ = sqlite3_step(stmt)
        }
    }

    func importStudioPackage(_ payload: StudioPackagePayload, overrideGroupId: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        openLocked()
        guard let db else { return }
        beginTxLocked()
        defer { commitTxLocked() }

        for card in payload.characters {
            var stmt: OpaquePointer?
            let sql = """
                INSERT OR REPLACE INTO characters
                (id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, opening_greeting, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, card.id)
                bindText(stmt, 2, card.name.trimmingCharacters(in: .whitespacesAndNewlines))
                bindText(stmt, 3, Self.encodeStringList(card.aliases))
                bindText(stmt, 4, card.avatarPreset.rawValue)
                bindOptText(stmt, 5, card.avatarUri)
                bindText(stmt, 6, card.personality.trimmingCharacters(in: .whitespacesAndNewlines))
                bindText(stmt, 7, card.persona.trimmingCharacters(in: .whitespacesAndNewlines))
                bindText(stmt, 8, card.openingGreeting.trimmingCharacters(in: .whitespacesAndNewlines))
                sqlite3_bind_int64(stmt, 9, card.createdAt)
                sqlite3_bind_int64(stmt, 10, card.updatedAt)
                _ = sqlite3_step(stmt)
            }
            for mem in card.memories {
                var copy = mem
                copy.characterId = card.id
                upsertMemoryLocked(copy)
            }
        }

        var allGroups: [CreationGroup] = []
        if let g = payload.group { allGroups.append(g) }
        for g in payload.groups where !allGroups.contains(where: { $0.id == g.id }) {
            allGroups.append(g)
        }
        for grp in allGroups {
            var finalGroup = grp
            if let ov = overrideGroupId, allGroups.count == 1 {
                finalGroup.id = ov
            }
            var gStmt: OpaquePointer?
            let gSql = """
                INSERT OR REPLACE INTO creation_groups
                (id, name, description, character_ids_json, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """
            if sqlite3_prepare_v2(db, gSql, -1, &gStmt, nil) == SQLITE_OK, let gStmt {
                defer { sqlite3_finalize(gStmt) }
                bindText(gStmt, 1, finalGroup.id)
                bindText(gStmt, 2, finalGroup.name.trimmingCharacters(in: .whitespacesAndNewlines))
                bindText(gStmt, 3, finalGroup.description.trimmingCharacters(in: .whitespacesAndNewlines))
                bindText(gStmt, 4, Self.encodeStringList(finalGroup.characterIds))
                sqlite3_bind_int64(gStmt, 5, finalGroup.createdAt)
                sqlite3_bind_int64(gStmt, 6, finalGroup.updatedAt)
                _ = sqlite3_step(gStmt)
            }
        }

        let singleTargetGid: String? = allGroups.count <= 1 ? (overrideGroupId ?? allGroups.first?.id) : nil
        for entry in payload.worldbook {
            var finalEntry = entry
            if let gid = singleTargetGid { finalEntry.groupId = gid }
            upsertWorldbookLocked(finalEntry)
        }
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
                    groupId: remainingLore.isEmpty ? nil : groupEntries.first?.groupId,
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

    private func indexFtsDocLocked(kind: String, entityId: String, ownerId: String, rawText: String) {
        guard let db else { return }
        deactivateFtsDocLocked(kind: kind, entityId: entityId)
        let tokens = SearchTokenizer.tokenizeForIndex(rawText)
        guard !tokens.isEmpty else { return }

        var dStmt: OpaquePointer?
        let dSql = "INSERT INTO knowledge_fts_docs (doc_kind, entity_id, owner_id, active) VALUES (?, ?, ?, 1)"
        guard sqlite3_prepare_v2(db, dSql, -1, &dStmt, nil) == SQLITE_OK, let dStmt else { return }
        defer { sqlite3_finalize(dStmt) }
        bindText(dStmt, 1, kind)
        bindText(dStmt, 2, entityId)
        bindText(dStmt, 3, ownerId)
        guard sqlite3_step(dStmt) == SQLITE_DONE else { return }
        let docId = sqlite3_last_insert_rowid(db)

        var fStmt: OpaquePointer?
        let fSql = "INSERT INTO knowledge_fts (docid, tokens) VALUES (?, ?)"
        if sqlite3_prepare_v2(db, fSql, -1, &fStmt, nil) == SQLITE_OK, let fStmt {
            defer { sqlite3_finalize(fStmt) }
            sqlite3_bind_int64(fStmt, 1, docId)
            bindText(fStmt, 2, tokens)
            _ = sqlite3_step(fStmt)
        }
    }

    private func deactivateFtsDocLocked(kind: String, entityId: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = "UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = ? AND entity_id = ? AND active = 1"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, kind)
            bindText(stmt, 2, entityId)
            _ = sqlite3_step(stmt)
        }
    }

    private func queryFtsCandidates(rawQueryText: String, groupId: String?, characterId: String?) -> (Set<String>, Set<String>) {
        guard groupId != nil || characterId != nil else { return ([], []) }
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
        openLocked()
        guard let db else { return ([], []) }

        var loreHits = Set<String>()
        var memHits = Set<String>()
        var stmt: OpaquePointer?
        let sql = """
            SELECT d.doc_kind, d.entity_id, d.owner_id
            FROM knowledge_fts f
            JOIN knowledge_fts_docs d ON d.doc_id = f.docid
            WHERE f.tokens MATCH ? AND d.active = 1
            LIMIT 96
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, matchExpr)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let kind = colText(stmt, 0)
                let eid = colText(stmt, 1)
                let oid = colText(stmt, 2)
                if kind == Self.kindLore && oid == groupId {
                    loreHits.insert(eid)
                } else if kind == Self.kindMemory && oid == characterId {
                    memHits.insert(eid)
                }
            }
        }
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
        let pool: [T]
        if totalN > 24 && !ftsBoostIds.isEmpty {
            let narrowed = docs.filter { ftsBoostIds.contains(idOf($0)) }
            pool = narrowed.isEmpty ? docs : narrowed
        } else {
            pool = docs
        }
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

    private func execLocked(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func beginTxLocked() {
        execLocked("BEGIN IMMEDIATE TRANSACTION")
    }

    private func commitTxLocked() {
        execLocked("COMMIT")
    }

    private func runSingleParamLocked(_ sql: String, value: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, value)
            _ = sqlite3_step(stmt)
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        value.withCString { cstr in
            sqlite3_bind_text(stmt, index, cstr, -1, Self.sqliteTransient)
        }
    }

    private func bindOptText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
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
