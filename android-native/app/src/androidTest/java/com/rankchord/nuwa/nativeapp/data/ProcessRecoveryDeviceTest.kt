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

@RunWith(AndroidJUnit4::class)
class ProcessRecoveryDeviceTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext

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

    @Test fun beforeCommitRollsBackAllBatches() = verify(1)
    @Test fun afterCommitReplaysDurableSearchTickets() = verify(2)
    @Test fun afterIndexWriteBeforeAcknowledgementDoesNotDuplicateResults() = verify(3)
}
