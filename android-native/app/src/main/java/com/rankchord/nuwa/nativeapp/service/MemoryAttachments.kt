package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment

/** Only active summary ranges participate. The current question and uncompressed tail stay intact. */
internal object MemoryAttachments {
    data class Option(
        val key: String,
        val name: String,
        val round: Int,
        val bytes: Long?,
        val selected: Boolean,
        val excluded: Boolean,
    )

    private fun covered(session: ChatSession): Pair<List<ContextRound>, List<ResolvedCompactionSpan>> {
        val rounds = ContextCompaction.contextRounds(session.visibleMessages())
        return rounds to ContextCompaction.resolveActiveCompactions(rounds, session.compactions)
    }

    fun list(session: ChatSession, resolveBytes: (FileAttachment) -> Long? = { null }): List<Option> {
        val (rounds, spans) = covered(session)
        val selected = ContextCompaction.selectCarriedAttachmentsBySpan(rounds, spans, resolveBytes)
            .values.flatten().associateBy(CompactionAttachmentPolicy::attachmentDedupKey)
        val options = LinkedHashMap<String, Option>()
        for (span in spans) for (index in span.startRoundIndex..span.endRoundIndex) {
            for (file in rounds[index].question.files) {
                val key = CompactionAttachmentPolicy.attachmentDedupKey(file)
                val chosen = selected[key]
                if (chosen != null && file !== chosen) continue
                val size = file.size.takeIf { it > 0L } ?: resolveBytes(file)?.takeIf { it > 0L }
                options[key] = Option(key, file.name, index + 1, size, chosen != null, file.excludeFromMemory)
            }
        }
        return options.values.sortedWith(compareByDescending<Option> { it.selected }
            .thenByDescending { it.excluded }.thenByDescending { it.round })
    }

    fun setExcluded(session: ChatSession, key: String, excluded: Boolean, now: Long): ChatSession {
        val (rounds, spans) = covered(session)
        val targets = HashSet<String>()
        for (span in spans) for (index in span.startRoundIndex..span.endRoundIndex) {
            targets.add(rounds[index].question.id)
        }
        var changed = false
        val messages = session.messages.map { message ->
            if (message.id !in targets || message.files.isEmpty()) return@map message
            val files = message.files.map { file ->
                if (file.excludeFromMemory != excluded && CompactionAttachmentPolicy.attachmentDedupKey(file) == key) {
                    changed = true
                    file.copy(excludeFromMemory = excluded)
                } else file
            }
            if (files == message.files) message else message.copy(files = files)
        }
        if (!changed) return session
        val revision = RequestUsage.contextVersion(session)
        return session.copy(messages = messages, compactionsUpdatedAt = maxOf(now, revision + 1L))
    }
}
