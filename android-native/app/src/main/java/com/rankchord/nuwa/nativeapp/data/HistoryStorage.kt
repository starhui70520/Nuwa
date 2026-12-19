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
 * 模块职责：应用进程级唯一历史存储基础设施容器，集中持有三大 SQLite 数据库（[ChatDatabase]、[SearchIndexDatabase]、[KnowledgeDatabase]）、
 * 附件/角色头像文件仓、诊断日志仓以及单写入线程协调器（[SessionPersistenceCoordinator]）与异步全文建索引流水线。
 * 调用链与依赖：通过 [HistoryStorage.get] 按 `Application` 单例获取，向 `ChatViewModel` 提供数据库句柄、序列化持久化队列与媒体回收能力。
 * 核心约束：
 * 1. 整个进程内对同一组默认数据库文件严格只允许存在一个聊天写入队列与一个 `limitedParallelism(1)` 搜索索引写入器，防止 Activity/ViewModel 重建时产生竞争序列号或中断已提交的落盘/重试任务。
 * 2. 严禁在本单例中持有任何 Activity、Compose 视图或 `ViewModel` 引用；异步索引队列通过 `WeakReference<ChatSession>` 合并高频检查点，避免后台建索引滞后时在堆内积压多份长章节全文快照。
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
            if (truncate) knowledgeDb.compactTombstonesIfNeeded()
            knowledgeDb.checkpointWal(truncate = truncate)
            searchIndex.checkpointWal(truncate = truncate)
        },
        onPersistError = { _, err, count ->
            failures.value = count
            logStore.record(
                AppLogLevel.ERROR,
                "chatDb.save",
                "attempt=$count error=${ClientDiagnostics.failure(err).substringBefore(' ')}",
            )
        },
        onPersistRecovered = { failures.value = 0 },
    )

    val media = HistoryMediaMaintenance(db, knowledgeDb, attachments, portraits, persistence)

    /** 执行单会话主库提交、触发异步 FTS 增量索引，并将首轮挂起的角色绑定投递至 [KnowledgeDatabase]。 */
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

    /** 按会话 ID 合并高频索引请求并在单线程 `searchWriter` 上异步更新 FTS 索引；若弱引用已回收则按需从主库重读最新落盘稿。 */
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

        /** 获取进程级线程安全的 [HistoryStorage] 单例实例。 */
        @Synchronized
        fun get(app: Application): HistoryStorage = instance ?: HistoryStorage(app).also { instance = it }
    }
}
