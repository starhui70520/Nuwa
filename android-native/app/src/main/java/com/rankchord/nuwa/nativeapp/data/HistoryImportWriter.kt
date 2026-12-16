package com.rankchord.nuwa.nativeapp.data

import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource

internal data class ImportedHistory(
    val outcome: SessionImportOutcome,
    val active: ChatSession?,
    val summaries: Map<String, SessionSummary>,
)

/**
 * The caller owns the serial writer. A batch bounds object residency, not the transaction.
 * A failing final source row, merge, page read or publish preparation rolls back earlier
 * batches together with the catalog counters and secondary-index tickets.
 */
internal class HistoryImportWriter(
    private val store: ChatDatabase,
    private val studio: KnowledgeDatabase? = null,
) {
    fun <T> write(
        source: HistoryImportSource,
        active: ChatSession?,
        residentIds: Set<String>,
        checkCurrent: () -> Unit,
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
                val visible = residentIds + listOfNotNull(active?.id, total.focusSessionId)
                val summaries = store.catalog.find(visible).associateBy { it.id }
                val result = prepareResult(ImportedHistory(total, updatedActive, summaries))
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
