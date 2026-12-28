package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.text.Normalizer

/** Resolve only user-authored references in this branch. Never inspect file contents or other sessions. */
internal object DocumentRecall {
    data class Hit(
        val round: Int, val contextIndex: Int, val ordinal: Int, val slot: Int, val file: FileAttachment, val caption: String,
    ) {
        val key get() = CompactionAttachmentPolicy.attachmentDedupKey(file)

        // A valid shorter rule can supersede the requested original without meeting
        // the verbatim anchor's minimum length. Never resurrect it via manual recall.
        fun replacedIn(
            rounds: List<ContextRound>, active: List<ResolvedCompactionSpan>,
            available: ((FileAttachment) -> Boolean)?,
        ): Boolean {
            for (part in active) {
                val types = part.span.docTypes ?: continue
                if (part.endRoundIndex < contextIndex || types.values.none { it.startsWith("rule_replace:") }) continue
                for (i in maxOf(part.startRoundIndex, contextIndex)..minOf(part.endRoundIndex, rounds.lastIndex)) {
                    val files = rounds[i].question.files
                    for ((index, candidate) in files.withIndex()) {
                        if (candidate.isImage || candidate.excludeFromMemory || candidate.id == file.id) continue
                        if (i == contextIndex && index <= files.indexOf(file)) continue
                        val type = ContextCompaction.lookupDocType(types, candidate) ?: continue
                        if (!type.startsWith("rule_replace:")) continue
                        val target = type.removePrefix("rule_replace:").trim()
                        if (target != file.id && target != key && target != file.name) continue
                        if (available?.invoke(candidate) ?: (candidate.size > 0L)) return true
                    }
                }
            }
            return false
        }
        fun asItem(): ProjectedContextItem.Round {
            val name = file.name.take(180).replace('\n', ' ').replace('\r', ' ')
            val label = "【历史文档 · 原对话第${round}轮第${slot}份 · 全程第${ordinal}份】$name"
            return ProjectedContextItem.Round(
                ContextRound(
                    ChatMessage(role = "user", content = label, files = listOf(file)),
                    ChatMessage(role = "assistant", content = "已标注所查文档的原始位置。"),
                ),
                requestedDocument = true,
            )
        }
    }

    data class Selection(
        val hit: Hit? = null,
        val declined: Boolean = false,
        val blockedNames: Set<String> = emptySet(),
        val unavailable: Boolean = false,
        val currentOnly: Boolean = false,
        // The order of a four-file carry window differs from the original upload order.
        val focusOnOne: Boolean = false,
    ) {
        // The selected copy is attached once, close to the question. Do not silently use namesakes.
        fun hidesAnchor(name: String) = declined || (currentOnly && normalize(name) in blockedNames)

        fun omit(file: FileAttachment, rule: Boolean = false): Boolean = !file.isImage && (declined ||
            (focusOnOne && !unavailable && !rule) ||
            (blockedNames.isNotEmpty() && normalize(file.name) in blockedNames) ||
            (hit != null && CompactionAttachmentPolicy.attachmentDedupKey(file) == hit.key))
    }

    private const val N = """(?:[0-9]{1,9}|[零〇一二两三四五六七八九十百千]{1,8})"""
    private val round = Regex("""第\s*($N)\s*(?:轮|回合)|\b(?:round|turn)\s*#?\s*(\d{1,9})\b""")
    private val ordinal = Regex("""第\s*($N)\s*(?:份|个(?=文档|附件|文件))|\b(first|second|third|fourth|fifth|\d{1,9}(?:st|nd|rd|th))\s+(?:files?|documents?|attachments?)\b""")
    private val first = Regex("""最早|最初|最开始|\bearliest\b""")
    private val last = Regex("""上一份|最后一份|最近一份|最新|\b(?:last|latest|previous)\b""")
    private val cue = Regex("""文档|文件|附件|资料|原文|表格|\b(?:files?|documents?|attachments?)\b""")
    private val kind = Regex("""(?<![a-z0-9_])(txt|docx?|word|pdf|md|xlsx?|pptx?|csv|rtf|json|epub|odt|html)(?![a-z0-9_])""")
    private val decline = Regex("""(?:不要|不用|别|停止|取消|无需|请勿|禁止|不需要)(?:再)?(?:看|查看|用|使用|查阅|检索|引用|读|找|调取|回忆|发送|调用|载入|回看|回顾|访问|记忆|上传|附带|附上|带上).{0,18}(?:文档|文件|资料|附件|txt|docx?|pdf|word)|\b(?:do not|don't|never) (?:read|use|include|look at|retrieve|send|upload|attach|load|view) .{0,24}(?:documents?|files?|attachments?)\b""", RegexOption.IGNORE_CASE)
    private val originalRefusal = Regex("""(?:别|不要|不许|禁止|无需|不用)(?:再|长期)?(?:记住|记忆|保存|保留|留存|存储|存档|回忆|召回)|(?:仅限?|只限?)(?:在|供|用于)?(?:这|当|本|这一|当前)(?:轮|次|回合)|\b(?:do not|don't|never) (?:remember|save|retain|recall|store|keep)\b""", RegexOption.IGNORE_CASE)
    private val filename = Regex("""[一-龥a-z0-9_-]+\.(?:txt|docx?|pdf|md|xlsx?|pptx?|csv|rtf|json|epub|odt|html)(?![a-z0-9_])""")
    private val previous = Regex("""历史|上次|之前|先前|原来|前一份|上一个|旧版|对比|比较|比较一下|\b(?:compare|previous|earlier|old|prior)\b""")
    private val onlyDocument = Regex("""(?:只|仅)(?:需要|允许)?(?:看|回看|查看|查阅|读|阅读|使用|参考|核对|用)|\bonly\s+(?:read|use|look at|refer to|view)\b""")
    private val comparison = Regex("""(?:对比|比较|异同|区别|差异)|\b(?:compare|contrast|versus|vs)\b""")
    private val reverse = Regex("""倒数\s*第""")
    private val quotedField = Regex("""(?:里|中|内|原文|字段|关键字|关键词)(?:面)?的?\s*[「『“《【"']""")
    private val bareAlias = Regex("""^[一-龥a-z0-9_-]{2,16}的?\s+(?:txt|docx?|pdf|md|xlsx?|pptx?|csv)(?![a-z0-9_])""")
    private val newFile = Regex("""另存为|保存为|转换为|生成一?[个份张]?|新建|创建|导出为|\b(?:save as|convert to|create|generate)\b""")
    private val quote = Regex("""[「『“《【"']([^」』”》】"'\n]{2,64})[」』”》】"']""")
    private val named = Regex("""(?:命名为?|称为|叫做?|名字是|名称是|代号是?|别名为?|记作|简称|取名为?|\b(?:named|called|labelled|labeled)\s+)\s*[:：]?\s*([^「『“《【"'，。！？、,.!?\n]{2,48})""")
    private val negatedGuess = Regex("""[,，。!?！？\n]\s*(?:请)?(?:别|不要|禁止|勿|请勿|不能)(?:根据|拿|猜|用|从)[^，。!?！？\n]{0,100}""")
    private fun normalize(value: String) = Normalizer.normalize(value, Normalizer.Form.NFKC).lowercase().trim()
    fun originalDeclined(content: String) = originalRefusal.containsMatchIn(content)
    fun declines(query: String) = query.isNotEmpty() && decline.containsMatchIn(query)
    private fun Regex.position(text: String) = find(text)?.let {
        ImageRecallRanker.number(it.groupValues.drop(1).first(String::isNotEmpty))
    }
    private fun String.mentions(term: String): Boolean {
        if (term.length < 2) return false
        fun Char?.latin() = this != null && (this in 'a'..'z' || this in '0'..'9')
        var start = indexOf(term)
        while (start >= 0) {
            if ((!term.first().latin() || !getOrNull(start - 1).latin()) &&
                (!term.last().latin() || !getOrNull(start + term.length).latin())) return true
            start = indexOf(term, start + 1)
        }
        return false
    }

    fun resolve(
        query: String, rounds: List<ContextRound>, history: List<ChatMessage>,
        currentFiles: List<FileAttachment> = emptyList(),
    ): Selection {
        if (rounds.isEmpty() || (query.isBlank() && currentFiles.isEmpty())) return Selection()
        if (declines(query)) return Selection(declined = true)
        val q = negatedGuess.replace(normalize(query.take(2048)), " ")
        if (currentFiles.any { !it.isImage } && !previous.containsMatchIn(q) &&
            !round.containsMatchIn(q) && !first.containsMatchIn(q)) {
            val names = currentFiles.filterNot { it.isImage }.mapTo(hashSetOf()) { normalize(it.name) }
            return Selection(blockedNames = names, currentOnly = true)
        }
        if (newFile.containsMatchIn(q)) return Selection()
        val kinds = kind.findAll(q).map { it.value }.flatMap {
            if (it == "word") listOf("doc", "docx") else listOf(it)
        }.toSet()
        val hasCue = kinds.isNotEmpty() || cue.containsMatchIn(q)
        if (!hasCue && '.' !in q) return Selection()
        val roundsNamed = round.findAll(q).mapNotNull { round.position(it.value) }.distinct().take(2).toList()
        val positions = ordinal.findAll(q).mapNotNull { ordinal.position(it.value) }.distinct().take(2).toList()
        // A comparison is not a single-target lookup. Preserve the ordinary group projection.
        if (roundsNamed.size > 1 || positions.size > 1) return Selection()
        val requestedRound = roundsNamed.firstOrNull()
        val requestedOrdinal = positions.firstOrNull()
        val earliest = first.containsMatchIn(q)
        val latest = last.containsMatchIn(q)
        if (requestedRound == 0 || requestedOrdinal == 0) return Selection()
        val quotes = if (quotedField.containsMatchIn(q)) emptyList()
            else quote.findAll(q).map { it.groupValues[1] }.toList()
        // Count displayed but refused turns for numbering. Their attachments are never eligible.
        val accepted = rounds.withIndex().filter { it.value.question.files.isNotEmpty() }
            .associate { it.value.question.id to it.index }
        val entries = buildList {
            var displayed = 0
            for (i in 0 until history.lastIndex) {
                val user = history[i]
                if (user.role != "user" || history[i + 1].role != "assistant") continue
                displayed++
                var slot = 0
                for (file in user.files) if (!file.isImage) {
                    add(Hit(displayed, accepted[user.id] ?: -1, size + 1, ++slot, file,
                        normalize(user.content.take(1024))))
                }
            }
        }
        if (entries.isEmpty()) return Selection()
        val byName = entries.filter {
            val name = normalize(it.file.name)
            '.' in name && q.mentions(name)
        }
        val located = requestedRound != null || requestedOrdinal != null || earliest || latest
        var pool = if (byName.isNotEmpty()) byName else entries.filter {
            kinds.isEmpty() || it.file.name.substringAfterLast('.', "").lowercase() in kinds
        }
        val byAlias = pool.filter { hit ->
            quotes.any { hit.caption.mentions(it) } ||
                quote.findAll(hit.caption).any { q.mentions(it.groupValues[1]) } ||
                named.findAll(hit.caption).any { q.mentions(it.groupValues[1].trim()) } ||
                (byName.isEmpty() && q.mentions(normalize(hit.file.name.substringBeforeLast('.'))))
        }
        val unknownAlias = byAlias.isEmpty() && hasCue && (quotes.isNotEmpty() ||
            (!located && bareAlias.containsMatchIn(q) && pool.any { quote.containsMatchIn(it.caption) }))
        if (byName.isEmpty() && (filename.containsMatchIn(q) || unknownAlias)) {
            return Selection(blockedNames = pool.mapTo(hashSetOf()) { normalize(it.file.name) }, unavailable = true)
        }
        if (byName.isEmpty() && (!hasCue || (!located && byAlias.isEmpty()))) return Selection()
        if (byAlias.isNotEmpty()) pool = byAlias
        val names = pool.mapTo(hashSetOf()) { normalize(it.file.name) }
        if (requestedRound != null) pool = pool.filter { it.round == requestedRound }
        if (requestedOrdinal != null) {
            val index = if (reverse.containsMatchIn(q)) pool.size - requestedOrdinal else requestedOrdinal - 1
            pool = listOfNotNull(pool.getOrNull(index))
        } else if (earliest != latest) {
            pool = if (earliest) pool.take(1) else pool.takeLast(1)
        }
        // Keep multi-document requests on the normal group path, never pick one sibling at random.
        if (pool.size > 1 && names.size > 1) return Selection()
        // The same original can be uploaded many times under fresh IDs. Count every occurrence
        // for ordinal lookups above, but don't force a disambiguation when the bytes are identical.
        val hit = pool.singleOrNull() ?: pool.lastOrNull()?.takeIf { latest ->
            latest.key.startsWith("hash:") && pool.all {
                it.key == latest.key && it.file.size == latest.file.size && it.file.mimeType == latest.file.mimeType &&
                    it.contextIndex >= 0 && !it.file.excludeFromMemory && !originalDeclined(it.caption)
            }
        } ?: return Selection(blockedNames = names, unavailable = true)
        val blocked = setOf(normalize(hit.file.name))
        if (hit.contextIndex < 0 || hit.file.excludeFromMemory || originalDeclined(hit.caption)) {
            return Selection(blockedNames = blocked, unavailable = true)
        }
        val focus = (requestedOrdinal != null || onlyDocument.containsMatchIn(q)) &&
            !comparison.containsMatchIn(q) && !(earliest && latest) &&
            byName.all { normalize(it.file.name) in blocked } && quotes.size <= 1 &&
            (kinds.size <= 1 || kinds.all { it == "doc" || it == "docx" })
        return Selection(hit, blockedNames = blocked, focusOnOne = focus)
    }
}
