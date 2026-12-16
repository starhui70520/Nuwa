package com.rankchord.nuwa.nativeapp.data

import android.app.Service
import android.content.Intent
import android.os.Binder
import android.os.IBinder
import android.os.Parcel
import android.os.Process
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import java.io.File
import java.util.UUID

/**
 * Test-only service. The instrumentation process observes binder death while the writer
 * exits without unwinding its stack, closing SQLite or running finally blocks.
 */
class ImportRecoveryProcess : Service() {
    override fun onBind(intent: Intent): IBinder = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            if (code != FIRST_CALL_TRANSACTION) return super.onTransact(code, data, reply, flags)
            check(packageName == "com.rankchord.nuwa.scalelab")
            check(getCallingUid() == Process.myUid() && getCallingPid() != Process.myPid())
            val token = UUID.fromString(data.readString()).toString()
            val checkpoint = data.readInt()
            require(checkpoint in 1..3)
            val name = "process-recovery-$token"
            val marker = File(cacheDir, name)
            check(!marker.exists() && getDatabasePath("$name.db").isFile)
            fun interruptAt(stage: Int) {
                if (checkpoint != stage) return
                marker.outputStream().use {
                    it.write("$stage:${Process.myPid()}".toByteArray())
                    it.fd.sync()
                }
                Process.killProcess(Process.myPid())
                error("Writer unexpectedly survived a forced exit")
            }

            try {
                val records = (1..131).map { id ->
                    val key = "doc-$id"
                    val text = if (id == 131) "target phoenix" else "ordinary"
                    ChatSession(id = key, title = key, rootMessageId = "q-$id", createdAt = 1, updatedAt = 2,
                        messages = listOf(ChatMessage(id = "q-$id", role = "user", content = text, createdAt = 1)))
                }
                ChatDatabase(applicationContext, "$name.db").use { store ->
                    HistoryImportWriter(store).write(HistoryImportSource.of(records), null, emptySet(), {}) {
                        check(it.outcome.addedCount == 131 && store.catalog.count() == 132)
                        interruptAt(1)
                    }
                    interruptAt(2)
                    SearchIndexDatabase(applicationContext, "$name-index.db").use { index ->
                        index.indexSessionsIncremental(records, index.writeGeneration)
                        check(store.searchJournal.hasPending())
                        interruptAt(3)
                    }
                }
            } catch (error: Exception) {
                // Do not let the runner mistake an unexpected exception for the requested checkpoint.
                marker.writeText("-1:${Process.myPid()}:${error.javaClass.simpleName}")
                Process.killProcess(Process.myPid())
            }
            return true
        }
    }
}
