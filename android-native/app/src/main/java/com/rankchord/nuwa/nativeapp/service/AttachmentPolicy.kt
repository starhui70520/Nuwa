package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.io.InputStream
import java.io.OutputStream
import java.net.URI

/**
 * 模块职责：多协议渠道（DeepSeek 账号、RankAI 官方通道、通用 OpenAI/Gemini 兼容端点）下的附件类型用途路由、体积上限校验与受控流式拷贝策略。
 * 调用链与依赖：被 [AttachmentStore]、[DraftAttachmentCheck]、[HistoryFileReader]、[IncompleteHistoryZip] 统一调用。
 * 核心约束与容错边界：
 * 1. 严格通过 HTTPS Scheme、精确主机名 `api.rankai.rankchord.com`、标准端口（-1/443）且无 UserInfo 凭据判定 RankAI 官方网关，防止恶意中转地址伪造主机前缀绕过文件体积策略。
 * 2. 区分版式文档（`rich_layout_recognition`：PDF/Word/PPT，上限 64 MiB，RankAI 为 50 MiB）、普通用户数据文件（`user_data`：32 MiB）与图片（通用 64 MiB，RankAI 视觉上传限制 20 MiB）。
 * 3. [copyBounded] 始终多探读 1 字节并在落盘前拦截超限流，绝不盲信 `ContentProvider` 可能漏报或谎报的 `OpenableColumns.SIZE`。
 */
object AttachmentPolicy {
    const val MAX_SIZE_MB = 64
    const val MAX_USER_DATA_SIZE_MB = 32
    const val MIB = 1024L * 1024L
    const val RANKAI_DOCUMENT_BYTES = 50 * MIB
    const val RANKAI_VISION_BYTES = 20 * MIB

    private val LAYOUT_DOC_EXTS = setOf("pdf", "doc", "docx", "ppt", "pptx")

    private const val DOCX_MIME_TYPE = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

    /**
     * 判定附件是否为 Word `.docx`（ZIP 压缩容器）：按扩展名或 MIME 识别，供草稿预检、三协议内联发包与上传降级共用
     * 同一套 `!isDocx` 原始字节门控豁免，避免出现“草稿校验通过、发包期 100% 失败”的分歧（FL-18）。
     */
    fun isDocxAttachment(file: FileAttachment): Boolean {
        val ext = file.name.substringAfterLast('.', "").lowercase()
        return ext == "docx" || file.mimeType.equals(DOCX_MIME_TYPE, ignoreCase = true)
    }

    /**
     * 原始附件来源是否允许进入内联文本通道：普通文本受 200 KiB 原始字节上限约束；
     * `.docx` 为压缩 ZIP，常见文档可超过 200 KiB，因此豁免原始字节门控，统一由解出文本字数的 `MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS` 把关。
     */
    fun inlineTextSourceAllowed(file: FileAttachment, localBytes: Long): Boolean =
        isDocxAttachment(file) || localBytes <= AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES

    /**
     * 发包期单条内联文本附件是否允许读取：当前轮受剩余字符预算与 `perFileBytes` 约束；历史轮仅受预算约束；
     * `.docx` 永不因原始 ZIP 字节数超过 `perFileBytes` 被丢弃（FL-18）。
     */
    fun inlineTextReadAllowed(
        file: FileAttachment,
        localBytes: Long,
        current: Boolean,
        remainingChars: Int,
        perFileBytes: Long,
    ): Boolean {
        if (remainingChars <= 0) return false
        if (!current) return true
        return isDocxAttachment(file) || localBytes <= perFileBytes
    }

    /** 根据扩展名判定非图片文件在文件上传 API 中的 `purpose`（版式解析文档或通用用户数据）；图片返回 `null`。 */
    fun uploadPurpose(fileName: String, isImage: Boolean): String? {
        if (isImage) return null
        val ext = fileName.substringAfterLast('.', "").lowercase()
        return if (ext in LAYOUT_DOC_EXTS) "rich_layout_recognition" else "user_data"
    }

    /** 严格校验当前自定义渠道配置是否指向官方 RankAI HTTPS 网关。 */
    fun isRankAI(protocol: ApiProtocol, baseUrl: String, account: Boolean): Boolean {
        if (account || protocol != ApiProtocol.OPENAI) return false
        val uri = runCatching { URI(baseUrl.trim()) }.getOrNull() ?: return false
        return uri.scheme.equals("https", true) && uri.host.equals("api.rankai.rankchord.com", true) &&
            uri.port in listOf(-1, 443) && uri.rawUserInfo == null
    }

    /** 基于完整 [AppSettings] 判定当前生效渠道是否为官方 RankAI 网关。 */
    fun isRankAI(settings: AppSettings?): Boolean = settings != null &&
        isRankAI(settings.effectiveProtocol, settings.effectiveBaseUrl, settings.isUsingDeepSeekAccount)

    /** 计算用户在选择器添加附件阶段允许通过的最大字节上限。 */
    fun selectionLimit(name: String, image: Boolean, rankAI: Boolean): Long = when {
        image -> MAX_SIZE_MB * MIB
        rankAI -> RANKAI_DOCUMENT_BYTES
        uploadPurpose(name, false) == "rich_layout_recognition" -> MAX_SIZE_MB * MIB
        else -> MAX_USER_DATA_SIZE_MB * MIB
    }

    /** 校验字节数 [bytes] 未超过 [limit]，超限时抛出 [LimitExceeded]。 */
    fun requireWithin(bytes: Long, limit: Long) {
        if (bytes > limit) throw LimitExceeded("文件超过 ${limit / MIB} MiB 限制")
    }

    /** 发送前复核本地附件真实物理长度 [actualSize] 是否非空且满足当前渠道的上传与视觉尺寸上限。 */
    fun validateUpload(file: FileAttachment, actualSize: Long, rankAI: Boolean) {
        if (actualSize <= 0) throw LimitExceeded("附件为空或本地原件不可用")
        requireWithin(actualSize, selectionLimit(file.name, file.isImage, rankAI))
        if (rankAI && file.isImage) requireWithin(actualSize, RANKAI_VISION_BYTES)
    }

    /** 附件体积超出当前渠道或本地安全阈值时抛出的受检业务状态异常。 */
    class LimitExceeded(message: String) : IllegalStateException(message)

    /**
     * 受字节上限 [limit] 与取消回调 [checkCancelled] 约束的流式拷贝器：一旦输入流超出 `limit` 立即在写出超限字节前抛出 [LimitExceeded]。
     */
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
