package com.rankchord.nuwa.nativeapp.data

import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource

/**
 * 模块职责：历史备份包（DeepSeek / Nuwa ZIP 或 JSON）的定界分批合并与全库单事务原子导入写入器。
 * 调用链与依赖：在 `SessionPersistenceCoordinator` 的单线程写入器上运行，调用 `DeepSeekArchiveCodec.mergeSessionBatch`
 * 执行会话树合并，并通过 [ImportOwnership] 隔离孤儿绑定、通过 [ChatDatabase.saveSessionsBatch] 写入主库。
 * 核心约束：
 * 1. 内存分批（128 会话 / 1,024 条消息 / 512K 字符阈值）仅用于限制 JVM 堆驻留峰值，全部批次共享同一个外层 SQLite 事务！
 * 2. 只要源流条数不符、任一记录解码失败、ID 主键冲突或结果准备异常，整个导入事务连同目录计数器、索引票据及暂存图片全部原子回滚，保证本地既有历史零污染。
 */

/** 归档导入事务完成后的合并统计、更新后的当前激活会话、可见窗口摘要快照及全部已写入会话 ID。 */
internal data class ImportedHistory(
    val outcome: SessionImportOutcome,
    val active: ChatSession?,
    val summaries: Map<String, SessionSummary>,
    val changedIds: Set<String> = emptySet(),
)

/**
 * 内存有界、事务原子的历史会话批量导入协调写入器。
 */
internal class HistoryImportWriter(
    private val store: ChatDatabase,
    private val studio: KnowledgeDatabase? = null,
) {
    /**
     * 在单一 SQLite 写事务内流式消费 [source]，按内存阈值分批与既有历史合并落盘，并在提交前原子发布导入图片文件。
     * [onProgress] 只在批次完成后回调，进度表示已完成数据库处理的会话数，事务仍保持整体原子提交。
     */
    fun <T> write(
        source: HistoryImportSource,
        active: ChatSession?,
        residentIds: Set<String>,
        checkCurrent: () -> Unit,
        prepareResult: (ImportedHistory) -> T,
    ): T = write(
        source,
        active,
        residentIds,
        checkCurrent,
        onProgress = { _, _ -> },
        prepareResult = prepareResult,
    )

    fun <T> write(
        source: HistoryImportSource,
        active: ChatSession?,
        residentIds: Set<String>,
        checkCurrent: () -> Unit,
        onProgress: (consumed: Int, total: Int) -> Unit,
        prepareResult: (ImportedHistory) -> T,
    ): T {
        checkCurrent()
        val ownership = studio?.let { ImportOwnership(store, it) }
        val pending = ArrayList<ChatSession>(BATCH_SIZE)
        var messages = 0
        var characters = 0L
        var consumed = 0
        var updatedActive: ChatSession? = null
        var total = SessionImportOutcome(0, 0, 0, 0)
        val allChangedIds = LinkedHashSet<String>()

        fun current(row: SessionSummary): ChatSession =
            (updatedActive ?: active)?.takeIf { it.id == row.id && it.hasLoadedMessages }
                ?: row.toMetadataSession()

        fun flush() {
            if (pending.isEmpty()) return
            checkCurrent()
            val existing = store.catalog.find(pending.map { it.id }.distinct())
            val records = existing.map(::current)
            val merged = DeepSeekArchiveCodec.mergeSessionBatch(
                incoming = pending,
                existing = records,
                previousBranch = { id -> store.catalog.find(listOf(id)).singleOrNull()?.let(::current) },
                loadExisting = store.importLoader(records),
            )
            if (merged.changedIds.isNotEmpty()) {
                allChangedIds.addAll(merged.changedIds)
                val changed = merged.mergedSessions.filter { it.id in merged.changedIds }
                val newIds = merged.changedIds - existing.mapTo(hashSetOf()) { it.id }
                ownership?.reserve(newIds)
                source.images?.let { images -> changed.forEach(images::include) }
                store.saveSessionsBatch(changed, updateLegacySearchIndex = false, mustBeNew = newIds)
                changed.firstOrNull { it.id == active?.id }?.let { updatedActive = it }
            }
            val batch = merged.outcome
            total = SessionImportOutcome(
                total.addedCount + batch.addedCount,
                total.updatedCount + batch.updatedCount,
                total.skippedCount + batch.skippedCount,
                total.branchedCount + batch.branchedCount,
                if (batch.totalChanged > 0) batch.focusSessionId else total.focusSessionId ?: batch.focusSessionId,
            )
            pending.clear()
            messages = 0
            characters = 0
            // Keep the import atomic while exposing a truthful batch heartbeat.
            // Reporting once per batch avoids flooding the main thread.
            onProgress(consumed, source.count)
        }

        return try {
            store.writableDatabase.transaction(exclusive = false) {
                source.forEachSession { session ->
                    val length = session.messages.sumOf { it.fullTextContent.length.toLong() + it.fullThinkingContent.length }
                    if (pending.size >= BATCH_SIZE || messages + session.messages.size > MAX_MESSAGES ||
                        characters + length > MAX_CHARACTERS
                    ) flush()
                    pending.add(session)
                    messages += session.messages.size
                    characters += length
                    consumed++
                }
                check(consumed > 0 && consumed == source.count) { "备份记录数量不符，已取消导入" }
                flush()
                onProgress(consumed, source.count)
                val visible = residentIds + listOfNotNull(active?.id, total.focusSessionId)
                val summaries = store.catalog.find(visible).associateBy { it.id }
                val result = prepareResult(ImportedHistory(total, updatedActive, summaries, allChangedIds))
                checkCurrent()
                source.images?.publish()
                checkCurrent()
                result
            }
        } catch (failure: Throwable) {
            source.images?.rollback()
            throw failure
        }
    }

    private companion object {
        const val BATCH_SIZE = 128
        const val MAX_MESSAGES = 1_024
        const val MAX_CHARACTERS = 512 * 1_024L
    }
}
