package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.json.JSONArray
import org.json.JSONObject
import java.util.IdentityHashMap
import com.rankchord.nuwa.nativeapp.service.ContextCompaction

/** Coordinates are indexes in the final provider payload, including system and reminder rows. */
class RequestAttachments internal constructor(
    private val sent: Map<Pair<Int, Int>, Part>,
    val inlineTextCount: Int,
    val omittedHistoryCount: Int,
    val duplicateHistoryCount: Int = 0,
) {
    internal data class Part(val file: FileAttachment, val current: Boolean, val reference: Boolean)

    val referencedCount get() = sent.count { it.value.reference }
    val inlineBinaryCount get() = sent.size - referencedCount

    fun historicalImage(message: Int, block: Int): String? =
        sent[message to block]?.takeIf { !it.current && it.file.isImage }?.file?.id

    fun rejectsCurrentFile(kind: AiFailureKind): Boolean = when (kind) {
        is AiFailureKind.UnsupportedImage -> sent[kind.messageIndex to kind.blockIndex]?.let {
            it.current && it.file.isImage
        } == true
        is AiFailureKind.InvalidatedFiles -> sent.values.any {
            it.current && it.reference && it.file.serverId in kind.fileIds
        }
        else -> false
    }

    fun expiredFiles(ids: Set<String>, scope: String): Set<FileAttachment> {
        if (ids.isEmpty()) return emptySet()
        return sent.values.asSequence().filter { it.reference }
            .map { it.file }.filter { it.serverId in ids && it.canReferenceFrom(scope) }.toSet()
    }

    /** Only kept until JSON construction finishes. The snapshot holds no JSON, text or image bytes. */
    internal class Builder(private val params: StreamChatParams) {
        private val blocks = IdentityHashMap<JSONObject, Part>()
        private val textFiles = mutableListOf<Part>()
        private val retained = HashSet<String>()
        private var omitted = 0

        private var duplicates = 0

        fun omittedHistory(duplicate: Boolean = false) {
            if (duplicate) duplicates++ else omitted++
        }
        fun retain(file: FileAttachment) { retained.addAll(identities(file)) }
        fun alreadyRetained(file: FileAttachment): Boolean = identities(file).any { it in retained }

        private fun identities(file: FileAttachment): List<String> = buildList {
            add(ContextCompaction.attachmentDedupKey(file))
            if (!file.serverIdScope.isNullOrBlank() && !file.serverId.isNullOrBlank()) {
                add("remote:${file.serverIdScope}:${file.serverId}")
            }
        }

        fun bind(block: JSONObject, file: FileAttachment, current: Boolean, reference: Boolean): JSONObject {
            retained.addAll(identities(file))
            blocks[block] = Part(file, current, reference)
            return block
        }

        fun inlineText(file: FileAttachment, current: Boolean) {
            retained.addAll(identities(file))
            textFiles.add(Part(file, current, false))
        }

        fun finish(messages: JSONArray, key: String = "content"): RequestAttachments {
            val sent = mutableMapOf<Pair<Int, Int>, Part>()
            for (i in 0 until messages.length()) {
                val parts = messages.optJSONObject(i)?.optJSONArray(key) ?: continue
                for (j in 0 until parts.length()) {
                    val block = parts.optJSONObject(j) ?: continue
                    val part = blocks[block] ?: continue
                    sent[i to j] = part
                }
            }
            val requested = params.question.files.groupingBy { it.id }.eachCount()
            val included = (sent.values + textFiles).filter { it.current }.groupingBy { it.file.id }.eachCount()
            if (requested != included) {
                throw AiStreamException("本轮有附件无法完整发送，请检查文件、上传状态及当前渠道的附件限制",
                    kind = AiFailureKind.MissingCurrentAttachments)
            }
            val trace = RequestAttachments(sent, textFiles.size, omitted + blocks.size - sent.size, duplicates)
            params.onAttachmentsBuilt?.invoke(trace)
            return trace
        }
    }
}

/** Verification on retry must use the exact same scope rule as request assembly. */
internal fun FileAttachment.canReferenceFrom(scope: String): Boolean =
    AiStreamClient.isServerIdUsable(serverId, serverIdScope, scope, isOpenAI = scope.startsWith("openai:"))
