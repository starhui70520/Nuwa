package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.util.Locale
import kotlin.math.max

/** Shared rules for summarization, retained attachments and context routing. */
internal object CompactionAttachmentPolicy {
    const val MAX_CARRIED_COMPACTION_DOCS = 4
    const val MAX_CARRIED_COMPACTION_IMAGES = 6
    const val MAX_CARRIED_PLAIN_TEXT_DOC_BYTES = 40L * 1024L
    const val MAX_CARRIED_RULE_TEXT_DOC_BYTES = 80L * 1024L
    const val MAX_CARRIED_RICH_DOC_BYTES = 5L * 1024L * 1024L
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE = 6_000
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK = 16_000

    private val RULE_ATTACHMENT_SIGNAL_REGEX = Regex(
        """格式|规则|要求|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|对话|提示词|指令|世界观|角色卡|背景|大纲|禁止|必须|不要|切记|规范|遵守|strict|rule|format|prompt|style|guideline""",
        RegexOption.IGNORE_CASE,
    )
    private val RULE_REPLY_ACK_REGEX = Regex(
        """明白|收到|好的|严格遵守|严格按照|遵循|按照.{0,8}格式|记住|规则|要求|设定|环境描写|已了解"""
    )
    private val HASH_PREFIX_REGEX = Regex("""^([0-9a-fA-F]{24,64})(?:_|\.)""")
    private val PLAIN_TEXT_DOC_EXTS = setOf(
        "txt", "md", "markdown", "mkd", "json", "json5", "jsonl", "csv", "tsv",
        "yaml", "yml", "toml", "ini", "cfg", "conf", "log", "xml", "html", "htm",
        "srt", "vtt", "rst", "adoc", "org",
    )

    fun requiresLongContext(file: FileAttachment): Boolean =
        !file.isImage && (file.size !in 1L..MAX_CARRIED_PLAIN_TEXT_DOC_BYTES ||
            file.name.substringAfterLast('.', "").lowercase(Locale.ROOT) !in PLAIN_TEXT_DOC_EXTS)

    private data class CarriedAttachmentCandidate(
        val spanIndex: Int,
        val roundIndex: Int,
        val fileOrder: Int,
        val priority: Int,
        val file: FileAttachment,
    )

    internal fun attachmentDedupKey(file: FileAttachment): String {
        val local = file.localFileName?.trim().orEmpty()
        if (local.isNotEmpty()) {
            val hashMatch = HASH_PREFIX_REGEX.find(local)
            if (hashMatch != null) {
                return "hash:${hashMatch.groupValues[1].lowercase(Locale.ROOT)}"
            }
        }
        return when {
            local.isNotEmpty() -> "local:$local"
            !file.serverId.isNullOrBlank() && !file.serverIdScope.isNullOrBlank() ->
                "remote:${file.serverIdScope}:${file.serverId}"
            else -> "id:${file.id}"
        }
    }

    internal fun hasRuleSignal(value: String): Boolean = RULE_ATTACHMENT_SIGNAL_REGEX.containsMatchIn(value)

    internal fun isOversizedRuleText(file: FileAttachment, bytes: Long): Boolean =
        bytes > MAX_CARRIED_RULE_TEXT_DOC_BYTES &&
            file.name.substringAfterLast('.', "").lowercase(Locale.ROOT) in PLAIN_TEXT_DOC_EXTS

    private fun isEligibleCarriedDoc(file: FileAttachment, priority: Int, bytes: Long): Boolean {
        if (bytes <= 0L) return false
        val ext = file.name.substringAfterLast('.', "").lowercase(Locale.ROOT)
        if (ext in PLAIN_TEXT_DOC_EXTS) {
            val limit = if (priority >= 3) MAX_CARRIED_RULE_TEXT_DOC_BYTES else MAX_CARRIED_PLAIN_TEXT_DOC_BYTES
            return bytes <= limit
        }
        return bytes <= MAX_CARRIED_RICH_DOC_BYTES
    }

    class MemoryInventory {
        val docs = hashSetOf<String>()
        val images = hashSetOf<String>()
        val largeRules = hashSetOf<String>()
    }

    /** Rank once across active spans. Suppress duplicates against the tail only after wire checks. */
    fun retainedFiles(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        resolveMissingSize: ((FileAttachment) -> Long?)?,
        inventory: MemoryInventory?,
    ): Map<Int, List<FileAttachment>> {
        if (active.isEmpty() || rounds.isEmpty()) return emptyMap()
        val dedupedDocs = LinkedHashMap<String, CarriedAttachmentCandidate>()
        val dedupedImgs = LinkedHashMap<String, CarriedAttachmentCandidate>()

        for (spanIdx in active.indices) {
            val resolved = active[spanIdx]
            for (rIdx in resolved.startRoundIndex..resolved.endRoundIndex) {
                val round = rounds.getOrNull(rIdx) ?: continue
                val files = round.question.files
                if (files.isEmpty()) continue
                val qTrim = round.question.content.trim()
                val replyHead = round.reply.fullTextContent.trim().take(320)
                val roundPriority = when {
                    hasRuleSignal(qTrim) -> 3
                    rIdx < 3 -> 2
                    qTrim.length <= 40 && RULE_REPLY_ACK_REGEX.containsMatchIn(replyHead) -> 2
                    else -> 1
                }
                for (fIdx in files.indices) {
                    val f = files[fIdx]
                    if (f.excludeFromMemory) continue
                    val filePriority = if (hasRuleSignal(f.name)) 3 else roundPriority
                    val key = attachmentDedupKey(f)
                    if (f.isImage) {
                        inventory?.images?.add(key)
                    } else {
                        inventory?.docs?.add(key)
                        val size = f.size.takeIf { it > 0L } ?: resolveMissingSize?.invoke(f) ?: continue
                        if (filePriority >= 3 && isOversizedRuleText(f, size)) inventory?.largeRules?.add(key)
                        if (!isEligibleCarriedDoc(f, filePriority, size)) continue
                    }
                    val map = if (f.isImage) dedupedImgs else dedupedDocs
                    val prev = map[key]
                    val mergedPriority = if (prev != null) max(prev.priority, filePriority) else filePriority
                    // Keep the LATEST occurrence so updated/resent rules sit closest to the tail
                    map[key] = CarriedAttachmentCandidate(
                        spanIndex = spanIdx,
                        roundIndex = rIdx,
                        fileOrder = fIdx,
                        priority = mergedPriority,
                        file = f,
                    )
                }
            }
        }

        if (dedupedDocs.isEmpty() && dedupedImgs.isEmpty()) return emptyMap()

        val rankComparator = compareByDescending<CarriedAttachmentCandidate> { it.priority }
            .thenByDescending { it.roundIndex }
            .thenByDescending { it.fileOrder }
        val chosenDocs = dedupedDocs.values.sortedWith(rankComparator).take(MAX_CARRIED_COMPACTION_DOCS)
        val images = dedupedImgs.values.sortedWith(rankComparator)
        // Reserve one slot for an opening instruction when later images tie its priority.
        // Duplicates still use their latest source. Casual photos cannot displace a rule.
        val opening = images.filter { it.roundIndex < 3 && it.priority >= 2 }
            .minWithOrNull(compareByDescending<CarriedAttachmentCandidate> { it.priority }
                .thenBy { it.roundIndex }.thenBy { it.fileOrder })
        val chosenImgs = images.take(MAX_CARRIED_COMPACTION_IMAGES).toMutableList()
        if (opening != null && opening !in chosenImgs && opening.priority >= chosenImgs.last().priority) {
            chosenImgs[chosenImgs.lastIndex] = opening
        }

        val buckets = HashMap<Int, MutableList<CarriedAttachmentCandidate>>()
        for (c in chosenDocs) buckets.getOrPut(c.spanIndex) { mutableListOf() }.add(c)
        for (c in chosenImgs) buckets.getOrPut(c.spanIndex) { mutableListOf() }.add(c)

        val result = HashMap<Int, List<FileAttachment>>(buckets.size)
        for ((sIdx, list) in buckets) {
            list.sortWith(compareBy<CarriedAttachmentCandidate> { it.roundIndex }.thenBy { it.fileOrder })
            result[sIdx] = list.map { it.file }
        }
        return result
    }
}
