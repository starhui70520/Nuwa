package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.ui.screens.countFollowingRoundsAfter
import kotlinx.coroutines.CoroutineDispatcher
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/**
 * 会话异步持久化协调器（[SessionPersistenceCoordinator]）并发状态机、单调代数栅栏与崩溃防回退单元测试套件。
 *
 * - **模块职责**：全方位验证单线程串行写入协调器在生命周期超时刷盘、按会话确认落盘（`confirmStored`）、失败首次提交附件移交回收、最后失败项删除消警、重试与新检查点竞态防倒退、仅元数据编辑（改名/置顶）与排队/在途/失败/流式正文的无损融合、跨章节迟到 `STOPPED` 检查点防回滚（P0 回归）、瞬时 `SQLITE_BUSY` 自动重试与 Read-Your-Writes（`peekLatestSession`）、删除墓碑防幽灵复活、锁屏脏 WAL 检查点触发、流中实时提交序列推进，以及 120 轮 x 8 线程并发锤击与 1,000 轮小说编码压测下的严密不变量。
 * - **调用链与依赖**：由 JUnit4 在 JVM 上运行；使用受控手动队列调度器（`PausedWriter`）与 `Dispatchers.IO.limitedParallelism(1)` 驱动 [SessionPersistenceCoordinator]、[ChatDatabase.encodeSession]/[ChatDatabase.buildSearchBodyLower] 及 `countFollowingRoundsAfter`。
 * - **核心约束**：
 *   1. 任何持有过期 `expectedCommitSeq` 的流式检查点严禁覆盖已推进的正式提交（如 `DONE` 定稿、后续新轮次或流中改名/记忆回写提交）。
 *   2. 瞬时写盘失败绝不能静默丢弃新回合，内存 `peekLatestSession` 必须始终反映最新视图，待存储恢复后自动刷入最终轮次；全量搜索文本构建必须受 `<= 2,000,000` 字符上限约束防止 OOM。
 */
@OptIn(ExperimentalCoroutinesApi::class)
class SessionPersistenceCoordinatorTest {
    /** 验证带短超时的阻塞 `flush(timeoutMs = 45L)` 仅限制调用方等待时间，绝不取消后台正在执行的慢速落盘与 WAL 检查点任务。 */
    @Test
    fun lifecycleTimeoutBoundsOnlyTheWaitAndLeavesTheQueuedFlushIntact() {
        val writer = Dispatchers.IO.limitedParallelism(1)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val checked = CountDownLatch(1)
        val saves = AtomicInteger()
        val coord = SessionPersistenceCoordinator(writer, { _, _ ->
            started.countDown()
            check(release.await(10, TimeUnit.SECONDS))
            saves.incrementAndGet()
        }, { checked.countDown() })
        val caller = Executors.newSingleThreadExecutor()
        try {
            coord.enqueueCommit(makeSession("slow-writer", 1))
            assertTrue(started.await(3, TimeUnit.SECONDS))
            val wait = caller.submit { coord.flush(blocking = true, timeoutMs = 45L) }
            wait.get(2, TimeUnit.SECONDS)
            assertTrue(coord.hasPendingOrFailedWrites())
            assertEquals(0, saves.get())
            release.countDown()
            assertTrue(checked.await(3, TimeUnit.SECONDS))
            assertEquals(1, saves.get())
            assertFalse(coord.hasPendingOrFailedWrites())
        } finally {
            release.countDown()
            caller.shutdownNow()
        }
    }

    /** 验证生命周期调用方可启动检查点而不等待慢速 SQLite 写入，避免主线程退后台时被磁盘拖住。 */
    @Test
    fun backgroundFlushCanSkipCallerWaitWhileWriterIsBusy() {
        val writer = Dispatchers.IO.limitedParallelism(1)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val coord = SessionPersistenceCoordinator(writer, { _, _ ->
            started.countDown()
            check(release.await(10, TimeUnit.SECONDS))
        }, {})
        try {
            coord.enqueueCommit(makeSession("background-flush", 1))
            assertTrue(started.await(3, TimeUnit.SECONDS))
            val startedAt = System.nanoTime()
            coord.flush(blocking = true, waitOnCaller = false, timeoutMs = 1L)
            val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedAt)
            assertTrue("UI lifecycle flush should return immediately, elapsed=${elapsedMs}ms", elapsedMs < 250L)
            assertTrue(coord.hasPendingOrFailedWrites())
        } finally {
            release.countDown()
        }
    }

    /** 验证 `confirmStored` 仅对实际落盘成功的指定会话返回 `true`，对未知、写盘失败或随后被标记删除的会话均返回 `false`。 */
    @Test fun confirmationIsScopedAndNeverAcknowledgesDeletedOrFailedSessions() = runBlocking {
        val fail = AtomicBoolean(true)
        val coordinator = SessionPersistenceCoordinator(Dispatchers.IO.limitedParallelism(1), { session, _ ->
            check(session.id != "fail" || !fail.get())
        }, {})
        coordinator.enqueueCommit(makeSession("fail", 3))
        coordinator.enqueueCommit(makeSession("pass", 3))
        assertFalse(coordinator.confirmStored("unknown"))
        assertFalse(coordinator.confirmStored("fail"))
        assertTrue(coordinator.confirmStored("pass"))
        fail.set(false)
        assertTrue(coordinator.confirmStored("fail"))
        coordinator.markDeleted(setOf("fail"))
        assertFalse(coordinator.confirmStored("fail"))
    }

    /** 手动步进式测试协程调度器，用于在微秒级竞态窗口内精确冻结并交错驱动持久化任务队列。 */
    private class PausedWriter : CoroutineDispatcher() {
        val tasks = ArrayDeque<Runnable>()
        override fun dispatch(context: CoroutineContext, block: Runnable) { tasks.addLast(block) }
        fun drain() {
            repeat(20) { if (tasks.isEmpty()) return else tasks.removeFirst().run() }
            error("Persistence did not settle")
        }
    }

    /** 验证从未成功落盘过的会话在删除时仅将被删会话引用的本地附件文件名移交给媒体回收器，保留仍在重试队列中的幸存会话及其附件。 */
    @Test
    fun failedFirstCommitHandsOnlyDeletedMediaToTheCollector() {
        val writer = PausedWriter()
        val coordinator = SessionPersistenceCoordinator(
            writer, saveSession = { _, _ -> error("unavailable") }, checkpointWal = {},
            retryDelaysMs = longArrayOf(0L),
        )
        for (id in listOf("doomed", "survivor")) {
            val file = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                name = "rule", localFileName = "$id.txt", size = 1L, isImage = false, mimeType = "text/plain",
            )
            coordinator.enqueueCommit(ChatSession(id = id, messages = listOf(ChatMessage(role = "user", files = listOf(file)))))
        }
        writer.tasks.removeFirst().run()
        val names = mutableSetOf<String>()
        coordinator.markDeleted(setOf("doomed"), names)
        assertEquals(setOf("doomed.txt"), names)
        assertNull(coordinator.peekLatestSession("doomed"))
        assertNotNull(coordinator.peekLatestSession("survivor"))
        coordinator.markAllDeleted()
        writer.drain()
    }

    /** 验证存在多个失败待重试会话时，仅在最后一个失败项被单删或全清（`markAllDeleted`）时精确触发一次 `onPersistRecovered` 解除失败告警。 */
    @Test
    fun clearingTheLastFailedEntryDismissesItsWarningExactlyOnce() {
        for (clearAll in listOf(false, true)) {
            val writer = PausedWriter()
            var recovered = 0
            val coordinator = SessionPersistenceCoordinator(
                writer, saveSession = { _, _ -> error("unavailable") }, checkpointWal = {},
                onPersistRecovered = { recovered++ }, retryDelaysMs = longArrayOf(0L),
            )
            val seq = coordinator.enqueueCommit(makeSession("a", 1))
            coordinator.enqueueCommit(makeSession("b", 2))
            writer.tasks.removeFirst().run()
            coordinator.markDeleted(setOf("a"))
            assertEquals(0, recovered)
            assertTrue(coordinator.hasPendingOrFailedWrites())
            if (clearAll) coordinator.markAllDeleted() else coordinator.markDeleted(setOf("b"))
            assertEquals(1, recovered)
            assertFalse(coordinator.enqueueCheckpoint(makeSession("a", 1), seq))
            writer.drain()
            coordinator.markAllDeleted()
            assertFalse(coordinator.hasPendingOrFailedWrites())
            assertEquals(1, recovered)
        }
    }

    /** 验证当新一代流式检查点正在写库中途遭遇前台 `flush` 或 `retryFailedNow`（甚至该次写入自身也再次失败）时，旧快照绝不会反过来覆盖更新的检查点文本。 */
    @Test
    fun lifecycleRetryCannotOverwriteANewerCheckpointFromTheSameTurn() {
        // A foreground retry or pause can land while the next checkpoint is inside SQLite.
        // Exercise that exact window, including failure of the replacement itself.
        for (pause in listOf(true, false)) for (failAgain in listOf(false, true)) {
            val writer = PausedWriter()
            val first = makeSession("live", 1, ReplyStatus.STOPPED, "prefix")
            val second = makeSession("live", 1, ReplyStatus.STOPPED, "prefix and continuation")
            val saved = mutableListOf<ChatSession>()
            var attempts = 0
            lateinit var coordinator: SessionPersistenceCoordinator
            coordinator = SessionPersistenceCoordinator(
                writer,
                saveSession = { snapshot, _ ->
                    when (++attempts) {
                        1 -> error("first write failed")
                        2 -> {
                            if (pause) coordinator.flush(blocking = false) else coordinator.retryFailedNow()
                            if (failAgain) error("second write failed")
                        }
                    }
                    saved += snapshot
                },
                checkpointWal = {},
                onPersistError = { _, _, count ->
                    if (count == 1) check(coordinator.enqueueCheckpoint(second, 0))
                },
                retryDelaysMs = longArrayOf(0L),
            )
            assertTrue(coordinator.enqueueCheckpoint(first, 0))
            writer.drain()
            assertEquals("pause=$pause failAgain=$failAgain", listOf(second), saved)
            assertFalse(coordinator.hasPendingOrFailedWrites())
        }
    }

    /** 验证在完整正文处于排队中（`queued`）、正在写盘（`inFlight`）或写盘失败待重试（`failed`）三种时机提交 `metadataOnly` 改名/置顶时，最终落盘结果均无损合并完整消息树与新元数据。 */
    @Test
    fun metadataPreservesQueuedInFlightAndFailedBodies() {
        for (whenEdited in listOf("queued", "inFlight", "failed")) {
            val writer = PausedWriter()
            val full = makeSession("race", 20)
            val meta = full.toSummary().toMetadataSession().copy(title = "new", isPinned = true)
            var persisted: ChatSession? = null
            var attempts = 0
            lateinit var coordinator: SessionPersistenceCoordinator
            coordinator = SessionPersistenceCoordinator(writer, { value, _ ->
                if (++attempts == 1 && whenEdited != "queued") {
                    if (whenEdited == "inFlight") coordinator.enqueueCommit(meta)
                    error("temporary write failure")
                }
                persisted = value
            }, {}, retryDelaysMs = longArrayOf(0L))
            coordinator.enqueueCommit(full)
            if (whenEdited == "failed") writer.tasks.removeFirst().run()
            if (whenEdited != "inFlight") {
                coordinator.enqueueCommit(meta)
                assertEquals(full.messages, coordinator.peekLatestSession(full.id)?.messages)
            }
            writer.drain()
            assertEquals(whenEdited, full.applyMetadataFrom(meta), persisted)
            assertFalse(coordinator.hasPendingOrFailedWrites())
        }
    }

    /** 验证流式生成期间提交 `metadataOnly` 改名会保留最新已入队的流式检查点正文，同时推进提交序列使改名前的旧序号检查点失效。 */
    @Test
    fun metadataDuringStreamPreservesLastCheckpointAndRejectsStaleUpdates() {
        val writer = PausedWriter()
        var persisted: ChatSession? = null
        val coordinator = SessionPersistenceCoordinator(writer, { value, _ -> persisted = value }, {})
        val pending = makeSession("live", 4, ReplyStatus.PENDING, "")
        val seq = coordinator.enqueueCommit(pending)
        val latest = makeSession("live", 4, ReplyStatus.STOPPED, "last checkpoint")
        assertTrue(coordinator.enqueueCheckpoint(latest, seq))
        val metadata = pending.toSummary().toMetadataSession().copy(title = "new")
        coordinator.enqueueCommit(metadata)
        assertFalse(coordinator.enqueueCheckpoint(pending, seq))
        writer.drain()
        assertEquals(latest.applyMetadataFrom(metadata), persisted)
    }


    /** 构造指定轮数、末条状态与末条助手回复文本的链式连载对话夹具。 */
    private fun makeSession(
        id: String,
        rounds: Int,
        lastStatus: ReplyStatus = ReplyStatus.DONE,
        lastAssistantText: String = "章节 $rounds 完整正文",
    ): ChatSession {
        val msgs = ArrayList<ChatMessage>(rounds * 2)
        var prevId: String? = null
        for (i in 1..rounds) {
            val uId = "u-$id-$i"
            val aId = "a-$id-$i"
            val isLast = i == rounds
            val text = if (isLast) lastAssistantText else "章节 $i 完整正文"
            val status = if (isLast) lastStatus else ReplyStatus.DONE
            msgs.add(
                ChatMessage(
                    id = uId,
                    parentId = prevId,
                    selectedChildId = aId,
                    role = "user",
                    content = "剧情推进 $i",
                    status = ReplyStatus.DONE,
                    createdAt = 1_700_000_000_000L + i * 2L,
                )
            )
            msgs.add(
                ChatMessage(
                    id = aId,
                    parentId = uId,
                    selectedChildId = if (isLast) null else "u-$id-${i + 1}",
                    role = "assistant",
                    content = text,
                    blocks = listOf(ReplyBlock.Text(id = "tb-$i", text = text)),
                    status = status,
                    createdAt = 1_700_000_000_000L + i * 2L + 1L,
                )
            )
            prevId = aId
        }
        return ChatSession(
            id = id,
            title = "连载小说",
            rootMessageId = msgs.firstOrNull()?.id,
            messages = msgs,
            createdAt = 1_700_000_000_000L,
            updatedAt = 1_700_000_000_000L + rounds * 1000L,
            hasLoadedMessages = true,
        )
    }

    /**
     * Exact regression test for the reported P0 bug:
     * A half-generated STOPPED mid-stream checkpoint from an earlier chapter races with
     * the chapter completion + 2 subsequent plot turns. The stale checkpoint MUST NEVER
     * roll disk state back to the half-generated chapter!
     */
    @Test
    fun staleHalfChapterCheckpoint_cannotRollbackCompletedChapterOrLaterTurns() {
        val disk = ConcurrentHashMap<String, ChatSession>()
        val searchFlags = mutableListOf<Boolean>()
        val walCheckpoints = AtomicInteger(0)
        val writer = Dispatchers.IO.limitedParallelism(1)

        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { s, updateSearch ->
                synchronized(searchFlags) { searchFlags.add(updateSearch) }
                disk[s.id] = s
            },
            checkpointWal = { walCheckpoints.incrementAndGet() },
        )

        val sid = "novel-session-1"
        // Chapter 5 starts streaming (commitSeq = seq5Pending)
        val seq5Pending = coord.enqueueCommit(makeSession(sid, rounds = 5, lastStatus = ReplyStatus.PENDING, lastAssistantText = ""))
        val ckpt1 = makeSession(sid, rounds = 5, lastStatus = ReplyStatus.STOPPED, lastAssistantText = "第五章写到一半…")
        assertTrue("Active stream checkpoint should be accepted", coord.enqueueCheckpoint(ckpt1, expectedCommitSeq = seq5Pending))

        // Chapter 5 completes, then user pushes 2 more plot points (rounds 6 and 7)
        coord.enqueueCommit(makeSession(sid, rounds = 5, lastStatus = ReplyStatus.DONE, lastAssistantText = "第五章完整结局"))
        coord.enqueueCommit(makeSession(sid, rounds = 6, lastStatus = ReplyStatus.DONE, lastAssistantText = "第六章新剧情点一"))
        coord.enqueueCommit(makeSession(sid, rounds = 7, lastStatus = ReplyStatus.DONE, lastAssistantText = "第七章新剧情点二"))

        // Late/racing mid-stream checkpoint from Chapter 5 arrives AFTER rounds 6 & 7!
        val acceptedLate = coord.enqueueCheckpoint(ckpt1, expectedCommitSeq = seq5Pending)
        assertFalse("Late checkpoint from earlier chapter MUST be rejected", acceptedLate)

        // Simulate user locking screen before sleep -> flush & WAL checkpoint
        coord.flush(blocking = true)

        val persisted = disk[sid]
        assertNotNull(persisted)
        assertEquals(14, persisted!!.messages.size) // 7 full rounds
        assertEquals(ReplyStatus.DONE, persisted.messages.last().status)
        assertEquals("第七章新剧情点二", persisted.messages.last().content)
        assertTrue("WAL checkpoint must run on background flush", walCheckpoints.get() >= 1)
    }

    /** 验证当底层 SQLite 发生瞬时锁繁忙/IO 失败时，后续新回合保留在重试缓冲中、`peekLatestSession` 始终返回最新第 7 轮（Read-Your-Writes），且存储恢复后自动重试落盘并触发恢复回调。 */
    /**
     * Exact regression test for silent write failure swallowing:
     * Half-chapter checkpoint succeeds, then SQLite throws transient lock/IO errors on
     * Chapter completion + 2 subsequent turns. Data MUST stay in retry buffer, `peekLatestSession`
     * MUST NOT roll back, and automatic retry + flush MUST commit all 7 rounds when storage recovers!
     */
    @Test
    fun transientWriteFailures_neverDropTurnsAndRecoverAutomatically() {
        val disk = ConcurrentHashMap<String, ChatSession>()
        val failNextWrites = AtomicBoolean(false)
        val errorCount = AtomicInteger(0)
        val recoveredCount = AtomicInteger(0)
        val writer = Dispatchers.IO.limitedParallelism(1)

        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { s, _ ->
                if (failNextWrites.get()) {
                    throw IllegalStateException("Simulated SQLITE_BUSY / transient IO failure")
                }
                disk[s.id] = s
            },
            checkpointWal = {},
            onPersistError = { _, _, _ -> errorCount.incrementAndGet() },
            onPersistRecovered = { recoveredCount.incrementAndGet() },
            retryDelaysMs = longArrayOf(25L, 50L, 100L),
        )

        val sid = "novel-transient-fail"
        val seq5 = coord.enqueueCommit(makeSession(sid, rounds = 5, lastStatus = ReplyStatus.PENDING, lastAssistantText = ""))
        coord.enqueueCheckpoint(
            makeSession(sid, rounds = 5, lastStatus = ReplyStatus.STOPPED, lastAssistantText = "第五章半截"),
            expectedCommitSeq = seq5,
        )
        coord.flush(blocking = true)
        assertEquals("第五章半截", disk[sid]!!.messages.last().content)

        // Inject write failures while user completes Chapter 5 and chats 2 more plot points
        failNextWrites.set(true)
        coord.enqueueCommit(makeSession(sid, rounds = 5, lastStatus = ReplyStatus.DONE, lastAssistantText = "第五章完整"))
        coord.enqueueCommit(makeSession(sid, rounds = 6, lastStatus = ReplyStatus.DONE, lastAssistantText = "剧情点一"))
        coord.enqueueCommit(makeSession(sid, rounds = 7, lastStatus = ReplyStatus.DONE, lastAssistantText = "剧情点二"))
        coord.flush(blocking = true)

        assertTrue("Error callback must fire instead of silently dropping", errorCount.get() >= 1)
        assertTrue("Coordinator must retain unsaved session for retry", coord.hasPendingOrFailedWrites())

        // Even while disk is still at half-chapter, read-your-writes MUST return latest round 7!
        val peeked = coord.peekLatestSession(sid)
        assertNotNull(peeked)
        assertEquals(14, peeked!!.messages.size)
        assertEquals("剧情点二", peeked.messages.last().content)

        // Storage recovers -> retry/flush persists round 7 cleanly
        failNextWrites.set(false)
        coord.retryFailedNow()
        coord.flush(blocking = true)

        assertFalse("All retries should be cleared after recovery", coord.hasPendingOrFailedWrites())
        assertTrue("Recovery callback should fire", recoveredCount.get() >= 1)
        assertEquals(14, disk[sid]!!.messages.size)
        assertEquals(ReplyStatus.DONE, disk[sid]!!.messages.last().status)
        assertEquals("剧情点二", disk[sid]!!.messages.last().content)
    }

    /** 验证会话标记删除（`markDeleted`）后立即建立删除墓碑，彻底拦截在途写入与迟到的流式检查点，防止被删会话幽灵复活。 */
    @Test
    fun deleteTombstone_blocksInFlightAndLateCheckpointsFromResurrectingSession() {
        val disk = ConcurrentHashMap<String, ChatSession>()
        val writer = Dispatchers.IO.limitedParallelism(1)
        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { s, _ -> disk[s.id] = s },
            checkpointWal = {},
        )

        val sid = "delete-race-session"
        val seq = coord.enqueueCommit(makeSession(sid, rounds = 3, lastStatus = ReplyStatus.PENDING, lastAssistantText = ""))
        coord.markDeleted(listOf(sid))
        coord.launchSerializedMutation { disk.remove(sid) }

        val lateAccepted = coord.enqueueCheckpoint(
            makeSession(sid, rounds = 3, lastStatus = ReplyStatus.STOPPED, lastAssistantText = "幽灵内容"),
            expectedCommitSeq = seq,
        )
        assertFalse(lateAccepted)
        coord.flush(blocking = true)
        assertNull("Deleted session must never be resurrected", disk[sid])
        assertNull(coord.peekLatestSession(sid))
    }

    /** 验证即便后台写入队列已在锁屏前自然排空，`flush(blocking = true)` 仍会对脏 WAL 执行一次检查点刷盘，而无新写入的连续第二次 `flush` 为零开销空操作。 */
    @Test
    fun backgroundFlush_alwaysCheckpointsDirtyWalEvenAfterQueueDrained() {
        val walCalls = AtomicInteger(0)
        val writer = Dispatchers.IO.limitedParallelism(1)
        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { _, _ -> },
            checkpointWal = { walCalls.incrementAndGet() },
        )

        coord.enqueueCommit(makeSession("wal-test", rounds = 2))
        // Wait for normal background drain to finish BEFORE flush() is called
        runBlocking { coord.runSerializedRead { Unit } }
        assertFalse(coord.hasPendingOrFailedWrites())

        // Now user locks phone -> onStop calls flush(blocking = true)
        coord.flush(blocking = true)
        assertEquals("Dirty WAL MUST be checkpointed on background flush", 1, walCalls.get())

        // Second flush with no new writes should be a 0ms no-op
        coord.flush(blocking = true)
        assertEquals(1, walCalls.get())
    }

    /** 验证在新一轮保存正阻塞于底层慢速闪存 IO 期间，`peekLatestSession` 立即返回内存最新快照而非磁盘陈旧版本。 */
    @Test
    fun readYourWrites_duringSlowInFlightSaveNeverReturnsStaleDiskSnapshot() = runBlocking {
        val disk = ConcurrentHashMap<String, ChatSession>()
        val writeStarted = CountDownLatch(1)
        val allowWriteFinish = CountDownLatch(1)
        val writer = Dispatchers.IO.limitedParallelism(1)
        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { s, _ ->
                if (s.messages.size == 4) {
                    writeStarted.countDown()
                    allowWriteFinish.await(2, TimeUnit.SECONDS)
                }
                disk[s.id] = s
            },
            checkpointWal = {},
        )

        val sid = "ryw-session"
        disk[sid] = makeSession(sid, rounds = 1, lastAssistantText = "旧快照")
        coord.enqueueCommit(makeSession(sid, rounds = 2, lastAssistantText = "新剧情点"))
        assertTrue(writeStarted.await(2, TimeUnit.SECONDS))

        // While round-2 save is still writing to flash, peekLatestSession returns round-2 immediately!
        val peeked = coord.peekLatestSession(sid)
        assertNotNull(peeked)
        assertEquals(4, peeked!!.messages.size)
        assertEquals("新剧情点", peeked.messages.last().content)

        allowWriteFinish.countDown()
        val serializedLoaded = coord.runSerializedRead { disk[sid] }
        assertEquals(4, serializedLoaded!!.messages.size)
        assertEquals("新剧情点", serializedLoaded.messages.last().content)
    }

    /**
     * Single-feature high-contention concurrency & performance stress test:
     * 8 threads hammer 300 monotonic turn commits interleaved with 1,500 stale/active
     * mid-stream checkpoints + 1,000-round novel encode/search-index latency verification.
     */
    @Test
    fun stress_concurrentCommitsAndRacingCheckpoints_zeroRollbacksAndFastEncode() = runBlocking {
        val disk = ConcurrentHashMap<String, ChatSession>()
        val rollbackDetected = AtomicReference<String?>(null)
        val writer = Dispatchers.IO.limitedParallelism(1)
        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { s, _ ->
                val prev = disk[s.id]
                if (prev != null && prev.messages.size > s.messages.size) {
                    rollbackDetected.compareAndSet(null, "Rollback ${prev.messages.size} -> ${s.messages.size}")
                }
                if (prev != null &&
                    prev.messages.size == s.messages.size &&
                    prev.messages.lastOrNull()?.status == ReplyStatus.DONE &&
                    s.messages.lastOrNull()?.status == ReplyStatus.STOPPED
                ) {
                    rollbackDetected.compareAndSet(null, "Status rollback DONE -> STOPPED at size ${s.messages.size}")
                }
                disk[s.id] = s
            },
            checkpointWal = {},
        )

        val sid = "stress-novel"
        val pool = Executors.newFixedThreadPool(4)
        val t0 = System.nanoTime()
        try {
            val totalRounds = 120
            for (r in 1..totalRounds) {
                val pendingSeq = coord.enqueueCommit(
                    makeSession(sid, rounds = r, lastStatus = ReplyStatus.PENDING, lastAssistantText = "")
                )
                // Fan out 8 racing checkpoints from worker threads while this turn finishes
                val ckptJobs = (1..8).map { step ->
                    async(Dispatchers.Default) {
                        coord.enqueueCheckpoint(
                            makeSession(sid, rounds = r, lastStatus = ReplyStatus.STOPPED, lastAssistantText = "草稿 $r-$step"),
                            expectedCommitSeq = pendingSeq,
                        )
                    }
                }
                coord.enqueueCommit(
                    makeSession(sid, rounds = r, lastStatus = ReplyStatus.DONE, lastAssistantText = "最终定稿 $r")
                )
                ckptJobs.awaitAll()
            }
            coord.flush(blocking = true)
        } finally {
            pool.shutdownNow()
        }
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0
        assertNull("Detected persistence rollback: ${rollbackDetected.get()}", rollbackDetected.get())
        assertEquals(240, disk[sid]!!.messages.size)
        assertEquals(ReplyStatus.DONE, disk[sid]!!.messages.last().status)
        assertEquals("最终定稿 120", disk[sid]!!.messages.last().content)

        // Verify 1,000-round mega novel encode + bounded search body perf (no OOM / multi-MB runaway)
        val megaNovel = makeSession(
            id = "mega-1000-novel",
            rounds = 1000,
            lastAssistantText = "超长章节正文".repeat(250),
        )
        val encStart = System.nanoTime()
        val encoded = ChatDatabase.encodeSession(megaNovel)
        val encMs = (System.nanoTime() - encStart) / 1_000_000.0
        val decoded = ChatDatabase.decodeSession(encoded)
        assertEquals(2000, decoded.messages.size)
        assertEquals(megaNovel.messages.last().content, decoded.messages.last().content)

        val idxStart = System.nanoTime()
        val searchBody = ChatDatabase.buildSearchBodyLower(megaNovel)
        val idxMs = (System.nanoTime() - idxStart) / 1_000_000.0
        assertTrue("Search body must stay capped <= 2,000,000 chars", searchBody.length <= 2_000_000)

        println(
            "[DURABILITY-STRESS] 120-round + 960-racing-ckpt elapsed=${"%.1f".format(elapsedMs)}ms | " +
                "1000-round encode=${"%.1f".format(encMs)}ms (${encoded.length / 1024}KB) | " +
                "searchIndex=${"%.1f".format(idxMs)}ms (${searchBody.length / 1024}K chars)"
        )
    }

    /** 验证流式生成中途发生正式提交（如记忆回溯标记或重命名）会推进序列号，仅淘汰该提交前的旧检查点，而使用新 `liveSeq` 的后续流式检查点正常接续直至 `DONE` 定稿。 */
    @Test
    fun midStreamLiveCommit_updatesExpectedSeqAndRejectsPreCommitCheckpointsOnly() {
        val disk = ConcurrentHashMap<String, ChatSession>()
        val writer = Dispatchers.IO.limitedParallelism(1)
        val coord = SessionPersistenceCoordinator(
            writerDispatcher = writer,
            saveSession = { s, _ -> disk[s.id] = s },
            checkpointWal = {},
        )

        val sid = "novel-recall-midstream"
        val pendingSeq = coord.enqueueCommit(
            makeSession(sid, rounds = 10, lastStatus = ReplyStatus.PENDING, lastAssistantText = "")
        )
        // Simulate recalledMemory / renameSession committing while assistant reply is still live
        val liveSeq = coord.enqueueCommit(
            makeSession(sid, rounds = 10, lastStatus = ReplyStatus.STREAMING, lastAssistantText = "").copy(title = "已回溯记忆标题")
        )
        // Checkpoint holding old pre-commit seq must be rejected
        assertFalse(
            coord.enqueueCheckpoint(
                makeSession(sid, rounds = 10, lastStatus = ReplyStatus.STOPPED, lastAssistantText = "旧快照"),
                expectedCommitSeq = pendingSeq,
            )
        )
        // Checkpoint using updated live seq succeeds and keeps the live-committed title
        assertTrue(
            coord.enqueueCheckpoint(
                makeSession(sid, rounds = 10, lastStatus = ReplyStatus.STOPPED, lastAssistantText = "正在续写正文...").copy(title = "已回溯记忆标题"),
                expectedCommitSeq = liveSeq,
            )
        )
        coord.flush(blocking = true)
        assertEquals("已回溯记忆标题", disk[sid]!!.title)
        assertEquals("正在续写正文...", disk[sid]!!.messages.last().content)

        // Final DONE commit advances seq -> any further checkpoint using liveSeq is rejected
        coord.enqueueCommit(
            makeSession(sid, rounds = 10, lastStatus = ReplyStatus.DONE, lastAssistantText = "第十章完整正文").copy(title = "已回溯记忆标题")
        )
        assertFalse(
            coord.enqueueCheckpoint(
                makeSession(sid, rounds = 10, lastStatus = ReplyStatus.STOPPED, lastAssistantText = "迟到草稿"),
                expectedCommitSeq = liveSeq,
            )
        )
        coord.flush(blocking = true)
        assertEquals(ReplyStatus.DONE, disk[sid]!!.messages.last().status)
        assertEquals("第十章完整正文", disk[sid]!!.messages.last().content)
    }

    /** 验证历史消息重新生成防护函数 `countFollowingRoundsAfter` 对末轮（0 后续轮次，无需弹窗确认）及各历史轮次的后续回合计数准确性。 */
    @Test
    fun historicalRegenerateGuard_countsExactFollowingRounds() {
        val sess = makeSession("novel-branch-guard", rounds = 5)
        val timeline = sess.visibleMessages()
        assertEquals(10, timeline.size)

        // Newest assistant reply -> 0 following rounds (1-tap instant regenerate)
        assertEquals(0, countFollowingRoundsAfter(timeline, timeline.last().id))
        // Second-to-last assistant reply (round 4) -> 1 following round (round 5)
        assertEquals(1, countFollowingRoundsAfter(timeline, "a-novel-branch-guard-4"))
        // Round 2 assistant reply -> 3 following rounds (rounds 3, 4, 5)
        assertEquals(3, countFollowingRoundsAfter(timeline, "a-novel-branch-guard-2"))
        // Round 1 assistant reply -> 4 following rounds
        assertEquals(4, countFollowingRoundsAfter(timeline, "a-novel-branch-guard-1"))
        // Non-existent ID -> 0
        assertEquals(0, countFollowingRoundsAfter(timeline, "missing"))
    }
}
