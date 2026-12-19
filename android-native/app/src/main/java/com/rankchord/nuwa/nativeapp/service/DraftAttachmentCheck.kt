package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.OpenAIFileStyle

/**
 * 模块职责：用户点击发送后、清空输入框草稿前的附件可用性与当前渠道协议配额预检器。
 * 调用链与依赖：在聊天发送 IO 预检阶段调用；依赖 [AttachmentStore]、[AttachmentPolicy] 与 [AiStreamClient] 的渠道能力表。
 * 核心约束与容错边界：
 * 1. 前置失败无损草稿：若本地原件丢失、体积超限或当前渠道不支持上传且无法内联，立即抛出可读中文异常，确保输入框文字与已选附件不被误清空。
 * 2. 渠道作用域隔离：仅当附件已有 `serverId` 且 `serverIdScope` 与当前生效协议/BaseURL/密钥指纹完全一致时才允许跳过本地文件上传校验。
 * 3. 纯内联渠道累计配额：对 Gemini（内联二进制总和 <= 18 MiB）及不支持 `/files` 接口的 OpenAI 兼容端点（单文本 <= 200 KiB、总内联字符数上限及单轮最多内联图片数）执行全轮次累计核查。
 */
internal class DraftAttachmentCheck(private val store: AttachmentStore, private val client: AiStreamClient) {
    /**
     * 针对当前生效设置 [settings] 校验本轮待发送附件列表 [files] 的可读性与协议传输配额；不满足时抛出 [IllegalStateException]。
     */
    fun checkFiles(files: List<FileAttachment>, settings: AppSettings) {
        val protocol = settings.effectiveProtocol
        val base = settings.effectiveBaseUrl
        val scope = AiStreamClient.providerScope(protocol, base, settings.effectiveSecret, settings.isUsingDeepSeekAccount)
        val inlineOnly = protocol == ApiProtocol.GEMINI ||
            (protocol == ApiProtocol.OPENAI && client.openAIFileStyleFor(base) == OpenAIFileStyle.UNSUPPORTED)
        var binaryBytes = 0L
        var imageCount = 0
        var textLength = 0L
        for (file in files) {
            val local = store.localFile(file)
            val size = local?.length() ?: file.size
            val rankAI = AttachmentPolicy.isRankAI(settings)
            if (!inlineOnly && file.serverIdScope == scope && !file.serverId.isNullOrBlank()) {
                if (rankAI && file.isImage) AttachmentPolicy.requireWithin(size, AttachmentPolicy.RANKAI_VISION_BYTES)
                continue
            }
            check(local != null && local.canRead()) { "附件原件不可用，请移除后重新选择" }
            AttachmentPolicy.validateUpload(file, size, rankAI)
            if (!inlineOnly) continue
            if (file.isImage) imageCount++
            val binary = file.isImage || (protocol == ApiProtocol.GEMINI &&
                (file.mimeType.equals("application/pdf", true) || file.mimeType.startsWith("audio/", true) ||
                    file.mimeType.startsWith("video/", true)))
            if (binary) {
                binaryBytes += size
                if (protocol == ApiProtocol.GEMINI) {
                    AttachmentPolicy.requireWithin(binaryBytes, AttachmentStore.MAX_GEMINI_INLINE_FILE_BYTES.toLong())
                }
            } else {
                val ext = file.name.substringAfterLast('.', "").lowercase()
                val isDocx = AttachmentPolicy.isDocxAttachment(file)
                val isBinaryDoc = !isDocx && (
                    file.mimeType.equals("application/pdf", ignoreCase = true) ||
                        ext in UNSUPPORTED_INLINE_BINARY_DOC_EXTS
                    )
                check(!isBinaryDoc) {
                    UNSUPPORTED_INLINE_BINARY_DOC_MESSAGE
                }
                check(AttachmentPolicy.inlineTextSourceAllowed(file, size)) { "当前渠道无法完整内联该文档，请拆分后发送" }
                val inline = store.readInlineTextFile(file)
                if (inline == null) {
                    error(
                        if (isDocx) "当前渠道无法读取该 DOCX 文档内容，请检查文件是否有效"
                        else UNSUPPORTED_INLINE_BINARY_DOC_MESSAGE,
                    )
                }
                textLength += inline.length
                check(textLength <= AiStreamClient.MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS) { "附件内联文字超限，请分次发送" }
            }
            check(imageCount <= AiStreamClient.MAX_OPENAI_INLINE_IMAGES) { "本轮图片超出内联数量限制，请分次发送" }
        }
    }

    companion object {
        internal const val UNSUPPORTED_INLINE_BINARY_DOC_MESSAGE =
            "当前渠道不支持直传 PDF 等二进制文档，请切换支持文件上传的渠道或转为文本/DOCX"
        private val UNSUPPORTED_INLINE_BINARY_DOC_EXTS = setOf(
            "pdf", "doc", "ppt", "pptx", "xls", "xlsx", "odt", "ods", "odp", "pages", "numbers", "key", "epub",
        )
    }
}
