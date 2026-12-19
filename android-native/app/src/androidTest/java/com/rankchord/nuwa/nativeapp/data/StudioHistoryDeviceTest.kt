package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

/**
 * 创作工坊与普通对话跨库视图融合及分页隔离（[StudioHistory]）真机测试。
 *
 * - **模块职责**：验证 [ChatDatabase] 与 [KnowledgeDatabase] 双 WAL 库独立运行时，高密项目组、稀疏项目组、角色专属会话与普通无绑定会话的双向分页互不干扰；验证主库未投递绑定日志与删除清理日志对二级工坊绑定的实时覆盖屏蔽、折叠项目导入预览定位、孤立工坊归属清理、全局自动压缩跨页角色会话豁免回滚，以及删除最后一张授权角色卡后的阵容防越权泄露。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；使用私有 UUID 前缀隔离创建聊天库、工坊库与内存暂存绑定表，联合测试 [StudioHistory]、[HistoryImportWriter]、[SessionBindingJournal] 与 [HistoryCleanup]。
 * - **核心约束**：
 *   1. 双库绝不使用 `ATTACH DATABASE`（确保各自保持 SQLite WAL 模式）；项目名称含单引号与中文（`"test ' project 中文"`）时参数化查询安全无注入。
 *   2. 项目组限定了 `characterIds` 后若唯一允许的角色被删，即使二级清理尚未跑完，`castFor` 也必须返回空阵容，严禁回退暴露未授权的无关角色卡。
 */
@RunWith(AndroidJUnit4::class)
class StudioHistoryDeviceTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "links-" + UUID.randomUUID()
    private val chat = ChatDatabase(app, "$name.db")
    private val studio = KnowledgeDatabase(app, "$name-studio.db")
    private val staged = mutableMapOf<String, SessionCreationBinding>()
    private val db = StudioHistory(chat, studio, staged)
    private val groupId = "test ' project 中文"
    private val hero = "studio-hero"

    /** 关闭并清理测试使用的聊天库、工坊库及按需创建的索引库。 */
    @After fun close() {
        chat.close()
        studio.close()
        app.deleteDatabase("$name.db")
        app.deleteDatabase("$name-studio.db")
        app.deleteDatabase("$name-index.db")
    }

    /** 构造按 11 取模交错置顶且制造 `updatedAt` 跨批并列的测试会话。 */
    private fun session(n: Int) = ChatSession(
        id = "s-$n", title = "标题 $n", createdAt = 10L, updatedAt = 20L + n / 200,
        isPinned = n % 11 == 0, pinnedAt = if (n % 11 == 0) 1_000L - n else null,
        rootMessageId = "answer",
        messages = listOf(ChatMessage(id = "answer", role = "user", content = "test")),
    )

    /** 构造指定会话到项目组（`CREATION_SESSION`）或专属角色（`CHARACTER_CHAT`）的绑定记录。 */
    private fun link(n: Int, group: String? = groupId) = SessionCreationBinding(
        "s-$n", if (group == null) SessionRoleMode.CHARACTER_CHAT else SessionRoleMode.CREATION_SESSION,
        groupId = group, characterId = if (group == null) hero else null, createdAt = 10000L - n,
    )

    /** 验证 2,167 条会话中 1,100 条密集项目、100 条稀疏项目、128 条专属角色与 839 条普通对话各自正反向游标翻页精确无误，且两库均保持 WAL 开启。 */
    @Test fun denseAndSparseProjectsAreIndependentFromOrdinaryPagesAndKeepBothWals() {
        val sessions = (1..2167).map(::session)
        chat.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        studio.writeTransaction {
            for (n in 1..1328) saveSessionBinding(when {
                n <= 1100 -> link(n)
                n <= 1200 -> link(n, "sparse")
                else -> link(n, null)
            })
            saveSessionBinding(link(9000, null))
        }
        val sort = compareByDescending<ChatSession> { it.updatedAt }.thenByDescending { it.id }
        val roleExpected = sessions.subList(1200, 1328).sortedWith(sort).first()
        assertEquals(roleExpected.id, db.dedicated(hero).page.rows.single().id)
        assertTrue(db.dedicated("other").page.rows.isEmpty())
        for ((id, expected) in listOf(groupId to sessions.take(1100), "sparse" to sessions.subList(1100, 1200))) {
            val all = mutableListOf<String>()
            var loaded = db.project(id, size = 37)
            while (true) {
                val page = loaded.page
                assertTrue(page.rows.size <= 37)
                assertEquals(page.rows.map { it.id }.toSet(), loaded.bindings.keys)
                assertTrue(loaded.bindings.values.all { it.groupId == id })
                all.addAll(page.rows.map { it.id })
                if (!page.hasOlder) break
                loaded = db.project(id, page.rows.last(), CatalogDirection.OLDER, size = 37)
                val previous = db.project(id, loaded.page.rows.first(), CatalogDirection.NEWER, size = 37)
                assertEquals(page.rows, previous.page.rows)
            }
            assertEquals(expected.sortedWith(sort).map { it.id }, all)
        }
        val all = mutableListOf<String>()
        var page = db.ordinary()
        while (true) {
            all.addAll(page.rows.map { it.id })
            if (!page.hasOlder) break
            val next = db.ordinary(page.rows.last(), CatalogDirection.OLDER)
            assertEquals(page.rows, db.ordinary(next.rows.first(), CatalogDirection.NEWER).rows)
            page = next
        }
        assertEquals(sessions.drop(1328).map { it.id }.toSet(), all.toSet())
        assertEquals(sessions.size - 1328, all.size)
        assertTrue(studio.writableDatabase.isWriteAheadLoggingEnabled)
        assertTrue(chat.writableDatabase.isWriteAheadLoggingEnabled)
        assertEquals(sessions.size, chat.catalog.count())
        assertEquals(1328, db.links(sessions.map { it.id }).size)
    }

    /** 验证主库待投递的绑定日志优先级高于工坊库旧绑定，会话删除后立即隐藏残留绑定且同 ID 重建为普通会话不继承旧项目归属，同时合并内存暂存绑定。 */
    @Test fun primaryBindingBeatsSecondaryUntilDeliveryAndCleanupImmediatelyHidesStaleLinks() {
        val session = session(1)
        studio.saveSessionBinding(link(1, "old"))
        val binding = link(1)
        chat.saveSession(session, binding = binding)
        assertTrue(db.ordinary().rows.isEmpty())
        assertTrue(db.project("old").page.rows.isEmpty())
        assertEquals(binding, db.project(groupId).bindings[session.id])
        SessionBindingJournal.recover(chat, studio)
        assertEquals(binding, db.project(groupId).bindings[session.id])
        chat.deleteSession(session.id)
        assertTrue(db.project(groupId).page.rows.isEmpty())
        assertTrue(db.links(setOf(session.id)).isEmpty())
        chat.saveSession(session)
        assertEquals(session.id, db.ordinary().rows.single().id)
        assertTrue(db.project(groupId).page.rows.isEmpty())
        staged["s-2"] = link(2, null)
        assertEquals(staged, db.links(setOf("s-2")))
    }

    /** 验证前 581 条最新会话全部属于折叠项目组时，导入更新该项目内焦点会话后 `importPreview` 能跳过整段绑定页直接返回普通对话首页并保留焦点项目链接。 */
    @Test fun importPreviewSkipsEntireBoundPagesAndFindsFocusInAFoldedProject() {
        val sessions = (1..900).map { n ->
            session(n).copy(isPinned = false, pinnedAt = null, updatedAt = n.toLong())
        }
        chat.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        studio.writeTransaction { for (n in 320..900) saveSessionBinding(link(n)) }
        val focus = sessions.last()
        val followUp = ChatMessage(id = "next", parentId = "answer", role = "assistant", content = "next")
        val source = HistoryImportSource.of(listOf(
            session(0).copy(isPinned = false, pinnedAt = null, updatedAt = 0),
            focus.copy(messages = focus.messages + followUp),
        ))
        val preview = HistoryImportWriter(chat, studio).write(source, null, emptySet(), {}) { imported ->
            val id = checkNotNull(imported.outcome.focusSessionId)
            assertEquals(focus.id, id)
            assertEquals(focus.id, imported.summaries[id]?.id)
            assertEquals(groupId, db.links(listOf(id))[id]?.groupId)
            db.importPreview {}
        }
        assertEquals((319 downTo 64).map { "s-$it" }, preview.rows.map { it.id })
        assertTrue(preview.hasOlder && !preview.hasNewer)
        assertEquals(preview, db.ordinary())
        assertEquals(64, db.ordinary(preview.rows.last(), CatalogDirection.OLDER).rows.size)
    }

    /** 验证工坊库中主库已不存在的孤立绑定/角色调用在外部归档导入同 ID 会话时：提交失败不留清理票据，提交成功后立即对读取隐藏并在重启 `HistoryCleanup.recover` 后彻底清除孤立归属。 */
    @Test fun orphanedOwnershipIsHiddenOnlyAfterCommitAndCleanedAfterRestart() {
        val lost = session(1)
        val independent = session(2)
        val existing = session(3)
        studio.saveSessionBinding(link(1, null))
        studio.saveSessionBinding(link(3))
        chat.saveSession(existing)
        studio.upsertCharacterCall(CharacterInvocationRecord(sessionId = independent.id, assistantMessageId = "m",
            characterId = hero, characterName = "old"))
        val incoming = listOf(lost, independent, existing)
        fun merge(fail: Boolean) {
            HistoryImportWriter(chat, studio).write(HistoryImportSource.of(incoming), null, emptySet(), {}) {
                assertEquals(setOf(existing.id), db.links(incoming.map { r -> r.id }).keys)
                assertEquals(setOf(lost.id, independent.id), db.importPreview {}.rows.map { r -> r.id }.toSet())
                check(!fail)
            }
        }
        assertTrue(runCatching { merge(true) }.isFailure)
        assertEquals(1, chat.catalog.count())
        assertTrue(HistoryCleanup.pending(chat)?.sessions.orEmpty().isEmpty())
        assertEquals(link(1, null), studio.loadAllSessionBindings()[lost.id])
        merge(false)
        assertEquals(setOf(lost.id, independent.id), HistoryCleanup.pending(chat)?.sessions.orEmpty())
        assertTrue(db.dedicated(hero).page.rows.isEmpty())
        assertEquals(setOf(lost.id, independent.id), db.ordinary().rows.map { it.id }.toSet())
        studio.writableDatabase.execSQL("CREATE TRIGGER fail BEFORE DELETE ON session_creation_bindings " +
            "BEGIN SELECT RAISE(ABORT, 'test'); END")
        fun recover() = SearchIndexDatabase(app, "$name-index.db").use { index ->
            HistoryCleanup.recover(chat, studio, AttachmentStore(app), index)
        }
        assertTrue(runCatching { recover() }.isFailure)
        assertTrue(db.links(listOf(lost.id)).isEmpty())
        assertTrue(studio.loadCharacterCallsForSession(independent.id).isNotEmpty())
        studio.writableDatabase.execSQL("DROP TRIGGER fail")
        chat.close()
        studio.close()
        repeat(2) { recover() }
        assertTrue(studio.loadCharacterCallsForSession(independent.id).isEmpty())
        assertTrue(HistoryCleanup.pending(chat)?.sessions.orEmpty().isEmpty())
        assertEquals(mapOf(existing.id to link(3)), studio.loadAllSessionBindings())
        assertTrue(studio.characterChatIds(hero).isEmpty())
        assertEquals(3, chat.catalog.count())
        assertEquals(lost.id, chat.loadSession(lost.id)?.id)
    }

    /** 验证 `disableAllCompactions` 分页回调查询工坊绑定排除 `CHARACTER_CHAT` 会话时，若中途回调抛错则全库原子回滚，正常完成则跨页精准豁免角色私聊。 */
    @Test fun globalCompactionChecksOffPageCharactersAndRollsBackIfExclusionsFail() {
        val sessions = (1..542).map { session(it).copy(autoCompact = true) }
        chat.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        val keep = listOf(1, 209, 530)
        studio.writeTransaction {
            keep.forEach { saveSessionBinding(link(it, null)) }
            saveSessionBinding(link(105))
        }
        var pages = 0
        fun change(fail: Boolean) = chat.disableAllCompactions(true) { ids ->
            check(!fail || ++pages != 2)
            db.links(ids).filterValues { it.mode == SessionRoleMode.CHARACTER_CHAT }.keys
        }
        assertTrue(runCatching { change(true) }.isFailure)
        assertTrue(chat.catalog.find(sessions.map { it.id }).all { it.autoCompact == true })
        assertEquals(539, change(false))
        assertEquals(0, change(false))
        for (n in keep + listOf(105, 511, 542)) assertEquals(n in keep, chat.loadSession("s-$n")?.autoCompact)
    }

    /** 验证限定单角色阵容的项目在删除该角色后（无论处于待清理日志屏蔽期还是物理删除后），项目可用角色阵容保持为空，绝不把无关角色暴露给该项目。 */
    @Test fun deletingTheLastAllowedCardCannotExposeUnrelatedCardsEvenWhileCleanupIsPending() {
        val old = CharacterCard(id = hero, name = "A", persona = "old")
        val other = CharacterCard(id = "other", name = "B", persona = "unrelated")
        studio.upsertCharacter(old)
        studio.upsertCharacter(other)
        studio.upsertCreationGroup(CreationGroup(groupId, "only A", characterIds = listOf(hero)))
        fun verifyRestricted() {
            val directory = studio.readStudioDirectory(chat)
            val state = CreationStudioUiState(characters = directory.characters)
            assertEquals(listOf(other.id), state.characters.map { it.id })
            assertTrue(state.castFor(directory.groups.single()).isEmpty())
            assertEquals(listOf(other.id), state.castFor(CreationGroup(name = "open")).map { it.id })
        }
        chat.deleteSessions(emptySet(), characterId = hero)
        verifyRestricted()
        studio.deleteCharacter(hero)
        chat.writableDatabase.delete(HistoryCleanup.TABLE, null, null)
        studio.close()
        verifyRestricted()
    }
}
