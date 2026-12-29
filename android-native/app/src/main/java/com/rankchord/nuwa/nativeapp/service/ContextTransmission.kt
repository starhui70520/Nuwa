package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem.Compaction
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem.Round

/**
 * Final, transient layout of already-authorized context. Never alter the stored conversation, its
 * attachment sequence, the source spans used for recall, or the rules' replacement relationships.
 */
internal object ContextTransmission {
    private const val MAX_GROUP_CHARS = 24_000
    private const val MAX_GROUP_SPANS = 32
    private const val MIN_GROUP_SPANS = 4

    // A displayed name or a per-upload UUID is not proof of content identity. Android's managed
    // filenames carry a SHA-256 prefix. Legacy remote-only references keep their provider-specific
    // delivery, retry and per-occurrence semantics in RequestAttachments.
    private fun identity(file: FileAttachment): String? {
        val key = ContextCompaction.attachmentDedupKey(file)
        if (!key.startsWith("hash:") && !key.startsWith("local:")) return null
        return "${file.isImage}:${file.size}:${file.mimeType}:$key"
    }

    private val ProjectedContextItem.files: List<FileAttachment>
        get() = when (this) {
            is Compaction -> carriedFiles
            is Round -> round.question.files
        }

    /**
     * The current draft and explicit references win. A repeat inside one user turn is intentional.
     * If the newest upload is missing, don't let it shadow the earlier readable copy.
     */
    fun distinctUploads(
        items: List<ProjectedContextItem>,
        current: List<FileAttachment>,
        available: (FileAttachment) -> Boolean,
    ): List<ProjectedContextItem> {
        val seen = current.mapNotNullTo(hashSetOf(), ::identity)
        val repeated = hashSetOf<String>()
        for (item in items) for (file in item.files) {
            val key = identity(file) ?: continue
            if (!seen.add(key)) repeated.add(key)
        }
        if (repeated.isEmpty()) return items
        val sent = current.mapNotNullTo(hashSetOf(), ::identity)
        val result = items.toMutableList()
        for (i in items.indices.reversed()) {
            val item = items[i]
            if (item.files.isEmpty()) continue
            val claimed = mutableListOf<String>()
            val remaining = item.files.filter { file ->
                val key = identity(file)
                when {
                    key == null || key !in repeated -> true
                    item is Round && item.requestedDocument -> { claimed.add(key); true }
                    key in sent -> false
                    !available(file) -> false
                    else -> { claimed.add(key); true }
                }
            }
            sent.addAll(claimed)
            if (remaining.size == item.files.size) continue
            result[i] = when (item) {
                is Compaction -> item.copy(carriedFiles = remaining)
                is Round -> {
                    val q = item.round.question
                    val content = if (remaining.isEmpty() && q.content.isBlank()) "（历史附件已省略）" else q.content
                    item.copy(round = item.round.copy(question = q.copy(content = content, files = remaining)))
                }
            }
        }
        return result
    }

    /** Share the memory envelope, not the facts. Keep every title, body and turn count in order. */
    internal fun pack(items: List<ProjectedContextItem>): List<ProjectedContextItem> {
        if (items.size < MIN_GROUP_SPANS) return items
        val result = ArrayList<ProjectedContextItem>()
        val group = ArrayList<Compaction>(MAX_GROUP_SPANS)
        var chars = 0
        fun flush() {
            if (group.size < MIN_GROUP_SPANS) {
                result.addAll(group)
            } else {
                val text = group.joinToString("\n\n") {
                    "【${it.span.title} · ${it.span.coveredRounds} 轮】\n${it.span.summary}"
                }
                val first = group.first().span
                result.add(Compaction(first.copy(
                    id = "packed-${first.id}", title = "此前对话记忆（按原顺序）",
                    endMessageId = group.last().span.endMessageId,
                    coveredRounds = group.sumOf { it.span.coveredRounds },
                    originalTokensEstimate = group.sumOf { it.span.originalTokensEstimate },
                    summaryTokensEstimate = ContextCompaction.estimateTextTokens(text),
                    summary = text, docTypes = null, keywords = null,
                )))
            }
            group.clear()
            chars = 0
        }
        for (item in items) {
            if (item !is Compaction || item.carriedFiles.isNotEmpty() || item.span.coveredRounds <= 0 ||
                item.span.editedByUser == true || item.span.disabled == true) {
                flush()
                result.add(item)
                continue
            }
            val length = item.span.title.length + item.span.summary.length + 24
            if (group.size >= MAX_GROUP_SPANS || chars + length > MAX_GROUP_CHARS) flush()
            group.add(item)
            chars += length
        }
        flush()
        return result
    }

    data class Layout(val items: List<ProjectedContextItem>, val reminder: String = "") {
        fun question(text: String) = if (reminder.isBlank()) text else "$reminder\n\n【用户本轮消息】\n$text"
    }

    private val lasting = Regex(
        "始终|全程|长期|永久|往后|今后|以后|后续|接下来都|后面都|之后都|整段|一直|每次|每轮|每一轮|持续|每条|每回|每个回合|" +
            "\\b(?:always|every (?:turn|reply|message)|throughout|from now on)\\b", RegexOption.IGNORE_CASE,
    )
    private val revoked = Regex(
        "(?:忽略|废止|停用|暂停|停止(?:遵守|使用|沿用|执行)|取消|不再|不要|不用|无须|无需|替换|作废|撤销|别再|别用|别按|别遵守).{0,20}(?:约定|要求|文档|图片|长图|这张图|规则|规范|设定)|" +
            "(?:约定|规则|设定).{0,12}(?:作废|失效|停用|取消)|\\b(?:ignore|disregard|revoke|replace|stop using)\\b.{0,38}\\b(?:files?|documents?|images?|rules?|instructions?|guidelines?)\\b",
        RegexOption.IGNORE_CASE,
    )

    private val keepInstruction = Regex(
        "(?:不要|不得|不许|请勿|别|禁止|不能)(?:再)?(?:忘记|忘了|忘|忽略|遗漏|丢失|违反|取消|撤销|停用|停止遵守)|" +
            "\\b(?:do not|don't|never) (?:ignore|forget|cancel|stop following|revoke)\\b", RegexOption.IGNORE_CASE,
    )
    internal fun suspended(text: String): Boolean = DocumentRecall.declines(text) ||
        ImageRecallRanker.declinesHistoryImages(text) ||
        (revoked.containsMatchIn(text) && revoked.containsMatchIn(keepInstruction.replace(text, "")))

    private val permanent = Regex(
        "永久|从(?:这|本|此|现).{0,6}(?:起|开始)|今后不再|以后不再|\\b(?:permanently|from now on)\\b",
        RegexOption.IGNORE_CASE,
    )
    private val directive = Regex(
        "遵守|遵循|执行|记住|照做|依照|按照|按.{0,12}(?:来|写|回复)|沿用|生效|适用|为准|不要忘|别忘|" +
            "(?:长期|全程|永久).{0,8}(?:规则|约定|规范|设定)|\\b(?:follow|apply|observe|adhere|comply)\\b",
        RegexOption.IGNORE_CASE,
    )
    private val discussing = Regex(
        "翻译|分析一下|是否|假如|假设|解释一下|举例|什么是|[?？]|\\b(?:translate|what if|explain|for example)\\b",
        RegexOption.IGNORE_CASE,
    )

    private val temporary = Regex(
        "这(?:一)?(?:次|轮|回合)|本(?:次|轮|回合)|仅限当前|暂时|先不|\\b(?:this (?:turn|time|reply)|for now|temporarily)\\b",
        RegexOption.IGNORE_CASE,
    )

    private val resume = Regex(
        "恢复(?:使用|执行|遵守|沿用)?(?:之前|此前|先前|原先|原来|刚才|最初|旧)的?(?:全部)?(?:规则|约定|设定)|" +
            "\\bresume (?:using )?(?:the )?(?:previous|original) (?:rules|instructions)\\b", RegexOption.IGNORE_CASE,
    )
    private const val COUNT = "([1-4一二两三四])"
    private const val PICTURES = COUNT + "张(?:规则)?(?:长图|图片|图)"
    private const val DOCUMENTS = COUNT + "(?:份|个)(?:规则)?(?:文档|文件)"
    private const val AND = "(?:和|与|、|及|以及|，|,|\\+|＋)"
    private val recentBundle = Regex(
        "(?:刚才|刚刚|刚|上面|前面|上述)(?:(?:发给你|发送|上传|发)(?:过)?)?的?(?:这|那)?" +
            "(?:$PICTURES$AND$DOCUMENTS|$DOCUMENTS$AND$PICTURES)",
    )
    // A closed vocabulary keeps instructions about a subset, exceptions, questions and
    // unrelated material from turning the entire upload into a standing requirement.
    private val grantAction = Regex("遵守|遵循|执行|照做|为准")
    private val grantWords = Regex(
        "以后|今后|往后|后续|接下来|之后|每一轮|每轮|每次|每个回合|每回合|每条回复|每条|每回|全程|长期|永久|一直|持续|始终|" +
            "请|你|我|把|将|从现在起|务必|严格|必须|需要|记得|记住|遵守|遵循|执行|照做|按照|依照|沿用|适用|生效|为准|规则|规范|设定|" +
            "约定|要求|内容|写作|回复|回答|格式|使用|作为|全部|所有|都|按|要|是|里面|里|中|的|以|来|写|[，。、,！!：:]",
    )

    private fun number(value: String): Int = when (value) {
        "一" -> 1
        "二", "两" -> 2
        "三" -> 3
        "四" -> 4
        else -> value.toInt()
    }

    // A later, explicit grant can describe a mixed upload sent through separate pickers. Match
    // whole adjacent completed turns only. Never fetch more files or widen the summary shortcut.
    internal fun referencedUploads(history: List<ChatMessage>, index: Int, raw: String): List<FileAttachment> {
        if (index < 2 || index >= history.lastIndex || raw.length !in 10..180 || '图' !in raw ||
            ('档' !in raw && '件' !in raw)) return emptyList()
        val text = raw.filterNot { it.isWhitespace() }
        val reference = recentBundle.find(text) ?: return emptyList()
        if (!lasting.containsMatchIn(text) || !grantAction.containsMatchIn(text) || discussing.containsMatchIn(text) ||
            temporary.containsMatchIn(text) || suspended(text) || grantWords.replace(text.removeRange(reference.range), "").isNotEmpty() ||
            history[index + 1].status != ReplyStatus.DONE ||
            ContextCompaction.contextRounds(history.subList(index, index + 2), false).size != 1) return emptyList()
        val groups = reference.groupValues
        var images = number(groups[1].ifEmpty { groups[4] })
        var docs = number(groups[2].ifEmpty { groups[3] })
        val files = mutableListOf<FileAttachment>()
        for (i in index - 2 downTo maxOf(0, index - 8) step 2) {
            if (history[i + 1].status != ReplyStatus.DONE) return emptyList()
            val source = ContextCompaction.contextRounds(history.subList(i, i + 2), false)
                .singleOrNull()?.question ?: return emptyList()
            if (source.files.isEmpty() || source.files.any { it.excludeFromMemory } ||
                suspended(source.content)) return emptyList()
            for (file in source.files) {
                if (file.isImage) images-- else {
                    when (file.mimeType.substringBefore('/').lowercase()) {
                        "audio", "video", "image" -> return emptyList()
                    }
                    docs--
                }
                if (images < 0 || docs < 0) return emptyList()
                files += file
            }
            if (images == 0 && docs == 0) {
                // Never select an arbitrary suffix of a larger sequence of uploads.
                if (i >= 2 && history[i - 2].role == "user" && history[i - 2].files.isNotEmpty()) return emptyList()
                return files
            }
        }
        return emptyList()
    }

    private fun key(file: FileAttachment) = identity(file) ?: "id:${file.id}"
    internal data class Standing(val keys: Set<String>, val fileIds: Set<String>)

    /** Same pause, withdrawal and resume semantics for excerpts and their original files. */
    internal fun ruleChange(text: String): Boolean? = when {
        suspended(text) && (!temporary.containsMatchIn(text) || permanent.containsMatchIn(text)) -> false
        resume.containsMatchIn(text) && !discussing.containsMatchIn(text) -> true
        else -> null
    }

    internal fun standingRules(history: Sequence<ChatMessage>): Standing =
        standingRules(history) { _, _ -> emptyList() }

    private fun standingRules(
        history: Sequence<ChatMessage>,
        referenced: (Int, String) -> List<FileAttachment>,
    ): Standing {
        // A resend gets a new attachment ID even for the exact same source.
        val rules = hashSetOf<String>()
        val ruleIds = hashSetOf<String>()
        val suspendedKeys = hashSetOf<String>()
        val suspendedIds = hashSetOf<String>()
        for ((index, message) in history.withIndex()) {
            if (message.role != "user") continue
            val text = message.content
            val files = message.files.ifEmpty { referenced(index, text) }
            if (files.isEmpty() && rules.isEmpty() && suspendedKeys.isEmpty()) continue
            if (suspended(text)) {
                if (rules.isNotEmpty() && (!temporary.containsMatchIn(text) || permanent.containsMatchIn(text))) {
                    suspendedKeys.clear()
                    suspendedIds.clear()
                    suspendedKeys.addAll(rules)
                    suspendedIds.addAll(ruleIds)
                    rules.clear()
                    ruleIds.clear()
                }
                continue
            }
            if (files.isEmpty()) {
                if (suspendedKeys.isNotEmpty() && resume.containsMatchIn(text) && !discussing.containsMatchIn(text)) {
                    rules.addAll(suspendedKeys)
                    ruleIds.addAll(suspendedIds)
                    suspendedKeys.clear()
                    suspendedIds.clear()
                }
                continue
            }
            if (DocumentRecall.originalDeclined(text)) continue
            val standing = message.files.isEmpty() || lasting.containsMatchIn(text) && directive.containsMatchIn(text) &&
                !discussing.containsMatchIn(text) &&
                (CompactionAttachmentPolicy.hasRuleSignal(text) || text.contains("约定") || text.contains("要求"))
            if (standing) {
                suspendedKeys.clear()
                suspendedIds.clear()
            }
            for (file in files) if (!file.excludeFromMemory) {
                val fileKey = key(file)
                if (standing) rules.add(fileKey)
                if (fileKey in rules) ruleIds.add(file.id)
            }
        }
        return Standing(rules, ruleIds)
    }

    // Both the image trim and the final reminder must agree on the complete, eligible
    // group. Direct grants use the legacy path. An excluded/missing item vetoes a group.
    private fun projectedRules(
        history: List<ChatMessage>,
        items: List<ProjectedContextItem>,
        available: (FileAttachment) -> Boolean,
        blocked: Set<String> = emptySet(),
        accepted: ((List<FileAttachment>) -> Unit)? = null,
    ) = standingRules(history.asSequence()) { index, text ->
        val refs = referencedUploads(history, index, text)
        if (refs.isEmpty() || refs.map(::key).distinct().size != refs.size || refs.any { file ->
                (file.isImage && ContextCompaction.attachmentDedupKey(file) in blocked) ||
                    items.none { item ->
                        (item is Compaction && file.id in item.anchoredFileIds) ||
                            item.files.any { key(it) == key(file) && available(it) }
                    }
            }) emptyList() else refs.also { accepted?.invoke(it) }
    }

    internal fun confirmedImageKeys(
        history: List<ChatMessage>,
        items: List<ProjectedContextItem>,
        query: String,
        blocked: Set<String>,
        available: (FileAttachment) -> Boolean,
    ): Set<String> {
        if (query.isBlank() || suspended(query) || items.any { it is Round && it.requestedDocument } ||
            items.sumOf { (it as? Compaction)?.span?.coveredRounds ?: 0 } < ContextCompaction.MAX_COMPACT_ROUNDS_PER_SPAN
        ) return emptySet()
        val candidates = mutableListOf<FileAttachment>()
        val active = projectedRules(history, items, available, blocked) { files ->
            files.filterTo(candidates) { it.isImage }
        }
        return candidates.asSequence().filter { key(it) in active.keys }
            .mapTo(hashSetOf(), ContextCompaction::attachmentDedupKey)
    }

    /**
     * Make an explicitly ongoing agreement close to a casual follow-up. Never retrieve another
     * file here. Work only on the filtered selection, with no promotion into the system role.
     * Source text is left at its original position, only the existing carried files move.
     */
    fun layout(
        items: List<ProjectedContextItem>,
        history: List<ChatMessage>,
        query: String,
        allowReminder: Boolean,
        available: (FileAttachment) -> Boolean = { true },
    ): Layout {
        fun ordinary() = Layout(pack(items))
        if (!allowReminder || query.isBlank() || suspended(query) ||
            items.any { it is Round && it.requestedDocument }) return ordinary()
        val spans = items.filterIsInstance<Compaction>()
        if (spans.sumOf { it.span.coveredRounds } < ContextCompaction.MAX_COMPACT_ROUNDS_PER_SPAN) return ordinary()
        val (rules, ruleIds) = projectedRules(history, items, available)
        if (rules.isEmpty()) return ordinary()
        val foreground = mutableListOf<Compaction>()
        val rest = mutableListOf<ProjectedContextItem>()
        val anchor = spans.firstOrNull {
            it.span.coveredRounds == 0 && it.span.id.startsWith("rule-anchor-") &&
                it.anchoredFileIds.isNotEmpty() && ruleIds.containsAll(it.anchoredFileIds)
        }
        var imageCount = 0
        var documentCount = 0
        for (item in items) {
            if (item is Compaction && item.carriedFiles.isNotEmpty() &&
                item.carriedFiles.all { key(it) in rules }) {
                imageCount += item.carriedFiles.count { it.isImage }
                documentCount += item.carriedFiles.count { !it.isImage }
                if (item.span.summary.isNotBlank()) rest.add(item.copy(carriedFiles = emptyList()))
                foreground.add(item.copy(span = item.span.copy(
                    // Preserve the original owner and file order for per-image retry filters.
                    title = "用户此前指定的持续约定", coveredRounds = 0,
                    summary = "仅在用户原定的范围内沿用，按用户后续的修改和本轮要求执行。",
                    keywords = null, docTypes = null,
                )))
            } else if (item !== anchor) {
                if (item is Round && item.files.isNotEmpty() && item.files.all { key(it) in rules }) {
                    // The most recent copy is already next to the question. Don't move its dialogue.
                    imageCount += item.files.count { it.isImage }
                    documentCount += item.files.count { !it.isImage }
                }
                rest.add(item)
            }
        }
        if (imageCount + documentCount == 0 && anchor == null) return ordinary()
        val labels = buildList {
            if (imageCount > 0) add("${imageCount} 张规则图")
            if (documentCount > 0 || anchor != null) add("规则文档")
        }.joinToString("和")
        val reminder = "【沿用的用户约定】请逐份核对 $labels，落实各自适用的内容与格式要求。" +
            "有位置要求的文字要放在指定位置。以用户后续修订和本轮指示为准，无需解释核对过程。"
        return Layout(pack(rest) + listOfNotNull(anchor) + foreground, reminder)
    }
}
