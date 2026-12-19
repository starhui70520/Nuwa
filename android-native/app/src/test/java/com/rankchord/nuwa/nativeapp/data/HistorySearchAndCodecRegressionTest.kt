package com.rankchord.nuwa.nativeapp.data

import android.content.SharedPreferences
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 历史搜索超大待索引会话回退核验、`CompactionSpan.docTypes` 持久化编解码与 `AccountPreferences` 回滚类型安全单元测试套件。
 *
 * - **模块职责**：
 *   1. 验证 `CompactionSpan.docTypes` 在 `ChatDatabase.encodeSession` / `decodeSession` 中的无损往返，并确保 JSON 中混入 `null`、非字符串或空白值时安全过滤，绝不产生 `"null"`；
 *   2. 验证 `HistorySearch.resolveQueuedIndexedHit` 在待同步会话超出 `pendingSearchSession` 64 KiB 快捷上限（`currentSession == null`）时，自动回退读取原始会话 JSON 精确核验当前可见分支（剔除隐藏旧分支假命中），并对超过 1M 字符的长篇小说会话回退至零 DOM 流式文本提取；
 *   3. 验证 `AccountPreferences.persistDeviceId` 双写 `vault` 与 `general`，且 `save` 提交失败触发内存回滚时，`fields()` 安全恢复 `Int`、`Float`、`Set<String>` 等全类型偏好项而不抛 `IllegalStateException`。
 * - **调用链与依赖**：由 JUnit4 在主机 JVM（配合 AOSP `android-json`）运行；覆盖 [ChatDatabase]、[HistorySearch]、[SearchTokenizer] 与 [AccountPreferences]。
 * - **核心约束**：纯内存与流式测试夹具，不依赖 Android SQLite 或 Keystore 宿主进程。
 */
class HistorySearchAndCodecRegressionTest {

    /** 验证 `CompactionSpan.docTypes` 完整往返序列化，且反序列化严格忽略 `null`、数字、对象与空白键值。 */
    @Test
    fun compactionSpanDocTypesRoundTripsCleanlyAndIgnoresNullOrNonStringEntries() {
        val span = CompactionSpan(
            id = "span-1",
            startMessageId = "u1",
            endMessageId = "a1",
            title = "第一章设定归档",
            summary = "主角抵达边境要塞",
            coveredRounds = 1,
            originalTokensEstimate = 1200,
            summaryTokensEstimate = 120,
            createdAt = 1000L,
            updatedAt = 2000L,
            keywords = listOf("边境要塞"),
            docTypes = mapOf("doc-outline" to "story_outline", "doc-world" to "worldbook_lore"),
        )
        val session = ChatSession(
            id = "s-doctypes",
            title = "测试会话",
            messages = listOf(
                ChatMessage(id = "u1", role = "user", content = "开篇"),
                ChatMessage(id = "a1", parentId = "u1", role = "assistant", content = "正文"),
            ),
            compactions = listOf(span),
            compactionsUpdatedAt = 2000L,
        ).normalizedTree()

        val encoded = ChatDatabase.encodeSession(session)
        val decoded = ChatDatabase.decodeSession(encoded, strict = true)
        assertEquals(
            mapOf("doc-outline" to "story_outline", "doc-world" to "worldbook_lore"),
            decoded.compactions?.single()?.docTypes,
        )

        // Inject null, numeric, object, and blank entries into docTypes JSON to test AOSP org.json resilience
        val mutatedRoot = JSONObject(encoded)
        val spanObj = mutatedRoot.getJSONArray("compactions").getJSONObject(0)
        spanObj.put(
            "docTypes",
            JSONObject()
                .put("keep", "character_card")
                .put("nullVal", JSONObject.NULL)
                .put("intVal", 42)
                .put("blankVal", "   ")
                .put("nestedObj", JSONObject().put("a", "b")),
        )
        val sanitized = ChatDatabase.decodeSession(mutatedRoot.toString(), strict = true)
        assertEquals(mapOf("keep" to "character_card"), sanitized.compactions?.single()?.docTypes)
    }

    /** 验证超过 64 KiB 快捷解码上限（`currentSession == null`）的待同步 FTS 命中回退核验可见分支、拒绝隐藏分支，并在超 1M 字符时零 DOM 提取核验。 */
    @Test
    fun queuedLargeSessionOver64KiBVerifiesVisibleBranchAndRejectsHiddenBranchViaRawJsonFallback() {
        val padding = "长篇背景铺垫段落。".repeat(8_500) // ~76.5K chars (> 64 KiB cap, <= 1M chars)
        val rootUser = ChatMessage(
            id = "u-root",
            role = "user",
            content = "请继续撰写第七卷",
            selectedChildId = "a-visible",
        )
        val hiddenReply = ChatMessage(
            id = "a-hidden",
            parentId = "u-root",
            role = "assistant",
            content = "废弃旧草稿暗号：$padding",
        )
        val visibleReply = ChatMessage(
            id = "a-visible",
            parentId = "u-root",
            role = "assistant",
            content = "星海舰队跃迁坐标已锁定：$padding",
        )
        val branchedSession = ChatSession(
            id = "s-large-queued",
            title = "第七卷长章",
            rootMessageId = "u-root",
            messages = listOf(rootUser, hiddenReply, visibleReply),
            updatedAt = 99_000L,
        ).normalizedTree()
        val rawBranchedJson = ChatDatabase.encodeSession(branchedSession)
        assertTrue(rawBranchedJson.toByteArray(Charsets.UTF_8).size > 65_536)

        val candidateTemplate = SearchHit(
            sessionId = "s-large-queued",
            messageId = "a-visible",
            roundNumber = 1,
            role = "assistant",
            updatedAt = 90_000L,
            snippetText = "stale",
            highlightStart = 0,
            highlightEnd = 5,
            matchedTitle = false,
        )

        // 1. Visible branch query MUST succeed instead of being silently dropped when currentSession == null
        val visibleParsed = checkNotNull(SearchTokenizer.parseQuery("星海舰队"))
        val visibleRes = HistorySearch.resolveQueuedIndexedHit(
            hit = candidateTemplate,
            parsed = visibleParsed,
            currentSession = null,
            loadRawJson = { id -> if (id == "s-large-queued") rawBranchedJson else null },
        )
        assertTrue(visibleRes.verified)
        assertNotNull(visibleRes.hit)
        assertTrue(visibleRes.hit!!.snippetText.contains("星海舰队"))
        assertEquals("a-visible", visibleRes.hit!!.messageId)
        assertEquals("第七卷长章", visibleRes.summary?.title)

        // 2. Hidden switched-away branch query MUST be rejected (zero false positive!)
        val hiddenParsed = checkNotNull(SearchTokenizer.parseQuery("废弃旧草稿"))
        val hiddenRes = HistorySearch.resolveQueuedIndexedHit(
            hit = candidateTemplate.copy(messageId = "a-hidden"),
            parsed = hiddenParsed,
            currentSession = null,
            loadRawJson = { id -> if (id == "s-large-queued") rawBranchedJson else null },
        )
        assertTrue(hiddenRes.verified)
        assertNull(hiddenRes.hit)

        // 3. Multi-megabyte (> 1,048,576 chars) novel session falls back to zero-DOM extractMessageTextFromSessionJson
        val hugePadding = "天地玄黄宇宙洪荒。".repeat(125_000) // > 1.12M chars
        val hugeSession = ChatSession(
            id = "s-huge-novel",
            title = "百万字巨著",
            messages = listOf(
                ChatMessage(id = "u-h1", role = "user", content = "开启终章"),
                ChatMessage(id = "a-h1", parentId = "u-h1", role = "assistant", content = "$hugePadding 终章黎明破晓时刻"),
            ),
        ).normalizedTree()
        val rawHugeJson = ChatDatabase.encodeSession(hugeSession)
        assertTrue(rawHugeJson.length > HistorySearch.MAX_QUEUED_DECODE_CHARS)

        val hugeParsed = checkNotNull(SearchTokenizer.parseQuery("黎明破晓"))
        val hugeRes = HistorySearch.resolveQueuedIndexedHit(
            hit = candidateTemplate.copy(sessionId = "s-huge-novel", messageId = "a-h1"),
            parsed = hugeParsed,
            currentSession = null,
            loadRawJson = { id -> if (id == "s-huge-novel") rawHugeJson else null },
        )
        assertTrue(hugeRes.verified)
        assertNotNull(hugeRes.hit)
        assertTrue(hugeRes.hit!!.snippetText.contains("黎明破晓"))
    }

    /** 验证 `AccountPreferences.persistDeviceId` 同步写入双表，且 `save` 提交失败回滚时兼容 `Int`、`Float`、`Set` 等全类型字段。 */
    @Test
    fun accountPreferencesPersistsDeviceIdToBothStoresAndRollbackHandlesIntAndFloatEntries() {
        val general = InMemorySharedPreferences()
        val vault = InMemorySharedPreferences()
        val accounts = AccountPreferences(general, vault) { plain -> "enc:test:$plain" }

        accounts.persistDeviceId("device-fixed-uuid")
        assertEquals("device-fixed-uuid", vault.getString("nuwa.rcDeviceId", null))
        assertEquals("device-fixed-uuid", general.getString("nuwa.rcDeviceId", null))

        // Seed vault with Int, Float, Set<String> (including a corrupted Int under an account key to exercise rollback fields())
        vault.edit()
            .putInt("nuwa.rcAccessExpiresAt", 12345)
            .putFloat("nuwa.legacyFloatMetric", 2.5f)
            .putStringSet("nuwa.legacyTags", setOf("tagA", "tagB"))
            .putString("nuwa.apiModel", "deepseek-chat")
            .commit()

        vault.failNextCommit = true
        val mirrorEditor = general.edit()
        val saved = accounts.save(
            settings = AppSettings(
                authMode = AuthMode.API_KEY,
                apiKey = "new-key",
                apiModel = "claude-sonnet-4-20250514",
                rcAccessExpiresAtSec = 99999L,
                rcDeviceId = "device-fixed-uuid",
            ),
            mirror = mirrorEditor,
            clear = emptySet(),
        )
        assertFalse(saved)
        // Rollback restored previous values without throwing IllegalStateException on Int/Float
        assertEquals(12345, vault.all["nuwa.rcAccessExpiresAt"])
        assertEquals("deepseek-chat", vault.getString("nuwa.apiModel", null))
    }

    /** 用于 JVM 单元测试的纯内存 [SharedPreferences] 实现，支持模拟 `commit()` 磁盘写入失败。 */
    private class InMemorySharedPreferences : SharedPreferences {
        private val data = LinkedHashMap<String, Any>()
        var failNextCommit: Boolean = false

        override fun getAll(): MutableMap<String, *> = LinkedHashMap(data)
        override fun getString(key: String?, defValue: String?): String? = (data[key] as? String) ?: defValue
        @Suppress("UNCHECKED_CAST")
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
            (data[key] as? Set<String>)?.toMutableSet() ?: defValues
        override fun getInt(key: String?, defValue: Int): Int = (data[key] as? Int) ?: defValue
        override fun getLong(key: String?, defValue: Long): Long = (data[key] as? Long) ?: defValue
        override fun getFloat(key: String?, defValue: Float): Float = (data[key] as? Float) ?: defValue
        override fun getBoolean(key: String?, defValue: Boolean): Boolean = (data[key] as? Boolean) ?: defValue
        override fun contains(key: String?): Boolean = data.containsKey(key)
        override fun edit(): SharedPreferences.Editor = EditorImpl()
        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit

        private inner class EditorImpl : SharedPreferences.Editor {
            private val staged = LinkedHashMap<String, Any?>()
            private var clearAll = false

            override fun putString(key: String, value: String?): SharedPreferences.Editor = apply { staged[key] = value }
            override fun putStringSet(key: String, values: MutableSet<String>?): SharedPreferences.Editor =
                apply { staged[key] = values?.toSet() }
            override fun putInt(key: String, value: Int): SharedPreferences.Editor = apply { staged[key] = value }
            override fun putLong(key: String, value: Long): SharedPreferences.Editor = apply { staged[key] = value }
            override fun putFloat(key: String, value: Float): SharedPreferences.Editor = apply { staged[key] = value }
            override fun putBoolean(key: String, value: Boolean): SharedPreferences.Editor = apply { staged[key] = value }
            override fun remove(key: String): SharedPreferences.Editor = apply { staged[key] = null }
            override fun clear(): SharedPreferences.Editor = apply { clearAll = true }

            override fun commit(): Boolean {
                if (failNextCommit) {
                    failNextCommit = false
                    return false
                }
                apply()
                return true
            }

            override fun apply() {
                if (clearAll) data.clear()
                for ((k, v) in staged) {
                    if (v == null) data.remove(k) else data[k] = v
                }
            }
        }
    }
}
