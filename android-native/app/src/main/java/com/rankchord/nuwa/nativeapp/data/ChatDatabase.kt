package com.rankchord.nuwa.nativeapp.data

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.RecalledMemory
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * Production SQLite WAL persistence with lightweight `session_catalog` metadata table,
 * lazy full-session decoding, and fast SQL pre-filtered full-text search.
 */
class ChatDatabase(context: Context) : SQLiteOpenHelper(
    context.applicationContext,
    "nuwa_native_preview.db",
    null,
    2
) {
    init {
        setWriteAheadLoggingEnabled(true)
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                pinned_at INTEGER,
                updated_at INTEGER NOT NULL,
                payload_json TEXT NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_sessions_sort ON sessions (pinned_at DESC, updated_at DESC)")
        createCatalogSchema(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            createCatalogSchema(db)
            rebuildCatalog(db)
        }
    }

    private fun createCatalogSchema(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS session_catalog (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                pinned_at INTEGER,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL,
                auto_compact INTEGER
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_catalog_sort ON session_catalog (is_pinned DESC, pinned_at DESC, updated_at DESC)")
    }

    private fun rebuildCatalog(db: SQLiteDatabase) {
        db.rawQuery("SELECT id, payload_json FROM sessions", null).use { cursor ->
            while (cursor.moveToNext()) {
                val raw = cursor.getString(1) ?: continue
                val session = runCatching { decodeSession(raw) }.getOrNull() ?: continue
                upsertCatalogRow(db, session)
            }
        }
    }

    private fun upsertCatalogRow(db: SQLiteDatabase, session: ChatSession) {
        val cv = ContentValues().apply {
            put("id", session.id)
            put("title", session.title)
            put("is_pinned", if (session.isPinned) 1 else 0)
            if (session.pinnedAt != null) put("pinned_at", session.pinnedAt) else putNull("pinned_at")
            put("created_at", session.createdAt)
            put("updated_at", session.updatedAt)
            if (session.autoCompact != null) put("auto_compact", if (session.autoCompact) 1 else 0) else putNull("auto_compact")
        }
        db.insertWithOnConflict("session_catalog", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    fun loadCatalog(): List<ChatSession> {
        val db = readableDatabase
        val result = mutableListOf<ChatSession>()
        db.rawQuery(
            "SELECT id, title, is_pinned, pinned_at, created_at, updated_at, auto_compact FROM session_catalog ORDER BY is_pinned DESC, COALESCE(pinned_at, updated_at) DESC, updated_at DESC",
            null
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val isPinned = cursor.getInt(2) != 0
                val pinnedAt = if (cursor.isNull(3)) null else cursor.getLong(3)
                val autoCompact = if (cursor.isNull(6)) null else cursor.getInt(6) != 0
                result.add(
                    ChatSession(
                        id = cursor.getString(0),
                        title = cursor.getString(1) ?: "",
                        createdAt = cursor.getLong(4),
                        updatedAt = cursor.getLong(5),
                        isPinned = isPinned,
                        pinnedAt = pinnedAt,
                        autoCompact = autoCompact,
                        hasLoadedMessages = false,
                    )
                )
            }
        }
        if (result.isEmpty()) {
            // Ensure catalog synced if legacy rows existed
            val hasSessions = db.rawQuery("SELECT 1 FROM sessions LIMIT 1", null).use { it.moveToFirst() }
            if (hasSessions) {
                rebuildCatalog(writableDatabase)
                return loadCatalog()
            }
        }
        return result
    }

    fun loadSession(id: String): ChatSession? {
        readableDatabase.rawQuery(
            "SELECT payload_json FROM sessions WHERE id = ? LIMIT 1",
            arrayOf(id)
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            val raw = cursor.getString(0) ?: return null
            return runCatching { decodeSession(raw) }.getOrNull()
        }
    }

    fun loadAllSessions(): List<ChatSession> {
        val result = mutableListOf<ChatSession>()
        readableDatabase.rawQuery(
            "SELECT payload_json FROM sessions ORDER BY COALESCE(pinned_at, 0) DESC, updated_at DESC",
            null
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val raw = cursor.getString(0) ?: continue
                runCatching { decodeSession(raw) }.getOrNull()?.let { result.add(it) }
            }
        }
        return result
    }

    fun saveSession(session: ChatSession) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val resolved = if (session.hasLoadedMessages) {
                session
            } else {
                val existing = loadSession(session.id)
                existing?.applyMetadataFrom(session) ?: session
            }
            val values = ContentValues().apply {
                put("id", resolved.id)
                put("title", resolved.title)
                if (resolved.pinnedAt != null) put("pinned_at", resolved.pinnedAt) else putNull("pinned_at")
                put("updated_at", resolved.updatedAt)
                put("payload_json", encodeSession(resolved))
            }
            db.insertWithOnConflict("sessions", null, values, SQLiteDatabase.CONFLICT_REPLACE)
            upsertCatalogRow(db, resolved)
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun saveSessionsBatch(sessions: List<ChatSession>) {
        if (sessions.isEmpty()) return
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (session in sessions) {
                val resolved = if (session.hasLoadedMessages) {
                    session
                } else {
                    loadSession(session.id)?.applyMetadataFrom(session) ?: session
                }
                val values = ContentValues().apply {
                    put("id", resolved.id)
                    put("title", resolved.title)
                    if (resolved.pinnedAt != null) put("pinned_at", resolved.pinnedAt) else putNull("pinned_at")
                    put("updated_at", resolved.updatedAt)
                    put("payload_json", encodeSession(resolved))
                }
                db.insertWithOnConflict("sessions", null, values, SQLiteDatabase.CONFLICT_REPLACE)
                upsertCatalogRow(db, resolved)
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun deleteSession(id: String) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            db.delete("sessions", "id = ?", arrayOf(id))
            db.delete("session_catalog", "id = ?", arrayOf(id))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun deleteSessions(ids: Set<String>) {
        if (ids.isEmpty()) return
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (id in ids) {
                db.delete("sessions", "id = ?", arrayOf(id))
                db.delete("session_catalog", "id = ?", arrayOf(id))
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun clearAll() {
        val db = writableDatabase
        db.beginTransaction()
        try {
            db.delete("sessions", null, null)
            db.delete("session_catalog", null, null)
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    fun searchSessionIds(query: String): Set<String> {
        val q = query.trim().lowercase()
        if (q.isEmpty()) return emptySet()
        val matches = LinkedHashSet<String>()
        readableDatabase.rawQuery(
            "SELECT id, title, payload_json FROM sessions WHERE instr(lower(title), ?) > 0 OR instr(lower(payload_json), ?) > 0",
            arrayOf(q, q)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val id = cursor.getString(0) ?: continue
                val title = cursor.getString(1).orEmpty()
                if (title.lowercase().contains(q)) {
                    matches.add(id)
                    continue
                }
                val raw = cursor.getString(2) ?: continue
                val session = runCatching { decodeSession(raw) }.getOrNull() ?: continue
                if (session.messages.any {
                        it.fullTextContent.lowercase().contains(q) ||
                            it.fullThinkingContent.lowercase().contains(q)
                    }
                ) {
                    matches.add(id)
                }
            }
        }
        return matches
    }

    fun disableAllCompactions(disableSpans: Boolean): Int {
        val db = writableDatabase
        val now = System.currentTimeMillis()
        var changed = 0
        db.beginTransaction()
        try {
            val ids = mutableListOf<String>()
            db.rawQuery("SELECT id FROM sessions", null).use { c ->
                while (c.moveToNext()) c.getString(0)?.let { ids.add(it) }
            }
            for (id in ids) {
                val session = loadSession(id) ?: continue
                var dirty = false
                var nextAuto = session.autoCompact
                var nextSpans = session.compactions
                if (nextAuto == true) {
                    nextAuto = false
                    dirty = true
                }
                if (disableSpans && !nextSpans.isNullOrEmpty()) {
                    var anyDisabled = false
                    nextSpans = nextSpans.map { sp ->
                        if (sp.disabled != true) {
                            anyDisabled = true
                            sp.copy(disabled = true, updatedAt = now)
                        } else sp
                    }
                    if (anyDisabled) dirty = true
                }
                if (dirty) {
                    val updated = session.copy(
                        autoCompact = nextAuto,
                        compactions = nextSpans,
                        compactionsUpdatedAt = if (disableSpans) now else session.compactionsUpdatedAt,
                    )
                    val values = ContentValues().apply {
                        put("payload_json", encodeSession(updated))
                    }
                    db.update("sessions", values, "id = ?", arrayOf(id))
                    upsertCatalogRow(db, updated)
                    changed += 1
                }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        return changed
    }

    companion object {
        internal fun encodeSession(session: ChatSession): String {
            val obj = JSONObject()
            obj.put("id", session.id)
            obj.put("title", session.title)
            if (session.rootMessageId != null) obj.put("rootMessageId", session.rootMessageId)
            obj.put("createdAt", session.createdAt)
            obj.put("updatedAt", session.updatedAt)
            obj.put("isPinned", session.isPinned)
            if (session.pinnedAt != null) obj.put("pinnedAt", session.pinnedAt)
            if (session.autoCompact != null) obj.put("autoCompact", session.autoCompact)
            if (session.compactionsUpdatedAt != null) obj.put("compactionsUpdatedAt", session.compactionsUpdatedAt)

            if (session.compactions != null) {
                val cArr = JSONArray()
                for (span in session.compactions) {
                    cArr.put(encodeCompactionSpan(span))
                }
                obj.put("compactions", cArr)
            }

            val mArr = JSONArray()
            for (msg in session.messages) {
                mArr.put(encodeMessage(msg))
            }
            obj.put("messages", mArr)
            return obj.toString()
        }

        private fun encodeCompactionSpan(span: CompactionSpan): JSONObject = JSONObject().apply {
            put("id", span.id)
            put("startMessageId", span.startMessageId)
            put("endMessageId", span.endMessageId)
            put("title", span.title)
            put("summary", span.summary)
            if (span.keywords != null) {
                val kw = JSONArray()
                span.keywords.forEach { kw.put(it) }
                put("keywords", kw)
            }
            if (span.editedByUser != null) put("editedByUser", span.editedByUser)
            if (span.disabled != null) put("disabled", span.disabled)
            put("source", span.source.key)
            put("coveredRounds", span.coveredRounds)
            put("originalTokensEstimate", span.originalTokensEstimate)
            put("summaryTokensEstimate", span.summaryTokensEstimate)
            if (span.model != null) put("model", span.model)
            put("createdAt", span.createdAt)
            put("updatedAt", span.updatedAt)
        }

        private fun encodeMessage(msg: ChatMessage): JSONObject = JSONObject().apply {
            put("id", msg.id)
            if (msg.parentId != null) put("parentId", msg.parentId)
            if (msg.selectedChildId != null) put("selectedChildId", msg.selectedChildId)
            put("role", msg.role)
            put("content", msg.content)
            put("reasoning", msg.reasoning)
            if (msg.thinkingSeconds != null && !msg.thinkingSeconds.isNaN()) {
                put("thinkingSeconds", msg.thinkingSeconds)
            }
            val persistedStatus = if (msg.status.isLive) ReplyStatus.STOPPED else msg.status
            put("status", persistedStatus.key)
            if (msg.stopReason != null) put("stopReason", msg.stopReason)
            put("thinkingEnabled", msg.thinkingEnabled)
            put("searchEnabled", msg.searchEnabled)
            put("prefixEnabled", msg.prefixEnabled)
            if (msg.latestReminder != null) put("latestReminder", msg.latestReminder)
            if (!msg.errorMessage.isNullOrEmpty()) put("errorMessage", msg.errorMessage)
            put("createdAt", msg.createdAt)

            if (msg.usage != null) {
                put("usage", JSONObject().apply {
                    if (msg.usage.inputTokens != null) put("inputTokens", msg.usage.inputTokens)
                    if (msg.usage.outputTokens != null) put("outputTokens", msg.usage.outputTokens)
                    if (msg.usage.cachedInputTokens != null) put("cachedInputTokens", msg.usage.cachedInputTokens)
                })
            }
            if (msg.recalledMemory != null) {
                put("recalledMemory", JSONObject().apply {
                    val rArr = JSONArray()
                    msg.recalledMemory.roundNumbers.forEach { rArr.put(it) }
                    put("roundNumbers", rArr)
                    val tArr = JSONArray()
                    msg.recalledMemory.spanTitles.forEach { tArr.put(it) }
                    put("spanTitles", tArr)
                    if (msg.recalledMemory.blockText != null) put("blockText", msg.recalledMemory.blockText)
                })
            }
            if (msg.files.isNotEmpty()) {
                val fArr = JSONArray()
                for (f in msg.files) {
                    fArr.put(JSONObject().apply {
                        put("id", f.id)
                        if (f.serverId != null) put("serverId", f.serverId)
                        if (f.serverIdScope != null) put("serverIdScope", f.serverIdScope)
                        put("name", f.name)
                        put("size", f.size)
                        put("isImage", f.isImage)
                        put("mimeType", f.mimeType)
                        if (f.localFileName != null) put("localFileName", f.localFileName)
                    })
                }
                put("files", fArr)
            }
            if (msg.blocks.isNotEmpty()) {
                val bArr = JSONArray()
                for (b in msg.blocks) {
                    bArr.put(encodeReplyBlock(b))
                }
                put("blocks", bArr)
            }
        }

        private fun encodeReplyBlock(block: ReplyBlock): JSONObject = when (block) {
            is ReplyBlock.Thinking -> JSONObject().apply {
                put("type", "thinking")
                put("id", block.id)
                put("text", block.text)
                if (block.signature != null) put("signature", block.signature)
                if (block.startedAtMs != null) put("startedAtMs", block.startedAtMs)
                if (block.endedAtMs != null) put("endedAtMs", block.endedAtMs)
                if (block.elapsedSeconds != null && !block.elapsedSeconds.isNaN()) put("elapsedSeconds", block.elapsedSeconds)
            }
            is ReplyBlock.Text -> JSONObject().apply {
                put("type", "text")
                put("id", block.id)
                put("text", block.text)
                put("isTemplate", block.isTemplate)
                if (block.citations.isNotEmpty()) {
                    val cArr = JSONArray()
                    for (c in block.citations) {
                        cArr.put(JSONObject().apply {
                            put("url", c.url)
                            if (c.title != null) put("title", c.title)
                            if (c.citedText != null) put("citedText", c.citedText)
                        })
                    }
                    put("citations", cArr)
                }
            }
            is ReplyBlock.ServerToolUse -> JSONObject().apply {
                put("type", "server_tool_use")
                put("id", block.id)
                put("info", JSONObject().apply {
                    put("id", block.info.id)
                    put("name", block.info.name)
                    put("kind", block.info.kind)
                    put("action", block.info.action)
                    val qArr = JSONArray()
                    block.info.queries.forEach { qArr.put(it) }
                    put("queries", qArr)
                    if (block.info.url != null) put("url", block.info.url)
                    if (block.info.pattern != null) put("pattern", block.info.pattern)
                })
            }
            is ReplyBlock.WebSearchResult -> JSONObject().apply {
                put("type", "web_search_result")
                put("id", block.id)
                put("toolUseId", block.toolUseId)
                put("kind", block.kind)
                if (block.errorCode != null) put("errorCode", block.errorCode)
                val iArr = JSONArray()
                for (it in block.items) {
                    iArr.put(JSONObject().apply {
                        put("url", it.url)
                        put("title", it.title)
                        if (it.snippet != null) put("snippet", it.snippet)
                        if (it.siteName != null) put("siteName", it.siteName)
                        if (it.siteIcon != null) put("siteIcon", it.siteIcon)
                        if (it.pageAge != null) put("pageAge", it.pageAge)
                    })
                }
                put("items", iArr)
            }
            is ReplyBlock.WebFetchResult -> JSONObject().apply {
                put("type", "web_fetch_result")
                put("id", block.id)
                put("toolUseId", block.toolUseId)
                put("kind", block.kind)
                if (block.signature != null) put("signature", block.signature)
                put("result", JSONObject().apply {
                    if (block.result.url != null) put("url", block.result.url)
                    if (block.result.title != null) put("title", block.result.title)
                    if (block.result.publishedAt != null) put("publishedAt", block.result.publishedAt)
                    if (block.result.errorCode != null) put("errorCode", block.result.errorCode)
                    if (block.result.documentText != null) put("documentText", block.result.documentText)
                })
            }
        }

        internal fun decodeSession(raw: String): ChatSession {
            val obj = JSONObject(raw)
            val mArr = obj.optJSONArray("messages") ?: JSONArray()
            val messages = ArrayList<ChatMessage>(mArr.length())
            for (i in 0 until mArr.length()) {
                val m = mArr.optJSONObject(i) ?: continue
                messages.add(decodeMessage(m))
            }
            val cArr = obj.optJSONArray("compactions")
            val compactions = if (cArr != null) {
                List(cArr.length()) { idx -> cArr.optJSONObject(idx)?.let { decodeCompactionSpan(it) } }.filterNotNull()
            } else null

            val pinnedAt = if (obj.has("pinnedAt") && !obj.isNull("pinnedAt")) obj.optLong("pinnedAt") else null
            val isPinned = if (obj.has("isPinned")) obj.optBoolean("isPinned", pinnedAt != null) else (pinnedAt != null)

            return ChatSession(
                id = obj.optSafeString("id")?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString(),
                title = obj.optSafeString("title") ?: "",
                rootMessageId = obj.optSafeString("rootMessageId"),
                messages = messages,
                compactions = compactions,
                compactionsUpdatedAt = if (obj.has("compactionsUpdatedAt") && !obj.isNull("compactionsUpdatedAt")) obj.optLong("compactionsUpdatedAt") else null,
                autoCompact = if (obj.has("autoCompact") && !obj.isNull("autoCompact")) obj.optBoolean("autoCompact") else null,
                createdAt = obj.optLong("createdAt", System.currentTimeMillis()),
                updatedAt = obj.optLong("updatedAt", System.currentTimeMillis()),
                isPinned = isPinned,
                pinnedAt = pinnedAt,
                hasLoadedMessages = true,
            ).normalizedTree()
        }

        private fun decodeCompactionSpan(o: JSONObject): CompactionSpan {
            val kwArr = o.optJSONArray("keywords")
            val keywords = if (kwArr != null) List(kwArr.length()) { kwArr.optString(it) }.filter { it.isNotBlank() } else null
            return CompactionSpan(
                id = o.optSafeString("id") ?: UUID.randomUUID().toString(),
                startMessageId = o.optSafeString("startMessageId") ?: "",
                endMessageId = o.optSafeString("endMessageId") ?: "",
                title = o.optSafeString("title") ?: "",
                summary = o.optSafeString("summary") ?: "",
                keywords = keywords,
                editedByUser = if (o.has("editedByUser") && !o.isNull("editedByUser")) o.optBoolean("editedByUser") else null,
                disabled = if (o.has("disabled") && !o.isNull("disabled")) o.optBoolean("disabled") else null,
                source = CompactionSource.fromKey(o.optSafeString("source")),
                coveredRounds = o.optInt("coveredRounds", 0),
                originalTokensEstimate = o.optInt("originalTokensEstimate", 0),
                summaryTokensEstimate = o.optInt("summaryTokensEstimate", 0),
                model = o.optSafeString("model"),
                createdAt = o.optLong("createdAt", System.currentTimeMillis()),
                updatedAt = o.optLong("updatedAt", System.currentTimeMillis()),
            )
        }

        private fun decodeMessage(m: JSONObject): ChatMessage {
            val rawStatus = ReplyStatus.fromKey(m.optSafeString("status") ?: "done")
            val safeStatus = if (rawStatus.isLive) ReplyStatus.STOPPED else rawStatus
            val thinkingSec = if (m.has("thinkingSeconds") && !m.isNull("thinkingSeconds")) {
                m.optDouble("thinkingSeconds").takeIf { !it.isNaN() }
            } else null

            val usageObj = m.optJSONObject("usage")
            val usage = if (usageObj != null) {
                MessageTokenUsage(
                    inputTokens = if (usageObj.has("inputTokens") && !usageObj.isNull("inputTokens")) usageObj.optInt("inputTokens") else null,
                    outputTokens = if (usageObj.has("outputTokens") && !usageObj.isNull("outputTokens")) usageObj.optInt("outputTokens") else null,
                    cachedInputTokens = if (usageObj.has("cachedInputTokens") && !usageObj.isNull("cachedInputTokens")) usageObj.optInt("cachedInputTokens") else null,
                )
            } else if ((m.has("inputTokens") && !m.isNull("inputTokens")) || (m.has("outputTokens") && !m.isNull("outputTokens"))) {
                MessageTokenUsage(
                    inputTokens = if (m.has("inputTokens") && !m.isNull("inputTokens")) m.optInt("inputTokens") else null,
                    outputTokens = if (m.has("outputTokens") && !m.isNull("outputTokens")) m.optInt("outputTokens") else null,
                )
            } else null

            val recalledObj = m.optJSONObject("recalledMemory")
            val recalled = if (recalledObj != null) {
                val rArr = recalledObj.optJSONArray("roundNumbers") ?: JSONArray()
                val tArr = recalledObj.optJSONArray("spanTitles") ?: JSONArray()
                RecalledMemory(
                    roundNumbers = List(rArr.length()) { rArr.optInt(it) },
                    spanTitles = List(tArr.length()) { tArr.optString(it) },
                    blockText = recalledObj.optSafeString("blockText"),
                )
            } else null

            val fArr = m.optJSONArray("files")
            val files = if (fArr != null) {
                List(fArr.length()) { i ->
                    fArr.optJSONObject(i)?.let { fo ->
                        FileAttachment(
                            id = fo.optSafeString("id") ?: UUID.randomUUID().toString(),
                            serverId = fo.optSafeString("serverId"),
                            serverIdScope = fo.optSafeString("serverIdScope"),
                            name = fo.optSafeString("name") ?: "file",
                            size = fo.optLong("size", 0L),
                            isImage = fo.optBoolean("isImage", false),
                            mimeType = fo.optSafeString("mimeType") ?: "application/octet-stream",
                            localFileName = fo.optSafeString("localFileName"),
                        )
                    }
                }.filterNotNull()
            } else emptyList()

            val bArr = m.optJSONArray("blocks")
            val blocks = if (bArr != null) {
                List(bArr.length()) { i -> bArr.optJSONObject(i)?.let { decodeReplyBlock(it) } }.filterNotNull()
            } else emptyList()

            return ChatMessage(
                id = m.optSafeString("id")?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString(),
                parentId = m.optSafeString("parentId"),
                selectedChildId = m.optSafeString("selectedChildId"),
                role = m.optSafeString("role") ?: "user",
                content = m.optSafeString("content") ?: "",
                reasoning = m.optSafeString("reasoning") ?: "",
                thinkingSeconds = thinkingSec,
                files = files,
                blocks = blocks,
                status = safeStatus,
                stopReason = m.optSafeString("stopReason"),
                thinkingEnabled = m.optBoolean("thinkingEnabled", false),
                searchEnabled = m.optBoolean("searchEnabled", false),
                prefixEnabled = m.optBoolean("prefixEnabled", true),
                latestReminder = m.optSafeString("latestReminder"),
                recalledMemory = recalled,
                usage = usage,
                createdAt = m.optLong("createdAt", System.currentTimeMillis()),
                errorMessage = m.optSafeString("errorMessage"),
            )
        }

        private fun decodeReplyBlock(o: JSONObject): ReplyBlock? {
            val id = o.optSafeString("id") ?: UUID.randomUUID().toString()
            return when (o.optSafeString("type")) {
                "thinking" -> ReplyBlock.Thinking(
                    id = id,
                    text = o.optSafeString("text") ?: "",
                    signature = o.optSafeString("signature"),
                    startedAtMs = if (o.has("startedAtMs") && !o.isNull("startedAtMs")) o.optLong("startedAtMs") else null,
                    endedAtMs = if (o.has("endedAtMs") && !o.isNull("endedAtMs")) o.optLong("endedAtMs") else null,
                    elapsedSeconds = if (o.has("elapsedSeconds") && !o.isNull("elapsedSeconds")) o.optDouble("elapsedSeconds").takeIf { !it.isNaN() } else null,
                )
                "text" -> {
                    val cArr = o.optJSONArray("citations")
                    val citations = if (cArr != null) {
                        List(cArr.length()) { i ->
                            cArr.optJSONObject(i)?.let { co ->
                                TextCitation(
                                    url = co.optSafeString("url") ?: "",
                                    title = co.optSafeString("title"),
                                    citedText = co.optSafeString("citedText"),
                                )
                            }
                        }.filterNotNull()
                    } else emptyList()
                    ReplyBlock.Text(
                        id = id,
                        text = o.optSafeString("text") ?: "",
                        citations = citations,
                        isTemplate = o.optBoolean("isTemplate", false),
                    )
                }
                "server_tool_use" -> {
                    val io = o.optJSONObject("info") ?: return null
                    val qArr = io.optJSONArray("queries") ?: JSONArray()
                    ReplyBlock.ServerToolUse(
                        id = id,
                        info = ServerToolUseInfo(
                            id = io.optSafeString("id") ?: "",
                            name = io.optSafeString("name") ?: "",
                            kind = io.optSafeString("kind") ?: "search",
                            action = io.optSafeString("action") ?: "search",
                            queries = List(qArr.length()) { qArr.optString(it) }.filter { it.isNotBlank() },
                            url = io.optSafeString("url"),
                            pattern = io.optSafeString("pattern"),
                        ),
                    )
                }
                "web_search_result" -> {
                    val iArr = o.optJSONArray("items") ?: JSONArray()
                    val items = List(iArr.length()) { i ->
                        iArr.optJSONObject(i)?.let { item ->
                            WebSearchResultItem(
                                url = item.optSafeString("url") ?: "",
                                title = item.optSafeString("title") ?: "",
                                snippet = item.optSafeString("snippet"),
                                siteName = item.optSafeString("siteName"),
                                siteIcon = item.optSafeString("siteIcon"),
                                pageAge = item.optSafeString("pageAge"),
                            )
                        }
                    }.filterNotNull()
                    ReplyBlock.WebSearchResult(
                        id = id,
                        toolUseId = o.optSafeString("toolUseId") ?: "",
                        kind = o.optSafeString("kind") ?: "search",
                        items = items,
                        errorCode = o.optSafeString("errorCode"),
                    )
                }
                "web_fetch_result" -> {
                    val ro = o.optJSONObject("result")
                    ReplyBlock.WebFetchResult(
                        id = id,
                        toolUseId = o.optSafeString("toolUseId") ?: "",
                        kind = o.optSafeString("kind") ?: "open_page",
                        signature = o.optSafeString("signature"),
                        result = WebFetchResultInfo(
                            url = ro?.optSafeString("url"),
                            title = ro?.optSafeString("title"),
                            publishedAt = ro?.optSafeString("publishedAt"),
                            errorCode = ro?.optSafeString("errorCode"),
                            documentText = ro?.optSafeString("documentText"),
                        ),
                    )
                }
                else -> null
            }
        }

        private fun JSONObject.optSafeString(key: String): String? =
            if (!has(key) || isNull(key)) null else optString(key)
    }
}
