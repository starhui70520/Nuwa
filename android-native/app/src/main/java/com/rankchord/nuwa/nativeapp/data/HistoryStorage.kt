package com.rankchord.nuwa.nativeapp.data

import android.app.Application
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import java.lang.ref.WeakReference
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * A process has one writer for the default history databases. A disappearing screen
 * stops observing, but cannot cancel a committed turn, discard a retry, or start a
 * second queue with independent sequence numbers for the same files.
 * Never retain a screen, ViewModel or its scope here.
 */
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
internal class HistoryStorage private constructor(app: Application) {
    val db = ChatDatabase(app)
    val searchIndex = SearchIndexDatabase(app)
    val knowledgeDb = KnowledgeDatabase(app)
    val attachments = com.rankchord.nuwa.nativeapp.service.AttachmentStore(app)
    val portraits = com.rankchord.nuwa.nativeapp.service.CharacterAvatarStore(java.io.File(app.filesDir, "character_avatars"))
    val logStore = AppLogStore(app)
    val newBindings = ConcurrentHashMap<String, SessionCreationBinding>()

    private val failures = MutableStateFlow(0)
    val saveFailures = failures.asStateFlow()
    private val indexed = MutableSharedFlow<Long>(extraBufferCapacity = 1, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    val indexedGenerations = indexed.asSharedFlow()

    val searchWriter = Dispatchers.IO.limitedParallelism(1)
    private val indexScope = CoroutineScope(SupervisorJob() + searchWriter)
    val indexer = HistoryIndexer(db, searchIndex) { failure ->
        logStore.record(AppLogLevel.ERROR, "history.backfill", ClientDiagnostics.failure(failure))
    }

    val persistence = SessionPersistenceCoordinator(
        writerDispatcher = Dispatchers.IO.limitedParallelism(1),
        saveSession = { session, _ -> save(session) },
        checkpointWal = { truncate ->
            db.checkpointWal(truncate = truncate)
            knowledgeDb.checkpointWal(truncate = truncate)
            searchIndex.checkpointWal(truncate = truncate)
        },
        onPersistError = { _, err, count ->
            failures.value = count
            logStore.record(AppLogLevel.ERROR, "chatDb.save", "attempt=$count error=${err.javaClass.simpleName}")
        },
        onPersistRecovered = { failures.value = 0 },
    )

    val media = HistoryMediaMaintenance(db, knowledgeDb, attachments, portraits, persistence)

    private fun save(session: ChatSession) {
        val binding = newBindings[session.id]
        val committed = db.commitSession(session, binding)
        committed?.ticket?.let { enqueueIndex(committed.session, it) }
        if (binding != null) {
            SessionBindingJournal.deliver(db, knowledgeDb, binding)
            newBindings.remove(session.id, binding)
        }
    }

    // Coalesce rapid checkpoints for a session. A delayed search writer must not hold a
    // queue of full chapter snapshots. The durable primary ticket survives GC and exit.
    private class Update(val ticket: Long, val generation: Long, session: ChatSession) {
        val cached = WeakReference(session)
    }

    private val updates = ConcurrentHashMap<String, Update>()

    private fun enqueueIndex(session: ChatSession, ticket: Long) {
        val id = session.id
        if (updates.put(id, Update(ticket, searchIndex.writeGeneration, session)) != null) return
        indexScope.launch {
            val update = updates.remove(id) ?: return@launch
            if (update.generation != searchIndex.writeGeneration) return@launch
            try {
                val snapshot = update.cached.get() ?: db.loadSession(id) ?: return@launch
                indexer.indexCommitted(listOf(snapshot), mapOf(id to update.ticket), update.generation)
                indexed.tryEmit(update.generation)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                // The primary save already succeeded. Backfill can retry the journal ticket.
                logStore.record(AppLogLevel.ERROR, "history.index", ClientDiagnostics.failure(error))
            }
        }
    }

    companion object {
        private var instance: HistoryStorage? = null

        @Synchronized
        fun get(app: Application): HistoryStorage = instance ?: HistoryStorage(app).also { instance = it }
    }
}
