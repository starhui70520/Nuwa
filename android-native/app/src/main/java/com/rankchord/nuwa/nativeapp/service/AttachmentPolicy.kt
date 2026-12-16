package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.io.InputStream
import java.io.OutputStream
import java.net.URI

/** Selection, upload, model expansion and local fallback have different limits. */
object AttachmentPolicy {
    const val MAX_SIZE_MB = 64
    const val MAX_USER_DATA_SIZE_MB = 32
    const val MIB = 1024L * 1024L
    const val RANKAI_DOCUMENT_BYTES = 50 * MIB
    const val RANKAI_VISION_BYTES = 20 * MIB

    private val LAYOUT_DOC_EXTS = setOf("pdf", "doc", "docx", "ppt", "pptx")

    fun uploadPurpose(fileName: String, isImage: Boolean): String? {
        if (isImage) return null
        val ext = fileName.substringAfterLast('.', "").lowercase()
        return if (ext in LAYOUT_DOC_EXTS) "rich_layout_recognition" else "user_data"
    }

    fun isRankAI(protocol: ApiProtocol, baseUrl: String, account: Boolean): Boolean {
        if (account || protocol != ApiProtocol.OPENAI) return false
        val uri = runCatching { URI(baseUrl.trim()) }.getOrNull() ?: return false
        return uri.scheme.equals("https", true) && uri.host.equals("api.rankai.rankchord.com", true) &&
            uri.port in listOf(-1, 443) && uri.rawUserInfo == null
    }

    fun isRankAI(settings: AppSettings?): Boolean = settings != null &&
        isRankAI(settings.effectiveProtocol, settings.effectiveBaseUrl, settings.isUsingDeepSeekAccount)

    fun selectionLimit(name: String, image: Boolean, rankAI: Boolean): Long = when {
        image -> MAX_SIZE_MB * MIB
        rankAI -> RANKAI_DOCUMENT_BYTES
        uploadPurpose(name, false) == "rich_layout_recognition" -> MAX_SIZE_MB * MIB
        else -> MAX_USER_DATA_SIZE_MB * MIB
    }

    fun requireWithin(bytes: Long, limit: Long) {
        if (bytes > limit) throw LimitExceeded("文件超过 ${limit / MIB} MiB 限制")
    }

    fun validateUpload(file: FileAttachment, actualSize: Long, rankAI: Boolean) {
        if (actualSize <= 0) throw LimitExceeded("附件为空或本地原件不可用")
        requireWithin(actualSize, selectionLimit(file.name, file.isImage, rankAI))
        if (rankAI && file.isImage) requireWithin(actualSize, RANKAI_VISION_BYTES)
    }

    class LimitExceeded(message: String) : IllegalStateException(message)

    /** Content providers can omit or under-report the length. Never write the over-limit byte. */
    fun copyBounded(input: InputStream, output: OutputStream, limit: Long, checkCancelled: () -> Unit = {}): Long {
        require(limit > 0)
        val buf = ByteArray(32 * 1024)
        var total = 0L
        while (true) {
            checkCancelled()
            val n = input.read(buf, 0, minOf(limit - total + 1L, buf.size.toLong()).toInt())
            if (n == -1) break
            check(n > 0) { "无法继续读取所选文件" }
            requireWithin(total + n, limit)
            output.write(buf, 0, n)
            total += n
        }
        return total
    }
}
