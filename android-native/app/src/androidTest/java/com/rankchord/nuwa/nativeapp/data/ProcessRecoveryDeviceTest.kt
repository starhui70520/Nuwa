package com.rankchord.nuwa.nativeapp.data

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import android.os.Parcel
import android.os.Process
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * 跨进程真实 SIGKILL 杀进程崩溃恢复（[ImportRecoveryProcess] + WAL + [SearchJournal]）真机测试。
 *
 * - **模块职责**：在独立子进程（`ImportRecoveryProcess`）执行 131 条批量历史导入与二级 FTS 索引构建的三个精确阶段（事务提交前、主库提交后索引前、索引写入后票据确认前）直接调用 `Process.killProcess` 强杀写入进程，验证主进程重开数据库时的事务原子性与搜索票据无重无漏恢复。
 * - **调用链与依赖**：仅在 `com.rankchord.nuwa.scalelab` 隔离变体中激活（`assumeTrue`）；通过 `bindService` + `IBinder.FLAG_ONEWAY` 单向事务驱动 `scaleLab/debug` 下的 [ImportRecoveryProcess]，并监听 `linkToDeath` 确认子进程非正常死亡后在主进程使用 [ChatDatabase]、[SearchIndexDatabase] 与 [HistoryIndexer] 校验磁盘状态。
 * - **核心约束**：
 *   1. Stage 1（提交前进程死亡）：所有已写入未提交批次必须被 SQLite WAL 完全回滚，仅保留原种子会话 `seed`。
 *   2. Stage 2（主库提交后死亡）与 Stage 3（FTS 提交后未 `acknowledge` 前死亡）：131 条新会话与目录计数必须全部就绪，[HistoryIndexer.backfill] 重放持久化搜索票据后精确检索到目标词 `"phoenix"` 且不产生重复倒排结果。
 */
@RunWith(AndroidJUnit4::class)
class ProcessRecoveryDeviceTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext

    /** 绑定独立进程写入服务并发送令牌与自杀检查点编号，通过 Binder `linkToDeath` 同步等待子进程彻底退出。 */
    private fun interrupt(token: String, stage: Int) {
        val bound = ArrayBlockingQueue<IBinder>(1)
        val exited = CountDownLatch(1)
        val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName, service: IBinder) { bound.offer(service) }
            override fun onServiceDisconnected(name: ComponentName) = Unit
        }
        val intent = Intent().setClassName(app.packageName, "com.rankchord.nuwa.nativeapp.data.ImportRecoveryProcess")
        assertTrue(app.bindService(intent, connection, Context.BIND_AUTO_CREATE))
        try {
            val service = checkNotNull(bound.poll(30, TimeUnit.SECONDS)) { "writer did not bind" }
            service.linkToDeath({ exited.countDown() }, 0)
            val data = Parcel.obtain()
            try {
                data.writeString(token)
                data.writeInt(stage)
                assertTrue(service.transact(IBinder.FIRST_CALL_TRANSACTION, data, null, IBinder.FLAG_ONEWAY))
            } finally {
                data.recycle()
            }
            assertTrue("writer survived", exited.await(45, TimeUnit.SECONDS))
        } finally {
            app.unbindService(connection)
        }
    }

    /** 执行指定检查点（1/2/3）的跨进程强杀实验，并连续两轮冷重开主库与检索库验证数据完整性、计数一致性与倒排回填幂等性。 */
    private fun verify(stage: Int) {
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")
        val token = UUID.randomUUID().toString()
        val name = "process-recovery-$token"
        val marker = File(app.cacheDir, name)
        val primary = "$name.db"
        val secondary = "$name-index.db"
        val committed = stage >= 2
        check(!app.getDatabasePath(primary).exists() && !app.getDatabasePath(secondary).exists())
        try {
            ChatDatabase(app, primary).use { store ->
                store.saveSession(ChatSession(id = "seed", title = "before", rootMessageId = "q",
                    messages = listOf(ChatMessage(id = "q", role = "user", content = "original"))))
                store.searchJournal.acknowledge(store.searchJournal.tickets(listOf("seed")).values)
            }
            interrupt(token, stage)
            val signal = marker.readText().split(':')
            assertEquals(stage, signal[0].toInt())
            assertNotEquals(Process.myPid(), signal[1].toInt())
            repeat(2) { restart ->
                ChatDatabase(app, primary).use { store ->
                    assertTrue(store.readableDatabase.isDatabaseIntegrityOk)
                    assertEquals("original", store.loadSession("seed")!!.messages.single().content)
                    assertEquals(if (committed) 132 else 1, store.catalog.count())
                    assertEquals(if (committed) 132 else 1, store.loadCatalog().size)
                    assertEquals(committed && restart == 0, store.searchJournal.hasPending())
                    for (id in 1..131) {
                        assertEquals("stage=$stage restart=$restart row=$id", committed, store.loadSession("doc-$id") != null)
                    }
                    SearchIndexDatabase(app, secondary).use { index ->
                        runBlocking {
                            HistoryIndexer(store, index) { throw it }.backfill(index.writeGeneration, { false }, {})
                        }
                        assertFalse(store.searchJournal.hasPending())
                        val hits = index.search("phoenix", store::readRawSessionJson, { store.loadSession(it)?.title })
                        assertEquals(if (committed) listOf("doc-131") else emptyList(), hits.map { it.sessionId })
                    }
                }
            }
        } finally {
            marker.delete()
            app.deleteDatabase(primary)
            app.deleteDatabase(secondary)
        }
    }

    /** 检查点 1：主库导入事务完成分批写入但尚未 `setTransactionSuccessful`/提交时强杀进程，验证全部批次被干净回滚。 */
    @Test fun beforeCommitRollsBackAllBatches() = verify(1)
    /** 检查点 2：主库导入事务刚提交、二级 FTS 索引尚未开始写入时强杀进程，验证重启后从持久化 [SearchJournal] 完整重放索引。 */
    @Test fun afterCommitReplaysDurableSearchTickets() = verify(2)
    /** 检查点 3：二级 FTS 索引已落盘但主库搜索票据尚未 `acknowledge` 时强杀进程，验证重放回填幂等去重、不产生重复命中。 */
    @Test fun afterIndexWriteBeforeAcknowledgementDoesNotDuplicateResults() = verify(3)
}
