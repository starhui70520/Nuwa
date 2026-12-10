package com.rankchord.nuwa.nativeapp

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.LegacyMigrationProgress
import com.rankchord.nuwa.nativeapp.service.LegacyWebViewCodec
import com.rankchord.nuwa.nativeapp.service.LegacyWebViewMigrator
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.zip.GZIPOutputStream

/**
 * Real Android Emulator instrumentation tests exercising SQLite WAL, AndroidKeyStore AES-GCM,
 * atomic file writes, partial corruption isolation, and legacy upgrade crash-recovery.
 */
@RunWith(AndroidJUnit4::class)
class DurabilityEmulatorTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private lateinit var db: ChatDatabase
    private lateinit var prefs: SettingsPrefs
    private lateinit var attachmentStore: AttachmentStore
    private lateinit var logStore: AppLogStore

    @Before
    fun setUp() {
        db = ChatDatabase(context)
        prefs = SettingsPrefs(context)
        attachmentStore = AttachmentStore(context)
        logStore = AppLogStore(context)
        db.clearAll()
        attachmentStore.clearAllFiles()
        cleanupLegacyDirs()
        LegacyWebViewMigrator.resetMigrationFlags(prefs)
    }

    @After
    fun tearDown() {
        db.clearAll()
        attachmentStore.clearAllFiles()
        cleanupLegacyDirs()
        db.close()
    }

    private fun cleanupLegacyDirs() {
        File(context.filesDir, "nuwa_vault").deleteRecursively()
        File(context.dataDir, "app_webview/Default/IndexedDB/test_corrupt").deleteRecursively()
    }

    @Test
    fun testMetadataOnlySaveNeverWipesCorruptedPayload() {
        val sid = "corrupt-payload-guard-1"
        val healthy = ChatSession(
            id = sid,
            title = "原始标题",
            messages = listOf(
                ChatMessage(id = "u1", role = "user", content = "珍贵小说正文"),
                ChatMessage(id = "a1", parentId = "u1", role = "assistant", content = "珍贵续写内容"),
            ),
            createdAt = 1700000000000L,
            updatedAt = 1700000001000L,
            hasLoadedMessages = true,
        )
        db.saveSession(healthy)

        // Inject raw payload corruption directly into SQLite (simulating unreadable JSON / transient decode failure)
        val rawCorruptPayload = "{corrupted_payload_must_never_be_overwritten_with_empty_messages"
        db.writableDatabase.execSQL(
            "UPDATE sessions SET payload_json = ? WHERE id = ?",
            arrayOf(rawCorruptPayload, sid),
        )
        assertNull(db.loadSession(sid))

        // Perform metadata-only rename + pin (hasLoadedMessages = false, messages = emptyList())
        val metaOnlyUpdate = ChatSession(
            id = sid,
            title = "重命名后标题",
            createdAt = 1700000000000L,
            updatedAt = 1700000005000L,
            isPinned = true,
            pinnedAt = 1700000005000L,
            hasLoadedMessages = false,
        )
        db.saveSession(metaOnlyUpdate)

        // Verify metadata updated in catalog, while raw payload_json was NOT wiped to {"messages":[]}
        val catalog = db.loadCatalog().first { it.id == sid }
        assertEquals("重命名后标题", catalog.title)
        assertTrue(catalog.isPinned)

        val storedPayload = db.readableDatabase.rawQuery(
            "SELECT payload_json FROM sessions WHERE id = ?",
            arrayOf(sid),
        ).use { c -> if (c.moveToFirst()) c.getString(0) else null }
        assertEquals(rawCorruptPayload, storedPayload)
    }

    @Test
    fun testFailedChunkNeverPromotesCorruptTmpFileInLegacyBridge() {
        val migratedFileMap = ConcurrentHashMap<String, String>()
        val existingByStem = ConcurrentHashMap<String, String>()
        val filesMigrated = AtomicInteger(0)
        val sessionsMigrated = AtomicInteger(0)
        val filesFailed = AtomicInteger(0)
        val sessionsFailed = AtomicInteger(0)

        val bridge = LegacyWebViewMigrator.LegacyJsBridge(
            db = db,
            prefs = prefs,
            attachmentStore = attachmentStore,
            logStore = logStore,
            migratedFileMap = migratedFileMap,
            existingByStem = existingByStem,
            filesMigrated = filesMigrated,
            sessionsMigrated = sessionsMigrated,
            filesFailed = filesFailed,
            sessionsFailed = sessionsFailed,
            settingsImportedFlag = AtomicBoolean(false),
            lastActivityMs = AtomicLong(System.currentTimeMillis()),
            doneSignal = CompletableDeferred(),
            onProgress = { _: LegacyMigrationProgress -> },
        )

        // 1. Simulate a file whose chunk fails Base64 decoding mid-transfer
        bridge.beginFile("bad_img_1", "image/jpeg")
        bridge.writeFileChunk("bad_img_1", "///INVALID_BASE64@@@###")
        bridge.finishFile("bad_img_1")

        assertFalse("Corrupted file must NOT be marked migrated", bridge.hasFile("bad_img_1"))
        assertEquals(0, filesMigrated.get())
        assertEquals(1, filesFailed.get())
        val strayFiles = attachmentStore.filesDirectory.listFiles()?.filter { it.name.contains("bad_img_1") }.orEmpty()
        assertTrue("Corrupted tmp/target file must be deleted, found=$strayFiles", strayFiles.isEmpty())

        // 2. Simulate an empty (0-byte) file reaching finishFile
        bridge.beginFile("empty_img_2", "image/png")
        bridge.finishFile("empty_img_2")
        assertFalse("0-byte file must NOT be promoted", bridge.hasFile("empty_img_2"))
        assertEquals(2, filesFailed.get())

        // 3. Simulate a valid PNG file -> must succeed cleanly and be indexed
        val pngBytes = byteArrayOf(
            0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        )
        val b64 = android.util.Base64.encodeToString(pngBytes, android.util.Base64.NO_WRAP)
        bridge.beginFile("good_img_3", "image/png")
        bridge.writeFileChunk("good_img_3", b64)
        bridge.finishFile("good_img_3")

        assertTrue(bridge.hasFile("good_img_3"))
        assertEquals(1, filesMigrated.get())
        assertEquals("legacy_good_img_3.png", migratedFileMap["good_img_3"])
    }

    @Test
    fun testVaultMigrationIsolatesCorruptGzipAndBackfillsAttachmentsOnResume() = runBlocking {
        // Seed nuwa_vault with 1 healthy session (referencing attachment f_att_1), 1 truncated gzip, and 1 bad JSON gzip
        val vaultDir = File(context.filesDir, "nuwa_vault/sessions").apply { mkdirs() }
        val healthyJson = """
            {
              "id": "vault-s1",
              "title": "Vault 抢救测试",
              "createdAt": 1700000000000,
              "updatedAt": 1700000050000,
              "messages": [
                {
                  "id": "m1",
                  "role": "user",
                  "content": "带附件的老消息",
                  "files": [{"id": "f_att_1", "name": "photo.png", "size": 16, "isImage": true}],
                  "createdAt": 1700000010000
                },
                {
                  "id": "m2",
                  "parentId": "m1",
                  "role": "assistant",
                  "content": "老回复完好",
                  "status": "done",
                  "createdAt": 1700000020000
                }
              ]
            }
        """.trimIndent()
        GZIPOutputStream(FileOutputStream(File(vaultDir, "vault-s1.json.gz"))).use {
            it.write(healthyJson.toByteArray(Charsets.UTF_8))
        }
        // Corrupted gzip (random garbage bytes)
        File(vaultDir, "corrupt-gzip.json.gz").writeBytes(byteArrayOf(0x1F, 0x8B.toByte(), 0x08, 0xFF.toByte(), 0x00))
        // Valid gzip containing malformed JSON
        GZIPOutputStream(FileOutputStream(File(vaultDir, "corrupt-json.json.gz"))).use {
            it.write("{broken json".toByteArray(Charsets.UTF_8))
        }
        // Also seed a leftover crashed `.tmp` file to verify cleanup
        val strayTmp = File(attachmentStore.filesDirectory, "legacy_crashed.tmp").apply { writeText("partial") }

        val res1 = LegacyWebViewMigrator.migrateIfNeeded(context, db, prefs, attachmentStore, logStore)
        assertTrue(res1.ran)
        assertEquals(1, res1.vaultRescued)
        assertEquals(2, res1.vaultCorruptSkipped)
        assertFalse("Leftover .tmp must be cleaned", strayTmp.exists())

        val rescued = db.loadSession("vault-s1")
        assertNotNull(rescued)
        assertEquals("Vault 抢救测试", rescued!!.title)
        assertNull("Attachment was not yet migrated during vault-only pass", rescued.messages[0].files[0].localFileName)

        // Now simulate a resumed pass where the binary attachment was recovered on disk and same session re-arrives
        File(attachmentStore.filesDirectory, "legacy_f_att_1.png").writeBytes(
            byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
        )
        val backfilled = LegacyWebViewCodec.backfillMissingAttachments(
            existing = rescued,
            candidate = LegacyWebViewCodec.convertLegacySession(
                healthyJson,
                mapOf("f_att_1" to "legacy_f_att_1.png"),
            )!!,
        )
        assertNotNull(backfilled)
        db.saveSession(backfilled!!)
        assertEquals("legacy_f_att_1.png", db.loadSession("vault-s1")!!.messages[0].files[0].localFileName)
    }

    @Test
    fun testWalCheckpointAndAtomicAttachmentSurviveFreshReopen() {
        val sampleBytes = "atomic payload verify 12345".toByteArray(Charsets.UTF_8)
        val att = attachmentStore.saveBytes(sampleBytes, "novel.txt", "text/plain")
        val savedFile = attachmentStore.localFile(att)
        assertNotNull(savedFile)
        assertTrue(savedFile!!.readBytes().contentEquals(sampleBytes))
        val leftoverTmp = attachmentStore.filesDirectory.listFiles()?.filter { it.name.contains(".tmp.") }.orEmpty()
        assertTrue("No .tmp files should remain after atomic save", leftoverTmp.isEmpty())

        // Write a streaming checkpoint (persisted as STOPPED) + checkpoint WAL + close & reopen DB
        val sess = ChatSession(
            id = "stream-ckpt-1",
            title = "流式中断恢复",
            messages = listOf(
                ChatMessage(id = "u1", role = "user", content = "写一章小说"),
                ChatMessage(
                    id = "a1",
                    parentId = "u1",
                    role = "assistant",
                    content = "已经生成的 4000 字前半段内容",
                    blocks = listOf(
                        ReplyBlock.Thinking(text = "深度思考过程"),
                        ReplyBlock.Text(text = "已经生成的 4000 字前半段内容"),
                    ),
                    status = ReplyStatus.STREAMING,
                ),
            ),
            hasLoadedMessages = true,
        )
        db.saveSession(sess)
        db.checkpointWalPassive()
        db.close()

        val reopened = ChatDatabase(context)
        try {
            val loaded = reopened.loadSession("stream-ckpt-1")
            assertNotNull(loaded)
            assertEquals("已经生成的 4000 字前半段内容", loaded!!.messages[1].fullTextContent)
            assertEquals("深度思考过程", loaded.messages[1].fullThinkingContent)
            assertEquals(ReplyStatus.STOPPED, loaded.messages[1].status)
        } finally {
            reopened.close()
            db = ChatDatabase(context)
        }
    }

    @Test
    fun testSettingsPrefsSecretsCommitAndKeystoreRoundtrip() {
        val updated = AppSettings(
            authMode = AuthMode.API_KEY,
            apiKey = "sk-durability-test-secret-999",
            dshToken = "dsh-tok-888",
            rcAccessToken = "rc-acc-777",
            rcRefreshToken = "rc-ref-666",
            rcRankaiApiKey = "rk-key-555",
        )
        prefs.save(updated, sync = true)

        val freshPrefs = SettingsPrefs(context)
        val reloaded = freshPrefs.load()
        assertEquals("sk-durability-test-secret-999", reloaded.apiKey)
        assertEquals("dsh-tok-888", reloaded.dshToken)
        assertEquals("rc-acc-777", reloaded.rcAccessToken)
        assertEquals("rc-ref-666", reloaded.rcRefreshToken)
        assertEquals("rk-key-555", reloaded.rcRankaiApiKey)
    }
}
