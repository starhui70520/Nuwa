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

/**
 * 跨屏幕宿主（双 `ViewModelStore`）持久化失败交接、覆盖与删除栅栏（[HistoryStorage] + [ChatViewModel]）真机测试。
 *
 * - **模块职责**：模拟前一个界面实例（`ChatViewModel` A）在提交新会话时因 SQLite 写入故障滞留在 [HistoryStorage] 共享重试队列中并随即销毁，新界面实例（`ChatViewModel` B）接管同一进程存储单例后：(1) 提交新内容覆盖失败草稿并恢复正确会话计数与实时搜索；或 (2) 删除该失败会话以代数栅栏封锁旧重试并清零 `saveFailures` 告警。
 * - **调用链与依赖**：仅在无网络权限的 `com.rankchord.nuwa.scalelab` 包中运行；通过针对单个随机合成 ID 的 SQLite 触发器精确注入写失败，不影响库内其余任何会话。
 * - **核心约束**：旧宿主销毁与新宿主创建必须共享同一 `ChatDatabase` / `KnowledgeDatabase` / `SearchIndexDatabase` 实例；旧轮次的 `oldSeq` 流式检查点在被新提交或删除取代后必须被 `enqueueCheckpoint` 拒绝。
 */
@RunWith(AndroidJUnit4::class)
class HistoryOwnerDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application

    /** 轮询等待异步状态就绪，超时 30 秒抛出异常。 */
    private fun until(description: String, ready: () -> Boolean) {
        val start = SystemClock.elapsedRealtime()
        while (!ready()) {
            check(SystemClock.elapsedRealtime() - start < 30_000) { "Waiting for $description" }
            SystemClock.sleep(20)
        }
    }

    /** 在指定 [ViewModelStore] 上创建 [ChatViewModel] 并等待初始历史目录加载成功。 */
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

    /** 场景一：前任宿主写入失败退出后，新任宿主提交同 ID 新回复取代失败项，重试刷盘后目录总数递增且新内容可被全文搜索命中。 */
    @Test
    fun failedTurnIsSupersededAndNewScreenGetsCountAndSearch() = handoff(delete = false)

    /** 场景二：前任宿主写入失败退出后，新任宿主直接删除该会话 ID，验证旧失败重试被栅栏屏蔽、`saveFailures` 归零且数据库无残留。 */
    @Test
    fun deletionOnNewScreenFencesTheOldRetryAndClearsFailure() = handoff(delete = true)

    /** 执行双 ViewModel 宿主交接实验的核心编排逻辑，并在 `finally` 中移除触发器、清理临时会话与二级库状态。 */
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
