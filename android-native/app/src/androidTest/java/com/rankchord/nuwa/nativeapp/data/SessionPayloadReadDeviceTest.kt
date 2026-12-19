package com.rankchord.nuwa.nativeapp.data

import android.os.SystemClock
import android.util.Log
import androidx.core.database.sqlite.transaction
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * 超大会话正文跨窗口分块读取与 WAL 快照原子性（[ChatDatabase.readRawSessionJson]）真机测试。
 *
 * - **模块职责**：验证超过 Android `CursorWindow` 默认 2MB 限制的巨型多字节 Unicode（含 Emoji 代理对）会话 JSON 能够无截断、无乱码地分块拼接还原，并在高频并发更新期间绝不将两个不同已提交版本或未提交事务的数据拼接成“半 A 半 B”的撕裂快照。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动，也可由 [LargeHistoryDeviceTest] 在 `verifyAtomic=true` 阶段直接调用；操作私有 UUID 命名的 [ChatDatabase]。
 * - **核心约束**：
 *   1. 分块 `substr` 读取必须在同一只读事务快照内完成，避免分块跨越两次独立写提交导致 JSON 前后半段来自不同版本。
 *   2. 写线程处于未提交非独占事务中时，并发读线程只能读到上一已提交版本，严禁读到脏数据。
 */
@RunWith(AndroidJUnit4::class)
class SessionPayloadReadDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "payload-" + UUID.randomUUID() + ".db"
    private val store = ChatDatabase(context, name)

    /** 关闭并删除当前测试创建的临时会话数据库（亦供外部压测组合调用后清理）。 */
    @After
    fun close() {
        store.close()
        context.deleteDatabase(name)
    }

    /** 直接向 `sessions` 表底层写入指定原始 JSON 字符串夹具。 */
    private fun put(id: String, raw: String) {
        store.writableDatabase.execSQL(
            "INSERT OR REPLACE INTO sessions(id,title,updated_at,payload_json) VALUES (?, 'test', 1, ?)",
            arrayOf(id, raw),
        )
    }

    /** 验证缺失行与空字符串返回 `null`，且超过 3MB、含 32 万个四字节 Emoji（`江河🌍`）的超大会话经分块读取与解码后与原文逐字符一致。 */
    @Test
    fun readsFullUnicodeSessionLargerThanCursorWindow() {
        assertNull(store.readRawSessionJson("absent"))
        put("empty", "")
        assertNull(store.readRawSessionJson("empty"))
        val body = "江河🌍".repeat(320_000) + "终点"
        val session = ChatSession(
            id = "large", title = "测试", createdAt = 1L, updatedAt = 2L, rootMessageId = "entry",
            messages = listOf(ChatMessage(id = "entry", role = "user", content = body)),
        )
        val raw = ChatDatabase.encodeSession(session)
        assertTrue(raw.toByteArray().size > 3 * 1024 * 1024)
        put(session.id, raw)
        assertTrue("Raw JSON changed", store.readRawSessionJson(session.id) == raw)
        val restored = store.loadSession(session.id)
        assertTrue("Large Unicode message was cut or changed", restored?.messages?.single()?.content == body)
    }

    /** 验证后台单线程交替覆写 ~830KB 等长全 `'A'` / 全 `'B'` JSON（含栅栏挂起的未提交 WAL 事务）时，40 次并发分块读取零脏读、零跨版本拼接撕裂。 */
    @Test
    fun concurrentReadsNeverSpliceTwoVersionsOfTheSameLength() {
        fun json(c: Char) = "{\"text\":\"" + c.toString().repeat(830_000) + "\"}"
        val first = json('A')
        val second = json('B')
        put("a", first)
        put("b", second)
        put("live", first)
        val db = store.writableDatabase
        val writer = Executors.newSingleThreadExecutor()
        val staged = CountDownLatch(1)
        val readSnapshot = CountDownLatch(1)
        val writes = AtomicInteger()
        val job = writer.submit {
            db.compileStatement(
                "UPDATE sessions SET payload_json=(SELECT payload_json FROM sessions WHERE id=?) WHERE id='live'",
            ).use { statement ->
                repeat(36) { i ->
                    statement.bindString(1, if (i % 2 == 0) "b" else "a")
                    if (i == 1) {
                        // A single-core device can otherwise finish every write before
                        // the first read. Hold A uncommitted while the reader verifies B.
                        db.transaction(exclusive = false) {
                            check(statement.executeUpdateDelete() == 1)
                            staged.countDown()
                            check(readSnapshot.await(45, TimeUnit.SECONDS))
                        }
                    } else {
                        check(statement.executeUpdateDelete() == 1)
                    }
                    writes.incrementAndGet()
                }
            }
        }
        var mixed = 0
        var concurrent = 0
        val start = SystemClock.elapsedRealtime()
        try {
            check(staged.await(45, TimeUnit.SECONDS)) { "Writer did not enter the WAL transaction" }
            repeat(40) { i ->
                val value = store.readRawSessionJson("live")
                if (writes.get() in 1..35) concurrent++
                if (i == 0) {
                    assertTrue("Uncommitted data was visible during a write", value == second)
                    readSnapshot.countDown()
                }
                if (value != first && value != second) mixed++
            }
            job.get(90, TimeUnit.SECONDS)
        } finally {
            readSnapshot.countDown()
            writer.shutdownNow()
            check(writer.awaitTermination(15, TimeUnit.SECONDS))
        }
        val elapsed = SystemClock.elapsedRealtime() - start
        Log.i("NuwaScale", "NW_SCALE stage=atomicRead reads=40 writes=${writes.get()}" +
            " concurrent=$concurrent mixed=$mixed walSnapshot=true ms=$elapsed")
        assertTrue("No reads overlapped a write", concurrent > 0)
        assertEquals(36, writes.get())
        assertEquals("A read spliced two different committed versions", 0, mixed)
        assertTrue(store.readRawSessionJson("live") == first)
    }
}
