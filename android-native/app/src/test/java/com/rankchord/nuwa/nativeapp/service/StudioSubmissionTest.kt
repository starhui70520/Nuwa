package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.viewmodel.commitStudioEdit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/**
 * 创作工坊表单防重提交（`StudioSubmission`）、事务提交协调（`commitStudioEdit`）与草稿合并单元测试。
 *
 * - 模块职责：验证 `StudioSubmission` 防连点与过期回调隔离、脱离编辑器后的立绘结算、`DraftPortraits` 失败重试保护、
 *   `commitStudioEdit` 已落库但 UI 刷新失败时的防重插通知、事务回滚/取消保护、`WorldbookDraft` 不可变基线修订，以及 `CardDraftFields.fillUnchanged` 用户手改优先合并。
 * - 调用链与依赖：连接角色/企划/世界书编辑弹窗 UI（`CharacterCreationSheets`、`WorldbookEditor`、`StudioSubmissionDialog`）与 `ChatViewModel` 数据库写入。
 * - 核心约束：
 *   1. 提交进行中忽略连点；只有当前在途提交的首次成功回调才能推进关闭导航，旧轮失败重试前的残余回调一律忽略。
 *   2. `commitStudioEdit` 严格区分「数据库事务未提交（`committed = false`）」与「事务已持久化但后续内存刷新报错（`committed = true`）」，后者必须按已完成关闭表单以防用户再次点击造成重复插入。
 *   3. AI 视觉识别异步返回时，`CardDraftFields.fillUnchanged` 仅回填用户尚未动过的初始字段，用户已手动修改或主动清空的字段绝对优先。
 */
class StudioSubmissionTest {
    /**
     * 验证连续双击保存只发起一次提交，失败后允许重新提交，且前一次请求的迟到确认既不会干扰新一轮保存也不会导致重复导航。
     */
    @Test fun doubleTapAndStaleAcknowledgementsNeverReopenOrAdvanceTheNextSave() {
        val states = mutableListOf<Boolean>()
        val submissions = StudioSubmission { states.add(it) }
        val replies = mutableListOf<(Boolean) -> Unit>()
        var navigations = 0
        fun save() = submissions.submit({ replies.add(it) }) { navigations++ }
        save()
        save()
        assertEquals(1, replies.size)
        replies.first()(false)
        assertEquals(0, navigations)
        save()
        replies.first()(true)
        assertEquals(listOf(true, false, true), states)
        replies.last()(true)
        replies.last()(true)
        assertEquals(1, navigations)
        assertEquals(listOf(true, false, true, false), states)
    }

    /**
     * 验证提交尚未返回时用户提前关闭编辑器：绝不误关后续新开的替代弹窗，未选用的临时头像立即清理，而正在提交的头像待事务结果返回后按成功保留、失败回收精准结算。
     */
    @Test fun detachedEditorCannotDismissItsReplacementButStillSettlesItsPortrait() {
        for (saved in listOf(true, false)) {
            val released = mutableListOf<String>()
            val portraits = DraftPortraits { released.addAll(it) }
            portraits.track("chosen")
            portraits.track("unused")
            val scope = StudioSubmission {}
            lateinit var result: (Boolean) -> Unit
            scope.submit({ result = it }, portraits.holdForCommit("chosen")) { fail() }
            scope.close()
            portraits.close()
            assertEquals(listOf("unused"), released)
            result(saved)
            assertEquals(if (saved) listOf("unused") else listOf("unused", "chosen"), released)
            scope.submit({ fail("detached") })
        }
    }

    /**
     * 验证保存失败留在编辑页等待重试期间：既不误删数据库中原有的既有头像，也不提前销毁当前草稿选中的新头像，直至重试成功移交后安全关闭。
     */
    @Test fun failedSaveKeepsTheDraftForRetryAndNeverRetiresAnExistingPortrait() {
        val files = DraftPortraits { fail("wrongly purged $it") }
        files.holdForCommit("in-database")(false)
        files.track("draft")
        files.holdForCommit("draft")(false)
        files.holdForCommit("draft")(true)
        files.close()
    }

    /**
     * 验证数据库事务已成功提交但 `publish` 刷新抛错时，`failed` 与 `complete` 均收到 `committed = true`，避免诱导用户重复点击产生重复记录。
     */
    @Test fun durableWriteAndFailedRefreshDoNotInviteDuplicateInserts() = runBlocking {
        val calls = mutableListOf<String>()
        commitStudioEdit(
            transaction = { calls += "commit"; 7 },
            publish = { calls += "refresh:$it"; error("publication") },
            failed = { _, committed -> calls += "error:$committed" },
            complete = { calls += "done:$it" },
        )
        assertEquals(listOf("commit", "refresh:7", "error:true", "done:true"), calls)
    }

    /**
     * 验证事务阶段抛出业务异常或 `CancellationException` 时，绝不调用 `publish`，保持 `complete(false)` 留住草稿，且取消异常原样向外传播。
     */
    @Test fun rollbackAndCancellationNeverPublishOrCloseTheDraft() = runBlocking {
        val finished = mutableListOf<Boolean>()
        var classified = 0
        for (error in listOf(IllegalStateException("full"), CancellationException("gone"))) {
            try {
                commitStudioEdit<Unit>(
                    transaction = { throw error }, publish = { fail() },
                    failed = { _, committed -> assertFalse(committed); classified++ },
                    complete = { finished.add(it) },
                )
                assertFalse(error is CancellationException)
            } catch (stop: CancellationException) {
                assertSame(error, stop)
            }
        }
        assertEquals(1, classified)
        assertEquals(listOf(false, false), finished)
    }

    /**
     * 验证 `WorldbookDraft` 裁剪空白与分隔符（顿号/斜杠/逗号）生成稳定词条 ID，基于已存词条二次编辑时保持原 ID、`createdAt` 与 `original` 快照不变，且跨企划混用时立即抛错。
     */
    @Test fun retryUsesTheSameWorldbookDraftAndDoesNotModifyItsBase() {
        val draft = WorldbookDraft("project").copy(
            title = "  title  ", keywordsRaw = " north、 east / west ", content = "  text ",
            enabled = false, allowedChars = setOf("character"),
        )
        assertTrue(draft.ready)
        assertFalse(draft.copy(content = " ").ready)
        val saved = draft.toEntry()
        assertEquals(listOf("north", "east", "west"), saved.keywords)
        assertEquals(listOf("Night City", "雨夜"), draft.copy(keywordsRaw = "Night City、雨夜").toEntry().keywords)
        assertEquals(draft.id, saved.id)
        assertEquals("  text ", draft.content)
        assertFalse(saved.enabled)
        val revision = WorldbookDraft("project", saved).copy(content = "different")
        assertEquals(saved.id, revision.toEntry().id)
        assertEquals(saved.createdAt, revision.toEntry().createdAt)
        assertEquals(saved, revision.original)
        assertEquals("text", revision.original!!.content)
        assertThrows(IllegalArgumentException::class.java) { WorldbookDraft("other", saved) }
    }

    /**
     * 验证延迟返回的 AI 视觉识别草稿仅填充用户未编辑过的字段，保留用户手动输入的新名字与主动清空的开场白，且空白识别结果不会抹除原有字段。
     */
    @Test fun userTextAndExplicitClearsWinOverDelayedVisionFields() {
        val started = CardDraftFields("old", "nick", "original", "intro")
        val edited = started.copy(name = "new", greeting = "")
        val draft = ImportedCharacterDraft(
            name = "reader", aliases = listOf("a", "b"), persona = "story",
            openingGreeting = "hello", sourceKind = ImportedCharacterSourceKind.AI_VISION,
        )
        assertEquals(CardDraftFields("new", "a、b", "story", ""), edited.fillUnchanged(started, draft))
        val empty = draft.copy(name = " ", aliases = emptyList(), persona = "", openingGreeting = "")
        assertEquals(started, started.fillUnchanged(started, empty))
    }
}
