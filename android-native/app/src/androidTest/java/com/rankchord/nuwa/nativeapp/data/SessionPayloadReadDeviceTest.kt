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

@RunWith(AndroidJUnit4::class)
class SessionPayloadReadDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "payload-" + UUID.randomUUID() + ".db"
    private val store = ChatDatabase(context, name)

    @After
    fun close() {
        store.close()
        context.deleteDatabase(name)
    }

    private fun put(id: String, raw: String) {
        store.writableDatabase.execSQL(
            "INSERT OR REPLACE INTO sessions(id,title,updated_at,payload_json) VALUES (?, 'test', 1, ?)",
            arrayOf(id, raw),
        )
    }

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
