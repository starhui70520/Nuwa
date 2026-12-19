package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import kotlinx.coroutines.CoroutineDispatcher
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID
import kotlin.coroutines.CoroutineContext

/**
 * 跨分页历史清理事务与二级库延迟回收（[HistoryCleanup]）真机测试。
 *
 * - **模块职责**：验证角色专属历史跨 `CLEANUP_PAGE_SIZE` 分页删除时的单库原子回滚、清空栅栏对异步持久化队列 [SessionPersistenceCoordinator] 同 ID 复用的隔离，以及崩溃后 [HistoryCleanup.recover] 对工坊库与检索库的重放幂等性。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；在隔离命名的 [ChatDatabase]、[KnowledgeDatabase]、[SearchIndexDatabase] 上通过 SQLite `BEFORE DELETE` 触发器注入跨页尾部中断故障。
 * - **核心约束**：
 *   1. 第二页末尾删除失败必须回滚第一页已删的所有会话正文与目录计数，且不产生残留清理日志。
 *   2. `clearAll` 后二次重放 `HistoryCleanup.recover` 若遇触发器中断须完整回滚工坊库，恢复后仅清理清空前的旧绑定与索引，严禁误删清空后新建的同 ID 或新会话。
 */
@RunWith(AndroidJUnit4::class)
class HistoryCleanupPagingDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefix = UUID.randomUUID().toString()
    private val chat = ChatDatabase(context, "$prefix-chat")
    private val studio = KnowledgeDatabase(context, "$prefix-studio")
    private val index = SearchIndexDatabase(context, "$prefix-search")
    private val files = AttachmentStore(context)
    private val ids = (0..CLEANUP_PAGE_SIZE).map { "private-" + it.toString().padStart(5, '0') }

    /** 关闭并移除测试私有的聊天库、角色工坊库与搜索索引库。 */
    @After fun close() {
        chat.close()
        studio.close()
        index.close()
        for (suffix in listOf("chat", "studio", "search")) context.deleteDatabase("$prefix-$suffix")
    }

    /** 创建带规范化消息树的单轮测试会话。 */
    private fun sample(id: String) = ChatSession(
        id = id, title = id, messages = listOf(ChatMessage(role = "user", content = id)),
    ).normalizedTree()

    /** 预置跨越 `CLEANUP_PAGE_SIZE + 1` 条角色私聊会话、项目群聊会话、其他角色会话及独立角色调用记录。 */
    private fun seed() {
        chat.saveSessionsBatch((ids + listOf("project", "other")).map(::sample), updateLegacySearchIndex = false)
        studio.writeTransaction {
            upsertCharacter(CharacterCard(id = "a", name = "A", persona = "card"))
            for (id in ids + "orphan") saveSessionBinding(SessionCreationBinding(
                id, SessionRoleMode.CHARACTER_CHAT, characterId = "a",
                groupId = if (id == ids.first()) "g" else null,
            ))
            saveSessionBinding(SessionCreationBinding("project", SessionRoleMode.CREATION_SESSION,
                groupId = "g", characterId = "a"))
            saveSessionBinding(SessionCreationBinding("other", SessionRoleMode.CHARACTER_CHAT, characterId = "b"))
            upsertCharacterCall(CharacterInvocationRecord(
                sessionId = "calls-only", assistantMessageId = "reply", characterId = "a", characterName = "A",
            ))
        }
    }

    /** 验证 `deleteCharacterHistory` 在第二页尾行触发 `ABORT` 时整事务无损回滚；移除故障后仅删除目标角色私聊并保留项目群聊与仅调用记录。 */
    @Test fun rollbackInSecondPageKeepsEveryBodyAndOnlyReportsWatchedDeletionsAfterCommit() {
        seed()
        val watched = setOf(ids.first(), ids.last(), "other", "project", "orphan", "missing")
        fun delete() = chat.deleteCharacterHistory(studio, "a", setOf("unsaved", ids.first()), watched)
        chat.writableDatabase.execSQL("CREATE TRIGGER fail_tail BEFORE DELETE ON sessions WHEN old.id='${ids.last()}' " +
            "BEGIN SELECT RAISE(ABORT, 'tail'); END")
        assertTrue(runCatching { delete() }.isFailure)
        assertEquals(ids.size + 2, chat.prepareCatalog())
        assertEquals(ids.first(), chat.loadSession(ids.first())?.id)
        assertNull(HistoryCleanup.pending(chat))
        chat.writableDatabase.execSQL("DROP TRIGGER fail_tail")
        val result = delete()
        assertEquals(ids.size, result.deletedCount)
        assertEquals(setOf(ids.first(), ids.last(), "unsaved"), result.affectedIds)
        assertEquals(CatalogCounts(2, 2), CatalogCounts.cached(chat.readableDatabase))
        assertTrue(HistoryCleanup.filterBindings(chat, studio.loadSessionBindings(listOf("project"))).containsKey("project"))
        HistoryCleanup.recover(chat, studio, files, index)
        assertEquals(setOf("project", "other"), studio.loadAllSessionBindings().keys)
        assertEquals(setOf("project", "other"), chat.catalog.page().rows.map { it.id }.toSet())
        assertTrue(studio.loadAllCharacters().isEmpty())
        assertFalse(studio.loadCharacterCallsForSession("calls-only").isEmpty())
    }

    /** 验证 `SessionPersistenceCoordinator.markAllDeleted()` 能用代数栅栏拦截旧流式检查点，同时允许相同会话 ID 的新提交与新检查点正常落盘。 */
    @Test fun clearFencesOldCheckpointsAndAllowsANewCommitWithTheSameId() {
        val tasks = ArrayDeque<Runnable>()
        val writer = object : CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) { tasks.addLast(block) }
        }
        val written = mutableListOf<String>()
        var inFlight = emptySet<String>()
        lateinit var queue: SessionPersistenceCoordinator
        queue = SessionPersistenceCoordinator(writer, { row, _ ->
            inFlight = queue.pendingSessionIds()
            written.add(row.title)
        }, {})
        val old = sample("reuse")
        val before = queue.enqueueCommit(old)
        assertEquals(setOf(old.id), queue.pendingSessionIds())
        queue.markAllDeleted()
        assertTrue(queue.pendingSessionIds().isEmpty())
        assertFalse(queue.enqueueCheckpoint(old, before))
        val next = old.copy(title = "new")
        val after = queue.enqueueCommit(next)
        assertFalse(queue.enqueueCheckpoint(old, before))
        assertTrue(queue.enqueueCheckpoint(next, after))
        while (tasks.isNotEmpty()) tasks.removeFirst().run()
        assertEquals(listOf("new"), written)
        assertEquals(setOf(old.id), inFlight)
        assertTrue(queue.pendingSessionIds().isEmpty())
    }

    /** 验证 `clearAll` 提交后若 `HistoryCleanup.recover` 在工坊库尾页中断则整体回滚工坊事务，且重试恢复时绝不波及清空后新写入的会话、绑定与 FTS 词条。 */
    @Test fun replayRollsBackTheWholeStudioAndLeavesPostClearSessionsAndPostingsAlone() {
        seed()
        index.indexSessionIncremental(sample("other"))
        chat.clearAll(studio)
        assertEquals(0, chat.prepareCatalog())
        chat.close()
        studio.close()
        studio.writableDatabase.execSQL("CREATE TRIGGER fail_tail BEFORE DELETE ON session_creation_bindings " +
            "WHEN old.session_id='${ids.last()}' BEGIN SELECT RAISE(ABORT, 'tail'); END")
        assertTrue(runCatching { HistoryCleanup.recover(chat, studio, files, index) }.isFailure)
        assertTrue(studio.loadSessionBindings(listOf(ids.first())).isNotEmpty())
        assertTrue(studio.loadCharacterCallsForSession("calls-only").isNotEmpty())
        studio.writableDatabase.execSQL("DROP TRIGGER fail_tail")
        chat.saveSession(sample("new"), updateSearchIndex = false)
        studio.saveSessionBinding(SessionCreationBinding("new", SessionRoleMode.CREATION_SESSION, groupId = "g"))
        index.indexSessionIncremental(sample("new"))
        repeat(2) { HistoryCleanup.recover(chat, studio, files, index) }
        assertEquals(setOf("new"), studio.historySessionIds())
        assertEquals(setOf("new"), index.getIndexedSessionTimestamps().keys)
        assertEquals("new", chat.catalog.page().rows.single().id)
        assertEquals("a", studio.loadAllCharacters().single().id)
        assertNull(HistoryCleanup.pending(chat))
    }
}
