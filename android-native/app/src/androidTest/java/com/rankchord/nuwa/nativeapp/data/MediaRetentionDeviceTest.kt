package com.rankchord.nuwa.nativeapp.data

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import androidx.core.database.sqlite.transaction
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.HistoryMediaIndex.Step
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.CharacterAvatarStore
import com.rankchord.nuwa.nativeapp.service.CharacterCardReader
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 历史媒体附件引用计数、垃圾回收与角色头像生命周期（[HistoryMediaIndex] / [CharacterAvatarStore]）真机测试。
 *
 * - **模块职责**：验证聊天附件在非激活隐藏分支共享引用、写事务回滚、草稿固定（pinning）与未刷盘写入器阻塞、旧版无触发器冷库分页回填、损坏 JSON 延迟删除、延迟 `clearAll` 防误删重导入/越界文件，以及角色头像尺寸收敛（768px）与视觉识卡透明图白底合成（1568px 不透明 JPEG）中的全链路安全性。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；在私有缓存目录隔离创建 [AttachmentStore]、[CharacterAvatarStore] 及三套临时数据库（[ChatDatabase]、[KnowledgeDatabase]、[SearchIndexDatabase]），并测试 [CharacterCardReader]。
 * - **核心约束**：
 *   1. 任何仍在任一会话（含未选中的兄弟分支 `side`、内存草稿 pin 集合、或尚未回填完毕的历史行、或 JSON 损坏无法解析的行）中可能被引用的受管媒体文件，严禁被提前物理 `unlink`。
 *   2. 垃圾回收器必须忽略不受管文件名与路径穿越输入（如 `../outside.bin` 或绝对路径）；群聊历史调用记录 [CharacterInvocationRecord] 引用的角色旧头像即使在角色卡删除后也必须保留至群聊绑定销毁。
 */
@RunWith(AndroidJUnit4::class)
class MediaRetentionDeviceTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefix = UUID.randomUUID().toString()
    private val home = File(app.cacheDir, "references-$prefix").apply { check(mkdir()) }
    private val files = AttachmentStore(app).inImportDirectory(File(home, "files"))
    private val portraits = CharacterAvatarStore(File(home, "portraits"))
    private val chat = ChatDatabase(app, "$prefix-history")
    private val studio = KnowledgeDatabase(app, "$prefix-studio")
    private val index = SearchIndexDatabase(app, "$prefix-search")

    /** 关闭三套隔离数据库并递归删除测试附件与头像沙盒目录。 */
    @After fun close() {
        chat.close()
        studio.close()
        index.close()
        for (suffix in listOf("history", "studio", "search")) app.deleteDatabase("$prefix-$suffix")
        home.deleteRecursively()
    }

    /** 向隔离附件库写入一份合成文本附件并返回其 [FileAttachment] 元数据。 */
    private fun draft() = files.saveBytes("fixture".toByteArray(), "fixture.txt", "text/plain")
    /** 构造将附件挂载在非当前激活分支（`side`，而 `selectedChildId = "live"`）上的多分支会话夹具。 */
    private fun session(id: String, file: FileAttachment) = ChatSession(
        id = id, title = id, rootMessageId = "root", messages = listOf(
            ChatMessage(id = "root", role = "assistant", content = "greeting", selectedChildId = "live"),
            ChatMessage(id = "side", role = "user", parentId = "root", files = listOf(file)),
            ChatMessage(id = "live", role = "user", parentId = "root", content = "other"),
        ),
    ).normalizedTree()

    /** 驱动媒体索引回填（`advance`）与垃圾回收分页（`collectPage`）直至 `Step.READY`，上限 20 步防止死循环。 */
    private fun drain(pinned: Set<String> = emptySet()) {
        repeat(20) {
            when (chat.media.advance()) {
                Step.MORE -> Unit
                Step.BLOCKED -> error("incomplete media index")
                Step.READY -> {
                    when (chat.media.collectPage(files, pinned) { true }) {
                        Step.MORE -> Unit
                        Step.BLOCKED -> error("collector was blocked")
                        Step.READY -> return
                    }
                }
            }
        }
        error("unbounded media retry")
    }

    /** 验证两个会话在非活跃分支共享同一附件时，删除首个会话并重开后附件仍保留，直至最后一个引用会话删除并重开后才物理回收且清空票据。 */
    @Test fun sharedInactiveBranchSurvivesFirstDeleteAndReclaimsAfterLastCommitAcrossRestart() {
        val item = draft()
        val left = session("a", item)
        assertFalse(left.visibleMessages().any { it.id == "side" })
        chat.saveSessionsBatch(listOf(left, session("b", item)), updateLegacySearchIndex = false)
        chat.deleteSession("a")
        chat.close()
        drain()
        assertNotNull(files.localFile(item))
        chat.deleteSession("b")
        chat.close()
        drain()
        assertNull(files.localFile(item))
        chat.close()
        drain()
        assertFalse(chat.media.hasTickets())
    }

    /** 验证未提交写事务内的会话提交、绑定日志、媒体回填与删除在事务回滚及关闭重开后，对目录、搜索日志、绑定日志与媒体索引均不留任何脏状态。 */
    @Test fun historyReadersObserveWriterRollbackAndReopen() {
        val catalog = chat.catalog
        val journal = chat.searchJournal
        val media = chat.media
        val saved = ChatSession(id = "saved", title = "saved")
        val staged = ChatSession(id = "staged", title = "staged")
        val binding = SessionCreationBinding(staged.id, SessionRoleMode.CHARACTER_CHAT, characterId = "actor")
        chat.saveSession(saved, updateSearchIndex = false)
        val originalTickets = journal.page(0)
        assertEquals(setOf(saved.id), originalTickets.keys)
        assertFalse(media.hasTickets())
        assertEquals(saved.id, catalog.page().rows.single().id)
        chat.close()

        val legacyBody = ChatDatabase.encodeSession(session(saved.id, draft()))
        val db = chat.writableDatabase
        db.beginTransactionNonExclusive()
        try {
            val committed = checkNotNull(chat.commitSession(staged, binding))
            assertEquals(checkNotNull(committed.ticket), journal.page(0).getValue(staged.id))
            assertEquals(binding, SessionBindingJournal.pending(chat)[staged.id])

            // Only the current writer can see this legacy attachment before rollback.
            db.execSQL("UPDATE sessions SET payload_json=? WHERE id=?", arrayOf(legacyBody, saved.id))
            assertEquals(Step.MORE, media.advance())
            chat.deleteSession(saved.id)
            assertTrue(media.hasTickets())
            assertTrue(HistoryCleanup.hidesSession(chat, saved.id))
            assertEquals(staged.id, catalog.page().rows.single().id)
        } finally {
            db.endTransaction() // Deliberately roll back the entire edit, including both journals.
        }

        chat.close()
        assertEquals(saved.id, catalog.page().rows.single().id)
        assertEquals(originalTickets, journal.page(0))
        assertTrue(SessionBindingJournal.pending(chat).isEmpty())
        assertNull(HistoryCleanup.pending(chat))
        assertFalse(media.hasTickets())
        assertEquals(Step.READY, media.advance())
    }

    /** 验证删除事务回滚、持久化写入器未刷盘（回调返回 `false` 触发 `Step.BLOCKED`）以及活跃草稿固定集合（`pinned`）三重防线均能阻止附件被误删。 */
    @Test fun rollbackDraftPinAndUnflushedWriterCannotLoseMedia() {
        val item = draft()
        val name = requireNotNull(item.localFileName)
        chat.saveSession(session("saved", item))
        val db = chat.writableDatabase
        assertTrue(runCatching {
            db.transaction(exclusive = false) {
                db.delete("sessions", "id=?", arrayOf("saved"))
                check(false) { "rollback" }
            }
        }.isFailure)
        chat.media.retire(listOf(name))
        drain()
        assertNotNull(files.localFile(item))
        chat.deleteSession("saved")
        assertEquals(Step.BLOCKED, chat.media.collectPage(files, emptySet()) { false })
        drain(setOf(name))
        assertNotNull(files.localFile(item))
        chat.media.retire(listOf(name))
        drain()
        assertNull(files.localFile(item))
    }

    /** 验证删去媒体表与触发器模拟旧库升级时，跨页（103 行）回填期间回收器保持 `Step.BLOCKED` 保护尾页非活跃分支附件，直至回填完成且引用会话删除后才安全清理。 */
    @Test fun coldLegacyUpgradeResumesAfterFirstPageAndProtectsAllBranches() {
        val item = draft()
        val db = chat.writableDatabase
        for (kind in listOf("insert", "update", "delete")) db.execSQL("DROP TRIGGER media_$kind")
        for (table in listOf("media_refs", "media_retired", "media_backfill")) db.execSQL("DROP TABLE $table")
        db.transaction(exclusive = false) {
            for (i in 0..102) {
                val id = "row-" + i.toString().padStart(4, '0')
                val body = if (i == 102) session(id, item) else ChatSession(id = id, title = id)
                db.execSQL("INSERT INTO sessions(id,title,updated_at,payload_json) VALUES(?,?,?,?)",
                    arrayOf<Any>(id, id, 10, ChatDatabase.encodeSession(body)))
            }
        }
        chat.close()
        chat.media.retire(listOf(requireNotNull(item.localFileName)))
        assertEquals(Step.MORE, chat.media.advance())
        assertEquals(Step.BLOCKED, chat.media.collectPage(files, emptySet()) { true })
        chat.close()
        drain()
        assertNotNull(files.localFile(item))
        chat.deleteSession("row-0102")
        drain()
        assertNull(files.localFile(item))
    }

    /** 验证当某会话 `payload_json` 损坏导致无法扫描引用时，媒体推进与回收挂起为 `Step.BLOCKED` 拒绝删文件；待合法会话覆盖修复并随后移除引用后立即恢复正常回收。 */
    @Test fun damagedPayloadDefersUnlinkAndCorrectedReplacementRestartsCleanup() {
        val item = draft()
        chat.saveSession(session("a", item))
        chat.writableDatabase.execSQL(
            "UPDATE sessions SET payload_json=? WHERE id='a'", arrayOf("{\"localFileName\":"),
        )
        assertEquals(Step.BLOCKED, chat.media.advance())
        assertEquals(Step.BLOCKED, chat.media.collectPage(files, emptySet()) { true })
        assertNotNull(files.localFile(item))
        chat.saveSession(session("a", item))
        drain()
        assertNotNull(files.localFile(item))
        chat.saveSession(ChatSession(id = "a", title = "removed"))
        drain()
        assertNull(files.localFile(item))
    }

    /** 验证 `clearAll` 延迟二级清理执行前若同内容附件已被重新导入，[HistoryCleanup.recover] 仅清理无引用的旧文件且拒绝删除未知文件或越界路径。 */
    @Test fun delayedClearDoesNotDeleteReimportedContentOrUnknownFiles() {
        val item = draft()
        val other = draft()
        chat.saveSession(session("old", item))
        chat.clearAll(studio, files.storedFileNames())
        chat.close()
        chat.saveSession(session("restored", item))
        HistoryCleanup.recover(chat, studio, files, index)
        assertNull(files.localFile(other))
        assertNotNull(files.localFile(item))
        val local = File(files.filesDirectory, "unknown.bin").apply { writeText("retain") }
        val outside = File(home, "outside.bin").apply { writeText("retain") }
        chat.media.retire(listOf(local.name, "../outside.bin", outside.absolutePath))
        drain()
        assertTrue(local.exists() && outside.exists())
        assertNotNull(files.localFile(item))
    }

    /** 验证旧版迁移文档（`legacy_*` 常见扩展名）仅在引用会话全部删除后被回收，而未知扩展名的非受管文件始终保留。 */
    @Test fun migrationDocumentsRetireOnlyWhenNotReferencedAndIgnoreUnmanagedNames() {
        val items = listOf("pdf", "txt", "json", "bin").map { ext ->
            val name = "legacy_tag-02.$ext"
            File(files.filesDirectory, name).writeText("retained data")
            FileAttachment(name = name, size = 13, isImage = false, mimeType = "text/plain", localFileName = name)
        }
        for (item in items) chat.saveSession(session(item.id, item))
        val unknown = File(files.filesDirectory, "legacy_a.else").apply { writeText("preserve") }
        chat.media.retire(items.mapNotNull { it.localFileName } + unknown.name)
        drain()
        assertTrue(items.all { files.localFile(it) != null })
        chat.deleteSessions(items.map { it.id }.toSet())
        drain()
        assertTrue(items.none { files.localFile(it) != null })
        assertTrue(unknown.isFile)
    }

    /** 验证尚未落盘的新建角色调用可通过 `live` 活跃集合保护头像快照，落盘后改由数据库引用保护，直至会话绑定删除后回收。 */
    @Test fun pendingActorCanKeepItsSnapshotUntilDatabasePublication() {
        val portrait = File(portraits.save(image()))
        val live = setOf(portrait.name)
        portraits.collect(studio.referencedAvatars() + live, 1L, live)
        assertTrue(portrait.isFile)
        studio.upsertCharacterCall(CharacterInvocationRecord(
            sessionId = "s", assistantMessageId = "m", characterId = "a", characterName = "Actor",
            avatarUri = portrait.path,
        ))
        portraits.collect(studio.referencedAvatars(), 1L)
        assertTrue(portrait.isFile)
        studio.deleteSessionBindings(listOf("s"))
        portraits.collect(studio.referencedAvatars(), 1L)
        assertFalse(portrait.exists())
    }

    /** 生成一张 2100x160 全透明 ARGB_8888 PNG 字节数组，用于测试超宽图缩放与透明通道白底合成。 */
    private fun image(): ByteArray {
        val bitmap = Bitmap.createBitmap(2100, 160, Bitmap.Config.ARGB_8888)
        return try {
            bitmap.eraseColor(Color.TRANSPARENT)
            ByteArrayOutputStream().use { out ->
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, out))
                out.toByteArray()
            }
        } finally {
            bitmap.recycle()
        }
    }

    /** 验证角色头像保存拒绝非法字节、将 2100px 宽图等比收敛至 768px PNG，且角色卡删除后仍被群聊历史调用记录 (`file://` URI) 固定直至群聊解绑。 */
    @Test fun storedAvatarsAreBoundedAndPinnedByHistoricalGroupCalls() {
        assertTrue(runCatching { portraits.save("not an image".toByteArray()) }.isFailure)
        val file = File(portraits.save(image()))
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, bounds)
        assertEquals(768, bounds.outWidth)
        assertEquals("image/png", bounds.outMimeType)
        val card = CharacterCard(id = "a", name = "A", persona = "test", avatarUri = file.path)
        portraits.collect(emptySet(), 1)
        assertTrue(file.exists())
        studio.upsertCharacter(card)
        portraits.collect(studio.referencedAvatars(), Long.MAX_VALUE)
        assertTrue(file.exists())
        studio.upsertCharacterCall(CharacterInvocationRecord(
            sessionId = "group", assistantMessageId = "m", characterId = card.id,
            characterName = card.name, avatarUri = file.toURI().toString(),
        ))
        studio.upsertCharacter(card.copy(avatarUri = null))
        studio.deleteCharacter(card.id)
        portraits.collect(studio.referencedAvatars(), 1, setOf(file.name))
        assertTrue(file.exists())
        studio.deleteSessionBindings(listOf("group"))
        portraits.collect(studio.referencedAvatars(), 1)
        assertFalse(file.exists())
    }

    /** 验证普通无元数据截图经 [CharacterCardReader] 读取时在发往多模态模型前已缩放为 1568px 宽、4MB 以内、去除透明通道合成浅底的不透明 JPEG。 */
    @Test fun plainScreenshotProducesBoundedOpaqueJpegBeforeAnyModelCall() {
        val reader = CharacterCardReader(portraits::save) { CharacterAvatarStore.visionJpeg(it, 4 * 1024 * 1024) }
        val bytes = (reader.read(image().inputStream()) as CharacterCardReader.Result.Image).jpeg
        assertTrue(bytes.size in 1..4 * 1024 * 1024)
        val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
        try {
            assertEquals(1568, bitmap.width)
            assertFalse(bitmap.hasAlpha())
            assertTrue(Color.red(bitmap.getPixel(20, 20)) >= 245)
        } finally {
            bitmap.recycle()
        }
        assertTrue(runCatching { reader.read("broken".byteInputStream()) }.isFailure)
        assertTrue(runCatching { CharacterAvatarStore.visionJpeg(image(), 5) }.isFailure)
    }
}
