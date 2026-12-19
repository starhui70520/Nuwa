package com.rankchord.nuwa.nativeapp.data

import android.os.SystemClock
import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.yield

/**
 * 模块职责：主聊天库（[ChatDatabase]）到独立全文索引库（[SearchIndexDatabase]）的异步增量同步与冷启动后台回填器。
 * 调用链与依赖：由 [HistoryStorage] 绑定在专用单并发调度器 `searchWriter` 上执行；消费 [SearchJournal] 中的变更票据，
 * 调用 [SearchIndexDatabase.indexSessionsIncremental] 写入分词倒排表。
 * 核心约束：
 * 1. 主聊天写入线程绝不阻塞等待本索引器；所有索引写入前均比对 `writeGeneration` 代际号与票据最新 `seq`，防止被删除或已发生新编辑的陈旧快照回写覆盖。
 * 2. 后台回填（[backfill]）同时受单批 24 个会话、512 条消息与 256KB 文本三重上界约束，并在检测到主业务繁忙（`busy()`）时自动休眠让路；单条损坏会话降级为逐条隔离跳过，绝不卡死后续页面回填。
 */
internal class HistoryIndexer(
    private val store: ChatDatabase,
    private val index: SearchIndexDatabase,
    private val onFailure: (Exception) -> Unit,
) {
    private val journal get() = store.searchJournal

    /**
     * 将已提交且无流式进行中消息的会话批次增量写入 FTS4 索引，并在同一 `generation` 下核销对应的 [SearchJournal] 票据。
     */
    fun indexCommitted(sessions: List<ChatSession>, tickets: Map<String, Long>, generation: Long): Int {
        if (generation != index.writeGeneration || tickets.isEmpty()) return 0
        val current = journal.tickets(tickets.keys)
        val eligible = sessions.filter { session ->
            val ticket = tickets[session.id]
            ticket != null && current[session.id] == ticket &&
                session.hasLoadedMessages && session.messages.none { it.isStreaming }
        }
        if (eligible.isEmpty()) return 0
        val inserted = index.indexSessionsIncremental(eligible, generation)
        if (generation == index.writeGeneration) {
            // An interrupted acknowledgement only causes an idempotent replay.
            journal.acknowledge(eligible.map { tickets.getValue(it.id) })
        }
        return inserted
    }

    /**
     * 扫描早于 `SearchJournal` 触发器创建的旧版历史行，将尚未被 FTS 索引覆盖或时间戳不一致的会话补入待索引队列，全部核对完毕后写入 `history_coverage` 认证标记。
     */
    private suspend fun coverLegacyRows(generation: Long, busy: () -> Boolean): Boolean {
        val uid = journal.identity
        if (index.covers(uid)) return false
        var after: String? = null
        while (generation == index.writeGeneration) {
            currentCoroutineContext().ensureActive()
            while (busy()) delay(500)
            val page = store.catalog.timestamps(after)
            if (page.isEmpty()) {
                index.markCovered(uid, generation)
                return true
            }
            val indexed = index.getIndexedSessionTimestamps(page.map { it.first })
            journal.enqueueMissing(page.mapNotNull { (id, time) -> id.takeIf { indexed[it] != time } })
            after = page.last().first
            yield()
        }
        return false
    }

    /**
     * 在后台协程中按序消费 [SearchJournal] 积压票据并分批建立全文索引，每 3 秒及完成时通过 [onProgress] 通知搜索界面刷新。
     */
    suspend fun backfill(
        generation: Long,
        busy: () -> Boolean,
        onProgress: (Boolean) -> Unit,
    ) {
        var rebuiltTombstones = false
        while (generation == index.writeGeneration) {
            val newlyCovered = coverLegacyRows(generation, busy)
            var after = 0L
            var failed = false
            var processed = false
            var lastRefresh = SystemClock.elapsedRealtime()
            val batch = ArrayList<ChatSession>(24)
            var characters = 0L
            var messages = 0
            fun report(error: Exception) {
                if (error is CancellationException) throw error
                if (!failed) onFailure(error)
                failed = true
            }
            suspend fun flush(page: Map<String, Long>) {
                currentCoroutineContext().ensureActive()
                if (batch.isEmpty()) return
                if (generation != index.writeGeneration) throw CancellationException("Search index changed")
                try {
                    indexCommitted(batch, batch.associate { it.id to page.getValue(it.id) }, generation)
                } catch (error: Exception) {
                    report(error)
                    for (session in batch) {
                        currentCoroutineContext().ensureActive()
                        try {
                            indexCommitted(listOf(session), mapOf(session.id to page.getValue(session.id)), generation)
                        } catch (rowError: Exception) {
                            report(rowError)
                        }
                    }
                }
                processed = true
                batch.clear()
                characters = 0
                messages = 0
                val now = SystemClock.elapsedRealtime()
                if (now - lastRefresh > 3_000) {
                    onProgress(false)
                    lastRefresh = now
                }
                yield()
            }
            while (generation == index.writeGeneration) {
                currentCoroutineContext().ensureActive()
                val page = journal.page(after)
                if (page.isEmpty()) break
                for ((id, seq) in page) {
                    currentCoroutineContext().ensureActive()
                    while (busy()) delay(500)
                    if (generation != index.writeGeneration) return
                    after = seq
                    val full = try {
                        store.loadSession(id)
                    } catch (error: Exception) {
                        report(error)
                        null
                    } ?: continue
                    val length = full.messages.sumOf { it.content.length.toLong() + it.reasoning.length } + full.title.length
                    if (characters + length > 256 * 1024 || messages + full.messages.size > 512) flush(page)
                    batch.add(full)
                    characters += length
                    messages += full.messages.size
                    if (batch.size == 24 || characters >= 256 * 1024 || messages >= 512) flush(page)
                }
                flush(page)
                yield()
            }
            if (!rebuiltTombstones && !busy() && generation == index.writeGeneration &&
                index.resetForTombstoneRebuildIfNeeded(generation)
            ) {
                rebuiltTombstones = true
                continue
            }
            if (generation == index.writeGeneration && (newlyCovered || processed || failed || rebuiltTombstones)) {
                onProgress(true)
            }
            return
        }
    }
}
