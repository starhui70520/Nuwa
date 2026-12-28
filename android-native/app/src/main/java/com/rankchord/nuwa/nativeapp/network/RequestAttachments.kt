package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem
import org.json.JSONArray
import org.json.JSONObject
import java.util.IdentityHashMap

/**
 * 模块职责：单次模型请求报文中的附件坐标映射与完整性追踪器（[RequestAttachments]），将最终发往网关的 `(messageIndex, blockIndex)` 精确反查回本地历史或当前轮 [FileAttachment]。
 * 调用链与依赖：在 [AiStreamClient] 三协议构建 JSON 请求体期间由内部 [Builder] 收集，构建完毕后交付给 [TurnTransport] 与 [RequestFallbacks] 用于处理坏图剔除、图片上限裁剪与过期 `file_id` 定向刷新。
 * 核心约束：
 * 1. `finish()` 在发出网络请求前强制断言“当前轮用户选中的所有附件（`requestedFiles`）均已 100% 成功编入报文或内联文本”，一旦有任何当前轮附件遗漏立即抛出 `MissingCurrentAttachments` 中止发送，绝不静默丢附件提问。
 * 2. 构建完成后的 [RequestAttachments] 快照不持有任何 `JSONObject`、正文字符串或 Base64 图像字节，确保长流进行期间零大对象内存滞留。
 */
class RequestAttachments internal constructor(
    private val sent: Map<Pair<Int, Int>, Part>,
    val inlineTextCount: Int,
    val omittedHistoryCount: Int,
    val duplicateHistoryCount: Int = 0,
    internal val options: Options = Options(),
) {
    /** Only features that were present in this actual provider request can be renegotiated. */
    internal data class Options(
        val search: OpenAISearchMode = OpenAISearchMode.NONE,
        val thinking: Boolean = false,
        val files: OpenAIFileStyle = OpenAIFileStyle.UNSUPPORTED,
        val extended: Boolean = false,
    )

    /** Stable across re-encoding, provider message merging and file-reference refresh. */
    data class HistoryImage(val ownerId: String, val carried: Boolean, val index: Int, val fileId: String)

    internal data class Part(
        val file: FileAttachment,
        val current: Boolean,
        val reference: Boolean,
        val source: HistoryImage? = null,
    )

    internal val currentImages get() = sent.values.count { it.current && it.file.isImage }
    internal val imageCount get() = sent.values.count { it.file.isImage }
    internal fun includedHistory() = sent.values.mapNotNullTo(mutableSetOf()) { it.source }

    internal fun rejectedSource(message: Int, block: Int): HistoryImage? {
        val part = sent[message to block] ?: return null
        if (part.current || !part.file.isImage) return null
        val source = part.source ?: return null
        return source.takeIf { sent.values.count { it.source == source } == 1 }
    }

    val referencedCount get() = sent.count { it.value.reference }
    val inlineBinaryCount get() = sent.size - referencedCount

    fun historicalImage(message: Int, block: Int): String? =
        sent[message to block]?.takeIf { !it.current && it.file.isImage }?.file?.id

    /** 判断上游返回的附件拒收错误 [kind] 是否由**当前轮**用户刚上传的附件引起（若是则直接向用户报错，不静默丢弃当前轮附件重试）。 */
    fun rejectsCurrentFile(kind: AiFailureKind): Boolean = when (kind) {
        is AiFailureKind.TooManyImages -> kind.reportedCap < currentImages
        is AiFailureKind.UnsupportedImage -> sent[kind.messageIndex to kind.blockIndex]?.let {
            it.current && it.file.isImage
        } == true
        is AiFailureKind.InvalidatedFiles -> sent.values.any {
            it.current && it.reference && it.file.serverId in kind.fileIds
        }
        else -> false
    }

    /** 根据上游报错指出的失效 `file_id` 集合 [ids]，反查出本次请求中可按当前作用域 [scope] 重新上传刷新的本地附件集合。 */
    fun expiredFiles(ids: Set<String>, scope: String): Set<FileAttachment> {
        if (ids.isEmpty()) return emptySet()
        return sent.values.asSequence().filter { it.reference }
            .map { it.file }.filter { it.serverId in ids && it.canReferenceFrom(scope) }.toSet()
    }

    /** Only kept until JSON construction finishes. The snapshot holds no JSON, text or image bytes. */
    internal class Builder(
        private val requestedFiles: List<FileAttachment>,
        private val allowedHistoryImages: Set<HistoryImage>?,
        private val onAttachmentsBuilt: ((RequestAttachments) -> Unit)?,
    ) {
        private val blocks = IdentityHashMap<JSONObject, Part>()
        private val textFiles = mutableListOf<Part>()
        private var requestedDocument: FileAttachment? = null
        private val sources = IdentityHashMap<FileAttachment, HistoryImage>()

        /** Keep original occurrences, not IDs shared by unrelated rows or the current turn. */
        fun historyFiles(item: ProjectedContextItem): List<FileAttachment> {
            val (owner, files) = when (item) {
                is ProjectedContextItem.Compaction -> item.span.id to item.carriedFiles
                is ProjectedContextItem.Round -> item.round.question.let { it.id to it.files }
            }
            if (item is ProjectedContextItem.Round && item.requestedDocument) {
                requestedDocument = files.single { !it.isImage }
            }
            if (files.none { it.isImage }) return files
            return files.mapIndexedNotNull { index, file ->
                if (!file.isImage) return@mapIndexedNotNull file
                val source = HistoryImage(owner, item is ProjectedContextItem.Compaction, index, file.id)
                if (allowedHistoryImages != null && source !in allowedHistoryImages) {
                    omittedHistory()
                    return@mapIndexedNotNull null
                }
                // Two positions can even hold the same object (e.g. repeated imports).
                val occurrence = if (sources.containsKey(file)) file.copy() else file
                sources[occurrence] = source
                occurrence
            }
        }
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
            blocks[block] = Part(file, current, reference, if (current) null else sources[file])
            return block
        }

        private fun missingDocument(): Nothing = throw AiStreamException(
            "所查历史文档的原件无法完整发送，请重新添加文件，或选择支持该文档的渠道",
            kind = AiFailureKind.MissingCurrentAttachments,
        )

        fun inlineText(file: FileAttachment, current: Boolean, complete: Boolean = true) {
            if (!complete && requestedDocument == file) missingDocument()
            retained.addAll(identities(file))
            textFiles.add(Part(file, current, false))
        }

        fun finish(
            messages: JSONArray,
            key: String = "content",
            options: Options = Options(),
        ): RequestAttachments {
            val sent = mutableMapOf<Pair<Int, Int>, Part>()
            for (i in 0 until messages.length()) {
                val parts = messages.optJSONObject(i)?.optJSONArray(key) ?: continue
                for (j in 0 until parts.length()) {
                    val block = parts.optJSONObject(j) ?: continue
                    val part = blocks[block] ?: continue
                    sent[i to j] = part
                }
            }
            val requested = requestedFiles.groupingBy { it.id }.eachCount()
            val included = (sent.values + textFiles).filter { it.current }.groupingBy { it.file.id }.eachCount()
            if (requested != included) {
                throw AiStreamException("本轮有附件无法完整发送，请检查文件、上传状态及当前渠道的附件限制",
                    kind = AiFailureKind.MissingCurrentAttachments)
            }
            requestedDocument?.let { target ->
                val keys = identities(target)
                if ((sent.values + textFiles).none { part ->
                        !part.file.isImage && identities(part.file).any { it in keys }
                    }) missingDocument()
            }
            val trace = RequestAttachments(sent, textFiles.size, omitted + blocks.size - sent.size, duplicates, options)
            onAttachmentsBuilt?.invoke(trace)
            return trace
        }
    }
}
