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

/** Alter only the two temporary rows created by this test, in the isolated lab APK. */
@RunWith(AndroidJUnit4::class)
class HistoryMutationDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application

    private fun waitFor(label: String, check: () -> Boolean) {
        val until = SystemClock.elapsedRealtime() + 30_000
        while (!check()) {
            if (SystemClock.elapsedRealtime() > until) error("Timeout waiting for $label")
            SystemClock.sleep(20)
        }
    }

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
