package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.OpenAIFileStyle

/** Called from IO before clearing the composer. Final payload validation is still mandatory. */
internal class DraftAttachmentCheck(private val store: AttachmentStore, private val client: AiStreamClient) {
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
                check(size <= AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES) { "当前渠道无法完整内联该文档，请拆分后发送" }
                val inline = checkNotNull(store.readInlineTextFile(file)) { "当前渠道无法内联该文件，请调整附件" }
                textLength += inline.length
                check(textLength <= AiStreamClient.MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS) { "附件内联文字超限，请分次发送" }
            }
            check(imageCount <= AiStreamClient.MAX_OPENAI_INLINE_IMAGES) { "本轮图片超出内联数量限制，请分次发送" }
        }
    }
}
