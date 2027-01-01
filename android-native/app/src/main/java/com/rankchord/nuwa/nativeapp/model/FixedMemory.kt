package com.rankchord.nuwa.nativeapp.model

import java.util.UUID

/** Only labels are exposed to the picker. A selection is re-resolved on the visible path. */
data class FixedRuleOption(
    val messageId: String,
    val round: Int,
    val names: List<String>,
    val recommended: Boolean,
)

/** A session-local note, separate from shared character lore and the compaction cache. */
data class FixedMemory(
    val id: String = UUID.randomUUID().toString(),
    val kind: String,
    val text: String,
    val sourceMessageIds: List<String> = emptyList(),
    val sourceFileIds: List<String> = emptyList(),
    val sourceSpanId: String? = null,
    val enabled: Boolean = true,
    val edited: Boolean = false,
    val updatedAt: Long = System.currentTimeMillis(),
) {
    /** Removed rules retain only source links. A later resend must not undo the deletion. */
    val isDeleted: Boolean get() = text.isBlank()

    fun remap(messageIds: Map<String, String>, spanIds: Map<String, String>? = null): FixedMemory? {
        val mapped = sourceMessageIds.map { messageIds[it] ?: return null }
        return copy(
            sourceMessageIds = mapped,
            sourceSpanId = if (spanIds == null) sourceSpanId else sourceSpanId?.let { spanIds[it] ?: it },
        )
    }

    /** A pinned summary remains a snapshot if later compaction replaces the span itself. */
    fun validSource(index: Map<String, ChatMessage>): Boolean {
        if (sourceMessageIds.any { it !in index }) return false
        return when (kind) {
            MANUAL -> sourceMessageIds.isEmpty() && sourceFileIds.isEmpty() && sourceSpanId == null
            MESSAGE -> sourceMessageIds.size == 1 && sourceFileIds.isEmpty() && sourceSpanId == null &&
                index[sourceMessageIds.first()]?.role in setOf("user", "assistant")
            SUMMARY -> sourceMessageIds.size == 2 && sourceFileIds.isEmpty() && !sourceSpanId.isNullOrBlank()
            RULE -> sourceMessageIds.isNotEmpty() && sourceFileIds.isNotEmpty() && sourceSpanId == null &&
                sourceMessageIds.all { index[it]?.role == "user" } &&
                sourceFileIds.all { fileId ->
                    sourceMessageIds.any { index[it]?.files?.any { f -> f.id == fileId } == true }
                }
            else -> false
        }
    }

    companion object {
        const val RULE = "rule"
        const val MESSAGE = "message"
        const val SUMMARY = "summary"
        const val MANUAL = "manual"
        const val MAX_TEXT = 2_000
        const val MAX_TOTAL = 12_000
        const val MAX_ITEMS = 32
        const val MAX_REMOVED = 64
        const val MAX_SOURCES = 12
        const val MAX_ID = 256

        fun accepts(items: List<FixedMemory>): Boolean =
            items.size <= MAX_ITEMS + MAX_REMOVED &&
                items.count { !it.isDeleted } <= MAX_ITEMS &&
                items.count { it.isDeleted } <= MAX_REMOVED &&
                items.all { it.text.length <= MAX_TEXT } &&
                items.sumOf { if (it.enabled) it.text.length else 0 } <= MAX_TOTAL
    }
}
