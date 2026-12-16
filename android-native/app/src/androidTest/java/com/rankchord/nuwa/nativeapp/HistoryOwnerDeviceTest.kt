package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.os.SystemClock
import androidx.core.database.sqlite.transaction
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.HistoryCleanup
import com.rankchord.nuwa.nativeapp.data.HistoryStorage
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import java.util.UUID
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Fail exactly one synthetic ID across two real screen owners. All other writes are untouched. */
@RunWith(AndroidJUnit4::class)
class HistoryOwnerDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application

    private fun until(description: String, ready: () -> Boolean) {
        val start = SystemClock.elapsedRealtime()
        while (!ready()) {
            check(SystemClock.elapsedRealtime() - start < 30_000) { "Waiting for $description" }
            SystemClock.sleep(20)
        }
    }

    private fun open(owner: ViewModelStore): ChatViewModel {
        lateinit var model: ChatViewModel
        runner.runOnMainSync {
            val factory = ViewModelProvider.AndroidViewModelFactory.getInstance(app)
            model = ViewModelProvider(owner, factory)[ChatViewModel::class.java]
        }
        until("initial history") {
            check(!model.uiState.value.historyLoadFailed)
            model.uiState.value.historyLoaded
        }
        return model
    }

    @Test
    fun failedTurnIsSupersededAndNewScreenGetsCountAndSearch() = handoff(delete = false)

    @Test
    fun deletionOnNewScreenFencesTheOldRetryAndClearsFailure() = handoff(delete = true)

    private fun handoff(delete: Boolean) {
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")
        check(app.checkSelfPermission(android.Manifest.permission.INTERNET) == android.content.pm.PackageManager.PERMISSION_DENIED)
        SettingsPrefs(app).apply {
            setLegacyWebViewMigrated(true)
            setLegacyWebViewOriginMigrated(true)
        }
        val token = UUID.randomUUID().toString().replace("-", "")
        val id = "handoff-$token"
        val trigger = "fail_$token"
        val drop = "DROP TRIGGER IF EXISTS $trigger"
        val first = ViewModelStore()
        val second = ViewModelStore()
        val storage = HistoryStorage.get(app)
        val queue = storage.persistence
        val db = storage.db
        val old = ChatMessage(id = "old", role = "user", content = "旧稿")
        val replacement = ChatMessage(id = "new", role = "user", content = "杏花驿站$token")
        fun row(m: ChatMessage) = ChatSession(id = id, title = "交接", rootMessageId = m.id, messages = listOf(m))

        try {
            val a = open(first)
            val initial = a.uiState.value.sessionCount
            assertSame(db, a.db)
            runBlocking {
                queue.runSerializedMutation {
                    db.writableDatabase.transaction(exclusive = false) {
                        execSQL(
                            "CREATE TRIGGER $trigger BEFORE INSERT ON sessions WHEN NEW.id='$id' " +
                                "BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END"
                        )
                    }
                }
            }
            val oldSeq = queue.enqueueCommit(row(old))
            until("first failure") { storage.saveFailures.value >= 1 }
            runner.runOnMainSync { first.clear() }
            val b = open(second)
            assertSame(db, b.db)
            assertSame(a.knowledgeDb, b.knowledgeDb)
            assertSame(a.searchIndex, b.searchIndex)
            assertEquals(initial, b.uiState.value.sessionCount)
            assertEquals(old.content, queue.peekLatestSession(id)?.messages?.single()?.content)
            assertNull(db.loadSession(id))
            runBlocking {
                queue.runSerializedMutation {
                    db.writableDatabase.transaction(exclusive = false) { execSQL(drop) }
                    if (delete) {
                        db.deleteSession(id)
                        queue.markDeleted(setOf(id))
                    } else {
                        queue.enqueueCommit(row(replacement))
                    }
                }
            }
            assertFalse(queue.enqueueCheckpoint(row(old), oldSeq))
            queue.retryFailedNow()
            queue.flush(blocking = true)
            assertFalse(queue.hasPendingOrFailedWrites())
            assertEquals(0, storage.saveFailures.value)
            assertEquals(!delete, runBlocking { queue.confirmStored(id) })
            if (delete) {
                assertNull(db.loadSession(id))
                assertEquals(initial, b.uiState.value.sessionCount)
            } else {
                assertEquals(replacement.content, db.loadSession(id)?.messages?.single()?.content)
                until("recovered count") { b.uiState.value.sessionCount == initial + 1 }
                runner.runOnMainSync { b.updateSearchQuery("杏花驿站") }
                until("recovered search") {
                    val view = b.drawerState.value
                    !view.isSearching && view.searchHitsBySessionId[id]?.messageId == replacement.id
                }
                assertTrue(b.drawerState.value.searchHitsBySessionId.containsKey(id))
            }
        } finally {
            runner.runOnMainSync {
                first.clear()
                second.clear()
            }
            runBlocking {
                queue.runSerializedMutation {
                    db.writableDatabase.transaction(exclusive = false) { execSQL(drop) }
                    db.deleteSession(id)
                    queue.markDeleted(setOf(id))
                }
                withContext(storage.searchWriter) {
                    HistoryCleanup.recover(db, storage.knowledgeDb, AttachmentStore(app), storage.searchIndex)
                }
            }
        }
    }
}
