package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.FixedMemory
import com.rankchord.nuwa.nativeapp.model.FixedRuleOption
import com.rankchord.nuwa.nativeapp.model.ReplyStatus

/** Selected, already sent files only. No transcript, reply, role prompt or hidden reasoning. */
internal data class FixedRuleBatch(
    val messageId: String,
    val round: Int,
    val messages: List<String>,
    val files: List<FileAttachment>,
    val captions: List<String>,
    val recommended: Boolean,
) {
    val fileIds = files.map { it.id }
    fun option() = FixedRuleOption(messageId, round, files.map { it.name }, recommended)

    /** Provider reference refreshes do not change a selection. A different source or caption does. */
    fun sameSource(other: FixedRuleBatch?): Boolean =
        other != null && messageId == other.messageId && messages == other.messages &&
            fileIds == other.fileIds && captions == other.captions &&
            files.map(FixedRuleSources::identity) == other.files.map(FixedRuleSources::identity)
}

internal object FixedRuleSources {
    private val alt = setOf("doc", "pdf", "rtf", "odt", "pptx", "xlsx", "xls", "ppt", "epub")
    private val deny = Regex(
        "不要.{0,6}(?:保存|提炼|提取|记住|记忆)|不(?:用|必|要)存|不许存|别记住|仅供本轮|这次就好|" +
            "\\b(?:do not|don't|never) (?:remember|save|store|extract|retain)\\b",
        RegexOption.IGNORE_CASE,
    )
    private val singleUse = Regex(
        "这(?:一)?(?:轮|次)就|只(?:限|在)(?:本|这)|临时参考|本次有效|仅供参考|只翻译|仅翻译|" +
            "\\b(?:only (?:for )?this (?:turn|time)|for reference only|translate only)\\b",
        RegexOption.IGNORE_CASE,
    )

    fun usableCaption(text: String): Boolean = !DocumentRecall.originalDeclined(text) &&
        !ContextTransmission.suspended(text) && !deny.containsMatchIn(text) && !singleUse.containsMatchIn(text)

    fun identity(file: FileAttachment): String {
        val key = CompactionAttachmentPolicy.attachmentDedupKey(file)
        // Never treat a name, extension or length alone as an identity.
        val stable = if (key.startsWith("hash:") || key.startsWith("local:")) key else "id:" + file.id
        return (if (file.isImage) "image:" else "doc:") + stable
    }

    private fun supported(file: FileAttachment) = file.isImage ||
        CompactionAttachmentPolicy.isTextExtractableDoc(file) ||
        file.mimeType.startsWith("text/") || file.name.substringAfterLast('.', "").lowercase() in alt

    fun suggests(user: ChatMessage): Boolean = (user.files.isNotEmpty() &&
        (CompactionAttachmentPolicy.hasRuleSignal(user.content) || user.files.any {
            CompactionAttachmentPolicy.hasRuleSignal(it.name)
        })) || user.files.isEmpty() && user.content.length <= 180 &&
        user.content.contains('图') && ('档' in user.content || '件' in user.content)

    /** For automatic use, only examine a just completed turn or its exact adjacent confirmed batch.
     * For one-off extraction present choices, never send before selection and confirmation. */
    fun list(
        session: ChatSession,
        path: List<ChatMessage>,
        blocked: Set<String> = emptySet(),
        only: String? = null,
        available: (FileAttachment) -> Boolean = { true },
    ): List<FixedRuleBatch> {
        if (path.size < 2) return emptyList()
        val rules = session.fixedMemories.filter { it.kind == FixedMemory.RULE }
        val branch = if (rules.isEmpty()) emptySet() else path.mapTo(hashSetOf()) { it.id }
        val existing = rules.filter { it.sourceMessageIds.all(branch::contains) }
        val ownerIds = existing.flatMapTo(hashSetOf()) { it.sourceMessageIds }
        val fileIds = existing.flatMapTo(hashSetOf()) { it.sourceFileIds }
        val seen = hashSetOf<String>()
        val disabled = hashSetOf<String>()
        val types = hashSetOf<String>()
        session.compactions.orEmpty().filter { it.disabled != true }.forEach { span ->
            span.docTypes?.forEach { (k, v) -> if (v == "rule_or_persona" || v.startsWith("rule_replace:")) types.add(k) }
        }
        for (m in path) {
            if (m.role != "user" || m.files.isEmpty()) continue
            for (file in m.files) {
                if (m.id in ownerIds && file.id in fileIds) seen += identity(file)
                if (file.excludeFromMemory || file.id in blocked) disabled += identity(file)
            }
        }
        val result = mutableListOf<FixedRuleBatch>()
        var userRound = 0
        for (i in path.indices) {
            val user = path[i]
            if (user.role != "user") continue
            userRound++
            if (only != null && user.id != only) continue
            if (user.files.isEmpty() && !suggests(user)) continue
            val reply = path.getOrNull(i + 1) ?: continue
            if (user.status != ReplyStatus.DONE || reply.role != "assistant" || reply.status != ReplyStatus.DONE ||
                reply.stopReason == "refusal" || reply.hasTemplateBlock || !usableCaption(user.content)) continue
            val referenced = if (user.files.isEmpty())
                ContextTransmission.referencedUploads(path, i, user.content) else emptyList()
            if (user.files.isEmpty() && referenced.isEmpty()) continue
            val messages = if (referenced.isEmpty()) listOf(user) else {
                val ids = referenced.mapTo(hashSetOf()) { it.id }
                path.subList(maxOf(0, i - 8), i).filter { m ->
                    m.role == "user" && m.files.any { it.id in ids }
                } + user
            }
            if (messages.any { !usableCaption(it.content) }) continue
            val originals = messages.flatMap { it.files }
            if (referenced.isNotEmpty() && (originals.size != referenced.size ||
                    originals.any { identity(it) in disabled || !supported(it) })) continue
            val chosen = originals.filter { f ->
                val key = identity(f)
                key !in seen && key !in disabled && supported(f) && !f.excludeFromMemory
            }.distinctBy(::identity)
            if (chosen.isEmpty() || chosen.size > FixedMemory.MAX_SOURCES ||
                chosen.any { it.id.length !in 1..FixedMemory.MAX_ID || !available(it) }) continue
            val included = messages.filter { m -> m.id == user.id || m.files.any { it in chosen } }
            val recommended = referenced.isNotEmpty() || suggests(user) || chosen.any {
                it.id in types || ContextCompaction.attachmentDedupKey(it) in types
            }
            val captions = included.map { it.content.trim().take(600).dropLastWhile(Char::isHighSurrogate) }
            result += FixedRuleBatch(user.id, userRound, included.map { it.id }, chosen, captions, recommended)
        }
        return result.sortedWith(compareByDescending<FixedRuleBatch> { it.recommended }.thenByDescending { it.round })
            .distinctBy { it.files.map(::identity) }
    }
}
