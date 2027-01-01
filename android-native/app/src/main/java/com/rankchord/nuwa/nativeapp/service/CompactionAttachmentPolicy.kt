package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.util.Locale
import kotlin.math.max

/**
 * 模块职责：上下文压缩摘要透传附件（Carried Attachments）的去重、规则优先级打分、配额筛选及长上下文（1M 模式）触发判定策略。
 * 调用链与依赖：被 [ContextCompaction]、[CompactionPrompt]、[MemoryAttachments] 调用。
 * 核心约束与容错边界：
 * 1. 去重键优先级：优先提取本地内容寻址文件名的 24~64 位十六进制哈希前缀（`hash:<hex>`），确保同一文件多次重传能跨轮次合并去重并取最新轮次位置；其次回退本地文件名、远端 `(scope, serverId)` 或附件 `id`。
 * 2. 配额与体积硬上限：跨所有生效压缩区间最多保留 4 份文档与 6 张图片；普通纯文本上限 40 KiB、命中规则信号词（人设/格式/禁忌等）的规则纯文本放宽至 80 KiB、富版式文档（PDF/Office 等）上限 5 MiB。
 * 3. 首部规则图保底：前 3 轮（`roundIndex < 3`）里优先级不低于 2 的开场图，在 6 张总预算内最多保住 4 张，日常配图不能把整组开场设定图挤掉。
 */
internal object CompactionAttachmentPolicy {
    const val MAX_CARRIED_COMPACTION_DOCS = 4
    const val MAX_CARRIED_COMPACTION_IMAGES = 6
    const val MAX_PROTECTED_OPENING_RULE_IMAGES = 4
    const val MAX_CARRIED_PLAIN_TEXT_DOC_BYTES = 40L * 1024L
    const val MAX_CARRIED_RULE_TEXT_DOC_BYTES = 80L * 1024L
    const val MAX_CARRIED_RICH_DOC_BYTES = 5L * 1024L * 1024L
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE = 6_000
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK = 16_000

    private val RULE_ATTACHMENT_SIGNAL_REGEX = Regex(
        """格式|规则|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|提示词|指令|世界观|角色卡|大纲|禁止|切记|规范|遵守|strict|rule|format|prompt|style|guideline""",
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

    /** 判断非图片附件是否超出 40 KiB 纯文本范畴（如富版式文档或大文本），从而要求保持 1M 长上下文通道不可提前释放。 */
    fun requiresLongContext(file: FileAttachment): Boolean =
        !file.isImage && (file.size !in 1L..MAX_CARRIED_PLAIN_TEXT_DOC_BYTES ||
            file.name.substringAfterLast('.', "").lowercase(Locale.ROOT) !in PLAIN_TEXT_DOC_EXTS)

    private data class CarriedAttachmentCandidate(
        val spanIndex: Int,
        val roundIndex: Int,
        val fileOrder: Int,
        val priority: Int,
        val file: FileAttachment,
        val firstPriority: Int,
        val firstRound: Int,
        val firstOrder: Int,
    )

    /** 计算附件的跨轮次稳定去重键（内容哈希优先）。 */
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

    /** 检测文本或文件名中是否包含格式、人设、世界观、禁忌等长效约束信号词。 */
    internal fun hasRuleSignal(value: String): Boolean = RULE_ATTACHMENT_SIGNAL_REGEX.containsMatchIn(value)

    /** 判断纯文本文档是否因超过 80 KiB 规则文档上限而无法随摘要原件透传（需在摘要提示词中优先摘录）。 */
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

    /** 判断非图片附件是否支持本地文本抽取（纯文本或 `.docx`）。 */
    internal fun isTextExtractableDoc(file: FileAttachment): Boolean {
        if (file.isImage) return false
        val ext = file.name.substringAfterLast('.', "").lowercase(Locale.ROOT)
        return ext in PLAIN_TEXT_DOC_EXTS || ext == "docx"
    }

    /** 汇总已压缩轮次内涉及的全部去重文档、图片与超限大规则文档集合，供 [ContextStats] 计算遗漏数量。 */
    class MemoryInventory {
        val docs = hashSetOf<String>()
        val images = hashSetOf<String>()
        val largeRules = hashSetOf<String>()
    }

    /**
     * 在所有生效压缩区间 [active] 上统一打分、去重并筛选应随各段摘要继续透传给模型的附件映射表（`spanIndex -> List<FileAttachment>`）。
     */
    fun retainedFiles(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        resolveMissingSize: ((FileAttachment) -> Long?)?,
        inventory: MemoryInventory?,
        isReplacerAvailable: ((FileAttachment) -> Boolean)? = null,
        document: DocumentRecall.Selection = DocumentRecall.Selection(),
        reserveDocumentSlot: Boolean = false,
        canSendImage: ((FileAttachment) -> Boolean)? = null,
    ): Map<Int, List<FileAttachment>> {
        if (active.isEmpty() || rounds.isEmpty()) return emptyMap()
        val dedupedDocs = LinkedHashMap<String, CarriedAttachmentCandidate>()
        val dedupedImgs = LinkedHashMap<String, CarriedAttachmentCandidate>()

        val hasRuleReplace = active.any { resolved ->
            resolved.span.docTypes?.values?.any { it.startsWith("rule_replace:") } == true
        }
        val tailDeliverableDocs: List<Pair<FileAttachment, String>> = if (hasRuleReplace) {
            val covered = BooleanArray(rounds.size)
            for (resolved in active) {
                val end = minOf(resolved.endRoundIndex, rounds.lastIndex)
                if (resolved.startRoundIndex <= end) {
                    for (rIdx in resolved.startRoundIndex..end) covered[rIdx] = true
                }
            }
            buildList {
                for (rIdx in rounds.indices) {
                    if (covered[rIdx]) continue
                    for (tf in rounds[rIdx].question.files) {
                        if (tf.isImage || tf.excludeFromMemory) continue
                        val tSize = tf.size.takeIf { it > 0L } ?: resolveMissingSize?.invoke(tf) ?: continue
                        if (tSize > 0L) add(tf to attachmentDedupKey(tf))
                    }
                }
            }
        } else emptyList()

        for (spanIdx in active.indices) {
            val resolved = active[spanIdx]
            val docTypes = resolved.span.docTypes
            val end = minOf(resolved.endRoundIndex, rounds.lastIndex)
            if (resolved.startRoundIndex > end) continue
            for (rIdx in resolved.startRoundIndex..end) {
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
                    val key = attachmentDedupKey(f)
                    // A separate picker upload may have a neutral caption and filename. Use
                    // the span's classification for this source before checking the byte limit.
                    // A shared display name alone must not enlarge another document's budget.
                    val identifiedType = if (f.isImage) null else docTypes?.get(f.id) ?: docTypes?.get(key)
                    val classifiedRule = identifiedType == "rule_or_persona" ||
                        identifiedType?.startsWith("rule_replace:") == true
                    val filePriority = if (classifiedRule || hasRuleSignal(f.name)) 3 else roundPriority
                    if (f.isImage) {
                        inventory?.images?.add(key)
                    } else {
                        val size = f.size.takeIf { it > 0L } ?: resolveMissingSize?.invoke(f)
                        val eligibleHere = size != null && isEligibleCarriedDoc(f, filePriority, size)
                        if (hasRuleReplace) {
                            val cls = docTypes?.let { ContextCompaction.lookupDocType(it, f) }
                            if (cls != null && cls.startsWith("rule_replace:")) {
                                val target = cls.removePrefix("rule_replace:").trim()
                                val replacerReady = if (isReplacerAvailable != null) {
                                    isReplacerAvailable(f)
                                } else {
                                    eligibleHere || tailDeliverableDocs.any { (tf, tKey) ->
                                        tf.id == f.id || tKey == key ||
                                            (tf.name.isNotBlank() && tf.name == f.name && f.localFileName.isNullOrBlank())
                                    }
                                }
                                if (target.isNotEmpty() && replacerReady) {
                                    val staleKeys = dedupedDocs.entries
                                        .filter { (_, cand) ->
                                            cand.file.id != f.id && (
                                                cand.file.id == target ||
                                                    attachmentDedupKey(cand.file) == target ||
                                                    cand.file.name == target
                                                )
                                        }
                                        .map { it.key }
                                    for (staleKey in staleKeys) {
                                        dedupedDocs.remove(staleKey)
                                        inventory?.docs?.remove(staleKey)
                                        inventory?.largeRules?.remove(staleKey)
                                    }
                                }
                            }
                        }
                        val standingRule = filePriority >= 3 || (document.focusOnOne && docTypes?.let {
                            val type = ContextCompaction.lookupDocType(it, f)
                            type == "rule_or_persona" || type?.startsWith("rule_replace:") == true
                        } == true)
                        if (document.omit(f, rule = standingRule)) continue
                        inventory?.docs?.add(key)
                        if (size == null) continue
                        if (filePriority >= 3 && isOversizedRuleText(f, size)) inventory?.largeRules?.add(key)
                        if (!eligibleHere) continue
                    }
                    val map = if (f.isImage) dedupedImgs else dedupedDocs
                    val prev = map[key]
                    val mergedPriority = if (prev != null) max(prev.priority, filePriority) else filePriority
                    // Use the newest usable copy. A broken upload must not hide a readable
                    // opening image. Only inspect copies already eligible in this projection.
                    if (prev != null && f.isImage && canSendImage != null &&
                        !canSendImage(f) && canSendImage(prev.file)) {
                        map[key] = prev.copy(priority = mergedPriority)
                        continue
                    }
                    map[key] = CarriedAttachmentCandidate(
                        spanIndex = spanIdx,
                        roundIndex = rIdx,
                        fileOrder = fIdx,
                        priority = mergedPriority,
                        file = f,
                        // A fresh ID does not make the user's opening illustration a late arrival.
                        firstPriority = prev?.firstPriority ?: filePriority,
                        firstRound = prev?.firstRound ?: rIdx,
                        firstOrder = prev?.firstOrder ?: fIdx,
                    )
                }
            }
        }

        if (dedupedDocs.isEmpty() && dedupedImgs.isEmpty()) return emptyMap()

        val rankComparator = compareByDescending<CarriedAttachmentCandidate> { it.priority }
            .thenByDescending { it.roundIndex }
            .thenByDescending { it.fileOrder }
        val docSlots = if (reserveDocumentSlot) MAX_CARRIED_COMPACTION_DOCS - 1 else MAX_CARRIED_COMPACTION_DOCS
        val chosenDocs = dedupedDocs.values.sortedWith(rankComparator).take(docSlots)
        val images = dedupedImgs.values.toList()
        // 前 3 轮的开场图按优先级、再按出现顺序保住最多 4 张，剩下的名额才按常规排序给后续图片。
        val openingOrder = compareByDescending<CarriedAttachmentCandidate> { it.firstPriority }
            .thenBy { it.firstRound }
            .thenBy { it.firstOrder }
        val protectedOpening = images
            .filter { it.firstRound < 3 && it.firstPriority >= 2 }
            .sortedWith(openingOrder)
            .take(minOf(MAX_PROTECTED_OPENING_RULE_IMAGES, MAX_CARRIED_COMPACTION_IMAGES))
        val protectedIds = protectedOpening.toSet()
        val remainingCap = (MAX_CARRIED_COMPACTION_IMAGES - protectedOpening.size).coerceAtLeast(0)
        val chosenImgs = protectedOpening + images
            .filter { it !in protectedIds }
            .sortedWith(rankComparator)
            .take(remainingCap)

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
