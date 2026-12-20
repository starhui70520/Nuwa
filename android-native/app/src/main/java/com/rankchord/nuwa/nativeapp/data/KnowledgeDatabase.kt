package com.rankchord.nuwa.nativeapp.data

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.StudioPackagePayload
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.service.KnowledgeRetrieval
import com.rankchord.nuwa.nativeapp.service.StudioImportPlan
import com.rankchord.nuwa.nativeapp.service.MemorySlotPolicy
import org.json.JSONArray

/**
 * 模块职责：创作工坊独立 SQLite WAL 数据库（`nuwa_knowledge.db`），持久化存储角色卡（`characters`）、
 * 角色长期记忆（`character_memories`）、创作项目（`creation_groups`）、世界书词条（`worldbook_entries`）、
 * 会话角色绑定（`session_creation_bindings`）、子角色调用轨迹（`message_character_calls`）及本地 FTS4 知识倒排索引（`knowledge_fts`）。
 * 调用链与依赖：继承 [DurableDatabase] 防静默删库；由 [HistoryStorage] 持有单例，配合 `KnowledgeRetrieval`、
 * `MemorySlotPolicy`、`StudioImportPlan` 与 [SearchTokenizer] 提供工坊 CRUD、乐观并发校验与毫秒级三层本地知识召回。
 * 核心约束：
 * 1. 数据库升级（[onUpgrade]）严格遵循“建缺失表 -> `PRAGMA table_info` 补缺失列 -> 建索引”三步序，杜绝旧库缺列时建索引崩溃。
 * 2. 实体正文、记忆槽位归一化替换与 FTS4 派生索引更新共享同一外层事务，但 FTS4 派生写入包裹在 `runCatching` 中以确保索引异常绝不回滚用户核心创作数据。
 * 3. AI 提炼记忆提交（[applyExtractedMemories]）与手动编辑（[saveMemoryEdit] / [saveLoreEdit]）均执行快照基线比对，发生并发变更时抛出冲突异常拒绝盲写覆盖。
 */

/** 创作工坊实体乐观并发编辑冲突异常。 */
internal class StudioEditConflict : IllegalStateException("记录已被修改，请核对最新内容")

/**
 * 创作工坊核心知识库与本地 FTS4 检索引擎存储层。
 */
class KnowledgeDatabase(
    context: Context,
    dbName: String = DB_NAME,
) : DurableDatabase(context, dbName, DB_VERSION) {
    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        runCatching { db.enableWriteAheadLogging() }
        runCatching {
            db.rawQuery("PRAGMA busy_timeout = 5000", null).close()
            db.rawQuery("PRAGMA synchronous = NORMAL", null).close()
            db.rawQuery("PRAGMA temp_store = MEMORY", null).close()
            db.rawQuery("PRAGMA cache_size = -2000", null).close()
        }
    }

    override fun onOpen(db: SQLiteDatabase) {
        super.onOpen(db)
        if (db.isReadOnly) return
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_project_links ON session_creation_bindings(group_id, session_id)")
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_character_links ON session_creation_bindings(character_id, mode, session_id)")
    }

    override fun onCreate(db: SQLiteDatabase) {
        createSchema(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        // Strictly ordered: 1) create missing tables -> 2) ALTER TABLE add missing columns -> 3) create indexes.
        // Running indexes before ensureMigratedColumns crashes v1/v2 upgrades with "no such column: slot_key".
        createSchema(db)
    }

    private fun ensureMigratedColumns(db: SQLiteDatabase) {
        val tables = UPGRADE_COLUMN_SPECS.map { it.table }.distinct()
        val existingByTable = HashMap<String, Set<String>>(tables.size)
        for (table in tables) {
            val existing = HashSet<String>()
            db.rawQuery("PRAGMA table_info($table)", null).use { c ->
                val nameIdx = c.getColumnIndex("name")
                while (c.moveToNext()) {
                    if (nameIdx >= 0) {
                        c.getString(nameIdx)?.let { existing.add(it) }
                    }
                }
            }
            existingByTable[table] = existing
        }
        for (sql in planMissingColumnMigrations(existingByTable)) {
            db.execSQL(sql)
        }
    }

    private fun createSchema(db: SQLiteDatabase) {
        for (sql in SCHEMA_TABLE_STATEMENTS) {
            db.execSQL(sql)
        }
        ensureMigratedColumns(db)
        for (sql in SCHEMA_INDEX_STATEMENTS) {
            db.execSQL(sql)
        }
    }

    /**
     * Flushes dirty SQLite WAL frames into the primary `nuwa_knowledge.db` file on disk.
     * Safe to invoke from lifecycle `onPause`/`onStop`/`onCleared` and before backups.
     */
    fun checkpointWal(truncate: Boolean = false) {
        runCatching {
            val mode = if (truncate) "TRUNCATE" else "PASSIVE"
            writableDatabase.rawQuery("PRAGMA wal_checkpoint($mode)", null).use { }
        }
    }

    // MARK: - FTS4 Indexing Helpers

    private fun indexEntityInTx(
        db: SQLiteDatabase,
        docKind: String, // "lore" | "memory"
        entityId: String,
        ownerId: String,
        rawText: String,
    ) {
        // Derived FTS4 index errors must NEVER roll back primary character/memory/worldbook persistence.
        runCatching {
            db.execSQL(
                "UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = ? AND entity_id = ? AND active = 1",
                arrayOf(docKind, entityId),
            )
            val tokens = SearchTokenizer.tokenizeForIndex(rawText)
            if (tokens.isEmpty()) return
            val cv = ContentValues().apply {
                put("doc_kind", docKind)
                put("entity_id", entityId)
                put("owner_id", ownerId)
                put("active", 1)
            }
            val docId = db.insert("knowledge_fts_docs", null, cv)
            if (docId > 0L) {
                val ftsCv = ContentValues().apply {
                    put("docid", docId)
                    put("tokens", tokens)
                }
                db.insert("knowledge_fts", null, ftsCv)
            }
        }
    }

    private fun deactivateEntityInTx(db: SQLiteDatabase, docKind: String, entityId: String) {
        runCatching {
            db.execSQL(
                "UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = ? AND entity_id = ? AND active = 1",
                arrayOf(docKind, entityId),
            )
        }
    }

    /**
     * 空闲期有界 FTS4 墓碑回收：当 `knowledge_fts_docs` 中 `active = 0` 墓碑行数超过 `active = 1` 活跃行数且高于 [minDeadDocs]（默认 2,000）时，
     * 在单事务内从当前有效角色记忆与启用世界书词条原地重建 `knowledge_fts` 倒排索引。
     */
    fun compactTombstonesIfNeeded(minDeadDocs: Long = 2_000L): Boolean {
        val (dead, live) = runCatching {
            readableDatabase.rawQuery(
                "SELECT COALESCE(SUM(CASE WHEN active = 0 THEN 1 ELSE 0 END), 0), " +
                    "COALESCE(SUM(CASE WHEN active = 1 THEN 1 ELSE 0 END), 0) FROM knowledge_fts_docs",
                null,
            ).use { c ->
                if (c.moveToFirst()) c.getLong(0) to c.getLong(1) else 0L to 0L
            }
        }.getOrDefault(0L to 0L)
        if (dead <= minDeadDocs || dead <= live) return false
        return runCatching {
            val db = writableDatabase
            db.transaction(exclusive = false) {
                db.execSQL("DELETE FROM knowledge_fts_docs")
                db.execSQL("DROP TABLE IF EXISTS knowledge_fts")
                db.execSQL(
                    """
                    CREATE VIRTUAL TABLE knowledge_fts USING fts4(
                        tokens,
                        content="",
                        tokenize=simple,
                        order=desc
                    )
                    """.trimIndent()
                )
                val memories = ArrayList<Triple<String, String, String>>()
                db.rawQuery(
                    "SELECT id, character_id, content, keywords_json, category, slot_key FROM character_memories",
                    null,
                ).use { c ->
                    while (c.moveToNext()) {
                        val id = c.getString(0) ?: continue
                        val cid = c.getString(1) ?: continue
                        val content = c.getString(2).orEmpty()
                        val kws = decodeStringList(c.getString(3))
                        val cat = c.getString(4)?.takeIf { it.isNotBlank() } ?: CharacterMemoryEntry.DEFAULT_CATEGORY
                        val slot = c.getString(5).orEmpty().trim()
                        memories.add(Triple(id, cid, "$cat $slot ${kws.joinToString(" ")}\n$content"))
                    }
                }
                for ((id, cid, text) in memories) {
                    indexEntityInTx(db, KIND_MEMORY, id, cid, text)
                }
                val lores = ArrayList<Triple<String, String, String>>()
                db.rawQuery(
                    "SELECT id, group_id, title, category, content, keywords_json FROM worldbook_entries WHERE enabled = 1",
                    null,
                ).use { c ->
                    while (c.moveToNext()) {
                        val id = c.getString(0) ?: continue
                        val gid = c.getString(1) ?: continue
                        val title = c.getString(2).orEmpty()
                        val cat = c.getString(3).orEmpty()
                        val content = c.getString(4).orEmpty()
                        val kws = decodeStringList(c.getString(5))
                        lores.add(Triple(id, gid, "$title $cat ${kws.joinToString(" ")}\n$content"))
                    }
                }
                for ((id, gid, text) in lores) {
                    indexEntityInTx(db, KIND_LORE, id, gid, text)
                }
            }
            true
        }.getOrDefault(false)
    }

    // MARK: - Characters & Character Memories CRUD

    private fun readMemories(db: SQLiteDatabase, characterId: String? = null): Map<String, List<CharacterMemoryEntry>> {
        val memoriesByChar = HashMap<String, MutableList<CharacterMemoryEntry>>()
        val filter = if (characterId == null) "" else " WHERE character_id = ?"
        db.rawQuery(
            "SELECT id, character_id, content, keywords_json, category, slot_key, is_pinned, source_session_id, created_at, updated_at FROM character_memories$filter ORDER BY is_pinned DESC, updated_at DESC",
            characterId?.let { arrayOf(it) },
        ).use { c ->
            while (c.moveToNext()) {
                val cid = c.getString(1) ?: continue
                memoriesByChar.getOrPut(cid) { mutableListOf() }.add(
                    CharacterMemoryEntry(
                        id = c.getString(0),
                        characterId = cid,
                        content = c.getString(2).orEmpty(),
                        keywords = decodeStringList(c.getString(3)),
                        category = c.getString(4)?.takeIf { it.isNotBlank() } ?: CharacterMemoryEntry.DEFAULT_CATEGORY,
                        slotKey = c.getString(5).orEmpty().trim(),
                        isPinned = c.getInt(6) != 0,
                        sourceSessionId = c.getString(7),
                        createdAt = c.getLong(8),
                        updatedAt = c.getLong(9),
                    )
                )
            }
        }

        return memoriesByChar
    }

    /** Group replies retain the portrait displayed at the time of the call. */
    internal fun referencedAvatars(): Set<String> = readableDatabase.rawQuery(
        "SELECT avatar_uri FROM characters WHERE avatar_uri IS NOT NULL " +
            "UNION SELECT avatar_uri FROM message_character_calls WHERE avatar_uri IS NOT NULL",
        null,
    ).use { rows ->
        buildSet {
            while (rows.moveToNext()) {
                val value = rows.getString(0)
                android.net.Uri.parse(value).lastPathSegment?.let { add(it) }
            }
        }
    }

    /** 全量读取角色卡列表及其按置顶与更新时间倒序归组的长期记忆。 */
    fun loadAllCharacters(): List<CharacterCard> {
        val db = readableDatabase
        val memoriesByChar = readMemories(db)
        val out = mutableListOf<CharacterCard>()
        db.rawQuery(
            "SELECT id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, opening_greeting, created_at, updated_at FROM characters ORDER BY updated_at DESC",
            null,
        ).use { c ->
            while (c.moveToNext()) {
                val id = c.getString(0) ?: continue
                out.add(
                    CharacterCard(
                        id = id,
                        name = c.getString(1).orEmpty(),
                        aliases = decodeStringList(c.getString(2)),
                        avatarPreset = CharacterAvatarPreset.fromKey(c.getString(3)),
                        avatarUri = c.getString(4)?.takeIf { it.isNotBlank() },
                        personality = c.getString(5).orEmpty(),
                        persona = c.getString(6).orEmpty(),
                        openingGreeting = c.getString(7).orEmpty(),
                        memories = memoriesByChar[id].orEmpty(),
                        createdAt = c.getLong(8),
                        updatedAt = c.getLong(9),
                    )
                )
            }
        }
        return out
    }

    /** Nested operations run on the same thread and commit only with the outer transaction. */
    internal fun <T> writeTransaction(block: KnowledgeDatabase.() -> T): T {
        return writableDatabase.transaction(exclusive = false) {
            this@KnowledgeDatabase.block()
        }
    }

    /**
     * 新增或更新角色卡；当 `preserveExistingMemories = true` 且角色已存在时仅更新人设资料列，防止表单旧快照回滚并发提炼的新记忆。
     */
    fun upsertCharacter(card: CharacterCard, preserveExistingMemories: Boolean = false) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            val cv = ContentValues().apply {
                put("id", card.id)
                put("name", card.name.trim())
                put("aliases_json", encodeStringList(card.aliases))
                put("avatar_preset", card.avatarPreset.key)
                put("avatar_uri", card.avatarUri)
                put("personality", card.personality.trim())
                put("persona", card.persona.trim())
                put("opening_greeting", card.openingGreeting.trim())
                put("created_at", card.createdAt)
                put("updated_at", card.updatedAt)
            }
            // A profile edit must not replay an old memory list over the current database.
            if (preserveExistingMemories && db.update("characters", cv, "id = ?", arrayOf(card.id)) == 1) {
                return@transaction
            }
            check(db.insertWithOnConflict("characters", null, cv, SQLiteDatabase.CONFLICT_REPLACE) != -1L)

            val existingMemIds = HashSet<String>()
            db.rawQuery("SELECT id FROM character_memories WHERE character_id = ?", arrayOf(card.id)).use { c ->
                while (c.moveToNext()) c.getString(0)?.let { existingMemIds.add(it) }
            }
            val keepIds = card.memories.map { it.id }.toHashSet()
            for (removedId in existingMemIds - keepIds) {
                db.delete("character_memories", "id = ?", arrayOf(removedId))
                deactivateEntityInTx(db, KIND_MEMORY, removedId)
            }
            for (mem in MemorySlotPolicy.forSnapshot(card.memories)) {
                upsertMemoryInTx(db, mem.copy(characterId = card.id))
            }
        }
    }

    /** 在同一事务内校验角色快照与槽位策略无并发漂移后，批量写入大模型自动提炼的角色记忆。 */
    fun applyExtractedMemories(snapshot: CharacterCard, changes: List<CharacterMemoryEntry>) {
        if (changes.isEmpty()) return
        val db = writableDatabase
        db.transaction(exclusive = false) {
            val current = readMemories(db, snapshot.id)[snapshot.id].orEmpty()
            check(MemorySlotPolicy.canApplyExtractedMemories(snapshot, current, changes)) {
                "角色记忆已变化，请重新提炼"
            }
            val updated = db.update("characters", ContentValues().apply { put("updated_at", System.currentTimeMillis()) },
                "id = ? AND updated_at = ?", arrayOf(snapshot.id, snapshot.updatedAt.toString()))
            check(updated == 1) { "角色已变化，请重新提炼" }
            for (mem in changes) upsertMemoryInTx(db, mem)
        }
    }

    /** Compare the exact draft base before slot normalization can replace another memory. */
    internal fun saveMemoryEdit(memory: CharacterMemoryEntry, original: CharacterMemoryEntry?) = writeTransaction {
        val current = readMemories(writableDatabase, memory.characterId)[memory.characterId]
            ?.firstOrNull { it.id == memory.id }
        if (current != original || original?.let { it.characterId != memory.characterId || it.id != memory.id } == true) {
            throw StudioEditConflict()
        }
        // 带实时状态槽位的记忆由专属 activeStateMemories 通道注入；置顶会被召回层排除并按 .take(8) 淘汰，故禁止置顶（FL-36）。
        val pinned = memory.isPinned && MemorySlotPolicy.pinAllowed(memory.slotKey)
        if (current != null && pinned != current.isPinned &&
            memory.copy(isPinned = current.isPinned, updatedAt = current.updatedAt) == current
        ) {
            // Pinning has no effect on slot replacement or full-text indexing.
            val db = writableDatabase
            val cv = ContentValues().apply {
                put("is_pinned", if (pinned) 1 else 0)
                put("updated_at", memory.updatedAt)
            }
            check(db.update("character_memories", cv, "id = ? AND character_id = ?",
                arrayOf(memory.id, memory.characterId)) == 1)
            check(db.update("characters", ContentValues().apply { put("updated_at", memory.updatedAt) },
                "id = ?", arrayOf(memory.characterId)) == 1)
        } else {
            upsertCharacterMemory(if (pinned == memory.isPinned) memory else memory.copy(isPinned = false))
        }
    }

    fun upsertCharacterMemory(memory: CharacterMemoryEntry) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            upsertMemoryInTx(db, memory)
            check(db.update("characters", ContentValues().apply { put("updated_at", System.currentTimeMillis()) },
                "id = ?", arrayOf(memory.characterId)) == 1) { "角色已不存在" }
        }
    }

    private fun upsertMemoryInTx(db: SQLiteDatabase, mem: CharacterMemoryEntry) {
        val foreign = db.rawQuery("SELECT 1 FROM character_memories WHERE id = ? AND character_id != ?",
            arrayOf(mem.id, mem.characterId)).use { it.moveToFirst() }
        check(!foreign) { "记忆归属不一致" }
        val cleanCat = mem.category.trim().ifEmpty { CharacterMemoryEntry.DEFAULT_CATEGORY }
        val cleanSlot = MemorySlotPolicy.normalize(mem.slotKey)
        // Legacy aliases share one active slot. Keep their old text as an ordinary
        // memory when collapsing aliases. Exact slot replacement retains its old semantics.
        if (cleanSlot.isNotEmpty()) {
            val staleIds = mutableListOf<String>()
            val aliases = mutableListOf<String>()
            db.rawQuery(
                "SELECT id, slot_key FROM character_memories WHERE character_id = ? AND slot_key != '' AND id != ?",
                arrayOf(mem.characterId, mem.id),
            ).use { c ->
                while (c.moveToNext()) {
                    val previousKey = c.getString(1)
                    if (!MemorySlotPolicy.matches(previousKey, cleanSlot)) continue
                    // Compare the stored canonical key with the new canonical key. The incoming
                    // model is allowed to use an alias such as `伪装身份`, while the database
                    // stores `当前伪装造型`. Comparing against the raw input would incorrectly
                    // demote every later replacement to an ordinary memory and leak old rows.
                    if (previousKey == cleanSlot) staleIds.add(c.getString(0))
                    else aliases.add(c.getString(0))
                }
            }
            for (id in aliases) {
                check(db.update("character_memories", ContentValues().apply { put("slot_key", "") },
                    "id = ? AND character_id = ?", arrayOf(id, mem.characterId)) == 1)
            }
            for (oldId in staleIds) {
                db.delete("character_memories", "id = ?", arrayOf(oldId))
                deactivateEntityInTx(db, KIND_MEMORY, oldId)
            }
        }
        val cv = ContentValues().apply {
            put("id", mem.id)
            put("character_id", mem.characterId)
            put("content", mem.content.trim())
            put("keywords_json", encodeStringList(mem.keywords))
            put("category", cleanCat)
            put("slot_key", cleanSlot)
            // 实时状态槽位永不以常驻置顶姿态落库，避免与置顶记忆召回通道冲突（FL-36）。
            put("is_pinned", if (mem.isPinned && cleanSlot.isEmpty()) 1 else 0)
            put("source_session_id", mem.sourceSessionId)
            put("created_at", mem.createdAt)
            put("updated_at", mem.updatedAt)
        }
        check(db.insertWithOnConflict("character_memories", null, cv, SQLiteDatabase.CONFLICT_REPLACE) != -1L)
        indexEntityInTx(
            db = db,
            docKind = KIND_MEMORY,
            entityId = mem.id,
            ownerId = mem.characterId,
            rawText = "$cleanCat $cleanSlot ${mem.keywords.joinToString(" ")}\n${mem.content}",
        )
    }

    fun deleteCharacterMemory(memoryId: String, characterId: String) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            check(db.delete("character_memories", "id = ? AND character_id = ?", arrayOf(memoryId, characterId)) == 1) {
                "记忆已移除或角色不符"
            }
            deactivateEntityInTx(db, KIND_MEMORY, memoryId)
        }
    }

    /** 删除角色卡，并在同一事务中停用其全部记忆 FTS 文档、移除专属私聊绑定及收敛所属项目阵容列表。 */
    fun deleteCharacter(characterId: String) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            db.rawQuery("SELECT id FROM character_memories WHERE character_id = ?", arrayOf(characterId)).use { c ->
                while (c.moveToNext()) {
                    c.getString(0)?.let { deactivateEntityInTx(db, KIND_MEMORY, it) }
                }
            }
            db.delete("character_memories", "character_id = ?", arrayOf(characterId))
            db.delete("session_creation_bindings", "character_id = ? AND mode = ?",
                arrayOf(characterId, SessionRoleMode.CHARACTER_CHAT.key))
            for (group in loadAllCreationGroups()) {
                if (characterId in group.characterIds) {
                    upsertCreationGroup(group.afterCardRemoval(setOf(characterId)).copy(updatedAt = System.currentTimeMillis()))
                }
            }
            db.delete("characters", "id = ?", arrayOf(characterId))
        }
    }

    // MARK: - Creation Groups & Worldbook CRUD

    fun loadAllCreationGroups(): List<CreationGroup> {
        val out = mutableListOf<CreationGroup>()
        readableDatabase.rawQuery(
            "SELECT id, name, description, character_ids_json, created_at, updated_at FROM creation_groups ORDER BY updated_at DESC",
            null,
        ).use { c ->
            while (c.moveToNext()) {
                out.add(
                    CreationGroup(
                        id = c.getString(0),
                        name = c.getString(1).orEmpty(),
                        description = c.getString(2).orEmpty(),
                        characterIds = decodeStringList(c.getString(3)),
                        createdAt = c.getLong(4),
                        updatedAt = c.getLong(5),
                    )
                )
            }
        }
        return out
    }

    fun upsertCreationGroup(group: CreationGroup) {
        val cv = ContentValues().apply {
            put("id", group.id)
            put("name", group.name.trim())
            put("description", group.description.trim())
            put("character_ids_json", encodeStringList(group.characterIds.distinct()))
            put("created_at", group.createdAt)
            put("updated_at", group.updatedAt)
        }
        check(writableDatabase.insertWithOnConflict("creation_groups", null, cv, SQLiteDatabase.CONFLICT_REPLACE) != -1L)
    }

    fun deleteCreationGroup(groupId: String) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            db.rawQuery("SELECT id FROM worldbook_entries WHERE group_id = ?", arrayOf(groupId)).use { c ->
                while (c.moveToNext()) {
                    c.getString(0)?.let { deactivateEntityInTx(db, KIND_LORE, it) }
                }
            }
            db.delete("worldbook_entries", "group_id = ?", arrayOf(groupId))
            db.delete("session_creation_bindings", "group_id = ?", arrayOf(groupId))
            db.delete("creation_groups", "id = ?", arrayOf(groupId))
        }
    }

    fun loadAllWorldbookEntriesByGroup(): Map<String, List<WorldbookEntry>> = readLore(null)

    private fun readLore(entryId: String?): Map<String, List<WorldbookEntry>> {
        val map = LinkedHashMap<String, MutableList<WorldbookEntry>>()
        val filter = if (entryId == null) "" else " WHERE id = ?"
        readableDatabase.rawQuery(
            "SELECT id, group_id, title, category, content, keywords_json, activation_mode, visibility_scope, allowed_character_ids_json, priority, enabled, created_at, updated_at FROM worldbook_entries$filter ORDER BY priority DESC, updated_at DESC",
            entryId?.let { arrayOf(it) },
        ).use { c ->
            while (c.moveToNext()) {
                val gid = c.getString(1) ?: continue
                map.getOrPut(gid) { mutableListOf() }.add(
                    WorldbookEntry(
                        id = c.getString(0),
                        groupId = gid,
                        title = c.getString(2).orEmpty(),
                        category = c.getString(3).orEmpty(),
                        content = c.getString(4).orEmpty(),
                        keywords = decodeStringList(c.getString(5)),
                        activationMode = LoreActivationMode.fromKey(c.getString(6)),
                        visibilityScope = LoreVisibilityScope.fromKey(c.getString(7)),
                        allowedCharacterIds = decodeStringList(c.getString(8)),
                        priority = c.getInt(9),
                        enabled = c.getInt(10) != 0,
                        createdAt = c.getLong(11),
                        updatedAt = c.getLong(12),
                    )
                )
            }
        }
        return map
    }

    internal fun saveLoreEdit(entry: WorldbookEntry, original: WorldbookEntry?) = writeTransaction {
        val current = readLore(entry.id).values.firstOrNull()?.firstOrNull()
        if (current != original || (current != null && current.groupId != entry.groupId)) throw StudioEditConflict()
        upsertWorldbookEntry(entry)
    }

    fun upsertWorldbookEntry(entry: WorldbookEntry) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            val changed = db.update(
                "creation_groups", ContentValues().apply { put("updated_at", System.currentTimeMillis()) },
                "id = ?", arrayOf(entry.groupId),
            )
            check(changed == 1) { "项目已不存在" }
            upsertWorldbookInTx(db, entry)
        }
    }

    private fun upsertWorldbookInTx(db: SQLiteDatabase, entry: WorldbookEntry) {
        val foreign = db.rawQuery(
            "SELECT 1 FROM worldbook_entries WHERE id = ? AND group_id != ?",
            arrayOf(entry.id, entry.groupId),
        ).use { it.moveToFirst() }
        check(!foreign) { "词条归属不一致" }
        val cv = ContentValues().apply {
            put("id", entry.id)
            put("group_id", entry.groupId)
            put("title", entry.title.trim())
            put("category", entry.category.trim().ifEmpty { "设定" })
            put("content", entry.content.trim())
            put("keywords_json", encodeStringList(entry.keywords))
            put("activation_mode", entry.activationMode.key)
            put("visibility_scope", entry.visibilityScope.key)
            put("allowed_character_ids_json", encodeStringList(entry.allowedCharacterIds))
            put("priority", entry.priority)
            put("enabled", if (entry.enabled) 1 else 0)
            put("created_at", entry.createdAt)
            put("updated_at", entry.updatedAt)
        }
        check(db.insertWithOnConflict("worldbook_entries", null, cv, SQLiteDatabase.CONFLICT_REPLACE) != -1L)
        if (entry.enabled) {
            indexEntityInTx(
                db = db,
                docKind = KIND_LORE,
                entityId = entry.id,
                ownerId = entry.groupId,
                rawText = "${entry.title} ${entry.category} ${entry.keywords.joinToString(" ")}\n${entry.content}",
            )
        } else {
            deactivateEntityInTx(db, KIND_LORE, entry.id)
        }
    }

    fun deleteWorldbookEntry(entryId: String, groupId: String) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            check(db.delete("worldbook_entries", "id = ? AND group_id = ?", arrayOf(entryId, groupId)) == 1) {
                "词条已移除或项目不符"
            }
            deactivateEntityInTx(db, KIND_LORE, entryId)
        }
    }

    // MARK: - Session Bindings & Character Invocation Records

    fun loadAllSessionBindings(): Map<String, SessionCreationBinding> = queryBindings(null)

    internal fun loadSessionBindings(ids: Collection<String>): Map<String, SessionCreationBinding> = buildMap {
        for (slice in ids.asSequence().chunked(400)) putAll(queryBindings(slice))
    }

    private fun queryBindings(ids: List<String>?): Map<String, SessionCreationBinding> {
        val out = HashMap<String, SessionCreationBinding>()
        val filter = if (ids == null) "" else " WHERE session_id IN (${ids.joinToString(",") { "?" }})"
        readableDatabase.rawQuery(
            "SELECT session_id, mode, group_id, character_id, created_at FROM session_creation_bindings$filter",
            ids?.toTypedArray(),
        ).use { c ->
            while (c.moveToNext()) {
                val sid = c.getString(0) ?: continue
                out[sid] = SessionCreationBinding(
                    sessionId = sid,
                    mode = SessionRoleMode.fromKey(c.getString(1)),
                    groupId = c.getString(2)?.takeIf { it.isNotBlank() },
                    characterId = c.getString(3)?.takeIf { it.isNotBlank() },
                    createdAt = c.getLong(4),
                )
            }
        }
        return out
    }

    fun saveSessionBinding(binding: SessionCreationBinding) {
        val cv = ContentValues().apply {
            put("session_id", binding.sessionId)
            put("mode", binding.mode.key)
            put("group_id", binding.groupId)
            put("character_id", binding.characterId)
            put("created_at", binding.createdAt)
        }
        check(writableDatabase.insertWithOnConflict("session_creation_bindings", null, cv, SQLiteDatabase.CONFLICT_REPLACE) != -1L)
    }

    /** Read on the session writer. Both scans seek their own index. The journal deduplicates overlaps. */
    internal fun historyIdPages(characterId: String? = null): Sequence<List<String>> {
        val db = readableDatabase
        val bindings = "SELECT session_id FROM session_creation_bindings WHERE session_id IS NOT NULL"
        if (characterId != null) return db.cleanupPages(
            "$bindings AND character_id=? AND mode=?", "session_id",
            listOf(characterId, SessionRoleMode.CHARACTER_CHAT.key),
        )
        return db.cleanupPages(bindings, "session_id") + db.cleanupPages(
            "SELECT DISTINCT session_id FROM message_character_calls WHERE session_id IS NOT NULL", "session_id",
        )
    }

    /** Compatibility helpers for callers explicitly requesting a small inventory. */
    internal fun characterChatIds(characterId: String): Set<String> = historyIdPages(characterId).flatten().toSet()
    fun historySessionIds(): Set<String> = historyIdPages().flatten().toSet()

    fun deleteSessionBindings(sessionIds: Collection<String>) {
        if (sessionIds.isEmpty()) return
        val db = writableDatabase
        db.transaction(exclusive = false) {
            for (batch in sessionIds.asSequence().chunked(400)) {
                val where = "session_id IN (" + batch.joinToString(",") { "?" } + ")"
                val args = batch.toTypedArray()
                db.delete("session_creation_bindings", where, args)
                db.delete("message_character_calls", where, args)
            }
        }
    }

    fun loadCharacterCallsForSession(sessionId: String): Map<String, List<CharacterInvocationRecord>> {
        val byMsg = LinkedHashMap<String, MutableList<CharacterInvocationRecord>>()
        readableDatabase.rawQuery(
            "SELECT id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri, injected_knowledge, prompt_to_character, character_reply, recalled_memories_used, triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at FROM message_character_calls WHERE session_id = ? ORDER BY seq_order ASC, created_at ASC",
            arrayOf(sessionId),
        ).use { c ->
            while (c.moveToNext()) {
                val mid = c.getString(2) ?: continue
                byMsg.getOrPut(mid) { mutableListOf() }.add(
                    CharacterInvocationRecord(
                        id = c.getString(0),
                        sessionId = c.getString(1),
                        assistantMessageId = mid,
                        characterId = c.getString(3),
                        characterName = c.getString(4).orEmpty(),
                        avatarPreset = CharacterAvatarPreset.fromKey(c.getString(5)),
                        avatarUri = c.getString(6)?.takeIf { it.isNotBlank() },
                        injectedKnowledge = c.getString(7).orEmpty(),
                        promptToCharacter = c.getString(8).orEmpty(),
                        characterReply = c.getString(9).orEmpty(),
                        recalledMemoriesUsed = c.getInt(10),
                        triggeredLoreTitles = decodeStringList(c.getString(11)),
                        status = CharacterCallStatus.fromKey(c.getString(12)),
                        elapsedMs = if (c.isNull(13)) null else c.getLong(13),
                        seqOrder = c.getInt(14),
                        createdAt = c.getLong(15),
                    )
                )
            }
        }
        return byMsg
    }

    fun upsertCharacterCall(record: CharacterInvocationRecord) {
        val cv = ContentValues().apply {
            put("id", record.id)
            put("session_id", record.sessionId)
            put("assistant_message_id", record.assistantMessageId)
            put("character_id", record.characterId)
            put("character_name", record.characterName)
            put("avatar_preset", record.avatarPreset.key)
            put("avatar_uri", record.avatarUri)
            put("injected_knowledge", record.injectedKnowledge)
            put("prompt_to_character", record.promptToCharacter)
            put("character_reply", record.characterReply)
            put("recalled_memories_used", record.recalledMemoriesUsed)
            put("triggered_lore_titles_json", encodeStringList(record.triggeredLoreTitles))
            put("status", record.status.key)
            if (record.elapsedMs != null) put("elapsed_ms", record.elapsedMs) else putNull("elapsed_ms")
            put("seq_order", record.seqOrder)
            put("created_at", record.createdAt)
        }
        check(writableDatabase.insertWithOnConflict("message_character_calls", null, cv, SQLiteDatabase.CONFLICT_REPLACE) != -1L)
    }

    // MARK: - 3-Tier Lightweight Local Knowledge Engine (<2ms, FTS4 + Lorebook + Information Fog)

    /** 执行三层本地知识检索（常驻设定 + 关键词触发 + FTS4 候选召回 + 信息迷雾过滤），控制在 [maxTokenBudget] 预算内。 */
    fun retrieveKnowledge(
        queryText: String,
        recentContextText: String = "",
        groupEntries: List<WorldbookEntry> = emptyList(),
        forCharacter: CharacterCard? = null,
        maxTokenBudget: Int = 2_800,
    ): KnowledgeRetrievalResult = KnowledgeRetrieval.retrieveKnowledge(
        queryText, recentContextText, groupEntries, forCharacter, maxTokenBudget, ::queryFtsCandidates,
    )

    /** 按项目与角色拥有者独立配额（各自最多 96 条候选）查询 `knowledge_fts` 倒排索引，防止大项目挤占角色个人记忆召回名额。 */
    internal fun queryFtsCandidates(
        rawQueryText: String,
        groupIds: Set<String>,
        characterId: String?,
    ): Pair<Set<String>, Set<String>> {
        if (groupIds.isEmpty() && characterId == null) return emptySet<String>() to emptySet()
        val ftsTokens = LinkedHashSet<String>()
        val tokStr = SearchTokenizer.tokenizeForIndex(if (rawQueryText.length > 300) rawQueryText.take(300) else rawQueryText)
        for (piece in tokStr.split(' ')) {
            if (piece.length >= 2 && piece !in KnowledgeRetrieval.STOP_WORDS && ftsTokens.size < 12) {
                ftsTokens.add(piece)
            }
        }
        if (ftsTokens.isEmpty()) return emptySet<String>() to emptySet()
        val matchExpr = ftsTokens.joinToString(" OR ")
        val loreHits = HashSet<String>()
        val memHits = HashSet<String>()
        // Independent budgets. A busy project or an unrelated character never consumes
        // the candidates of another owner, including when the same card spans projects.
        fun queryOwner(kind: String, ownerId: String, hits: MutableSet<String>) {
            try {
                readableDatabase.rawQuery(
                    """
                    SELECT d.entity_id
                    FROM knowledge_fts f JOIN knowledge_fts_docs d ON d.doc_id = f.docid
                    WHERE f.tokens MATCH ? AND d.active = 1 AND d.doc_kind = ? AND d.owner_id = ?
                    ORDER BY d.doc_id DESC LIMIT 96
                    """.trimIndent(),
                    arrayOf(matchExpr, kind, ownerId),
                ).use { cursor ->
                    while (cursor.moveToNext()) cursor.getString(0)?.let(hits::add)
                }
            } catch (_: android.database.sqlite.SQLiteException) {
                // The text ranker remains authoritative if FTS is rebuilding or unavailable.
            }
        }
        for (id in groupIds) queryOwner(KIND_LORE, id, loreHits)
        if (characterId != null) queryOwner(KIND_MEMORY, characterId, memHits)
        return loreHits to memHits
    }

    /** 在单一事务内构建去重重映射计划并原子导入 `.nuwa.json` 工坊包（角色卡、项目组与世界书词条）。 */
    fun importStudioPackage(payload: StudioPackagePayload, overrideGroupId: String? = null) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            val plan = StudioImportPlan.build(
                payload, overrideGroupId ?: payload.targetGroupId, loadAllCharacters(),
                loadAllCreationGroups(), loadAllWorldbookEntriesByGroup().values.flatten(),
            )
            for (card in plan.characters) upsertCharacter(card)
            for (group in plan.groups) upsertCreationGroup(group)
            for (entry in plan.entries) upsertWorldbookInTx(db, entry)
        }
    }

    internal data class UpgradeColumnSpec(
        val table: String,
        val column: String,
        val definition: String,
    )

    companion object {
        const val DB_NAME = "nuwa_knowledge.db"
        private const val DB_VERSION = 3
        private const val KIND_LORE = "lore"
        private const val KIND_MEMORY = "memory"

        internal val SCHEMA_TABLE_STATEMENTS: List<String> = listOf(
            """
            CREATE TABLE IF NOT EXISTS characters (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                aliases_json TEXT NOT NULL DEFAULT '[]',
                avatar_preset TEXT NOT NULL DEFAULT 'ink_sword',
                avatar_uri TEXT,
                personality TEXT NOT NULL,
                persona TEXT NOT NULL,
                opening_greeting TEXT NOT NULL DEFAULT '',
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """.trimIndent(),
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
            """.trimIndent(),
            """
            CREATE TABLE IF NOT EXISTS creation_groups (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                character_ids_json TEXT NOT NULL DEFAULT '[]',
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """.trimIndent(),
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
            """.trimIndent(),
            """
            CREATE TABLE IF NOT EXISTS session_creation_bindings (
                session_id TEXT PRIMARY KEY,
                mode TEXT NOT NULL,
                group_id TEXT,
                character_id TEXT,
                created_at INTEGER NOT NULL
            )
            """.trimIndent(),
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
            """.trimIndent(),
            """
            CREATE TABLE IF NOT EXISTS knowledge_fts_docs (
                doc_id INTEGER PRIMARY KEY AUTOINCREMENT,
                doc_kind TEXT NOT NULL,
                entity_id TEXT NOT NULL,
                owner_id TEXT NOT NULL,
                active INTEGER NOT NULL DEFAULT 1
            )
            """.trimIndent(),
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS knowledge_fts USING fts4(
                tokens,
                content="",
                tokenize=simple,
                order=desc
            )
            """.trimIndent(),
        )

        internal val UPGRADE_COLUMN_SPECS: List<UpgradeColumnSpec> = listOf(
            UpgradeColumnSpec("characters", "opening_greeting", "TEXT NOT NULL DEFAULT ''"),
            UpgradeColumnSpec("character_memories", "category", "TEXT NOT NULL DEFAULT '事件'"),
            UpgradeColumnSpec("character_memories", "slot_key", "TEXT NOT NULL DEFAULT ''"),
        )

        internal val SCHEMA_INDEX_STATEMENTS: List<String> = listOf(
            "CREATE INDEX IF NOT EXISTS idx_char_mem_cid ON character_memories(character_id, updated_at DESC)",
            "CREATE INDEX IF NOT EXISTS idx_char_mem_slot ON character_memories(character_id, slot_key)",
            "CREATE INDEX IF NOT EXISTS idx_worldbook_gid ON worldbook_entries(group_id, priority DESC)",
            "CREATE INDEX IF NOT EXISTS idx_char_calls_session ON message_character_calls(session_id, seq_order ASC)",
            "CREATE INDEX IF NOT EXISTS idx_kfts_entity ON knowledge_fts_docs(doc_kind, entity_id) WHERE active = 1",
        )

        internal fun planMissingColumnMigrations(
            existingColumnsByTable: Map<String, Set<String>>,
        ): List<String> {
            val sqls = ArrayList<String>()
            for (spec in UPGRADE_COLUMN_SPECS) {
                val existing = existingColumnsByTable[spec.table].orEmpty()
                if (existing.none { it.equals(spec.column, ignoreCase = true) }) {
                    sqls.add("ALTER TABLE ${spec.table} ADD COLUMN ${spec.column} ${spec.definition}")
                }
            }
            return sqls
        }

        fun encodeStringList(list: List<String>): String {
            val arr = JSONArray()
            list.map { it.trim() }.filter { it.isNotEmpty() }.distinct().forEach { arr.put(it) }
            return arr.toString()
        }

        fun decodeStringList(json: String?): List<String> {
            if (json.isNullOrBlank()) return emptyList()
            return runCatching {
                val arr = JSONArray(json)
                List(arr.length()) { arr.optNullableString(it)?.trim().orEmpty() }.filter { it.isNotEmpty() }
            }.getOrDefault(emptyList())
        }
    }
}
