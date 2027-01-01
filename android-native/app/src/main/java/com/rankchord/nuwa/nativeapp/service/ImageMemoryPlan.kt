package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.network.AiStreamClient

/**
 * An ephemeral view of history. No synthetic message enters SQLite, summaries, exports or
 * the visible branch. Upload negotiation and all three wire formats use this same projection.
 */
class ImageMemoryPlan internal constructor(
    internal val hits: List<ImageHit>,
    internal val blocked: Set<String>,
    private val trimUnrelated: Boolean,
    private val uncertain: Boolean,
    private val focused: Boolean = false,
) {
    internal fun withExternalFiles(uploads: Map<FileAttachment, FileAttachment>): ImageMemoryPlan =
        if (uploads.isEmpty()) this else ImageMemoryPlan(hits.map { hit ->
            if (hit.external) hit.copy(file=uploads[hit.file] ?: hit.file) else hit
        }, blocked, trimUnrelated, uncertain, focused)

    internal fun project(
        items: List<ProjectedContextItem>, history: List<ChatMessage>, current: List<FileAttachment>,
        query: String = "",
        available: (FileAttachment) -> Boolean = { true },
    ): List<ProjectedContextItem> {
        fun key(file: FileAttachment) = ContextCompaction.attachmentDedupKey(file)
        val active = items.filterIsInstance<ProjectedContextItem.Round>().map { it.round.question.id }
        // A model can miss a correctly selected photo hundreds of turns back. Put the image close
        // to this question, keeping the original transcript intact and sending the image only once.
        val activeIds = if (focused) active.takeLast(ContextCompaction.PROTECTED_TAIL_ROUNDS).toSet() else active.toSet()
        val selected = hits.groupBy { it.id }.mapValues { (_, group) -> group.sortedBy { it.originalPosition } }
        val originals = history.filter { it.role == "user" && it.id in selected }.associateBy { it.id }
        val newGroups = selected.filterKeys { it !in activeIds }
        val explicit = hits.mapTo(hashSetOf()) { key(it.file) }
        val protected = hashSetOf<String>()
        val opening = hashSetOf<String>()
        var userIndex = 0
        for (m in history) {
            if (m.role != "user") continue
            userIndex++
            if (m.files.isEmpty()) continue
            val rule = CompactionAttachmentPolicy.hasRuleSignal(m.content.take(1200))
            for (f in m.files) if (f.isImage) {
                if (rule || CompactionAttachmentPolicy.hasRuleSignal(f.name)) protected.add(key(f))
                if (userIndex <= 3) opening.add(key(f))
            }
        }
        // A user may confirm an entire batch only after uploading its pictures and documents.
        // Protect only candidates already selected by compaction, never a focused lookup.
        if (trimUnrelated && !uncertain && !focused && hits.isEmpty() && current.isEmpty() &&
            items.any { it is ProjectedContextItem.Compaction && it.carriedFiles.any { f ->
                f.isImage && key(f) !in blocked && key(f) !in protected
            } }) {
            protected += ContextTransmission.confirmedImageKeys(history, items, query, blocked, available)
        }
        // Preserve the six-picture ceiling. An exact requested source can replace a lower-priority
        // carry, even when the generic compaction picker had omitted it.
        val carries = items.filterIsInstance<ProjectedContextItem.Compaction>()
            .flatMap { it.carriedFiles }.filter { it.isImage }.map(::key)
            .filter { it !in explicit && it !in blocked && (!(trimUnrelated || uncertain || focused) || it in protected) }
            .distinct().asReversed().sortedByDescending { when (it) { in protected -> 2; in opening -> 1; else -> 0 } }
            .take((ContextCompaction.MAX_CARRIED_COMPACTION_IMAGES - newGroups.values.sumOf { it.size }).coerceAtLeast(0))
            .toSet()
        // The inline transports reserve the latest files first. Keep enough slots for an explicitly
        // requested early image, but leave all other text, non-image files and the current turn alone.
        val recent = if (hits.isEmpty()) null else items.asReversed().asSequence()
            .filterIsInstance<ProjectedContextItem.Round>().flatMap { it.round.question.files.asSequence() }
            .filter { it.isImage }.map(::key).filter { it !in explicit && it !in blocked }.distinct()
            .take((AiStreamClient.MAX_OPENAI_INLINE_IMAGES - current.count { it.isImage } -
                explicit.size - carries.size).coerceAtLeast(0)).toSet()
        fun attachLabel(text: String, group: List<ImageHit>): String {
            val source = group.first()
            val where = if (focused && !source.external && source.round > 0) {
                val sequence = group.filter { it.ordinal > 0 }.joinToString("、") { "第${it.ordinal}张" }
                "【历史图片 · 原对话第${source.round}轮" + (if (sequence.isBlank()) "" else " · $sequence") + "】"
            } else ""
            val labels = group.mapNotNull { hit ->
                val position = hit.originalPosition
                when {
                    position != null && hit.alias.isNotBlank() -> "原第 ${position} 张「${hit.alias}」"
                    position != null -> "原第 ${position} 张"
                    hit.alias.isNotBlank() && hit.alias !in text -> hit.alias
                    else -> null
                }
            }.distinct()
            val names = if (labels.isEmpty()) "" else "图片对应：" + labels.joinToString("、")
            return listOf(where, text, names).filter { it.isNotBlank() }.joinToString("\n")
        }
        val paired = newGroups.values.sortedBy { it.first().round }.mapNotNull { group ->
            val hit = group.first()
            val files = group.mapNotNull { source ->
                // Read refreshed IDs from the retried history instead of reusing an expired file_id.
                if (source.external) source.file else originals[source.id]?.files?.firstOrNull {
                    it.id == source.file.id && it.isImage && !it.excludeFromMemory && key(it) !in blocked
                }
            }
            if (files.isEmpty()) return@mapNotNull null
            val label = attachLabel(hit.caption,group).ifBlank { "历史图片" }
            val user = ChatMessage(id=hit.id,role="user",content=label,files=files)
            val reply = ChatMessage(id="image-recall-${hit.id}",role="assistant",
                content = if (hit.id in active) "已载入这段历史图片资料。" else hit.reply)
            ProjectedContextItem.Round(ContextRound(user,reply))
        }
        val lastSummary = items.indexOfLast { it is ProjectedContextItem.Compaction }
        return buildList {
            if (!focused && lastSummary < 0) addAll(paired)
            for ((index,item) in items.withIndex()) {
                when (item) {
                    is ProjectedContextItem.Compaction -> {
                        val files = item.carriedFiles.filter { !it.isImage || key(it) in carries }
                        if (item.span.summary.isNotBlank() || files.isNotEmpty()) add(item.copy(carriedFiles=files))
                    }
                    is ProjectedContextItem.Round -> {
                        val q = item.round.question
                        val group = selected[q.id].orEmpty()
                        val files = q.files.filter { f ->
                            if (!f.isImage) true else {
                                val k = key(f)
                                k !in blocked && when {
                                    k in explicit -> q.id !in newGroups && group.any { it.file.id == f.id }
                                    focused && k !in protected -> false
                                    recent != null -> k in recent
                                    else -> true
                                }
                            }
                        }
                        val label = when {
                            q.id in newGroups && files.isEmpty() && q.content.isBlank() -> "（原图附在历史图片资料中）"
                            files.isEmpty() && q.content.isBlank() && q.files.isNotEmpty() -> "（历史附件已省略）"
                            group.isEmpty() || q.id in newGroups -> q.content
                            else -> attachLabel(q.content, group)
                        }
                        if (files.size == q.files.size && label == q.content) add(item)
                        else add(ProjectedContextItem.Round(item.round.copy(question=q.copy(content=label,files=files))))
                    }
                }
                if (!focused && index == lastSummary) addAll(paired)
            }
            if (focused) addAll(paired)
        }
    }
}
