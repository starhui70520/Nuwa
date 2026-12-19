package com.rankchord.nuwa.nativeapp.service

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.zip.GZIPOutputStream

/**
 * 旧版 WebView 桥接与本地 `nuwa_vault` GZIP 双通道会话迁移恢复（[LegacyWebViewMigrator]）真机测试。
 *
 * - **模块职责**：在不启动真实 WebView 的纯隔离沙盒上下文中，验证旧版升级迁移的两条核心恢复路径：
 *   1. `SessionRetries` 状态机与 `LegacyJsBridge`（单次直传 `saveSession` + 分块拼接 `beginSession`/`appendSessionChunk`/`finishSession`）在面对本地已损坏不可读原生会话、本地更完整原生会话、已删除冲突会话及非法重复消息 ID 时的保护策略与精准失败重试；
 *   2. `nuwa_vault/sessions/<id>.json.gz` 扫描器在中途协程取消、目录被非法文件占据（抛 `IOException` 绝不误标完成）以及包含损坏原生行与坏 GZIP 包时的非破坏性保留与修复后二次重跑收口。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；通过自定义 `ContextWrapper` 将 `dataDir`、`filesDir`、`SharedPreferences` 与 [ChatDatabase] 完全隔离至临时随机前缀目录。
 * - **核心约束**：
 *   1. 原生库中虽然 JSON 损坏但真实存在的行严禁被旧版数据静默覆写（必须记为失败推迟，待原生侧修复或显式删除后再处理），且已删除的会话在重试中绝不复活。
 *   2. 迁移全程不得写入已废弃的旧版主库 `session_search` 表（`count(*) == 0`），且不得删除用户 `nuwa_vault` 下的原始 `.json.gz` 备份文件。
 */
@RunWith(AndroidJUnit4::class)
class LegacySessionRecoveryTest {
    private val base = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefix = "legacy-recovery-" + UUID.randomUUID()
    private val root = File(base.cacheDir, prefix).apply { check(mkdir()) }
    private val preferences = mutableSetOf<String>()
    private val isolated = object : ContextWrapper(base) {
        override fun getApplicationContext(): Context = this
        override fun getDataDir(): File = root
        override fun getFilesDir(): File = File(root, "files").apply { mkdirs() }
        override fun getSharedPreferences(name: String, mode: Int): SharedPreferences {
            val key = "$prefix-$name"
            preferences.add(key)
            return baseContext.getSharedPreferences(key, mode)
        }
    }
    private val store = ChatDatabase(isolated, "$prefix.db")
    private val settings = SettingsPrefs(isolated)
    private val attachments = AttachmentStore(isolated)
    private val logs = AppLogStore(isolated)

    /** 关闭测试数据库并清理所有隔离的 SharedPreferences 与临时文件目录。 */
    @After
    fun cleanFixture() {
        store.close()
        base.deleteDatabase("$prefix.db")
        preferences.forEach { base.deleteSharedPreferences(it) }
        root.deleteRecursively()
    }

    /** 验证 `SessionRetries` 状态机可独立追踪设置迁移失败与特定推迟会话，绝不重放已提交或已解决的会话，全部完成后自动清空持久化状态。 */
    @Test
    fun retriesSettingsWithoutReplayingCommittedOrDeletedSessions() {
        val prefs = isolated.getSharedPreferences("bridge-state", Context.MODE_PRIVATE)
        fun retries() = LegacyWebViewMigrator.SessionRetries(prefs, "test")
        val initial = retries()
        assertTrue(initial.needsSettings)
        assertTrue(initial.accepts("one"))
        assertFalse(initial.finish(settingsFailed = true))
        val justSettings = retries()
        assertTrue(justSettings.needsSettings)
        assertFalse(justSettings.accepts("one"))
        assertTrue(justSettings.finish())
        assertTrue(prefs.all.isEmpty())

        val mixed = retries()
        mixed.defer("two")
        assertFalse(mixed.finish(settingsFailed = true))
        val both = retries()
        assertTrue(both.needsSettings)
        assertFalse(both.accepts("one"))
        assertTrue(both.accepts("two"))
        assertFalse(both.finish())
        val justSession = retries()
        assertFalse(justSession.needsSettings)
        justSession.resolved("two")
        assertTrue(justSession.finish())
        assertTrue(prefs.all.isEmpty())
    }

    /** 构造单条消息的基准原生会话模型。 */
    private fun native(id: String) = ChatSession(
        id = id, title = "原生", createdAt = 1, updatedAt = 2,
        messages = listOf(ChatMessage(id = "m", role = "user", content = "原生正文", createdAt = 1)),
    )

    /** 构造时间戳更新的旧版 WebView 会话 JSON 字符串。 */
    private fun legacy(id: String) = """
        {"id":"$id","title":"旧版","createdAt":1,"updatedAt":10,
         "messages":[{"id":"m","role":"user","content":"旧版正文","createdAt":1}]}
    """.trimIndent()

    /** 先保存合法原生会话再将其 `payload_json` 篡改为含 `null` 元素的损坏 JSON，使其 `loadSession` 返回 `null`。 */
    private fun damage(id: String): String {
        store.saveSession(native(id), updateSearchIndex = false)
        // The payload is valid JSON, but a partial decode would silently drop one message.
        val raw = """{"id":"$id","title":"待恢复","messages":[{"id":"u","content":"原稿"},null]}"""
        store.writableDatabase.execSQL("UPDATE sessions SET payload_json=? WHERE id=?", arrayOf(raw, id))
        assertNull(store.loadSession(id))
        return raw
    }

    /** 断言迁移路径从未向已废弃的旧版 `session_search` 表写入任何记录。 */
    private fun assertNoLegacyIndexWrites() {
        store.readableDatabase.compileStatement("SELECT count(*) FROM session_search").use {
            assertEquals(0L, it.simpleQueryForLong())
        }
    }

    /** 模拟单次旧版 WebView 源迁移桥接会话，发送直传小会话、两段分块大会话与普通有效会话。 */
    private inner class Origin {
        val saved = AtomicInteger()
        val failed = AtomicInteger()
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val bridge = LegacyWebViewMigrator.LegacyJsBridge(
            db = store, prefs = settings, attachmentStore = attachments, logStore = logs,
            migratedFileMap = ConcurrentHashMap(), existingByStem = ConcurrentHashMap(),
            filesMigrated = AtomicInteger(), sessionsMigrated = saved,
            filesFailed = AtomicInteger(), sessionsFailed = failed, settingsImportedFlag = AtomicBoolean(),
            lastActivityMs = AtomicLong(), doneSignal = done,
            retries = LegacyWebViewMigrator.SessionRetries(
                isolated.getSharedPreferences("test-retries", Context.MODE_PRIVATE), "local",
            ),
            onProgress = {},
        )

        fun send() {
            bridge.saveSession("small", legacy("small"))
            val large = legacy("chunked")
            bridge.beginSession("chunked", large.length)
            bridge.appendSessionChunk("chunked", large.take(10))
            bridge.appendSessionChunk("chunked", large.drop(10))
            bridge.finishSession("chunked")
            bridge.saveSession("valid", legacy("valid"))
            bridge.onOriginDone()
        }
    }

    /** 验证 WebView 直传与分块通道均不会覆盖损坏的原生记录（标记失败推迟）；待原生记录修复、扩充或删除后，二次重试仅更新仍需合并的记录且不复活已删会话。 */
    @Test
    fun webViewDirectAndChunkedRowsPreserveUnreadableNativeAndRetryOnlyFailures() = runBlocking {
        val small = damage("small")
        val chunked = damage("chunked")
        val tickets = store.searchJournal.tickets(listOf("small", "chunked"))
        val first = Origin().apply { send() }
        assertFalse(first.done.await().first)
        assertEquals(2, first.failed.get())
        assertEquals(1, first.saved.get())
        assertEquals(small, store.readRawSessionJson("small"))
        assertEquals(chunked, store.readRawSessionJson("chunked"))
        assertEquals(tickets, store.searchJournal.tickets(tickets.keys))
        assertEquals("原生", store.catalog.find(listOf("small")).single().title)
        assertEquals("旧版", store.loadSession("valid")?.title)

        store.deleteSession("valid")
        store.saveSession(native("small"), updateSearchIndex = false)
        val longer = native("chunked")
        store.saveSession(longer.copy(messages = longer.messages + longer.messages.single().copy(id = "m2")), false)
        val retry = Origin().apply { send() }
        assertTrue(retry.done.await().first)
        assertEquals(0, retry.failed.get())
        assertEquals(1, retry.saved.get())
        assertEquals("旧版", store.loadSession("small")?.title)
        assertEquals(2, store.loadSession("chunked")?.messages?.size)
        assertNull(store.loadSession("valid"))
        assertNoLegacyIndexWrites()
    }

    /** 验证包含重复消息 ID 的非法旧版 JSON 不会污染本地可读原生会话，且冲突期间被用户主动删除的会话在后续重试中被忽略而不复活。 */
    @Test
    fun doesNotResurrectDeletedConflictOrReplaceReadableHistoryWithDuplicateIds() = runBlocking {
        damage("protected")
        store.saveSession(native("ok"), updateSearchIndex = false)
        val before = store.readRawSessionJson("ok")
        val invalid = """{"id":"ok","updatedAt":40,"messages":[{"id":"a"},{"id":"a"}]}"""
        val first = Origin()
        first.bridge.saveSession("ok", invalid)
        first.bridge.saveSession("protected", legacy("protected"))
        first.bridge.onOriginDone()
        assertFalse(first.done.await().first)
        assertEquals(2, first.failed.get())
        assertEquals(0, first.saved.get())
        assertEquals(before, store.readRawSessionJson("ok"))

        store.deleteSession("protected")
        val retry = Origin()
        assertFalse(retry.bridge.wantsSession("ok"))
        assertTrue(retry.bridge.wantsSession("protected"))
        retry.bridge.saveSession("protected", legacy("protected"))
        retry.bridge.onOriginDone()
        assertTrue(retry.done.await().first)
        assertEquals(0, retry.saved.get())
        assertNull(store.loadSession("protected"))
    }

    /** 验证 `nuwa_vault` 批量扫描中途被协程取消后不置位完成标志、保留已入库进度并在下次启动时续传剩余归档，且进度总数仅统计合法归档文件（排除 `.tmp` 与同名子目录）。 */
    @Test
    fun vaultCancellationLeavesIncompleteScanRetryableAndProgressCountsOnlyArchives() = runBlocking {
        val vault = File(isolated.filesDir, "nuwa_vault/sessions").apply { check(mkdirs()) }
        val count = 129
        repeat(count) { n ->
            File(vault, "$n.json.gz.tmp").writeText("partial")
            GZIPOutputStream(File(vault, "$n.json.gz").outputStream()).use {
                it.write(legacy("vault-$n").toByteArray())
            }
        }
        check(File(vault, "nested.json.gz").mkdir())
        val partial = async {
            LegacyWebViewMigrator.migrateIfNeeded(isolated, store, settings, attachments, logs) { progress ->
                if (progress.stage == "vault" && progress.sessionsDone > 0) cancel()
            }
        }
        partial.join()
        assertTrue(partial.isCancelled)
        assertFalse(settings.isLegacyVaultMigrated())
        assertFalse(settings.isLegacyWebViewMigrated())
        fun rows() = store.readableDatabase.compileStatement("SELECT count(*) FROM sessions").use {
            it.simpleQueryForLong().toInt()
        }
        val committed = rows()
        assertTrue(committed in 1 until count)

        val events = mutableListOf<LegacyMigrationProgress>()
        val result = LegacyWebViewMigrator.migrateIfNeeded(isolated, store, settings, attachments, logs) {
            if (it.stage == "vault") events.add(it)
        }
        assertTrue(result.ran && !result.vaultIncomplete)
        assertEquals(count, rows())
        assertEquals(count - committed, result.vaultRescued)
        assertEquals(0, result.vaultCorruptSkipped)
        assertTrue(events.size in 2..5)
        assertTrue(events.dropLast(1).all { it.sessionsTotal == 0 })
        assertEquals(count, events.last().sessionsDone)
        assertEquals(count, events.last().sessionsTotal)
    }

    /** 验证当 `nuwa_vault/sessions` 路径异常为普通文件而非目录时抛出 `IOException`，绝不误将该安装标记为已完成迁移。 */
    @Test
    fun unexpectedVaultDirectoryErrorMustNotMarkFreshInstallComplete() = runBlocking {
        val vault = File(isolated.filesDir, "nuwa_vault/sessions")
        check(vault.parentFile!!.mkdirs())
        vault.writeText("not a directory")
        val failure = runCatching {
            LegacyWebViewMigrator.migrateIfNeeded(isolated, store, settings, attachments, logs)
        }.exceptionOrNull()
        assertTrue(failure is IOException)
        assertFalse(settings.isLegacyVaultMigrated())
        assertFalse(settings.isLegacyWebViewMigrated())
        assertEquals("not a directory", vault.readText())
    }

    /** 验证 `nuwa_vault` 遇到原生损坏冲突行时保留源文件与未完成标志，直至原生记录修复后二次迁移成功合入并正式置位完成标志，同时原封不动保留 `.json.gz` 源文件。 */
    @Test
    fun vaultRetainsBothSourcesAndCompletionFlagsUntilNativeRepair() = runBlocking {
        val broken = damage("broken")
        val vault = File(isolated.filesDir, "nuwa_vault/sessions").apply { check(mkdirs()) }
        fun archive(id: String): File = File(vault, "$id.json.gz").apply {
            GZIPOutputStream(outputStream()).use { it.write(legacy(id).toByteArray()) }
        }
        val source = archive("broken")
        val original = source.readBytes()
        archive("valid")
        File(vault, "invalid.json.gz").writeText("not gzip")
        suspend fun migrate() = LegacyWebViewMigrator.migrateIfNeeded(isolated, store, settings, attachments, logs)
        val first = migrate()
        assertTrue(first.ran && first.vaultIncomplete)
        assertFalse(first.webViewIncomplete)
        assertEquals(1, first.vaultRescued)
        assertEquals(1, first.sessionsMigrated)
        assertEquals(1, first.sessionsFailed)
        assertEquals(1, first.vaultCorruptSkipped)
        assertFalse(settings.isLegacyVaultMigrated())
        assertFalse(settings.isLegacyWebViewMigrated())
        assertTrue(LegacyWebViewMigrator.needsMigration(isolated, settings))
        assertEquals(broken, store.readRawSessionJson("broken"))
        assertArrayEquals(original, source.readBytes())

        store.deleteSession("valid")
        store.saveSession(native("broken"), updateSearchIndex = false)
        val retry = migrate()
        assertTrue(retry.ran && !retry.vaultIncomplete)
        assertEquals(1, retry.vaultRescued)
        assertEquals(0, retry.sessionsFailed)
        assertEquals(0, retry.vaultCorruptSkipped)
        assertTrue(settings.isLegacyVaultMigrated())
        assertTrue(settings.isLegacyWebViewMigrated())
        assertEquals("旧版正文", store.loadSession("broken")?.messages?.single()?.content)
        assertNull(store.loadSession("valid"))
        assertArrayEquals(original, source.readBytes())
        assertFalse(migrate().ran)
        assertNoLegacyIndexWrites()
    }
}
