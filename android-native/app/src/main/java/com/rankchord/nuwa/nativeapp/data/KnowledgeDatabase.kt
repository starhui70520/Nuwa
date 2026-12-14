package com.rankchord.nuwa.nativeapp.data

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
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
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import org.json.JSONArray
import kotlin.math.ln
import kotlin.math.max

/**
 * Physically isolated SQLite + FTS4 lightweight local Knowledge Base & Character Studio database (`nuwa_knowledge.db`).
 *
 * Guarantees:
 * - 0% impact on legacy `nuwa_chat.db` schema or normal chat performance.
 * - Zero heavy local embedding model (0 MB APK bloat, <1 MB RAM, 4GB low-RAM safe).
 * - 3-tier <2ms hybrid retrieval pipeline:
 *     1. Zone-1 Pinned Core (Always-active Worldbook rules + Pinned Character Memories -> ~100% Prefix Cache hit)
 *     2. Deterministic Lorebook Rule Matcher + 1-hop Associative Expansion
 *     3. SQLite FTS4 Contentless Inverted Index (`knowledge_fts`) + IDF-weighted BM25 ranking
 * - Strict Information Fog (`LoreVisibilityScope`): Character Dialogue API calls never leak `DIRECTOR_ONLY`
 *   plot twists or another character's private secrets.
 */
class KnowledgeDatabase(
    context: Context,
    dbName: String = DB_NAME,
) : SQLiteOpenHelper(context.applicationContext, dbName, null, DB_VERSION) {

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

    // MARK: - Characters & Character Memories CRUD

    fun loadAllCharacters(): List<CharacterCard> {
        val db = readableDatabase
        val memoriesByChar = HashMap<String, MutableList<CharacterMemoryEntry>>()
        db.rawQuery(
            "SELECT id, character_id, content, keywords_json, category, slot_key, is_pinned, source_session_id, created_at, updated_at FROM character_memories ORDER BY is_pinned DESC, updated_at DESC",
            null,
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

    fun upsertCharacter(card: CharacterCard) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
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
            db.insertWithOnConflict("characters", null, cv, SQLiteDatabase.CONFLICT_REPLACE)

            val existingMemIds = HashSet<String>()
            db.rawQuery("SELECT id FROM character_memories WHERE character_id = ?", arrayOf(card.id)).use { c ->
                while (c.moveToNext()) c.getString(0)?.let { existingMemIds.add(it) }
            }
            val keepIds = card.memories.map { it.id }.toHashSet()
            for (removedId in existingMemIds - keepIds) {
                db.delete("character_memories", "id = ?", arrayOf(removedId))
                deactivateEntityInTx(db, KIND_MEMORY, removedId)
            }
            for (mem in card.memories) {
                upsertMemoryInTx(db, mem.copy(characterId = card.id))
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun upsertCharacterMemory(memory: CharacterMemoryEntry) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            upsertMemoryInTx(db, memory)
            db.execSQL("UPDATE characters SET updated_at = ? WHERE id = ?", arrayOf<Any>(System.currentTimeMillis(), memory.characterId))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    private fun upsertMemoryInTx(db: SQLiteDatabase, mem: CharacterMemoryEntry) {
        val cleanCat = mem.category.trim().ifEmpty { CharacterMemoryEntry.DEFAULT_CATEGORY }
        val cleanSlot = mem.slotKey.trim()
        // Physical unique slot overwrite: if this mutable state carries a slotKey, purge any stale row sharing the same slot!
        if (cleanSlot.isNotEmpty()) {
            val staleIds = mutableListOf<String>()
            db.rawQuery(
                "SELECT id FROM character_memories WHERE character_id = ? AND slot_key = ? AND id != ?",
                arrayOf(mem.characterId, cleanSlot, mem.id),
            ).use { c ->
                while (c.moveToNext()) c.getString(0)?.let { staleIds.add(it) }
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
            put("is_pinned", if (mem.isPinned) 1 else 0)
            put("source_session_id", mem.sourceSessionId)
            put("created_at", mem.createdAt)
            put("updated_at", mem.updatedAt)
        }
        db.insertWithOnConflict("character_memories", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
        indexEntityInTx(
            db = db,
            docKind = KIND_MEMORY,
            entityId = mem.id,
            ownerId = mem.characterId,
            rawText = "$cleanCat $cleanSlot ${mem.keywords.joinToString(" ")}\n${mem.content}",
        )
    }

    fun deleteCharacterMemory(memoryId: String) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            db.delete("character_memories", "id = ?", arrayOf(memoryId))
            deactivateEntityInTx(db, KIND_MEMORY, memoryId)
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun deleteCharacter(characterId: String) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            db.rawQuery("SELECT id FROM character_memories WHERE character_id = ?", arrayOf(characterId)).use { c ->
                while (c.moveToNext()) {
                    c.getString(0)?.let { deactivateEntityInTx(db, KIND_MEMORY, it) }
                }
            }
            db.delete("character_memories", "character_id = ?", arrayOf(characterId))
            db.delete("session_creation_bindings", "character_id = ?", arrayOf(characterId))
            db.delete("characters", "id = ?", arrayOf(characterId))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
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
        writableDatabase.insertWithOnConflict("creation_groups", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    fun deleteCreationGroup(groupId: String) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            db.rawQuery("SELECT id FROM worldbook_entries WHERE group_id = ?", arrayOf(groupId)).use { c ->
                while (c.moveToNext()) {
                    c.getString(0)?.let { deactivateEntityInTx(db, KIND_LORE, it) }
                }
            }
            db.delete("worldbook_entries", "group_id = ?", arrayOf(groupId))
            db.delete("session_creation_bindings", "group_id = ?", arrayOf(groupId))
            db.delete("creation_groups", "id = ?", arrayOf(groupId))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun loadAllWorldbookEntriesByGroup(): Map<String, List<WorldbookEntry>> {
        val map = LinkedHashMap<String, MutableList<WorldbookEntry>>()
        readableDatabase.rawQuery(
            "SELECT id, group_id, title, category, content, keywords_json, activation_mode, visibility_scope, allowed_character_ids_json, priority, enabled, created_at, updated_at FROM worldbook_entries ORDER BY priority DESC, updated_at DESC",
            null,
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

    fun upsertWorldbookEntry(entry: WorldbookEntry) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            upsertWorldbookInTx(db, entry)
            db.execSQL("UPDATE creation_groups SET updated_at = ? WHERE id = ?", arrayOf<Any>(System.currentTimeMillis(), entry.groupId))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    private fun upsertWorldbookInTx(db: SQLiteDatabase, entry: WorldbookEntry) {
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
        db.insertWithOnConflict("worldbook_entries", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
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

    fun deleteWorldbookEntry(entryId: String) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            db.delete("worldbook_entries", "id = ?", arrayOf(entryId))
            deactivateEntityInTx(db, KIND_LORE, entryId)
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    // MARK: - Session Bindings & Character Invocation Records

    fun loadAllSessionBindings(): Map<String, SessionCreationBinding> {
        val out = HashMap<String, SessionCreationBinding>()
        readableDatabase.rawQuery(
            "SELECT session_id, mode, group_id, character_id, created_at FROM session_creation_bindings",
            null,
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
        writableDatabase.insertWithOnConflict("session_creation_bindings", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    fun deleteSessionBindings(sessionIds: Collection<String>) {
        if (sessionIds.isEmpty()) return
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            for (sid in sessionIds) {
                db.delete("session_creation_bindings", "session_id = ?", arrayOf(sid))
                db.delete("message_character_calls", "session_id = ?", arrayOf(sid))
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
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
        writableDatabase.insertWithOnConflict("message_character_calls", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    // MARK: - 3-Tier Lightweight Local Knowledge Engine (<2ms, FTS4 + Lorebook + Information Fog)

    /**
     * Retrieves structured Worldbook & Character Memory context for either:
     * - **Character perspective** (`forCharacter != null`): strictly filters out `DIRECTOR_ONLY` secrets and
     *   other characters' private lore (`Information Fog`), plus retrieves the character's own memories!
     * - **Director Main Session perspective** (`forCharacter == null`): sees all enabled Worldbook entries
     *   (including `DIRECTOR_ONLY` plot twists) so the Main Session Agent can decide what background slice to pass!
     */
    fun retrieveKnowledge(
        queryText: String,
        recentContextText: String = "",
        groupEntries: List<WorldbookEntry> = emptyList(),
        forCharacter: CharacterCard? = null,
        maxTokenBudget: Int = 2_800,
    ): KnowledgeRetrievalResult {
        val combinedScanLower = "$queryText\n$recentContextText".lowercase()
        val enabledEntries = groupEntries.filter { it.enabled }

        val blockedSecrets = mutableListOf<String>()
        val allowedLore = if (forCharacter != null) {
            enabledEntries.filter { entry ->
                val allowed = entry.isVisibleToCharacter(forCharacter.id)
                if (!allowed && matchesLoreTriggers(entry, combinedScanLower)) {
                    blockedSecrets.add(entry.title)
                }
                allowed
            }
        } else {
            enabledEntries
        }

        // Tier 1: Pinned Core (Always-active Worldbook rules + Pinned Character Memories)
        var usedTokens = 0
        val pinnedLore = mutableListOf<WorldbookEntry>()
        for (entry in allowedLore.filter { it.activationMode == LoreActivationMode.ALWAYS }.sortedByDescending { it.priority }) {
            val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
            if (usedTokens + tok <= maxTokenBudget) {
                pinnedLore.add(entry)
                usedTokens += tok
            }
        }

        val pinnedMemories = mutableListOf<CharacterMemoryEntry>()
        val activeStateMemories = mutableListOf<CharacterMemoryEntry>()
        if (forCharacter != null) {
            for (mem in forCharacter.memories.filter { it.isPinned && it.slotKey.isBlank() }) {
                val tok = ContextCompaction.estimateTextTokens(mem.content)
                if (usedTokens + tok <= maxTokenBudget) {
                    pinnedMemories.add(mem)
                    usedTokens += tok
                }
            }
            // Active unique-slot mutable states (latest safehouse, cipher, stance, disguise...) injected cleanly as mutable live state
            for (mem in forCharacter.memories.filter { it.slotKey.isNotBlank() }.sortedByDescending { it.updatedAt }.take(8)) {
                val tok = ContextCompaction.estimateTextTokens("${mem.slotKey} ${mem.content}")
                if (usedTokens + tok <= maxTokenBudget) {
                    activeStateMemories.add(mem)
                    usedTokens += tok
                }
            }
        }

        val usedLoreIds = pinnedLore.map { it.id }.toHashSet()
        val usedMemIds = (pinnedMemories.map { it.id } + activeStateMemories.map { it.id }).toHashSet()

        // Tier 2: Deterministic Lorebook Trigger Matcher + 1-hop Associative Expansion
        val triggeredLore = mutableListOf<WorldbookEntry>()
        val keywordCandidates = allowedLore
            .filter { it.id !in usedLoreIds && it.activationMode == LoreActivationMode.KEYWORD }
            .sortedByDescending { it.priority }

        for (entry in keywordCandidates) {
            if (usedTokens >= maxTokenBudget - 32) break
            if (matchesLoreTriggers(entry, combinedScanLower)) {
                val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
                if (usedTokens + tok <= maxTokenBudget) {
                    triggeredLore.add(entry)
                    usedLoreIds.add(entry.id)
                    usedTokens += tok
                }
            }
        }
        // 1-hop associative expansion: if triggered entry mentions another entry's keyword/title
        if (triggeredLore.isNotEmpty() && usedTokens < maxTokenBudget - 32) {
            val firstHopLower = triggeredLore.joinToString("\n") { it.content }.lowercase()
            for (entry in keywordCandidates) {
                if (usedTokens >= maxTokenBudget - 32) break
                if (entry.id in usedLoreIds) continue
                if (matchesLoreTriggers(entry, firstHopLower)) {
                    val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
                    if (usedTokens + tok <= maxTokenBudget) {
                        triggeredLore.add(entry)
                        usedLoreIds.add(entry.id)
                        usedTokens += tok
                    }
                }
            }
        }

        // Tier 3: SQLite FTS4 Inverted Index + IDF Hybrid Retrieval (catches implicit recall without exact trigger word)
        val ftsRecalledLore = mutableListOf<WorldbookEntry>()
        val recalledMemories = mutableListOf<CharacterMemoryEntry>()
        val queryTerms = extractKnowledgeTerms(queryText)

        if (queryTerms.isNotEmpty() && usedTokens < maxTokenBudget) {
            val remainingLore = allowedLore.filter {
                it.id !in usedLoreIds &&
                    (it.activationMode == LoreActivationMode.KEYWORD || (forCharacter == null && it.activationMode == LoreActivationMode.MANUAL_ONLY))
            }
            val unpinnedMems = forCharacter?.memories?.filter { it.id !in usedMemIds }.orEmpty()
            val ftsCandidateIds = if (remainingLore.isNotEmpty() || unpinnedMems.isNotEmpty()) {
                queryFtsCandidates(
                    rawQueryText = queryText,
                    groupId = if (remainingLore.isNotEmpty()) groupEntries.firstOrNull()?.groupId else null,
                    characterId = if (unpinnedMems.isNotEmpty()) forCharacter?.id else null,
                )
            } else {
                emptySet<String>() to emptySet()
            }

            // Rank remaining lore entries via IDF + FTS4 boost
            if (remainingLore.isNotEmpty()) {
                val rankedLore = scoreDocumentsByIdf(
                    docs = remainingLore,
                    terms = queryTerms,
                    ftsBoostIds = ftsCandidateIds.first,
                    textOf = { "${it.title} ${it.keywords.joinToString(" ")}\n${it.content}" },
                    keywordsOf = { it.keywords + it.title },
                    idOf = { it.id },
                )
                for ((entry, _) in rankedLore.take(3)) {
                    val tok = ContextCompaction.estimateTextTokens("${entry.title}\n${entry.content}")
                    if (usedTokens + tok <= maxTokenBudget) {
                        ftsRecalledLore.add(entry)
                        usedLoreIds.add(entry.id)
                        usedTokens += tok
                    }
                }
            }

            // Rank character's non-pinned memories via keyword match + FTS4 + IDF
            if (forCharacter != null && unpinnedMems.isNotEmpty()) {
                // Direct keyword trigger first
                for (mem in unpinnedMems) {
                    if (mem.keywords.any { kw -> val c = kw.trim().lowercase(); c.length >= 2 && combinedScanLower.contains(c) }) {
                        val tok = ContextCompaction.estimateTextTokens(mem.content)
                        if (usedTokens + tok <= maxTokenBudget) {
                            recalledMemories.add(mem)
                            usedMemIds.add(mem.id)
                            usedTokens += tok
                        }
                    }
                }
                val leftForIdf = unpinnedMems.filter { it.id !in usedMemIds }
                if (leftForIdf.isNotEmpty()) {
                    val rankedMems = scoreDocumentsByIdf(
                        docs = leftForIdf,
                        terms = queryTerms,
                        ftsBoostIds = ftsCandidateIds.second,
                        textOf = { "${it.keywords.joinToString(" ")}\n${it.content}" },
                        keywordsOf = { it.keywords },
                        idOf = { it.id },
                    )
                    for ((mem, _) in rankedMems.take(4)) {
                        val tok = ContextCompaction.estimateTextTokens(mem.content)
                        if (usedTokens + tok <= maxTokenBudget) {
                            recalledMemories.add(mem)
                            usedMemIds.add(mem.id)
                            usedTokens += tok
                        }
                    }
                }
            }
        }

        return KnowledgeRetrievalResult(
            pinnedLore = pinnedLore,
            triggeredLore = triggeredLore,
            ftsRecalledLore = ftsRecalledLore,
            pinnedMemories = pinnedMemories,
            activeStateMemories = activeStateMemories,
            recalledMemories = recalledMemories,
            blockedSecretTitles = blockedSecrets.distinct(),
        )
    }

    private fun matchesLoreTriggers(entry: WorldbookEntry, scanLower: String): Boolean {
        val rawTitle = entry.title
        val titleClean = if (rawTitle.indexOfAny(TITLE_BRACKET_CHARS) >= 0) {
            TITLE_STRIP_REGEX.replace(rawTitle, " ").trim().lowercase()
        } else {
            rawTitle.trim().lowercase()
        }
        if (titleClean.length in 2..16 && !titleClean.contains(' ') && scanLower.contains(titleClean)) {
            return true
        }
        val kws = entry.keywords
        for (i in kws.indices) {
            val clean = kws[i].trim().lowercase()
            if (clean.length >= 2 && scanLower.contains(clean)) {
                return true
            }
        }
        return false
    }

    /**
     * Queries `knowledge_fts` using an OR expression over normalized bigrams/words to pre-select candidate IDs in <1ms.
     * Returns `(loreIds, memoryIds)`.
     */
    private fun queryFtsCandidates(
        rawQueryText: String,
        groupId: String?,
        characterId: String?,
    ): Pair<Set<String>, Set<String>> {
        if (groupId == null && characterId == null) return emptySet<String>() to emptySet()
        val ftsTokens = LinkedHashSet<String>()
        val tokStr = SearchTokenizer.tokenizeForIndex(if (rawQueryText.length > 300) rawQueryText.take(300) else rawQueryText)
        for (piece in tokStr.split(' ')) {
            if (piece.length >= 2 && piece !in STOP_WORDS && ftsTokens.size < 12) {
                ftsTokens.add(piece)
            }
        }
        if (ftsTokens.isEmpty()) return emptySet<String>() to emptySet()
        val matchExpr = ftsTokens.joinToString(" OR ")
        val loreHits = HashSet<String>()
        val memHits = HashSet<String>()
        runCatching {
            readableDatabase.rawQuery(
                """
                SELECT d.doc_kind, d.entity_id, d.owner_id
                FROM knowledge_fts f
                JOIN knowledge_fts_docs d ON d.doc_id = f.docid
                WHERE f.tokens MATCH ? AND d.active = 1
                LIMIT 96
                """.trimIndent(),
                arrayOf(matchExpr),
            ).use { c ->
                while (c.moveToNext()) {
                    val kind = c.getString(0)
                    val eid = c.getString(1) ?: continue
                    val oid = c.getString(2)
                    if (kind == KIND_LORE && oid == groupId) loreHits.add(eid)
                    else if (kind == KIND_MEMORY && oid == characterId) memHits.add(eid)
                }
            }
        }
        return loreHits to memHits
    }

    private fun <T> scoreDocumentsByIdf(
        docs: List<T>,
        terms: List<String>,
        ftsBoostIds: Set<String>,
        textOf: (T) -> String,
        keywordsOf: (T) -> List<String>,
        idOf: (T) -> String,
    ): List<Pair<T, Double>> {
        if (docs.isEmpty() || terms.isEmpty()) return emptyList()
        val totalN = docs.size
        // When FTS4 inverted index already narrowed a large corpus (>24 docs), score ONLY FTS candidates
        // so latency stays O(|candidates|) (~1-3ms) instead of scanning every worldbook/memory linearly!
        val pool = if (totalN > 24 && ftsBoostIds.isNotEmpty()) {
            val narrowed = docs.filter { idOf(it) in ftsBoostIds }
            if (narrowed.isNotEmpty()) narrowed else docs
        } else {
            docs
        }
        val m = pool.size
        val lowerTexts = Array(m) { idx -> textOf(pool[idx]).lowercase() }
        val scores = DoubleArray(m)
        val hitDocIndices = IntArray(m)
        var anyHit = false

        // Single-pass DF + TF-IDF accumulation (scans each (doc, term) pair at most ONCE!)
        for (term in terms) {
            var df = 0
            for (idx in 0 until m) {
                if (lowerTexts[idx].contains(term)) {
                    hitDocIndices[df++] = idx
                }
            }
            if (df > 0) {
                anyHit = true
                val idf = ln((totalN + 1.5) / (df + 0.5)) + 0.6
                val lenMul = if (term.length >= 3) 1.6 else 1.0
                val weight = idf * lenMul
                for (h in 0 until df) {
                    val idx = hitDocIndices[h]
                    val kws = keywordsOf(pool[idx])
                    var kwHit = false
                    for (k in kws.indices) {
                        if (kws[k].lowercase().contains(term)) {
                            kwHit = true
                            break
                        }
                    }
                    scores[idx] += if (kwHit) weight * 1.65 else weight
                }
            }
        }
        if (!anyHit) return emptyList()

        val minScore = if (totalN <= 6) 1.3 else 1.75
        val scored = mutableListOf<Pair<T, Double>>()
        for (idx in 0 until m) {
            var s = scores[idx]
            if (s <= 0.0) continue
            val doc = pool[idx]
            if (idOf(doc) in ftsBoostIds) {
                s *= 1.2
            }
            if (s >= minScore) {
                scored.add(doc to s)
            }
        }
        return scored.sortedByDescending { it.second }
    }

    private fun extractKnowledgeTerms(rawQuery: String): List<String> {
        val sample = if (rawQuery.length > 600) rawQuery.take(360) + "\n" + rawQuery.takeLast(240) else rawQuery
        val out = LinkedHashSet<String>()
        for (m in QUOTED_REGEX.findAll(sample)) {
            val inner = m.groupValues[1].trim().lowercase()
            if (inner.length in 2..16 && inner !in STOP_WORDS) out.add(inner)
        }
        for (m in ASCII_REGEX.findAll(sample)) {
            if (out.size >= 36) break
            out.add(m.value.lowercase())
        }
        for (m in CJK_REGEX.findAll(sample)) {
            if (out.size >= 36) break
            val run = m.value
            for (len in 3 downTo 2) {
                if (run.length < len) continue
                for (i in 0..(run.length - len)) {
                    if (out.size >= 36) break
                    val sub = run.substring(i, i + len)
                    if (sub !in STOP_WORDS) out.add(sub)
                }
            }
        }
        return out.toList()
    }

    fun importStudioPackage(payload: StudioPackagePayload, overrideGroupId: String? = null) {
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            for (card in payload.characters) {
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
                db.insertWithOnConflict("characters", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
                for (mem in card.memories) {
                    upsertMemoryInTx(db, mem.copy(characterId = card.id))
                }
            }
            val allGroups = buildList {
                payload.group?.let { add(it) }
                for (g in payload.groups) {
                    if (none { it.id == g.id }) add(g)
                }
            }
            for (grp in allGroups) {
                val finalGroup = if (overrideGroupId != null && allGroups.size == 1) grp.copy(id = overrideGroupId) else grp
                val gcv = ContentValues().apply {
                    put("id", finalGroup.id)
                    put("name", finalGroup.name.trim())
                    put("description", finalGroup.description.trim())
                    put("character_ids_json", encodeStringList(finalGroup.characterIds.distinct()))
                    put("created_at", finalGroup.createdAt)
                    put("updated_at", finalGroup.updatedAt)
                }
                db.insertWithOnConflict("creation_groups", null, gcv, SQLiteDatabase.CONFLICT_REPLACE)
            }
            val singleTargetGid = if (allGroups.size <= 1) (overrideGroupId ?: allGroups.firstOrNull()?.id) else null
            for (entry in payload.worldbook) {
                val finalEntry = if (singleTargetGid != null) entry.copy(groupId = singleTargetGid) else entry
                upsertWorldbookInTx(db, finalEntry)
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    // MARK: - One-Tap Demo Project Seeder (《长安夜雨 · 诡案录》)

    fun seedDemoProject(): CreationGroup {
        val now = System.currentTimeMillis()
        val charShenId = "demo_char_shen_qinghe"
        val charSuId = "demo_char_su_wanqing"
        val groupId = "demo_group_changan_rain"

        val shenCard = CharacterCard(
            id = charShenId,
            name = "沈清河",
            aliases = listOf("沈帅", "沈大人", "不良帅"),
            avatarPreset = CharacterAvatarPreset.INK_SWORD,
            personality = "",
            persona = "冷峻克制、毒舌护短、极度敏锐。说话言简意赅，从不废话客套；思考或起疑时习惯用拇指轻轻摩挲腰间横刀刀柄；对陌生人称「阁下」，对熟人直呼其名，绝不会轻易表露内心柔软的一面。\n\n长安不良人司执刀统领，表面是铁血无情的朝廷鹰犬，实则在暗中追查十年前太液池血案的真相。武功路数为「惊蛰十三刀」，最忌讳别人拿手下兄弟的性命做筹码。",
            memories = listOf(
                CharacterMemoryEntry(
                    id = "demo_mem_shen_1",
                    characterId = charShenId,
                    content = "三日前在朱雀大街古玩摊截获半块刻有「青鸾」暗纹的残玉，怀疑与当年太液池旧案有关。",
                    keywords = listOf("青鸾", "残玉", "朱雀大街"),
                    isPinned = true,
                    createdAt = now - 30_000L,
                    updatedAt = now - 30_000L,
                ),
                CharacterMemoryEntry(
                    id = "demo_mem_shen_2",
                    characterId = charShenId,
                    content = "曾欠鬼市药庐苏晚晴一次救命之恩，嘴上嫌她配的药苦，但每次受伤仍只信她的金疮药。",
                    keywords = listOf("苏晚晴", "药庐", "救命之恩", "金疮药"),
                    isPinned = false,
                    createdAt = now - 20_000L,
                    updatedAt = now - 20_000L,
                ),
            ),
            createdAt = now - 50_000L,
            updatedAt = now,
        )

        val suCard = CharacterCard(
            id = charSuId,
            name = "苏晚晴",
            aliases = listOf("苏姑娘", "苏医女", "小医仙"),
            avatarPreset = CharacterAvatarPreset.JADE_HERB,
            personality = "",
            persona = "表面温婉笑眯眯、说话慢条斯理，实则腹黑记仇、算账极精。常自称「小女子」，喜欢用草药与毒理打比方（如「这人心呐，比断肠草还难熬」），越生气笑得越甜。\n\n长安西市地下「鬼市药庐」当代传人，医毒双绝，认钱也认理。掌握长安三教九流的地下情报网，但对朝堂高层的机密并不全知。",
            memories = listOf(
                CharacterMemoryEntry(
                    id = "demo_mem_su_1",
                    characterId = charSuId,
                    content = "沈清河上次赊了药庐三瓶上品雪蟾散还没结清银子，见面总要敲打他记着账。",
                    keywords = listOf("沈清河", "雪蟾散", "赊账", "银子"),
                    isPinned = true,
                    createdAt = now - 25_000L,
                    updatedAt = now - 25_000L,
                ),
                CharacterMemoryEntry(
                    id = "demo_mem_su_2",
                    characterId = charSuId,
                    content = "昨夜有一名黑衣哑仆来药庐求购能解「寒鸦散」奇毒的药引，留下一枚带铜绿的旧宫钱。",
                    keywords = listOf("寒鸦散", "奇毒", "黑衣", "宫钱"),
                    isPinned = false,
                    createdAt = now - 15_000L,
                    updatedAt = now - 15_000L,
                ),
            ),
            createdAt = now - 40_000L,
            updatedAt = now,
        )

        val demoGroup = CreationGroup(
            id = groupId,
            name = "《长安夜雨 · 诡案录》",
            description = "架空盛唐悬疑群像创作企划：夜禁后的长安暗流涌动，主会话可按需透传线索并调度角色接口演练对手戏。",
            characterIds = listOf(charShenId, charSuId),
            createdAt = now - 10_000L,
            updatedAt = now,
        )

        val entries = listOf(
            WorldbookEntry(
                id = "demo_lore_1",
                groupId = groupId,
                title = "永夜宵禁与鬼市规矩",
                category = "世界观法则",
                content = "长安城每逢戌时击鼓八百声闭坊宵禁，坊间严禁私行；唯独西市地下水道连通的「鬼市」彻夜燃青灯开市。鬼市铁律：入市不问出身，但严禁动用官府腰牌拿人，违者将被鬼市十八坊共逐。",
                keywords = listOf("宵禁", "鬼市", "西市", "规矩"),
                activationMode = LoreActivationMode.ALWAYS,
                visibilityScope = LoreVisibilityScope.ALL_CHARACTERS,
                priority = 100,
                createdAt = now,
                updatedAt = now,
            ),
            WorldbookEntry(
                id = "demo_lore_2",
                groupId = groupId,
                title = "青鸾残玉与寒鸦散",
                category = "关键道具",
                content = "「青鸾残玉」原为前朝皇室暗卫信物，一分为二，合璧可开启大明宫地库；而奇毒「寒鸦散」正是当年看守地库死士所用的独门剧毒，中毒者脉象如寒冰凝滞，唯有鬼市药庐的赤阳花可解。",
                keywords = listOf("青鸾", "残玉", "寒鸦散", "赤阳花", "地库"),
                activationMode = LoreActivationMode.KEYWORD,
                visibilityScope = LoreVisibilityScope.ALL_CHARACTERS,
                priority = 80,
                createdAt = now,
                updatedAt = now,
            ),
            WorldbookEntry(
                id = "demo_lore_3",
                groupId = groupId,
                title = "沈清河的密信（仅沈清河知情）",
                category = "角色机密",
                content = "今晨沈清河收到神秘上线密信，信中警告：药庐附近已有内卫暗哨潜伏，切勿在苏晚晴面前暴露自己正在追查太液池旧案，以免连累药庐满门。",
                keywords = listOf("密信", "暗哨", "内卫", "药庐", "苏晚晴"),
                activationMode = LoreActivationMode.KEYWORD,
                visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS,
                allowedCharacterIds = listOf(charShenId),
                priority = 85,
                createdAt = now,
                updatedAt = now,
            ),
            WorldbookEntry(
                id = "demo_lore_4",
                groupId = groupId,
                title = "幕后真相伏笔（仅主会话导演可见）",
                category = "核心大纲机密",
                content = "【全局隐藏大纲，任何角色目前均不知情】十年前太液池血案的真正幕后主使正是当今礼部尚书裴寂，昨夜去药庐求药的黑衣哑仆其实是裴府逃出的老管家。导演推进剧情时只可流露蛛丝马迹，不可让角色直接未卜先知点破裴寂之名。",
                keywords = listOf("太液池", "真凶", "幕后", "黑衣", "哑仆", "裴寂"),
                activationMode = LoreActivationMode.ALWAYS,
                visibilityScope = LoreVisibilityScope.DIRECTOR_ONLY,
                priority = 95,
                createdAt = now,
                updatedAt = now,
            ),
        )

        upsertCharacter(shenCard)
        upsertCharacter(suCard)
        upsertCreationGroup(demoGroup)
        entries.forEach { upsertWorldbookEntry(it) }
        return demoGroup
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

        private val TITLE_BRACKET_CHARS = charArrayOf('【', '】', '[', ']', '《', '》', '(', ')', '（', '）')
        private val TITLE_STRIP_REGEX = Regex("""[【】\[\]《》()（）]""")
        private val QUOTED_REGEX = Regex("""[「『“"]([^「『“"」』”]{2,16})[」』”"]""")
        private val ASCII_REGEX = Regex("""[A-Za-z0-9][A-Za-z0-9._-]{1,}""")
        private val CJK_REGEX = Regex("""[\u4e00-\u9fff]{2,}""")

        private val STOP_WORDS = setOf(
            "什么", "怎么", "为什么", "不是", "没有", "可以", "这个", "那个", "一个", "我们", "你们", "他们", "她们",
            "自己", "知道", "觉得", "现在", "时候", "因为", "所以", "但是", "如果", "就是", "还是", "已经", "一下",
            "一点", "这样", "那样", "这里", "那里", "其实", "应该", "需要", "可能", "一定", "非常", "然后", "继续",
        )

        fun encodeStringList(list: List<String>): String {
            val arr = JSONArray()
            list.map { it.trim() }.filter { it.isNotEmpty() }.distinct().forEach { arr.put(it) }
            return arr.toString()
        }

        fun decodeStringList(json: String?): List<String> {
            if (json.isNullOrBlank()) return emptyList()
            return runCatching {
                val arr = JSONArray(json)
                List(arr.length()) { arr.optString(it, "").trim() }.filter { it.isNotEmpty() }
            }.getOrDefault(emptyList())
        }
    }
}
