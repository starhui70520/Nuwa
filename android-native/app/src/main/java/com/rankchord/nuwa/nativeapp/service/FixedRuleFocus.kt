package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan

/**
 * A compact rule may have a human-readable lookup table. Focus only on literal keys in the
 * user's message. No lookup uses assistant text, other memories or approximate semantic hits.
 */
internal object FixedRuleFocus {
    private val row = Regex("""^\s*(?:[-*•]\s*)?\[([^\]\n\r]{1,64})\]\s*[：:]?\s*(\S.+)$""")
    private val explicit = Regex(
        """资料|附件|文档|文件|原文|原件|来源|原始|全文|整[份张]|图片|照片|长图|图像|截图|图中|图里|表格|整表|原表|对照表|清单|全[部套]|所有|逐[个项一]|对比|比较|复核|核实|重新看|引用|哪一?条|哪一?[张份]|""" +
            """原图|看图|图文|出处|源表|源材料|列出|对照|查阅|概括|重读|汇总|列举|列表|分别|异同|差异|区别|完整|每一|各个|范围|查表|按表|附图|相片|上传的|""" +
            """\b(?:images?|photos?|pictures?|attachments?|documents?|files?|sources?|originals?|whole|all|entire|compar(?:e|ing|isons?)|verify|tables?|lists?|docs?|pdfs?|screenshots?|pics?|both|full|every|each|ranges?|between|versus|vs|differences?|uploaded)\b|""" +
            """[.](?:docx?|pptx?|xlsx?|pdf|txt|csv|md|rtf|png|jpe?g|webp|heic)\b""", RegexOption.IGNORE_CASE,
    )
    private val range = Regex(
        """[\p{Nd}〇零一二两三四五六七八九十百千][\p{L}\s]{0,10}(?:到|至|[-–~～—…、]|\.{2,}|\bto\b|\bthrough\b)[\p{L}\s]{0,10}[\p{Nd}〇零一二两三四五六七八九十百千]|\bfrom\b.{1,96}\bto\b""",
        RegexOption.IGNORE_CASE,
    )
    private val continuation = Regex(
        """(?:继续|请继续|继续写|继续吧|接着写|续写|然后呢|continue|go on|keep going)[\s。，、,.!?！？…]*""",
        RegexOption.IGNORE_CASE,
    )
    private val needsSource = Regex(
        """查表|按表|见表|表查询|见图|详见|表中|下表|附表|""" +
            """(?:查阅|查看|对照|参照|参考|根据|依照|按照|按|见|查|依据|核对).{0,10}(?:图片|图中|图示|文件|文档|附件|原文|原件|原图|原表|资料|表格|对应表|对照表)|""" +
            """\b(?:refer to|look up|(?:see|check|consult|use|follow)\s+(?:(?:the|an?|original|attached)\s+)*(?:tables?|files?|sources?|images?|attachments?|documents?))\b""",
        RegexOption.IGNORE_CASE,
    )
    private val cjkNumberSpace = Regex("""(?<=[\u3040-\u30ff\u3400-\u9fff])\s+(?=[0-9])|(?<=[0-9])\s+(?=[\u3040-\u30ff\u3400-\u9fff])""")
    fun normalize(s: String) = cjkNumberSpace.replace(s, "")

    private fun Char?.word() = this != null && (this in 'A'..'Z' || this in 'a'..'z' || this in '0'..'9' || this == '_')

    private fun mentions(text: String, key: String): Boolean {
        var start = text.indexOf(key, ignoreCase = true)
        while (start >= 0) {
            if (!(key.first().word() && text.getOrNull(start - 1).word()) &&
                !(key.last().word() && text.getOrNull(start + key.length).word())) return true
            start = text.indexOf(key, start + key.length, ignoreCase = true)
        }
        return false
    }

    /** Return the text that can stand in for the compacted files, or null to retain those files.
     * A correction supersedes its source. Plain automatic notes need a bare continuation. */
    fun select(memory: String, query: String, edited: Boolean = false): String? {
        if (query.isBlank() || query.length > 512 || explicit.containsMatchIn(query) || range.containsMatchIn(query)) return null
        if ('[' in memory) matchingRows(memory, query)?.let { return it }
        if (edited || ('[' !in memory && continuation.matches(query.trim()) && !needsSource.containsMatchIn(memory))) return memory
        return null
    }

    private fun matchingRows(memory: String, query: String): String? {
        val lines = memory.lines()
        val keys = lines.map { row.matchEntire(it)?.groupValues?.get(1)?.trim()?.takeIf(String::isNotEmpty)?.let(::normalize) }
        val distinct = keys.filterNotNull().distinct()
        if (distinct.size < 2) return null
        val input = normalize(query)
        val hits = distinct.filter { mentions(input, it) }
        if (hits.isEmpty() || hits.size > 3 || hits.size == distinct.size) return null
        return lines.filterIndexed { i, _ -> keys[i] == null || keys[i] in hits }.joinToString("\n").trim()
    }

    /** Both upload negotiation and wire serialization use this transient copy, including on
     * provider retries. Never remove a file in an uncompacted turn or current question. */
    fun history(
        messages: List<ChatMessage>, spans: List<CompactionSpan>?, coveredSources: Set<String>,
    ): List<ChatMessage> {
        if (coveredSources.isEmpty() || spans.isNullOrEmpty()) return messages
        val rounds = ContextCompaction.contextRounds(messages, attachOpeningGreeting = false)
        val covered = hashSetOf<String>()
        for (span in ContextCompaction.resolveActiveCompactions(rounds, spans)) {
            for (i in span.startRoundIndex..span.endRoundIndex) {
                val owner = rounds[i].question
                if (owner.files.any { FixedRuleSources.identity(it) in coveredSources }) covered.add(owner.id)
            }
        }
        if (covered.isEmpty()) return messages
        return messages.map { turn ->
            if (turn.id !in covered) turn else turn.copy(files = turn.files.filterNot {
                FixedRuleSources.identity(it) in coveredSources
            })
        }
    }
}
