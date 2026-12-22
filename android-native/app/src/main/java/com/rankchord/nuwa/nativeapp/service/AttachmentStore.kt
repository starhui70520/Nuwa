package com.rankchord.nuwa.nativeapp.service

import android.content.ContentUris
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Base64
import android.util.LruCache
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.AppSettings
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ensureActive
import java.io.InputStream
import java.security.DigestOutputStream
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.io.Reader
import java.io.StringReader
import java.security.MessageDigest
import java.util.UUID
import java.util.zip.ZipInputStream
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 模块职责：会话附件与相册媒体的私有沙盒原子落盘存储、缩略图受控并发解码缓存、协议内联编码（DataURL / Base64 / 文本与 DOCX 摘要抽取）中心。
 * 调用链与依赖：上游由聊天发送/预览 UI、[DeepSeekArchiveCodec]、[HistoryFileReader]、[ImportImages]、[DraftAttachmentCheck]、[ContextCompaction]、[LegacyWebViewMigrator] 调用；
 * 下游依赖 [AttachmentPolicy]、[DocumentExcerpt]、[applyExifOrientation]、[thumbnailSampleSize] 与 [isPrivateRegularFile]。
 * 核心约束与容错边界：
 * 1. 目录隔离与防路径穿越：[localFile] 强制校验文件名无路径分隔符且 `canonicalFile.parentFile` 严格等于 `nuwa_attachments`（或导入暂存子目录）。
 * 2. 原子写入：所有附件落盘均先写同目录随机临时文件并 `fd.sync()`，校验长度一致后再 `renameTo` 发布，杜绝半截损坏文件进入会话引用。
 * 3. OOM 防护：缩略图解码并发数和缓存预算按设备内存等级动态降档，低内存设备最低为 2 路与 4 MiB；对不透明 JPEG 优先使用 `RGB_565`；DOCX 文本提取通过流式 UTF-8 `Reader` 增量剥离 XML 标签，支持大型带样式文档且无多字节字符截断。
 */
data class RecentPhotoItem(
    val id: Long,
    val contentUri: Uri,
    val displayName: String,
    val mimeType: String,
)

/**
 * 管理应用私有附件目录（或导入事务隐藏暂存目录）的存储与媒体编解码服务。
 */
class AttachmentStore private constructor(private val appContext: Context, private val directory: File?) {
    constructor(appContext: Context) : this(appContext, null)

    /** 派生一个指向指定导入暂存目录 [path] 的隔离 [AttachmentStore] 视图（供 [ImportImages] 事务使用）。 */
    internal fun inImportDirectory(path: File) = AttachmentStore(appContext, path)

    val filesDirectory: File by lazy {
        (directory ?: File(appContext.filesDir, "nuwa_attachments")).apply { mkdirs() }
    }

    /** 供归档流式解压等场景使用的可写临时缓存目录（单元测试环境无 `cacheDir` 时自动回退至系统临时目录）。 */
    internal val tempCacheDirectory: File
        get() {
            val base = runCatching { appContext.cacheDir }.getOrNull()
                ?: File(System.getProperty("java.io.tmpdir") ?: ".")
            return File(base, "nuwa_tmp").apply { mkdirs() }
        }

    private val memoryBudget = AndroidResourcePolicy.memoryBudget(appContext)

    private val thumbCache = object : LruCache<String, Bitmap>(memoryBudget.thumbnailCacheBytes) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
    }

    // Low-RAM devices use fewer native decoders so a fast fling cannot create an OOM burst.
    private val thumbDecodeSemaphore = Semaphore(memoryBudget.thumbnailDecodeParallelism)

    /** 无阻塞查询内存 `LruCache` 中已缓存的缩略图（供 Compose 列表首帧同步直出，避免闪烁）。 */
    fun peekThumbnail(attachment: FileAttachment, targetPx: Int = 180): Bitmap? {
        if (!attachment.isImage) return null
        val name = attachment.localFileName?.takeIf { it.isNotBlank() } ?: return null
        return thumbCache.get("$name@$targetPx")
    }

    /** 清空全部内存缩略图缓存。 */
    fun purgeThumbnailCache() {
        thumbCache.evictAll()
    }

    /** 响应系统 `onTrimMemory` 压力信号，全量驱逐或收缩缩略图缓存至预算的四分之一。 */
    fun trimThumbnailCache(aggressive: Boolean) {
        if (aggressive) {
            thumbCache.evictAll()
        } else {
            thumbCache.trimToSize((memoryBudget.thumbnailCacheBytes / 4).coerceAtLeast(1 * 1024 * 1024))
        }
    }

    /**
     * 解析并校验附件对应的私有沙盒本地文件句柄；若路径含目录穿越、非普通文件或逃逸出附件根目录则返回 `null`。
     */
    fun localFile(attachment: FileAttachment): File? {
        val name = attachment.localFileName?.takeIf { it.isNotBlank() } ?: return null
        if (File(name).name != name || name == "." || name == "..") return null
        val f = File(filesDirectory, name)
        return if (f.isFile && f.canonicalFile.parentFile == filesDirectory.canonicalFile) f else null
    }

    /** 列出附件目录下当前现存的全部普通文件名集合。 */
    fun storedFileNames(): Set<String> = checkNotNull(filesDirectory.listFiles()) { "无法读取附件目录" }
        .filter { it.isFile }.mapTo(HashSet()) { it.name }

    /** 判断文件名是否符合本仓库受管附件命名规范且为非符号链接的私有普通文件（供孤儿文件 GC 安全核验）。 */
    internal fun isManagedAttachment(name: String): Boolean =
        MANAGED_ATTACHMENT.matches(name) && isPrivateRegularFile(filesDirectory, name)

    /** 清空附件目录下所有受管文件并驱逐缩略图缓存。 */
    fun clearAllFiles() = clearFiles(storedFileNames())

    /** 批量删除指定文件名集合 [names] 中的附件文件。 */
    fun clearFiles(names: Set<String>) {
        purgeThumbnailCache()
        for (name in names) {
            require(name.isNotBlank() && File(name).name == name && name != "." && name != "..")
            val f = File(filesDirectory, name)
            check(!f.exists() || f.isFile && f.delete()) { "附件清理未完成" }
        }
    }

    /**
     * 将内存字节数组保存为新附件（若为超大图或非常规格式图片则自动做方向纠正与最长边 4096 降采样归一化），原子落盘后返回 [FileAttachment]。
     */
    fun saveBytes(bytes: ByteArray, fileName: String, mimeType: String, settings: AppSettings? = null): FileAttachment {
        val normalizedInputMime = mimeType.trim().ifEmpty { mimeFromExtension(fileName) }
        val isImage = isImageFile(fileName, normalizedInputMime)
        val normalized = if (isImage) {
            normalizeImageBytes(bytes, fileName, normalizedInputMime, AttachmentPolicy.isRankAI(settings))
        } else {
            Triple(bytes, fileName, normalizedInputMime)
        }
        val finalBytes = normalized.first
        val finalName = normalized.second
        val finalMime = normalized.third
        if (isImage && AttachmentPolicy.isRankAI(settings)) {
            AttachmentPolicy.requireWithin(finalBytes.size.toLong(), AttachmentPolicy.RANKAI_VISION_BYTES)
        }
        val ext = safeExtension(finalName, finalMime)
        val localName = "${sha256Hex(finalBytes).take(24)}_${UUID.randomUUID().toString().take(8)}${if (ext.isNotEmpty()) ".$ext" else ""}"
        val target = File(filesDirectory, localName)
        writeBytesAtomically(target, finalBytes)
        return FileAttachment(
            id = UUID.randomUUID().toString(),
            name = finalName,
            size = finalBytes.size.toLong(),
            isImage = isImage,
            mimeType = finalMime,
            localFileName = localName,
        )
    }

    /**
     * 按完整 SHA-256 内容寻址保存归档导入的图片/附件字节数组（幂等复用已存在的同哈希非空文件），返回本地文件名。
     */
    fun saveImageContentAddressed(bytes: ByteArray, hintName: String): String {
        val ext = sniffImageExtension(bytes) ?: safeExtension(hintName, "application/octet-stream")
        val name = "${sha256Hex(bytes)}.$ext"
        val target = File(filesDirectory, name)
        if (!target.exists() || target.length() <= 0L) {
            writeBytesAtomically(target, bytes)
        }
        return name
    }

    /** Stream full-size archive images to the hidden import directory without allocating a 64 MiB array. */
    internal fun stageArchiveImage(
        input: InputStream,
        hintName: String,
        size: Long,
        crc: Long,
        checkActive: () -> Unit,
    ): String {
        check(directory != null)
        val limit = 64L * 1024 * 1024
        check(size < 0 || size in 1..limit) { "备份中的附件体积无效，已取消导入" }
        val tmp = File.createTempFile("image-", ".part", filesDirectory)
        try {
            val hash = MessageDigest.getInstance("SHA-256")
            val checksum = java.util.zip.CRC32()
            val bytes = FileOutputStream(tmp).use { stream ->
                val written = AttachmentPolicy.copyBounded(
                    java.util.zip.CheckedInputStream(input, checksum), DigestOutputStream(stream, hash), limit, checkActive,
                )
                stream.fd.sync()
                written
            }
            check(bytes > 0 && (size < 0 || size == bytes) && (crc < 0 || checksum.value == crc)) {
                "备份中的附件校验失败，已取消导入"
            }
            val header = ByteArray(minOf(bytes, 12L).toInt())
            java.io.DataInputStream(tmp.inputStream()).use { it.readFully(header) }
            val ext = sniffImageExtension(header) ?: safeExtension(hintName, "application/octet-stream")
            val name = hash.digest().joinToString("") { "%02x".format(it) } + ".$ext"
            val target = File(filesDirectory, name)
            if (!target.exists() || target.length() == 0L) publishFile(tmp, target, bytes)
            return name
        } finally {
            if (tmp.exists()) tmp.delete()
        }
    }

    private fun writeBytesAtomically(target: File, bytes: ByteArray) {
        val parent = target.parentFile ?: filesDirectory
        parent.mkdirs()
        val tmp = File(parent, "${target.name}.tmp.${UUID.randomUUID()}")
        try {
            FileOutputStream(tmp).use { fos ->
                fos.write(bytes)
                fos.flush()
                fos.fd.sync()
            }
            publishFile(tmp, target, bytes.size.toLong())
        } catch (t: Throwable) {
            runCatching { tmp.delete() }
            throw t
        }
    }

    private fun publishFile(tmp: File, target: File, expectedBytes: Long) {
        require(tmp.parentFile == target.parentFile && expectedBytes > 0L)
        check(tmp.length() == expectedBytes && tmp.renameTo(target) &&
            target.isFile && target.length() == expectedBytes) { "附件未能完整保存，请检查存储后重试" }
    }

    private fun safeExtension(fileName: String, mime: String): String =
        fileName.substringAfterLast('.', "").lowercase().takeIf { it.matches(Regex("[a-z0-9]{1,16}")) }
            ?: extFromMime(mime)

    /**
     * 从系统 `ContentResolver` 读取外部 [uri] 流并导入为本地受管附件（先校验声明元数据再执行有界流式落盘）。
     */
    suspend fun importFromUri(uri: Uri, settings: AppSettings? = null): FileAttachment = withContext(Dispatchers.IO) {
        val cr = appContext.contentResolver
        var displayName = "file"
        var size = -1L
        cr.query(uri, null, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (nameIndex >= 0) cursor.getString(nameIndex)?.takeIf { it.isNotBlank() }?.let { displayName = it }
                if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) size = cursor.getLong(sizeIndex)
            }
        }
        val mime = cr.getType(uri)?.takeIf { it.isNotBlank() } ?: mimeFromExtension(displayName)
        // Validate advertised length and format before opening large remote content providers.
        validateImport(displayName, mime, size, settings)
        cr.openInputStream(uri)?.use { importStream(it, displayName, mime, size, settings) }
            ?: throw IllegalStateException("无法读取所选文件")
    }

    private fun validateImport(name: String, mime: String, size: Long, settings: AppSettings?): Long {
        val image = isImageFile(name, mime)
        val limit = AttachmentPolicy.selectionLimit(name, image, AttachmentPolicy.isRankAI(settings))
        AttachmentPolicy.requireWithin(size, limit)
        val ext = name.substringAfterLast('.', "").lowercase()
        if (!image && ext in BLOCKED_BINARY_EXTS) throw IllegalStateException("暂不支持上传 .$ext 类型的二进制文件")
        return limit
    }

    /** 校验内存字节附件的体积上限与禁止上传的二进制扩展名黑名单。 */
    fun validateFileSizeAndType(fileName: String, mimeType: String, bytes: ByteArray) {
        validateImport(fileName, mimeType, bytes.size.toLong(), null)
    }

    /**
     * 受控流式导入核心：按渠道与调用方双重字节上限将 [input] 写入临时文件并同步计算 SHA-256，对图片走归一化管线，对文档直接原子重命名发布。
     */
    internal suspend fun importStream(
        input: InputStream, fileName: String, mime: String, size: Long, settings: AppSettings?,
        entryLimit: Long = Long.MAX_VALUE,
    ): FileAttachment = withContext(Dispatchers.IO) {
        val limit = minOf(entryLimit, validateImport(fileName, mime, size, settings))
        AttachmentPolicy.requireWithin(size, limit)
        val tmp = File.createTempFile("import-", ".part", filesDirectory)
        try {
            val hash = MessageDigest.getInstance("SHA-256")
            val bytes = FileOutputStream(tmp).use { stream ->
                val written = AttachmentPolicy.copyBounded(input, DigestOutputStream(stream, hash), limit) { ensureActive() }
                stream.fd.sync()
                written
            }
            check(bytes > 0) { "附件为空，未添加" }
            if (size > 0) check(bytes == size) { "文件读取不完整，请重新选择" }
            if (isImageFile(fileName, mime)) return@withContext saveBytes(tmp.readBytes(), fileName, mime, settings)
            val digest = hash.digest().take(12).joinToString("") { "%02x".format(it) }
            val ext = safeExtension(fileName, mime)
            val localName = "${digest}_${UUID.randomUUID().toString().take(8)}" + if (ext.isEmpty()) "" else ".$ext"
            val destination = File(filesDirectory, localName)
            publishFile(tmp, destination, bytes)
            FileAttachment(name = fileName, size = bytes, isImage = false, mimeType = mime, localFileName = localName)
        } finally {
            if (tmp.exists()) tmp.delete()
        }
    }

    /** 在 4 路并发信号量与 LRU 缓存保护下异步解码指定附件的图片缩略图。 */
    suspend fun loadThumbnail(attachment: FileAttachment, targetPx: Int = 180): Bitmap? = withContext(Dispatchers.IO) {
        if (!attachment.isImage) return@withContext null
        val file = localFile(attachment) ?: return@withContext null
        val key = "${file.name}@$targetPx"
        thumbCache.get(key)?.let { return@withContext it }
        thumbDecodeSemaphore.withPermit {
            thumbCache.get(key)?.let { return@withPermit it }
            val bmp = decodeThumbnailBitmap(file, targetPx) ?: return@withPermit null
            thumbCache.put(key, bmp)
            bmp
        }
    }

    /** 异步按最长边 [maxPixels] 采样解码高清预览大图（不进缩略图 LRU，防止挤占列表缓存）。 */
    suspend fun loadDisplayImage(attachment: FileAttachment, maxPixels: Int = 2048): Bitmap? = withContext(Dispatchers.IO) {
        if (!attachment.isImage) return@withContext null
        val file = localFile(attachment) ?: return@withContext null
        decodeSampledBitmap(file, maxPixels)
    }

    /**
     * 读取非图片纯文本或 `.docx` 文档附件并包装为 XML 转义安全的 `<attached_file ...>` 内联提示词片段（超大已知文本自动保留首尾截断摘要）。
     */
    fun readInlineTextFile(attachment: FileAttachment, maxBytes: Long = MAX_INLINE_TEXT_FILE_BYTES): String? {
        if (attachment.isImage) return null
        val file = localFile(attachment) ?: return null
        val fileLen = file.length()
        if (fileLen <= 0L) return null
        val ext = attachment.name.substringAfterLast('.', "").lowercase()
        val isDocx = ext == "docx" ||
            attachment.mimeType.equals("application/vnd.openxmlformats-officedocument.wordprocessingml.document", ignoreCase = true)
        val safeCap = maxBytes.coerceIn(4_096L, MAX_INLINE_TEXT_FILE_BYTES).toInt()
        val text = if (isDocx) {
            extractDocxPlainText(file, minOf(safeCap, MAX_DOCX_PLAIN_TEXT_CHARS))
        } else {
            val isKnownTextExt = ext.isNotEmpty() && ext in INLINE_TEXT_EXTS
            DocumentExcerpt.read(file, safeCap, safeCap, isKnownTextExt)
        } ?: return null
        val safeName = attachment.name.replace("&", "&amp;").replace("<", "&lt;")
            .replace(">", "&gt;").replace("\"", "&quot;")
        val wasTruncated = if (isDocx) {
            text.contains("[...中间内容已省略...]") || text.endsWith("...[已截断]")
        } else {
            fileLen > safeCap
        }
        val extra = if (wasTruncated) " truncated=\"true\" total_bytes=\"$fileLen\"" else ""
        return "<attached_file name=\"$safeName\"$extra>\n$text\n</attached_file>"
    }

    /**
     * Reads bounded plain text from a local attachment for context compaction summarization.
     * Supports plain-text files (.txt/.md/.json/etc.) and Word .docx (streaming word/document.xml
     * with strict decompressed byte ceiling to prevent zip-bomb OOM).
     */
    fun readTextForCompaction(
        attachment: FileAttachment,
        maxChars: Int = MAX_COMPACTION_EXTRACT_CHARS,
    ): String? {
        if (attachment.isImage || maxChars <= 0) return null
        val file = localFile(attachment) ?: return null
        val fileLen = file.length()
        if (fileLen <= 0L) return null
        val ext = attachment.name.substringAfterLast('.', "").lowercase()
        if (ext == "docx") {
            return extractDocxPlainText(file, maxChars)
        }
        val isKnownTextExt = ext.isNotEmpty() && ext in INLINE_TEXT_EXTS
        val byteCap = (maxChars.toLong() * 4L).coerceIn(4_096L, 64L * 1024L).toInt()
        return DocumentExcerpt.read(file, byteCap, maxChars, isKnownTextExt)
    }

    /**
     * 将图片附件编码为 OpenAI Vision 兼容的 `data:<mime>;base64,...` 字符串；若原图超过 [maxBytes]（默认 20 MiB）则自动降采样至 1600px JPEG 再编码。
     */
    fun readImageAsDataUrl(attachment: FileAttachment, maxBytes: Int = MAX_OPENAI_INLINE_IMAGE_BYTES): String? {
        val file = localFile(attachment) ?: return null
        val originalFits = file.length() in 1L..maxBytes.toLong()
        val finalBytes = if (originalFits) {
            runCatching { file.readBytes() }.getOrNull() ?: return null
        } else {
            val bmp = decodeSampledBitmap(file, 1600) ?: return null
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.JPEG, 82, out)
            bmp.recycle()
            out.toByteArray()
        }
        if (finalBytes.size > maxBytes) return null
        val mime = if (!originalFits) "image/jpeg" else attachment.mimeType.ifBlank { "image/jpeg" }
        val b64 = Base64.encodeToString(finalBytes, Base64.NO_WRAP)
        return "data:$mime;base64,$b64"
    }

    /** 读取满足 [maxBytes]（默认 18 MiB）上限的附件原始字节并返回 `(mimeType, rawBase64)`，供 Gemini `inlineData` 等协议直传。 */
    fun readRawBase64(attachment: FileAttachment, maxBytes: Int = MAX_GEMINI_INLINE_FILE_BYTES): Pair<String, String>? {
        val file = localFile(attachment) ?: return null
        if (file.length() > maxBytes) return null
        val bytes = runCatching { file.readBytes() }.getOrNull() ?: return null
        val mime = attachment.mimeType.ifBlank { mimeFromExtension(attachment.name) }
        return mime to Base64.encodeToString(bytes, Base64.NO_WRAP)
    }

    /** 查询系统 `MediaStore` 最近添加的最多 [limit] 张相册照片元数据（供聊天输入栏快捷选图抽屉展示）。 */
    suspend fun loadRecentGalleryPhotos(limit: Int = 16): List<RecentPhotoItem> = withContext(Dispatchers.IO) {
        val out = mutableListOf<RecentPhotoItem>()
        val projection = arrayOf(
            MediaStore.Images.Media._ID,
            MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.MIME_TYPE,
        )
        val uri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val sort = "${MediaStore.Images.Media.DATE_ADDED} DESC"
        runCatching {
            appContext.contentResolver.query(uri, projection, null, null, sort)?.use { cursor ->
                val idCol = cursor.getColumnIndexOrThrow(MediaStore.Images.Media._ID)
                val nameCol = cursor.getColumnIndexOrThrow(MediaStore.Images.Media.DISPLAY_NAME)
                val mimeCol = cursor.getColumnIndexOrThrow(MediaStore.Images.Media.MIME_TYPE)
                while (cursor.moveToNext() && out.size < limit) {
                    val id = cursor.getLong(idCol)
                    val contentUri = ContentUris.withAppendedId(uri, id)
                    val name = cursor.getString(nameCol) ?: "photo_$id.jpg"
                    val mime = cursor.getString(mimeCol) ?: "image/jpeg"
                    out.add(RecentPhotoItem(id = id, contentUri = contentUri, displayName = name, mimeType = mime))
                }
            }
        }
        out
    }

    /** 异步加载相册近期照片缩略图：Android 10+ 走 `ContentResolver.loadThumbnail`，低版本回退多趟采样流解码与 EXIF 旋转。 */
    suspend fun loadRecentPhotoThumbnail(item: RecentPhotoItem, sizePx: Int = 180): Bitmap? = withContext(Dispatchers.IO) {
        if (sizePx <= 0) return@withContext null
        val key = "recent_${item.id}@$sizePx"
        thumbCache.get(key)?.let { return@withContext it }
        thumbDecodeSemaphore.withPermit {
            thumbCache.get(key)?.let { return@withPermit it }
            val resolver = appContext.contentResolver
            val bmp = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    resolver.loadThumbnail(item.contentUri, android.util.Size(sizePx, sizePx), null)
                } else {
                    // A MediaStore stream need not support reset. Reopen it for the sampled decode.
                    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    resolver.openInputStream(item.contentUri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
                    val sample = thumbnailSampleSize(bounds.outWidth, bounds.outHeight, sizePx) ?: return@withPermit null
                    ensureActive()
                    val options = BitmapFactory.Options().apply {
                        inSampleSize = sample
                        if (bounds.outMimeType == "image/jpeg") inPreferredConfig = Bitmap.Config.RGB_565
                    }
                    val raw = resolver.openInputStream(item.contentUri)?.use { BitmapFactory.decodeStream(it, null, options) }
                        ?: return@withPermit null
                    val oriented = runCatching {
                        resolver.openInputStream(item.contentUri)?.use { applyExifOrientation(raw, it) }
                    }.getOrNull() ?: raw
                    val longest = max(oriented.width, oriented.height)
                    if (longest <= sizePx) oriented else {
                        val scale = sizePx.toFloat() / longest
                        Bitmap.createScaledBitmap(
                            oriented,
                            max(1, (oriented.width * scale).roundToInt()),
                            max(1, (oriented.height * scale).roundToInt()),
                            true,
                        ).also { if (it !== oriented) oriented.recycle() }
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                null
            }
            ensureActive()
            if (bmp != null) thumbCache.put(key, bmp)
            bmp
        }
    }

    /**
     * 解包用户选择的普通 ZIP 文件并提取最多 [maxCount] 个合法子文件导入为独立附件（单条目上限 16 MiB 并核对 CRC32）；中途失败时自动回滚已落盘文件。
     */
    suspend fun unpackZipToAttachments(zipFile: File, maxCount: Int = 15, settings: AppSettings? = null): List<FileAttachment> = withContext(Dispatchers.IO) {
        val out = mutableListOf<FileAttachment>()
        try {
            java.util.zip.ZipFile(zipFile).use { zip ->
                val entries = zip.entries()
                while (entries.hasMoreElements()) {
                    ensureActive()
                    val entry = entries.nextElement()
                    if (entry.isDirectory) continue
                    val name = entry.name.substringAfterLast('/')
                    if (name.isBlank() || name.startsWith(".") || entry.name.contains("__MACOSX")) continue
                    val ext = name.substringAfterLast('.', "").lowercase()
                    if (ext in BLOCKED_BINARY_EXTS || entry.size == 0L) continue
                    check(out.size < maxCount) { "压缩包内文件超过本次可添加的数量，请分批添加" }
                    val mime = mimeFromExtension(name)
                    zip.getInputStream(entry).use { input ->
                        val checked = java.util.zip.CheckedInputStream(input, java.util.zip.CRC32())
                        out.add(importStream(checked, name, mime, entry.size, settings, entryLimit = 16 * AttachmentPolicy.MIB))
                        check(entry.crc == -1L || checked.checksum.value == entry.crc) { "压缩包中文件不完整，请重新选择" }
                    }
                }
            }
            out
        } catch (e: Exception) {
            runCatching { clearFiles(out.mapNotNull { it.localFileName }.toSet()) }
            throw e
        }
    }

    /** 将外部图片 [uri] 安全采样解码、纠正 EXIF 方向、居中正方形裁剪并缩放至最大 512x512 的 JPEG 头像字节流。 */
    fun prepareAvatarJpeg(uri: Uri): ByteArray {
        val tmp = File.createTempFile("avatar-", ".part", appContext.cacheDir)
        val oriented = try {
            appContext.contentResolver.openInputStream(uri)?.use { input ->
                tmp.outputStream().use { AttachmentPolicy.copyBounded(input, it, MAX_SIZE_MB * AttachmentPolicy.MIB) }
            } ?: throw IllegalStateException("无法读取图片")
            decodeSampledBitmap(tmp, 1024) ?: throw IllegalStateException("图片解码失败")
        } finally {
            tmp.delete()
        }
        val side = minOf(oriented.width, oriented.height)
        val x = (oriented.width - side) / 2
        val y = (oriented.height - side) / 2
        val cropped = Bitmap.createBitmap(oriented, x, y, side, side)
        if (cropped !== oriented) oriented.recycle()
        val finalBmp = if (side > 512) {
            Bitmap.createScaledBitmap(cropped, 512, 512, true).also { cropped.recycle() }
        } else cropped
        val out = ByteArrayOutputStream()
        finalBmp.compress(Bitmap.CompressFormat.JPEG, 85, out)
        finalBmp.recycle()
        return out.toByteArray()
    }

    /**
     * 图片字节归一化管线：常规尺寸（<= 4096px）且满足渠道体积限制的 JPG/PNG/GIF/WEBP 原样零损耗保留；
     * 超限或非常规格式（如 HEIC/BMP/TIFF）自动采样解码、烘焙 EXIF 旋转并重编码为最长边 <= 4096px 的高质量 JPEG。
     */
    private fun normalizeImageBytes(bytes: ByteArray, fileName: String, mimeType: String, rankAI: Boolean): Triple<ByteArray, String, String> {
        val sniffedExt = sniffImageExtension(bytes)
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
        val w = opts.outWidth
        val h = opts.outHeight
        if ((!rankAI || bytes.size <= AttachmentPolicy.RANKAI_VISION_BYTES) &&
            sniffedExt in setOf("jpg", "png", "gif", "webp") && w in 1..MAX_IMAGE_DIMENSION && h in 1..MAX_IMAGE_DIMENSION) {
            val mime = when (sniffedExt) {
                "png" -> "image/png"
                "gif" -> "image/gif"
                "webp" -> "image/webp"
                else -> "image/jpeg"
            }
            return Triple(bytes, fileName, mime)
        }
        val maxEdge = max(w, h)
        var sample = 1
        while (maxEdge.toLong() / sample > MAX_IMAGE_DIMENSION * 2L ||
            (w.toLong() / sample) * (h.toLong() / sample) > MAX_IMAGE_DIMENSION.toLong() * MAX_IMAGE_DIMENSION
        ) sample *= 2
        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sample }
        val decoded = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, decodeOpts)
            ?: return Triple(bytes, fileName, mimeType)
        val oriented = applyExifOrientation(decoded, ByteArrayInputStream(bytes))
        val scale = MAX_IMAGE_DIMENSION.toFloat() / max(oriented.width, oriented.height).toFloat()
        val scaled = if (scale < 1f) {
            Bitmap.createScaledBitmap(
                oriented,
                max(1, (oriented.width * scale).roundToInt()),
                max(1, (oriented.height * scale).roundToInt()),
                true,
            ).also { oriented.recycle() }
        } else oriented
        val out = ByteArrayOutputStream()
        scaled.compress(Bitmap.CompressFormat.JPEG, 92, out)
        scaled.recycle()
        val base = fileName.substringBeforeLast('.')
        return Triple(out.toByteArray(), "$base.jpg", "image/jpeg")
    }

    /**
     * Memory-optimized thumbnail decoder for 400+ image sessions:
     * Uses RGB_565 (2 bytes/px instead of 4) for opaque JPEGs and scales down to exact [maxDim],
     * cutting per-thumbnail RAM from ~500KB down to ~60-80KB (~6.5x more thumbnails fit in 16MB LRU!).
     */
    private fun decodeThumbnailBitmap(file: File, maxDim: Int): Bitmap? {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, opts)
        if (opts.outWidth <= 0 || opts.outHeight <= 0) return null
        var sample = 1
        while (opts.outWidth / (sample * 2) >= maxDim && opts.outHeight / (sample * 2) >= maxDim) {
            sample *= 2
        }
        val isOpaqueJpeg = opts.outMimeType?.equals("image/jpeg", ignoreCase = true) == true ||
            file.name.endsWith(".jpg", ignoreCase = true) ||
            file.name.endsWith(".jpeg", ignoreCase = true)
        val decodeOpts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = if (isOpaqueJpeg) Bitmap.Config.RGB_565 else Bitmap.Config.ARGB_8888
        }
        val raw = BitmapFactory.decodeFile(file.absolutePath, decodeOpts) ?: return null
        val oriented = runCatching {
            file.inputStream().use { applyExifOrientation(raw, it) }
        }.getOrDefault(raw)
        val longest = max(oriented.width, oriented.height)
        return if (longest > maxDim * 1.25f) {
            val scale = maxDim.toFloat() / longest.toFloat()
            val tw = max(1, (oriented.width * scale).roundToInt())
            val th = max(1, (oriented.height * scale).roundToInt())
            runCatching {
                Bitmap.createScaledBitmap(oriented, tw, th, true).also {
                    if (it !== oriented) oriented.recycle()
                }
            }.getOrDefault(oriented)
        } else {
            oriented
        }
    }

    private fun decodeSampledBitmap(file: File, maxDim: Int): Bitmap? {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, opts)
        if (opts.outWidth <= 0 || opts.outHeight <= 0) return null
        var sample = 1
        while (opts.outWidth / (sample * 2) >= maxDim || opts.outHeight / (sample * 2) >= maxDim) {
            sample *= 2
        }
        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sample }
        val raw = BitmapFactory.decodeFile(file.absolutePath, decodeOpts) ?: return null
        return runCatching {
            file.inputStream().use { applyExifOrientation(raw, it) }
        }.getOrDefault(raw)
    }

    companion object {
        private val MANAGED_ATTACHMENT = Regex(
            "(?:[a-f0-9]{24}_[a-f0-9]{8}|[a-f0-9]{64})(?:[.][a-z0-9]{1,16})?" +
                "|legacy_[a-zA-Z0-9_-]{1,96}[.](?:jpe?g|png|gif|webp|bmp|heic|heif|avif|pdf|txt|json|bin)",
        )
        const val MAX_SIZE_MB = AttachmentPolicy.MAX_SIZE_MB
        const val MAX_USER_DATA_SIZE_MB = AttachmentPolicy.MAX_USER_DATA_SIZE_MB
        const val MAX_COUNT = 50
        const val MAX_IMAGE_DIMENSION = 4096
        const val MAX_OPENAI_INLINE_IMAGE_BYTES = 20 * 1024 * 1024
        const val MAX_GEMINI_INLINE_FILE_BYTES = 18 * 1024 * 1024
        const val MAX_INLINE_TEXT_FILE_BYTES = 200 * 1024L
        const val MAX_COMPACTION_EXTRACT_CHARS = 6_000
        const val MAX_DOCX_PLAIN_TEXT_CHARS = 120_000
        private const val MAX_DOCX_XML_CHARS_SCANNED = 16 * 1024 * 1024

        /**
         * 单趟流式 DOCX 纯文本提取器：通过 UTF-8 `InputStreamReader` 增量扫描 `word/document.xml` 并即时剥离 XML 样式标签，
         * 最多收集 [MAX_DOCX_PLAIN_TEXT_CHARS] 个真实纯文本字符后再交由 [DocumentExcerpt.fit] 做首尾保留裁剪，
         * 彻底避免 512 KiB 原始 XML 截断丢失带样式文档后半部分以及切裂多字节 UTF-8 字符的问题。
         */
        fun extractDocxPlainText(file: File, maxChars: Int = MAX_COMPACTION_EXTRACT_CHARS): String? {
            if (!file.exists() || !file.isFile || file.length() <= 0L || maxChars <= 0) return null
            val plainCap = maxOf(maxChars, MAX_DOCX_PLAIN_TEXT_CHARS).coerceAtMost(MAX_INLINE_TEXT_FILE_BYTES.toInt())
            val text = runCatching {
                ZipInputStream(FileInputStream(file).buffered()).use { zis ->
                    var extracted: String? = null
                    var entryCount = 0
                    while (entryCount < 512) {
                        val entry = zis.nextEntry ?: break
                        entryCount += 1
                        val entryName = entry.name.replace('\\', '/').trimStart('/')
                        if (entryName.equals("word/document.xml", ignoreCase = true)) {
                            extracted = extractPlainTextFromWordXmlReader(
                                InputStreamReader(zis, Charsets.UTF_8),
                                plainCap,
                            )
                            break
                        }
                        zis.closeEntry()
                    }
                    extracted
                }
            }.getOrNull() ?: return null
            return DocumentExcerpt.fit(text, maxChars)
        }

        internal fun extractPlainTextFromWordXml(xml: String, maxChars: Int = MAX_COMPACTION_EXTRACT_CHARS): String? {
            if (xml.isEmpty() || maxChars <= 0) return null
            return extractPlainTextFromWordXmlReader(StringReader(xml), maxChars)
        }

        internal fun extractPlainTextFromWordXmlReader(
            reader: Reader,
            maxChars: Int = MAX_DOCX_PLAIN_TEXT_CHARS,
        ): String? {
            if (maxChars <= 0) return null
            val sb = StringBuilder(minOf(maxChars + 16, 8192))
            val chunk = CharArray(8192)
            val tagProbe = CharArray(8)
            val entBuf = CharArray(12)
            var state = 0 // 0 = TEXT, 1 = TAG, 2 = ENTITY
            var tagProbeLen = 0
            var entLen = 0
            var consecutiveNewlines = 0
            var truncated = false
            var scannedXmlChars = 0

            fun appendNewline() {
                if (sb.isEmpty() || consecutiveNewlines >= 2) return
                sb.append('\n')
                consecutiveNewlines += 1
            }

            fun appendChar(ch: Char): Boolean {
                if (ch == '\r') return true
                if (sb.length >= maxChars) {
                    truncated = true
                    return false
                }
                if (ch == '\n') {
                    appendNewline()
                    return true
                }
                sb.append(ch)
                consecutiveNewlines = 0
                return true
            }

            fun isTagDelimiter(c: Char): Boolean = c == ' ' || c == '\t' || c == '/' || c == '\r' || c == '\n'

            fun matchesTagPrefix(offset: Int, target: String): Boolean {
                if (tagProbeLen < offset + target.length) return false
                for (k in target.indices) {
                    if (!tagProbe[offset + k].equals(target[k], ignoreCase = true)) return false
                }
                return tagProbeLen == offset + target.length || isTagDelimiter(tagProbe[offset + target.length])
            }

            fun handleClosedTag(): Boolean {
                if (tagProbeLen >= 3) {
                    val c0 = tagProbe[0]
                    if (c0 == '/') {
                        if (matchesTagPrefix(1, "w:p") || matchesTagPrefix(1, "w:tr")) {
                            appendNewline()
                        }
                    } else if (c0 == 'w' || c0 == 'W') {
                        if (matchesTagPrefix(0, "w:br") || matchesTagPrefix(0, "w:cr")) {
                            appendNewline()
                        } else if (matchesTagPrefix(0, "w:tab")) {
                            if (!appendChar('\t')) return false
                        }
                    }
                }
                return true
            }

            fun flushLiteralEntity(): Boolean {
                if (!appendChar('&')) return false
                for (k in 0 until entLen) {
                    if (!appendChar(entBuf[k])) return false
                }
                entLen = 0
                return true
            }

            fun decodeEntity(): Boolean {
                val ent = String(entBuf, 0, entLen)
                entLen = 0
                when (ent) {
                    "amp" -> return appendChar('&')
                    "lt" -> return appendChar('<')
                    "gt" -> return appendChar('>')
                    "quot" -> return appendChar('"')
                    "apos" -> return appendChar('\'')
                    else -> {
                        val cp = if (ent.startsWith("#x", ignoreCase = true)) {
                            ent.substring(2).toIntOrNull(16)
                        } else if (ent.startsWith("#")) {
                            ent.substring(1).toIntOrNull(10)
                        } else null
                        if (cp != null && Character.isValidCodePoint(cp)) {
                            for (c in Character.toChars(cp)) {
                                if (!appendChar(c)) return false
                            }
                            return true
                        }
                        if (!appendChar('&')) return false
                        for (c in ent) {
                            if (!appendChar(c)) return false
                        }
                        return appendChar(';')
                    }
                }
            }

            loop@ while (true) {
                val n = reader.read(chunk)
                if (n <= 0) break
                for (idx in 0 until n) {
                    scannedXmlChars += 1
                    if (scannedXmlChars > MAX_DOCX_XML_CHARS_SCANNED) {
                        truncated = sb.isNotEmpty()
                        break@loop
                    }
                    val ch = chunk[idx]
                    when (state) {
                        1 -> {
                            if (ch == '>') {
                                state = 0
                                if (!handleClosedTag()) break@loop
                            } else if (tagProbeLen < tagProbe.size) {
                                tagProbe[tagProbeLen++] = ch
                            }
                        }
                        2 -> {
                            if (ch == ';') {
                                state = 0
                                if (entLen == 0) {
                                    if (!appendChar('&') || !appendChar(';')) break@loop
                                } else if (!decodeEntity()) {
                                    break@loop
                                }
                            } else if (entLen >= entBuf.size || ch == '<' || ch == '&' || ch.isWhitespace()) {
                                state = 0
                                if (!flushLiteralEntity()) break@loop
                                if (ch == '<') {
                                    state = 1
                                    tagProbeLen = 0
                                } else if (ch == '&') {
                                    state = 2
                                    entLen = 0
                                } else if (!appendChar(ch)) {
                                    break@loop
                                }
                            } else {
                                entBuf[entLen++] = ch
                            }
                        }
                        else -> {
                            if (ch == '<') {
                                state = 1
                                tagProbeLen = 0
                            } else if (ch == '&') {
                                state = 2
                                entLen = 0
                            } else if (!appendChar(ch)) {
                                break@loop
                            }
                        }
                    }
                }
            }
            if (!truncated && state == 2) {
                flushLiteralEntity()
            }
            val cleaned = sb.toString().trim()
            if (cleaned.isEmpty()) return null
            return if (truncated) "$cleaned\n...[已截断]" else cleaned
        }

        private val IMAGE_EXTS = setOf("jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif")
        private val BLOCKED_BINARY_EXTS = setOf(
            "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "iso", "pkg", "deb", "rpm",
            "exe", "dll", "so", "dylib", "a", "o", "bin", "class", "jar", "war", "apk", "ipa", "hap",
            "mp3", "wav", "m4a", "aac", "flac", "ogg", "mp4", "mov", "avi", "mkv", "webm", "wmv",
            "ttf", "otf", "woff", "woff2", "eot", "sqlite", "db", "psd", "ai", "sketch", "fig",
        )
        private val INLINE_TEXT_EXTS = setOf(
            "txt", "md", "markdown", "mkd", "csv", "tsv", "json", "json5", "jsonl", "yaml", "yml", "toml",
            "ini", "cfg", "conf", "env", "log", "xml", "html", "htm", "css", "scss", "less",
            "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "py", "pyi", "java", "kt", "kts",
            "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "cxx", "cs", "go", "rs", "rb", "php",
            "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd", "sql", "graphql", "gql", "proto",
            "vue", "svelte", "astro", "dart", "lua", "r", "scala", "groovy", "gradle", "cmake",
            "dockerfile", "makefile", "diff", "patch", "tex", "rst", "adoc", "org", "properties",
            "plist", "srt", "vtt", "svg",
        )

        private val NON_PLAIN_DOCUMENT_EXTS = setOf(
            "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx", "odt", "ods", "odp", "rtf", "epub", "pages", "numbers", "key",
        )
        private val TEXT_APPLICATION_MIMES = setOf(
            "application/json", "application/xml", "application/javascript", "application/x-javascript",
            "application/typescript", "application/csv", "application/yaml", "application/x-yaml",
            "application/toml", "application/sql", "application/x-sh",
        )

        fun isImageFile(name: String, mimeType: String): Boolean {
            if (mimeType.lowercase().startsWith("image/") && !mimeType.lowercase().contains("svg")) return true
            return name.substringAfterLast('.', "").lowercase() in IMAGE_EXTS
        }

        internal fun isPlainTextUploadCandidate(name: String, mimeType: String): Boolean {
            if (isImageFile(name, mimeType)) return false
            val ext = name.substringAfterLast('.', "").lowercase()
            if (ext in BLOCKED_BINARY_EXTS || ext in NON_PLAIN_DOCUMENT_EXTS) return false
            if (ext in INLINE_TEXT_EXTS) return true
            val mime = mimeType.substringBefore(';').trim().lowercase()
            return mime.startsWith("text/") || mime in TEXT_APPLICATION_MIMES
        }

        fun uploadPurpose(fileName: String, isImage: Boolean): String? =
            AttachmentPolicy.uploadPurpose(fileName, isImage)

        fun sniffImageExtension(bytes: ByteArray): String? {
            if (bytes.size >= 3 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte()) return "jpg"
            if (bytes.size >= 8 && bytes[0] == 0x89.toByte() && bytes[1] == 0x50.toByte() && bytes[2] == 0x4E.toByte() && bytes[3] == 0x47.toByte()) return "png"
            if (bytes.size >= 6 && bytes[0] == 'G'.code.toByte() && bytes[1] == 'I'.code.toByte() && bytes[2] == 'F'.code.toByte()) return "gif"
            if (bytes.size >= 12 && bytes[0] == 'R'.code.toByte() && bytes[1] == 'I'.code.toByte() && bytes[8] == 'W'.code.toByte() && bytes[9] == 'E'.code.toByte()) return "webp"
            if (bytes.size >= 2 && bytes[0] == 'B'.code.toByte() && bytes[1] == 'M'.code.toByte()) return "bmp"
            return null
        }

        fun mimeFromExtension(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "gif" -> "image/gif"
            "webp" -> "image/webp"
            "pdf" -> "application/pdf"
            "txt", "md", "log" -> "text/plain"
            "json" -> "application/json"
            "csv" -> "text/csv"
            "doc" -> "application/msword"
            "docx" -> "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            "ppt" -> "application/vnd.ms-powerpoint"
            "pptx" -> "application/vnd.openxmlformats-officedocument.presentationml.presentation"
            "xls" -> "application/vnd.ms-excel"
            "xlsx" -> "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            else -> "application/octet-stream"
        }

        internal fun extFromMime(mime: String): String = when (mime.lowercase()) {
            "image/jpeg" -> "jpg"
            "image/png" -> "png"
            "image/gif" -> "gif"
            "image/webp" -> "webp"
            "application/pdf" -> "pdf"
            "text/plain" -> "txt"
            "application/json" -> "json"
            "application/octet-stream" -> "bin"
            else -> ""
        }

        fun formatFileSize(bytes: Long): String = when {
            bytes < 1024 -> "${bytes} B"
            bytes < 1024 * 1024 -> String.format(java.util.Locale.getDefault(), "%.1f KB", bytes / 1024.0)
            else -> String.format(java.util.Locale.getDefault(), "%.1f MB", bytes / (1024.0 * 1024.0))
        }

        fun sha256Hex(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            val sb = StringBuilder(digest.size * 2)
            for (b in digest) sb.append(String.format("%02x", b))
            return sb.toString()
        }
    }
}
