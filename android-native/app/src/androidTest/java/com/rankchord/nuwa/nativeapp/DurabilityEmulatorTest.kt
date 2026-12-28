package com.rankchord.nuwa.nativeapp

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SessionPersistenceCoordinator
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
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
import org.junit.Assume.assumeTrue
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
 * 真机/模拟器持久化耐用性、崩溃恢复与高频 WAL 并发压测套件。
 *
 * - **模块职责**：在真实 Android 存储栈与硬件/软件 Keystore 上验证：元数据更新绝不抹除损坏正文、旧版 WebView 桥接分块传输失败不提升残缺 `.tmp` 文件、`nuwa_vault` GZIP 抢救跳过损坏归档并支持续传回填附件、流式 `STREAMING` 检查点被动刷盘后重开收敛为 `STOPPED`、AndroidKeyStore `AES-GCM` 多凭据加解密往返、[SessionPersistenceCoordinator] 在 40 轮 x 6 并发检查点 + 并发读线程锤击下零锁冲突零回滚，以及 510 轮（~1.2MB）长篇连载真实闪存 WAL 写入延迟基准。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；联合调用 [ChatDatabase]、[SettingsPrefs]、[AttachmentStore]、[AppLogStore]、[SessionPersistenceCoordinator]、[LegacyWebViewMigrator] 与 [LegacyWebViewCodec]。
 * - **核心约束**：
 *   1. 注意本套件直接实例化默认名称的 [ChatDatabase] 与 [AttachmentStore] 并在 `@Before`/`@After` 中执行 `clearAll()`，仅应在专用模拟器或无个人数据的测试环境运行。
 *   2. 任何中途失败的 Base64 分块或 0 字节文件严禁进入 `migratedFileMap`；并发 WAL 读写下必须保证 0 次 SQLite 锁异常与 0 次状态回退。
 */
@RunWith(AndroidJUnit4::class)
class DurabilityEmulatorTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private var initialized = false
    private lateinit var db: ChatDatabase
    private lateinit var prefs: SettingsPrefs
    private lateinit var attachmentStore: AttachmentStore
    private lateinit var logStore: AppLogStore

    /** 初始化默认数据库、首选项、附件库与日志库（强制校验 `com.rankchord.nuwa.scalelab` 隔离测试包名，杜绝在日常正式包上误清空用户数据）。 */
    @Before
    fun setUp() {
        assumeTrue(
            "DurabilityEmulatorTest clears default storage and must only run under com.rankchord.nuwa.scalelab",
            context.packageName == "com.rankchord.nuwa.scalelab",
        )
        db = ChatDatabase(context)
        prefs = SettingsPrefs(context)
        attachmentStore = AttachmentStore(context)
        logStore = AppLogStore(context)
        initialized = true
        db.clearAll()
        attachmentStore.clearAllFiles()
        cleanupLegacyDirs()
        LegacyWebViewMigrator.resetMigrationFlags(prefs)
    }

    /** 清空测试写入的会话、附件与模拟旧版目录并关闭数据库连接。 */
    @After
    fun tearDown() {
        if (!initialized || context.packageName != "com.rankchord.nuwa.scalelab") return
        db.clearAll()
        attachmentStore.clearAllFiles()
        cleanupLegacyDirs()
        db.close()
    }

    /** 每个测试创建独立的旧库。不能沿用上一份旧库的失败重试清单。 */
    private fun cleanupLegacyDirs() {
        check(context.packageName == "com.rankchord.nuwa.scalelab")
        // A corrupt record deliberately leaves a retry cursor. Production must keep it
        // across restarts, but a newly seeded fixture has no previously imported rows.
        check(context.getSharedPreferences("nuwa_legacy_session_retries", android.content.Context.MODE_PRIVATE)
            .edit().clear().commit())
        File(context.filesDir, "nuwa_vault").deleteRecursively()
        File(context.dataDir, "app_webview/Default/IndexedDB/test_corrupt").deleteRecursively()
    }

    /** 验证当底层 `payload_json` 因异常损坏无法解码时，执行 `hasLoadedMessages = false` 的仅元数据重命名与置顶只更新目录列，绝不用空消息数组覆盖原始损坏负载。 */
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

    /** 验证旧版 JS 迁移桥 `LegacyJsBridge` 在收到非法 Base64 分块或 0 字节空文件时彻底删除临时文件并计入失败，仅完整有效 PNG 被原子提升并登记映射。 */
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

    /** 验证 `nuwa_vault` 抢救迁移自动清理残留 `.tmp`、隔离损坏 GZIP 与非法 JSON GZIP、成功导入健康会话，并在后续附件文件补齐时通过 `backfillMissingAttachments` 无损回填本地文件名。 */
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

    /** 验证附件原子落盘无 `.tmp.` 残留，且处于 `ReplyStatus.STREAMING` 的含思考块消息保存并执行 `checkpointWalPassive()` 后，冷重开数据库完整保留文本并自动归一化为 `ReplyStatus.STOPPED`。 */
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

    /** 验证五类敏感密钥/Token 经 [SettingsPrefs] 同步加密提交后，全新实例冷加载可从 AndroidKeyStore 无损解密还原。 */
    @Test
    fun testSettingsPrefsSecretsCommitAndKeystoreRoundtrip() {
        val updated = AppSettings(
            authMode = AuthMode.API_KEY,
            apiKey = "test-durability-secret-999",
            dshToken = "dsh-tok-888",
            rcAccessToken = "rc-acc-777",
            rcRefreshToken = "rc-ref-666",
            rcRankaiApiKey = "rk-key-555",
        )
        prefs.save(updated, sync = true)

        val freshPrefs = SettingsPrefs(context)
        val reloaded = freshPrefs.load()
        assertEquals("test-durability-secret-999", reloaded.apiKey)
        assertEquals("dsh-tok-888", reloaded.dshToken)
        assertEquals("rc-acc-777", reloaded.rcAccessToken)
        assertEquals("rc-ref-666", reloaded.rcRefreshToken)
        assertEquals("rk-key-555", reloaded.rcRankaiApiKey)
    }

    /** 构造指定轮数、单章填充长度及末轮回复状态的长篇小说链式对话树夹具。 */
    private fun buildNovelSession(
        id: String,
        rounds: Int,
        lastStatus: ReplyStatus = ReplyStatus.DONE,
        lastContent: String = "第 $rounds 章正文内容",
        bodyRepeat: Int = 8,
    ): ChatSession {
        val msgs = ArrayList<ChatMessage>(rounds * 2)
        var prevId: String? = null
        val filler = "夜色渐深，剧情稳步推进，伏笔逐渐揭晓。".repeat(bodyRepeat)
        for (i in 1..rounds) {
            val uId = "u-$id-$i"
            val aId = "a-$id-$i"
            val isLast = i == rounds
            val ans = if (isLast) lastContent else "第 $i 章：$filler"
            msgs.add(
                ChatMessage(
                    id = uId,
                    parentId = prevId,
                    selectedChildId = aId,
                    role = "user",
                    content = "推进第 $i 个剧情点",
                    status = ReplyStatus.DONE,
                    createdAt = 1_700_000_000_000L + i * 2L,
                )
            )
            msgs.add(
                ChatMessage(
                    id = aId,
                    parentId = uId,
                    selectedChildId = if (isLast) null else "u-$id-${i + 1}",
                    role = "assistant",
                    content = ans,
                    blocks = listOf(ReplyBlock.Text(id = "tb-$i", text = ans)),
                    status = if (isLast) lastStatus else ReplyStatus.DONE,
                    createdAt = 1_700_000_000_000L + i * 2L + 1L,
                )
            )
            prevId = aId
        }
        return ChatSession(
            id = id,
            title = "长篇连载压测",
            rootMessageId = msgs.firstOrNull()?.id,
            messages = msgs,
            createdAt = 1_700_000_000_000L,
            updatedAt = 1_700_000_000_000L + rounds * 1000L,
            hasLoadedMessages = true,
        )
    }

    /** 验证真实 SQLite WAL 模式下 40 轮正式提交与 240 个并发竞态检查点交织、同时后台读线程高频轮询目录/详情/搜索时，全程零读写锁错误且冷重开后精确停留在第 40 章定稿状态。 */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun testCoordinatorWithRealSqliteWal_racingCheckpointsAndConcurrentReadersNeverRollback() {
        runBlocking {
        val sid = "real-wal-stress-1"
        val persistErrors = AtomicInteger(0)
        val writer = Dispatchers.IO.limitedParallelism(1)
        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { s, updateSearch -> db.saveSession(s, updateSearchIndex = updateSearch) },
            checkpointWal = { truncate -> db.checkpointWal(truncate = truncate) },
            onPersistError = { _, _, _ -> persistErrors.incrementAndGet() },
        )

        // Concurrent reader thread hammering search + catalog + load while WAL writes run
        val readerStop = AtomicBoolean(false)
        val readerErrors = AtomicInteger(0)
        val readerThread = Thread {
            while (!readerStop.get()) {
                try {
                    db.loadCatalog()
                    db.loadSession(sid)
                    db.searchSessionIds("剧情")
                } catch (_: Throwable) {
                    readerErrors.incrementAndGet()
                }
            }
        }.apply { start() }

        val t0 = System.nanoTime()
        try {
            val totalRounds = 40
            for (r in 1..totalRounds) {
                val pendingSeq = coord.enqueueCommit(
                    buildNovelSession(sid, rounds = r, lastStatus = ReplyStatus.PENDING, lastContent = "")
                )
                val racing = (1..6).map { step ->
                    async(Dispatchers.Default) {
                        coord.enqueueCheckpoint(
                            buildNovelSession(sid, rounds = r, lastStatus = ReplyStatus.STOPPED, lastContent = "半截章节 $r-$step"),
                            expectedCommitSeq = pendingSeq,
                        )
                    }
                }
                coord.enqueueCommit(
                    buildNovelSession(sid, rounds = r, lastStatus = ReplyStatus.DONE, lastContent = "完整定稿章节 $r")
                )
                racing.awaitAll()
            }
            coord.flush(blocking = true)
        } finally {
            readerStop.set(true)
            readerThread.join(3000L)
        }
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0
        assertEquals("Zero SQLite write/lock errors expected under concurrent WAL load", 0, persistErrors.get())
        assertEquals("Zero SQLite reader lock errors expected under WAL non-exclusive tx", 0, readerErrors.get())

        // Simulate abrupt overnight kill & fresh cold reopen of SQLite database
        db.close()
        val reopened = ChatDatabase(context)
        try {
            val loaded = reopened.loadSession(sid)
            assertNotNull(loaded)
            assertEquals(80, loaded!!.messages.size)
            assertEquals(ReplyStatus.DONE, loaded.messages.last().status)
            assertEquals("完整定稿章节 40", loaded.messages.last().fullTextContent)
            assertTrue("Search index should find latest finalized chapter", reopened.searchSessionIds("完整定稿章节 40").contains(sid))
            android.util.Log.i(
                "NuwaDurabilityStress",
                "Real SQLite WAL 40-round + 240-racing-ckpt + concurrent readers passed in ${"%.1f".format(elapsedMs)}ms (0 errors, 0 rollbacks)"
            )
        } finally {
            reopened.close()
            db = ChatDatabase(context)
        }
        }
    }

    /** 压测 500~510 轮（1,020 条消息，约 1.2MB JSON）长篇连载会话在真实闪存 WAL 下流式检查点（免更索引）与定稿提交（含索引更新）的 P50 耗时与冷重开完整性。 */
    @Test
    fun testMegaNovel500RoundRealSqliteWalSaveAndReopenPerformance() {
        val sid = "mega-novel-500"
        var session = buildNovelSession(sid, rounds = 500, bodyRepeat = 18)
        db.saveSession(session, updateSearchIndex = true)

        val ckptTimesMs = DoubleArray(10)
        val commitTimesMs = DoubleArray(10)
        for (i in 0 until 10) {
            val nextRound = 501 + i
            val ckptSess = buildNovelSession(
                sid,
                rounds = nextRound,
                lastStatus = ReplyStatus.STOPPED,
                lastContent = "半截流式章节 $nextRound",
                bodyRepeat = 18,
            )
            val tCkpt = System.nanoTime()
            db.saveSession(ckptSess, updateSearchIndex = false)
            ckptTimesMs[i] = (System.nanoTime() - tCkpt) / 1_000_000.0

            session = buildNovelSession(
                sid,
                rounds = nextRound,
                lastStatus = ReplyStatus.DONE,
                lastContent = "最终完结章节 $nextRound",
                bodyRepeat = 18,
            )
            val tCommit = System.nanoTime()
            db.saveSession(session, updateSearchIndex = true)
            commitTimesMs[i] = (System.nanoTime() - tCommit) / 1_000_000.0
        }
        db.checkpointWal(truncate = false)
        db.close()

        val reopened = ChatDatabase(context)
        try {
            val loaded = reopened.loadSession(sid)
            assertNotNull(loaded)
            assertEquals(1020, loaded!!.messages.size)
            assertEquals(ReplyStatus.DONE, loaded.messages.last().status)
            assertEquals("最终完结章节 510", loaded.messages.last().fullTextContent)

            ckptTimesMs.sort()
            commitTimesMs.sort()
            val ckptP50 = ckptTimesMs[5]
            val commitP50 = commitTimesMs[5]
            android.util.Log.i(
                "NuwaDurabilityStress",
                "Mega 510-round (~1.2MB) real flash WAL: ckpt(no-search) p50=${"%.1f".format(ckptP50)}ms | " +
                    "commit(with-search) p50=${"%.1f".format(commitP50)}ms"
            )
        } finally {
            reopened.close()
            db = ChatDatabase(context)
        }
    }
}
