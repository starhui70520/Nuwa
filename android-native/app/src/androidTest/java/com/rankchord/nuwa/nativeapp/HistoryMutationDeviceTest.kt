package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.os.SystemClock
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

/**
 * 历史会话读取失败重试跳转保留与可见搜索命中实时联动（[ChatViewModel]）真机测试。
 *
 * - **模块职责**：在隔离 `com.rankchord.nuwa.scalelab` 环境中验证两项高频 UI 状态机不变量：(1) 点击搜索命中打开某会话遭遇底层 JSON 损坏失败时，即便侧边栏搜索词随后被清空，重试加载成功后依然保留原始 `pendingJumpMessageId` 与去空白后的 `pendingJumpQuery`；(2) 重命名当前搜索结果中的会话会实时剔除旧词命中并刷新新词索引，而删除正在报错的不可读活动会话能干净清除错误态与挂起跳转。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；仅修改并清理本测试生成的临时 UUID 会话行，不影响实验室 APK 内可能存在的其他基准夹具。
 * - **核心约束**：测试结束的 `finally` 块必须销毁 `ViewModelStore` 并精准删除临时会话，确保可重复运行且不残留脏行。
 */
@RunWith(AndroidJUnit4::class)
class HistoryMutationDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application

    /** 轮询等待异步状态收敛，超时 30 秒报错。 */
    private fun waitFor(label: String, check: () -> Boolean) {
        val until = SystemClock.elapsedRealtime() + 30_000
        while (!check()) {
            if (SystemClock.elapsedRealtime() > until) error("Timeout waiting for $label")
            SystemClock.sleep(20)
        }
    }

    /** 验证会话加载失败后清空抽屉搜索框不会丢失待跳转锚点，底层数据修复并点击重试后递增 `pendingJumpToken` 完成跳转，且 `consumePendingJump` 后再次重试不再重复触发跳转。 */
    @Test
    fun retryAfterReadFailureKeepsTheOriginalSearchTargetWhenDrawerWasCleared() {
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")
        SettingsPrefs(app).apply {
            setLegacyWebViewMigrated(true)
            setLegacyWebViewOriginMigrated(true)
        }
        val id = UUID.randomUUID().toString()
        val original = ChatSession(
            id = id, title = "暂时不可读", rootMessageId = "start",
            messages = listOf(
                ChatMessage(id = "start", role = "user", content = "山路", selectedChildId = "hit"),
                ChatMessage(id = "hit", role = "assistant", content = "桥头\n\n远处的汽笛", parentId = "start"),
            ),
        )
        val owner = ViewModelStore()
        lateinit var model: ChatViewModel
        try {
            ChatDatabase(app).use { db ->
                db.prepareCatalog()
                db.saveSessionsBatch(listOf(original), false)
                db.writableDatabase.execSQL("UPDATE sessions SET payload_json='broken' WHERE id=?", arrayOf(id))
            }
            runner.runOnMainSync {
                model = ViewModelProvider(owner, ViewModelProvider.AndroidViewModelFactory.getInstance(app))[ChatViewModel::class.java]
            }
            waitFor("history") { model.uiState.value.historyLoaded }
            runner.runOnMainSync {
                model.selectSession(id, "hit", "  汽笛  ")
                model.updateSearchQuery("")
            }
            waitFor("read failure") { model.uiState.value.activeSessionLoadFailed }
            val failure = model.uiState.value
            assertEquals("hit", failure.pendingJumpMessageId)
            assertEquals("汽笛", failure.pendingJumpQuery)
            model.db.saveSessionsBatch(listOf(original), false)
            runner.runOnMainSync { model.retryLoadActiveSession() }
            waitFor("recovered timeline") { model.uiState.value.activeTimeline?.sessionId == id }
            val recovered = model.uiState.value
            assertFalse(recovered.activeSessionLoadFailed)
            assertEquals("hit", recovered.pendingJumpMessageId)
            assertEquals("汽笛", recovered.pendingJumpQuery)
            assertEquals(failure.pendingJumpToken + 1L, recovered.pendingJumpToken)
            runner.runOnMainSync {
                model.consumePendingJump()
                model.retryLoadActiveSession()
            }
            assertNull(model.uiState.value.pendingJumpMessageId)
            assertNull(model.uiState.value.pendingJumpQuery)
            assertEquals(recovered.pendingJumpToken, model.uiState.value.pendingJumpToken)
        } finally {
            runner.runOnMainSync { owner.clear() }
            ChatDatabase(app).use { it.deleteSessions(setOf(id)) }
        }
    }

    /** 验证重命名已命中的会话能同步更新持久层与搜索索引并即时从旧查询结果中移除；同时验证删除处于 `activeSessionLoadFailed` 的会话会彻底复位加载错误与跳转状态。 */
    @Test
    fun editingAVisibleHitRefreshesItAndRemovingAnUnreadableChatClearsTheError() {
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")
        SettingsPrefs(app).apply {
            setLegacyWebViewMigrated(true)
            setLegacyWebViewOriginMigrated(true)
        }
        val good = UUID.randomUUID().toString()
        val broken = UUID.randomUUID().toString()
        val message = ChatMessage(id = "m", role = "user", content = "霜花晚钟")
        val session = ChatSession(id = good, title = "北庭寻梅", rootMessageId = "m", messages = listOf(message))
        val size = ChatDatabase(app).use { db ->
            val before = db.prepareCatalog()
            db.saveSessionsBatch(listOf(session, session.copy(id = broken, title = "残缺")), false)
            db.writableDatabase.execSQL("UPDATE sessions SET payload_json='broken' WHERE id=?", arrayOf(broken))
            before
        }
        val owner = ViewModelStore()
        lateinit var model: ChatViewModel
        try {
            runner.runOnMainSync {
                model = ViewModelProvider(owner, ViewModelProvider.AndroidViewModelFactory.getInstance(app))[ChatViewModel::class.java]
            }
            waitFor("history") { model.uiState.value.historyLoaded }
            assertEquals(size + 2, model.uiState.value.sessionCount)
            fun search(query: String) {
                runner.runOnMainSync { model.updateSearchQuery(query) }
                waitFor("matching $query") {
                    val state = model.drawerState.value
                    state.searchQuery == query && !state.isSearching && good in state.searchHitsBySessionId
                }
            }
            search("北庭寻梅")
            runner.runOnMainSync { model.renameSession(good, "青松新雪") }
            waitFor("persisted title") {
                model.db.catalog.find(listOf(good)).single().title == "青松新雪" &&
                    model.db.searchJournal.tickets(listOf(good)).isEmpty()
            }
            waitFor("stale hit removed") {
                val state = model.drawerState.value
                state.searchQuery == "北庭寻梅" && !state.isSearching && good !in state.searchHitsBySessionId
            }
            search("青松新雪")
            search("霜花晚钟")
            runner.runOnMainSync {
                model.updateSearchQuery("")
                model.selectSession(broken, "m", "霜花晚钟")
            }
            waitFor("error state") { model.uiState.value.activeSessionLoadFailed }
            runner.runOnMainSync { model.deleteSessions(setOf(good, broken)) }
            waitFor("committed deletion") { model.uiState.value.sessionCount == size && model.uiState.value.activeSessionId == null }
            val state = model.uiState.value
            assertFalse(state.activeSessionLoading)
            assertFalse(state.activeSessionLoadFailed)
            assertNull(state.pendingJumpMessageId)
            assertNull(state.pendingJumpQuery)
            assertNull(model.db.readRawSessionJson(broken))
            assertNull(model.db.readRawSessionJson(good))
        } finally {
            runner.runOnMainSync { owner.clear() }
            ChatDatabase(app).use { db ->
                val leftover = db.catalog.find(listOf(good, broken)).map { it.id }.toSet()
                if (leftover.isNotEmpty()) db.deleteSessions(leftover)
            }
        }
    }
}
