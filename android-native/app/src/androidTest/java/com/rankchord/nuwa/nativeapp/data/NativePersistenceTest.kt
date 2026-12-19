package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.AttachmentPolicy
import com.rankchord.nuwa.nativeapp.service.DraftAttachmentCheck
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okio.Buffer
import org.json.JSONObject
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import java.io.File
import java.util.UUID
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith

/**
 * 原生多库协同持久化治理（[ChatDatabase] / [KnowledgeDatabase] / [SearchIndexDatabase] / [AttachmentStore]）综合真机测试。
 *
 * - **模块职责**：覆盖跨百行批处理原子回滚、损坏正文在元数据改名下的无损保留、`clearAll` 与角色删除在二级库清理中断后的幂等重放、角色记忆乐观锁冲突（[StudioEditConflict]）、会话创作绑定日志（[SessionBindingJournal]）跨库投递恢复、角色+世界书单事务保存、流式导入长度校验及 Gemini 内联附件预检。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；每个测试使用 `governance-<uuid>` 前缀隔离三套 SQLite 数据库并追踪清理生成的附件文件，覆盖 `data`、`service` 与 `network` 跨层边界。
 * - **核心约束**：
 *   1. 跨多内部子批（>100 行）的 `saveSessionsBatch`、`disableAllCompactions`、`saveCharacterWithLore` 与 `importStudioPackage` 任一环节失败必须整事务回滚。
 *   2. 任何待清理的删除墓碑（角色删除/会话删除/全量清空）在 `HistoryCleanup` 完成前必须在读取视图中立即隐藏旧关联，且不得污染同 ID 重建的新会话或把已删项目组重新绑回。
 */
@RunWith(AndroidJUnit4::class)
class NativePersistenceTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefix = "governance-" + UUID.randomUUID().toString()
    private val chatName = "$prefix-chat.db"
    private val studioName = "$prefix-studio.db"
    private val searchName = "$prefix-search.db"
    private val store by lazy { AttachmentStore(context) }
    private val ownedFiles = mutableListOf<File>()
    private fun sample(id: String) = ChatSession(
        id = id, title = "样本",
        messages = listOf(ChatMessage(role = "user", content = "颜色"), ChatMessage(role = "assistant", content = "蓝色")),
    ).normalizedTree()

    /** 删除测试创建的隔离三库文件及所有追踪的本地测试附件。 */
    @After fun cleanTestFixtures() {
        for (name in listOf(chatName, studioName, searchName)) context.deleteDatabase(name)
        ownedFiles.forEach { it.delete() }
    }

    /** 验证超过首百行分块边界（第 105 行触发目录插入失败）时，`saveSessionsBatch` 回滚全部新增行与对既有会话标题的修改。 */
    @Test fun batchFailureBeyondFirstHundredRollsBackEveryRow() {
        val original = sample("original")
        ChatDatabase(context, chatName).use { db ->
            db.saveSession(original)
            db.writableDatabase.execSQL(
                "CREATE TRIGGER reject_last BEFORE INSERT ON session_catalog WHEN new.id = 'n105' " +
                    "BEGIN SELECT RAISE(ABORT, 'injected catalog failure'); END",
            )
            val batch = listOf(original.copy(title = "不能写入")) + (1..105).map { sample("n$it") }
            assertTrue(runCatching { db.saveSessionsBatch(batch, updateLegacySearchIndex = false) }.isFailure)
        }
        ChatDatabase(context, chatName).use { db ->
            assertEquals(listOf(original.id), db.loadCatalog().map { it.id })
            assertEquals(original, db.loadSession(original.id))
            assertNull(db.loadSession("n1"))
        }
    }

    /** 验证 `payload_json` 损坏不可读的会话在执行 `metadataOnly` 改名时原样保留损坏 JSON 不被空消息覆盖，且物理删除后再次迟到保存 `metadataOnly` 不会复活该行。 */
    @Test fun unreadableBodySurvivesRenameAndDeletedRowsStayDeleted() {
        val original = sample("session")
        ChatDatabase(context, chatName).use { db ->
            db.saveSession(original)
            val broken = """{"id":"session","messages":[null]}"""
            db.writableDatabase.execSQL("UPDATE sessions SET payload_json=? WHERE id=?", arrayOf(broken, original.id))
            assertNull(db.loadSession(original.id))
            db.saveSession(original.metadataOnly().copy(title = "改名"))
            assertEquals(broken, db.readRawSessionJson(original.id))
            db.deleteSession(original.id)
            db.saveSession(original.metadataOnly())
            assertTrue(db.loadCatalog().isEmpty())
            assertNull(db.readRawSessionJson(original.id))
        }
    }

    /** 验证 `clearAll` 在二级清理（工坊调用记录删除）首次被触发器打断后保持可恢复，故障解除后精确删除旧附件与工坊历史绑定而保留角色独立记忆与新附件，再次重放亦不伤及同 ID 新建会话。 */
    @Test fun clearInterruptedBeforeSecondaryCleanupIsRecoverableAndIdempotent() {
        val old = sample("reuse")
        val oldFile = File(store.filesDirectory, "$prefix-old.txt").also { ownedFiles.add(it); it.writeText("old") }
        val card = CharacterCard(id = "c", name = "角色", persona = "测试",
            memories = listOf(CharacterMemoryEntry(id = "m", characterId = "c", content = "独立记忆")))
        KnowledgeDatabase(context, studioName).use { studio ->
            studio.upsertCharacter(card)
            studio.saveSessionBinding(SessionCreationBinding(old.id, SessionRoleMode.CHARACTER_CHAT, characterId = card.id))
            for (id in listOf(old.id, "old-orphan")) {
                studio.upsertCharacterCall(CharacterInvocationRecord(
                    sessionId = id, assistantMessageId = "reply", characterId = "c", characterName = "角色",
                    characterReply = "旧的调用正文",
                ))
            }
            ChatDatabase(context, chatName).use { db ->
                db.saveSession(old)
                db.clearAll(studio.historySessionIds(), setOf(oldFile.name))
            }
        }
        val newFile = File(store.filesDirectory, "$prefix-new.txt").also { ownedFiles.add(it); it.writeText("new") }
        ChatDatabase(context, chatName).use { db ->
            KnowledgeDatabase(context, studioName).use { studio ->
                SearchIndexDatabase(context, searchName).use { index ->
                    studio.writableDatabase.execSQL("CREATE TRIGGER deny_delete BEFORE DELETE ON message_character_calls " +
                        "BEGIN SELECT RAISE(ABORT, 'interrupted'); END")
                    assertTrue(runCatching { HistoryCleanup.recover(db, studio, store, index) }.isFailure)
                    assertTrue(studio.loadAllSessionBindings().containsKey(old.id))
                    studio.writableDatabase.execSQL("DROP TRIGGER deny_delete")
                    HistoryCleanup.recover(db, studio, store, index)
                    assertFalse(oldFile.exists())
                    assertTrue(newFile.exists())
                    assertTrue(studio.historySessionIds().isEmpty())
                    assertEquals("独立记忆", studio.loadAllCharacters().single().memories.single().content)
                    db.saveSession(sample(old.id))
                    studio.saveSessionBinding(SessionCreationBinding(old.id, SessionRoleMode.CHARACTER_CHAT, characterId = "c"))
                    HistoryCleanup.recover(db, studio, store, index)
                    assertTrue(studio.loadAllSessionBindings().containsKey(old.id))
                    assertTrue(studio.loadCharacterCallsForSession(old.id).isEmpty())
                }
            }
        }
    }

    /** 验证角色记忆编辑器持过期快照提交时抛出 [StudioEditConflict]，无法撤销更新的同槽位新记忆或覆盖刚被置顶锁定的记忆文本，且带槽位记忆拒绝置顶（FL-36）。 */
    @Test fun anOlderMemoryEditorCannotUndoNewerSlotOwnersOrOverwritePinnedText() {
        val initial = CharacterMemoryEntry(id = "old", characterId = "c", slotKey = "颜色", content = "蓝色")
        val fact = CharacterMemoryEntry(id = "fact", characterId = "c", slotKey = "", content = "重要约定")
        KnowledgeDatabase(context, studioName).use { db ->
            db.upsertCharacter(CharacterCard(id = "c", name = "测试", persona = "测试", memories = listOf(initial, fact)))
            val old = db.loadAllCharacters().single().memories.first { it.id == "old" }
            val newer = old.copy(id = "new", content = "绿色")
            db.upsertCharacterMemory(newer)
            assertThrows(StudioEditConflict::class.java) {
                db.saveMemoryEdit(old.copy(keywords = listOf("旧草稿")), old)
            }
            val currentSlot = db.loadAllCharacters().single().memories.first { it.id == newer.id }
            assertEquals(newer.id, currentSlot.id)
            // FL-36: slot-keyed state memories cannot be pinned.
            db.saveMemoryEdit(currentSlot.copy(isPinned = true, updatedAt = currentSlot.updatedAt + 1), currentSlot)
            val normalizedSlot = db.loadAllCharacters().single().memories.first { it.id == newer.id }
            assertFalse(normalizedSlot.isPinned)

            val savedFact = db.loadAllCharacters().single().memories.first { it.id == fact.id }
            val pinned = savedFact.copy(isPinned = true, updatedAt = savedFact.updatedAt + 1)
            db.saveMemoryEdit(pinned, savedFact)
            assertThrows(StudioEditConflict::class.java) {
                db.saveMemoryEdit(savedFact.copy(content = "过期内容"), savedFact)
            }
            assertEquals(pinned, db.loadAllCharacters().single().memories.first { it.id == fact.id })
        }
        KnowledgeDatabase(context, studioName).use { reopened ->
            val memories = reopened.loadAllCharacters().single().memories.associateBy { it.id }
            val latestSlot = memories.getValue("new")
            assertEquals("绿色", latestSlot.content)
            assertFalse(latestSlot.isPinned)
            val latestFact = memories.getValue(fact.id)
            assertEquals("重要约定", latestFact.content)
            assertTrue(latestFact.isPinned)
        }
    }

    /** 验证批量应用提取记忆 `applyExtractedMemories` 遇单行失败时整体回滚，且成功应用一次后拒绝基于同一旧角色快照的重复重放。 */
    @Test fun memoryGroupRollsBackAndRefusesStaleSnapshot() {
        KnowledgeDatabase(context, studioName).use { studio ->
            val a = CharacterMemoryEntry(id = "a", characterId = "c", category = "状态", slotKey = "颜色", content = "蓝色")
            val b = a.copy(id = "b", slotKey = "地点", content = "站台")
            val card = CharacterCard(id = "c", name = "角色", persona = "测试", memories = listOf(a, b))
            studio.upsertCharacter(card)
            val snapshot = studio.loadAllCharacters().single()
            val changes = listOf(a.copy(content = "紫色"), b.copy(content = "车厢"))
            studio.writableDatabase.execSQL("CREATE TRIGGER deny_b BEFORE INSERT ON character_memories WHEN new.id='b' " +
                "BEGIN SELECT RAISE(ABORT, 'second row'); END")
            assertTrue(runCatching { studio.applyExtractedMemories(snapshot, changes) }.isFailure)
            assertEquals(snapshot, studio.loadAllCharacters().single())
            studio.writableDatabase.execSQL("DROP TRIGGER deny_b")
            studio.applyExtractedMemories(snapshot, changes)
            assertTrue(runCatching { studio.applyExtractedMemories(snapshot, changes) }.isFailure)
            val persisted = studio.loadAllCharacters().single().memories.associate { it.id to it.content }
            assertEquals(mapOf("a" to "紫色", "b" to "车厢"), persisted)
        }
    }

    /** 验证工坊库暂时不可写时会话绑定持久化在主库 [SessionBindingJournal] 中并在恢复后幂等投递；若会话已被删除并重建为普通会话，旧绑定绝不重放。 */
    @Test fun bindingIsRecoveredFromTheChatCommitAndNeverReplayedAfterDelete() {
        val session = sample("new-branch")
        val binding = SessionCreationBinding(session.id, SessionRoleMode.CREATION_SESSION, groupId = "group")
        KnowledgeDatabase(context, studioName).use { studio ->
            studio.upsertCreationGroup(CreationGroup(id = "group", name = "项目"))
            studio.writableDatabase.execSQL("CREATE TRIGGER reject_binding BEFORE INSERT ON session_creation_bindings " +
                "BEGIN SELECT RAISE(ABORT, 'offline'); END")
            ChatDatabase(context, chatName).use { db ->
                db.saveSession(session, binding = binding)
                assertTrue(runCatching { SessionBindingJournal.deliver(db, studio, binding) }.isFailure)
                assertEquals(binding, SessionBindingJournal.pending(db)[session.id])
            }
        }
        KnowledgeDatabase(context, studioName).use { studio ->
            studio.writableDatabase.execSQL("DROP TRIGGER reject_binding")
            ChatDatabase(context, chatName).use { db ->
                repeat(2) { SessionBindingJournal.recover(db, studio) }
                assertEquals(session, db.loadSession(session.id))
                assertEquals(binding, studio.loadAllSessionBindings()[session.id])
                assertTrue(SessionBindingJournal.pending(db).isEmpty())
                db.saveSession(session, binding = binding)
                db.deleteSession(session.id)
                studio.deleteSessionBindings(setOf(session.id))
                db.saveSession(sample(session.id))
                SessionBindingJournal.recover(db, studio)
                assertTrue(studio.loadAllSessionBindings().isEmpty())
            }
        }
    }

    /** 验证 `saveCharacterWithLore`（角色卡 + 受限项目成员追加 / 全库开放项目保持空数组 FL-44 + 内嵌世界书）与 `importStudioPackage` 均在单一 SQLite 事务内原子提交或整体回滚。 */
    @Test fun characterMembershipAndEmbeddedLoreUseOneTransaction() {
        val card = CharacterCard(id = "c", name = "new", persona = "sample")
        val group = CreationGroup(id = "group", name = "test", characterIds = listOf("existing"))
        val openGroup = CreationGroup(id = "open-group", name = "open")
        val lore = listOf("first", "reject").map { WorldbookEntry(groupId = group.id, title = it, content = "text") }
        KnowledgeDatabase(context, studioName).use { studio ->
            studio.upsertCharacter(card.copy(name = "old"))
            studio.upsertCreationGroup(group)
            studio.upsertCreationGroup(openGroup)
            studio.writableDatabase.execSQL("CREATE TRIGGER deny_lore BEFORE INSERT ON worldbook_entries " +
                "WHEN new.title='reject' BEGIN SELECT RAISE(ABORT, 'fail'); END")
            assertTrue(runCatching { studio.saveCharacterWithLore(card, group.id, lore, "") }.isFailure)
        }
        KnowledgeDatabase(context, studioName).use { studio ->
            assertEquals("old", studio.loadAllCharacters().single().name)
            assertTrue(studio.loadAllWorldbookEntriesByGroup().isEmpty())
            assertEquals(listOf("existing"), studio.loadAllCreationGroups().first { it.id == group.id }.characterIds)
            studio.writableDatabase.execSQL("DROP TRIGGER deny_lore")
            val snapshot = studio.saveCharacterWithLore(card, group.id, lore, "")
            assertEquals(listOf("existing", card.id), snapshot.groups.first { it.id == group.id }.characterIds)
            assertEquals(2, snapshot.worldbook[group.id]!!.size)
            // FL-44: open-roster group (empty characterIds) must stay open when attaching a character.
            val openSnapshot = studio.saveCharacterWithLore(card, openGroup.id, emptyList(), "")
            assertTrue(openSnapshot.groups.first { it.id == openGroup.id }.characterIds.isEmpty())
            studio.writableDatabase.execSQL("CREATE TRIGGER deny_group BEFORE INSERT ON creation_groups " +
                "BEGIN SELECT RAISE(ABORT, 'fail'); END")
            val payload = StudioPackagePayload(group = group, characters = listOf(card.copy(name = "bad")))
            assertTrue(runCatching { studio.importStudioPackage(payload) }.isFailure)
            assertEquals("new", studio.loadAllCharacters().single().name)
        }
    }

    /** 验证删除角色及私聊会话在工坊库中断后，重启恢复仅清理该角色卡、私聊绑定及项目成员引用，完整保留同项目的群聊创作会话。 */
    @Test fun interruptedCharacterDeleteReplaysOnlyItsPrivateChatAndMembership() {
        val card = CharacterCard(id = "c", name = "card", persona = "sample")
        val group = CreationGroup(id = "project", name = "test", characterIds = listOf("c", "other"))
        val privateChat = sample("private")
        val project = sample("project-chat")
        KnowledgeDatabase(context, studioName).use { studio ->
            studio.upsertCharacter(card)
            studio.upsertCreationGroup(group)
            studio.saveSessionBinding(SessionCreationBinding(privateChat.id, SessionRoleMode.CHARACTER_CHAT, characterId = card.id))
            studio.saveSessionBinding(SessionCreationBinding(project.id, SessionRoleMode.CREATION_SESSION, groupId = group.id))
            studio.writableDatabase.execSQL("CREATE TRIGGER deny_delete BEFORE DELETE ON characters " +
                "BEGIN SELECT RAISE(ABORT, 'interrupted'); END")
            ChatDatabase(context, chatName).use { db ->
                db.saveSessionsBatch(listOf(privateChat, project))
                db.deleteSessions(setOf(privateChat.id), card.id)
                SearchIndexDatabase(context, searchName).use { index ->
                    assertTrue(runCatching { HistoryCleanup.recover(db, studio, store, index) }.isFailure)
                }
            }
            assertEquals(2, studio.loadAllSessionBindings().size)
            assertEquals(group, studio.loadAllCreationGroups().single())
            studio.writableDatabase.execSQL("DROP TRIGGER deny_delete")
        }
        ChatDatabase(context, chatName).use { db ->
            KnowledgeDatabase(context, studioName).use { studio ->
                SearchIndexDatabase(context, searchName).use { index ->
                    repeat(2) { HistoryCleanup.recover(db, studio, store, index) }
                }
                assertNull(db.loadSession(privateChat.id))
                assertEquals(project, db.loadSession(project.id))
                assertEquals(setOf(project.id), studio.loadAllSessionBindings().keys)
                assertEquals(listOf("other"), studio.loadAllCreationGroups().single().characterIds)
                assertTrue(studio.loadAllCharacters().isEmpty())
            }
        }
    }

    /** 验证角色删除清理尚未在工坊库落盘前，工坊目录与 `StudioHistory.links` 已立即屏蔽该旧角色与旧绑定；清理完成后同 ID 导入的新会话亦不会继承旧角色绑定。 */
    @Test fun failedDeleteCannotRebindReusedId() {
        val card = CharacterCard(id = "old-role", name = "旧角色", persona = "本地测试")
        val session = sample("reused")
        val binding = SessionCreationBinding(session.id, SessionRoleMode.CHARACTER_CHAT, characterId = card.id)
        KnowledgeDatabase(context, studioName).use { studio ->
            studio.upsertCharacter(card)
            studio.upsertCreationGroup(CreationGroup(id = "g", name = "项目", characterIds = listOf(card.id, "survivor")))
            studio.saveSessionBinding(binding)
            ChatDatabase(context, chatName).use { db ->
                db.saveSession(session)
                db.deleteSessions(setOf(session.id), card.id)
            }
            studio.writableDatabase.execSQL("CREATE TRIGGER denied BEFORE DELETE ON session_creation_bindings " +
                "BEGIN SELECT RAISE(ABORT, 'readable but cannot delete'); END")
        }
        ChatDatabase(context, chatName).use { db ->
            KnowledgeDatabase(context, studioName).use { studio ->
                SearchIndexDatabase(context, searchName).use { index ->
                    assertTrue(runCatching { HistoryCleanup.recover(db, studio, store, index) }.isFailure)
                    assertEquals(binding, studio.loadAllSessionBindings()[session.id])
                    val visible = studio.readStudioDirectory(db)
                    val links = StudioHistory(db, studio, emptyMap()).links(listOf(session.id))
                    assertTrue(links.isEmpty())
                    assertTrue(visible.characters.isEmpty())
                    assertEquals(listOf("survivor"), visible.groups.single().characterIds)
                    studio.writableDatabase.execSQL("DROP TRIGGER denied")
                    HistoryCleanup.recover(db, studio, store, index)
                    val imported = sample(session.id).copy(title = "新会话")
                    db.saveSessionsBatch(listOf(imported), mustBeNew = setOf(session.id))
                    assertTrue(StudioHistory(db, studio, emptyMap()).links(listOf(session.id)).isEmpty())
                    assertEquals(imported, db.loadSession(session.id))
                }
            }
        }
    }

    /** 验证存在内存待投递或主库日志未投递的新项目会话绑定时拒绝删除项目组；解绑删除项目组后重放绑定恢复亦不会复活已删项目组。 */
    @Test fun bindingRetryCannotRestoreDeletedGroup() {
        val group = CreationGroup(id = "g", name = "项目")
        val session = sample("new-project")
        val binding = SessionCreationBinding(session.id, SessionRoleMode.CREATION_SESSION, groupId = group.id)
        val failed = mapOf(session.id to binding)
        ChatDatabase(context, chatName).use { db ->
            KnowledgeDatabase(context, studioName).use { studio ->
                studio.upsertCreationGroup(group)
                assertTrue(runCatching { studio.deleteSavedGroup(group.id, db, failed) }.isFailure)
                assertEquals(group, studio.loadAllCreationGroups().single())
                db.saveSession(session, binding = binding)
                assertTrue(runCatching { studio.deleteSavedGroup(group.id, db, emptyMap()) }.isFailure)
                assertEquals(binding, StudioHistory(db, studio, emptyMap()).links(listOf(session.id))[session.id])
                SessionBindingJournal.recover(db, studio)
                assertTrue(runCatching { studio.deleteSavedGroup(group.id, db, failed) }.isFailure)
                studio.deleteSavedGroup(group.id, db, emptyMap())
                SessionBindingJournal.recover(db, studio)
                assertTrue(studio.loadAllSessionBindings().isEmpty())
                assertTrue(studio.loadAllCreationGroups().isEmpty())
                assertEquals(session, db.loadSession(session.id))
            }
        }
    }

    /** 验证 `AttachmentStore.importStream` 严格核对声明字节长度，且 `unpackZipToAttachments` 超出 `maxCount` 失败时清理全部已解压文件不留残余。 */
    @Test fun streamLengthIsVerifiedAndAPartialZipLeavesNoNewOriginals() = runBlocking {
        val bytes = "ab".toByteArray()
        val before = store.storedFileNames()
        for (advertised in listOf(1L, 3L)) {
            assertTrue(runCatching { store.importStream(bytes.inputStream(), "test.txt", "text/plain", advertised, null) }.isFailure)
        }
        val zip = File.createTempFile(prefix, ".zip", context.cacheDir).also { ownedFiles.add(it) }
        ZipOutputStream(zip.outputStream()).use { output ->
            for (index in 1..2) {
                output.putNextEntry(ZipEntry("part-$index.txt"))
                output.write(bytes)
                output.closeEntry()
            }
        }
        assertTrue(runCatching { store.unpackZipToAttachments(zip, maxCount = 1) }.isFailure)
        assertEquals(before, store.storedFileNames())
        val files = store.unpackZipToAttachments(zip, maxCount = 2)
        for (selected in files) {
            val saved = checkNotNull(store.localFile(selected))
            ownedFiles.add(saved)
            assertArrayEquals(bytes, saved.readBytes())
        }
        assertEquals(2, files.size)
    }

    /** 验证 Gemini 协议将 PDF 编码为 `inlineData`、纯文本内联进 `text` 并准确统计 `RequestAttachments`，且 [DraftAttachmentCheck] 在发包前拦截路径穿越文件名与超大二进制附件。 */
    @Test fun inlineProviderMapsRealBytesAndRejectsUnsendableDraftBeforeTransport() = runBlocking {
        val document = store.importStream("document-mark".byteInputStream(), "file.txt", "text/plain", 0, null)
        val pdf = store.importStream("%PDF-synthetic".byteInputStream(), "file.pdf", "application/pdf", 0, null)
        for (f in listOf(document, pdf)) ownedFiles.add(checkNotNull(store.localFile(f)))
        var captured = ""
        val client = OkHttpClient.Builder().addInterceptor { chain ->
            val sink = Buffer()
            chain.request().body!!.writeTo(sink)
            captured = sink.readUtf8()
            throw IllegalStateException("offline")
        }.build()
        val api = AiStreamClient(store) { client }
        var trace: RequestAttachments? = null
        val params = StreamChatParams(ApiProtocol.GEMINI, "https://offline.invalid", "synthetic", false, "mock",
            "", emptyList(), null, ChatMessage(role = "user", content = "question", files = listOf(document, pdf)),
            onAttachmentsBuilt = { trace = it })
        runCatching { api.streamChat(params).collect() }
        val parts = JSONObject(captured).getJSONArray("contents").getJSONObject(0).getJSONArray("parts")
        assertEquals("application/pdf", parts.getJSONObject(0).getJSONObject("inlineData").getString("mimeType"))
        assertTrue(parts.getJSONObject(1).getString("text").contains("document-mark"))
        assertEquals(1, trace!!.inlineTextCount)
        assertEquals(1, trace!!.inlineBinaryCount)
        val settings = AppSettings(apiProtocol = ApiProtocol.GEMINI, authMode = AuthMode.API_KEY)
        val check = DraftAttachmentCheck(store, api)
        check.checkFiles(listOf(document, pdf), settings)
        assertTrue(runCatching { check.checkFiles(listOf(pdf.copy(localFileName = "../bad")), settings) }.isFailure)
        java.io.RandomAccessFile(store.localFile(pdf)!!, "rw").use { it.setLength(19 * AttachmentPolicy.MIB) }
        assertTrue(runCatching { check.checkFiles(listOf(pdf), settings) }.isFailure)
    }

    /** 验证即使 `session_catalog` 被部分清空且既有会话 `payload_json` 损坏，`loadCatalog` 仍能发现并修复全部会话，且 `mustBeNew` 约束严禁外部归档静默覆盖这些既有 ID。 */
    @Test fun partialOrUnreadableCatalogDoesNotHideAnExistingSessionFromImport() {
        val keep = sample("existing")
        val broken = sample("broken")
        ChatDatabase(context, chatName).use { db ->
            db.saveSessionsBatch(listOf(keep, broken, sample("visible")))
            db.writableDatabase.execSQL("DELETE FROM session_catalog WHERE id != 'visible'")
            db.writableDatabase.execSQL("UPDATE sessions SET payload_json = 'not-json' WHERE id = 'broken'")
            assertEquals(setOf(keep.id, broken.id, "visible"), db.loadCatalog().map { it.id }.toSet())
            assertNull(db.loadSession(broken.id))
            for (id in listOf(keep.id, broken.id)) {
                val archive = listOf(sample("fresh"), sample(id).copy(title = "外来副本"))
                assertTrue(runCatching {
                    db.saveSessionsBatch(archive, updateLegacySearchIndex = false, mustBeNew = setOf(id, "fresh"))
                }.isFailure)
            }
        }
        ChatDatabase(context, chatName).use { db ->
            assertEquals(keep, db.loadSession(keep.id))
            assertEquals("not-json", db.readRawSessionJson(broken.id))
            assertNull(db.loadSession("fresh"))
        }
    }

    /** 验证全局关闭自动压缩 `disableAllCompactions` 与批量置顶在遇到触发器失败或损坏 JSON 时绝不发布半成品修改，修复后按排除集精准更新普通会话。 */
    @Test fun batchRestoreAndPinFailureDoNotPublishPartialChanges() {
        val first = sample("a").copy(autoCompact = true)
        val second = sample("b").copy(autoCompact = true)
        val role = sample("role").copy(autoCompact = true)
        ChatDatabase(context, chatName).use { db ->
            db.saveSessionsBatch(listOf(first, second, role))
            db.writableDatabase.execSQL(
                "CREATE TRIGGER reject_b BEFORE INSERT ON session_catalog WHEN new.id = 'b' " +
                    "BEGIN SELECT RAISE(ABORT,'injected failure'); END",
            )
            assertTrue(runCatching { db.disableAllCompactions(true) }.isFailure)
            assertTrue(runCatching {
                db.saveSessionsBatch(listOf(first, second).map { it.metadataOnly().copy(isPinned = true) })
            }.isFailure)
            assertEquals(first, db.loadSession(first.id))
            assertFalse(db.loadCatalog().any { it.isPinned })
            db.writableDatabase.execSQL("DROP TRIGGER reject_b")
            db.writableDatabase.execSQL("UPDATE sessions SET payload_json = 'bad' WHERE id = 'b'")
            assertTrue(runCatching { db.disableAllCompactions(true) }.isFailure)
            assertEquals(first, db.loadSession(first.id))
            assertEquals("bad", db.readRawSessionJson("b"))
            db.saveSession(second)
            assertEquals(2, db.disableAllCompactions(true, setOf(role.id), now = 123))
        }
        ChatDatabase(context, chatName).use { db ->
            assertEquals(first.withCompactionOff(true, 123), db.loadSession(first.id))
            assertEquals(role, db.loadSession(role.id))
        }
    }

    /** 验证保存旧表单的角色资料 `saveCharacterWithLore` 仅更新角色元数据，绝不复活表单打开期间已被删除的记忆或覆盖并发更新/新增的记忆，同时校验错误 owner 删除记忆抛异常。 */
    @Test fun profileSaveDoesNotResurrectDeletedMemoriesOrUndoConcurrentEdits() {
        val deleted = CharacterMemoryEntry(id = "m", characterId = "c", content = "待删除")
        val old = deleted.copy(id = "v", content = "旧版")
        val form = CharacterCard(id = "c", name = "角色", persona = "原设定", memories = listOf(deleted, old))
        KnowledgeDatabase(context, studioName).use { db ->
            db.saveCharacterWithLore(form, null, emptyList(), "")
            db.upsertCharacterMemory(old.copy(content = "新版"))
            assertThrows(IllegalStateException::class.java) {
                db.deleteCharacterMemory(old.id, "stale-owner")
            }
            db.deleteCharacterMemory(deleted.id, form.id)
            db.upsertCharacterMemory(old.copy(id = "n", content = "新增"))
            db.saveCharacterWithLore(form.copy(name = "新名字"), null, emptyList(), "")
        }
        KnowledgeDatabase(context, studioName).use { db ->
            val card = db.loadAllCharacters().single()
            assertEquals("新名字", card.name)
            assertEquals(mapOf("v" to "新版", "n" to "新增"), card.memories.associate { it.id to it.content })
        }
    }

    /** 验证持有旧 `writeGeneration` 的滞后增量搜索快照在会话被标记删除或全库清空后返回 0 写入，绝不产生幽灵倒排文档，仅最新代数快照可正常入库。 */
    @Test fun lateSearchSnapshotsCannotRecreateDeletedOrClearedEntries() {
        val stale = sample("same")
        SearchIndexDatabase(context, searchName).use { index ->
            for (clear in listOf(false, true)) {
                val previous = index.writeGeneration
                index.indexSessionIncremental(stale, previous)
                assertTrue(index.getActiveDocCount() > 0)
                if (clear) index.clearAll() else index.markSessionsDeleted(listOf(stale.id))
                assertEquals(0, index.indexSessionIncremental(stale, previous))
                assertTrue(index.getIndexedSessionTimestamps().isEmpty())
                assertEquals(0L, index.getActiveDocCount())
            }
            val fresh = stale.copy(title = "新会话", updatedAt = 12345)
            assertTrue(index.indexSessionIncremental(fresh, index.writeGeneration) > 0)
            assertEquals(12345L, index.getIndexedSessionTimestamps()[fresh.id])
        }
    }
}
