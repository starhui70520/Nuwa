package com.rankchord.nuwa.nativeapp.service

import android.content.ContentUris
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Base64
import android.util.LruCache
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.AppSettings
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
import java.security.MessageDigest
import java.util.UUID
import java.util.zip.ZipInputStream
import kotlin.math.max
import kotlin.math.roundToInt

data class RecentPhotoItem(
    val id: Long,
    val contentUri: Uri,
    val displayName: String,
    val mimeType: String,
)

class AttachmentStore private constructor(private val appContext: Context, private val directory: File?) {
    constructor(appContext: Context) : this(appContext, null)

    internal fun inImportDirectory(path: File) = AttachmentStore(appContext, path)

    val filesDirectory: File by lazy {
        (directory ?: File(appContext.filesDir, "nuwa_attachments")).apply { mkdirs() }
    }

    private val thumbCache = object : LruCache<String, Bitmap>(16 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
    }

    // Bound simultaneous thumbnail decodes so fast-flinging past 400+ images never triggers native OOM spikes
    private val thumbDecodeSemaphore = Semaphore(4)

    fun peekThumbnail(attachment: FileAttachment, targetPx: Int = 180): Bitmap? {
        if (!attachment.isImage) return null
        val name = attachment.localFileName?.takeIf { it.isNotBlank() } ?: return null
        return thumbCache.get("$name@$targetPx")
    }

    fun purgeThumbnailCache() {
        thumbCache.evictAll()
    }

    fun trimThumbnailCache(aggressive: Boolean) {
        if (aggressive) {
            thumbCache.evictAll()
        } else {
            thumbCache.trimToSize(4 * 1024 * 1024)
        }
    }

    fun localFile(attachment: FileAttachment): File? {
        val name = attachment.localFileName?.takeIf { it.isNotBlank() } ?: return null
        if (File(name).name != name || name == "." || name == "..") return null
        val f = File(filesDirectory, name)
        return if (f.isFile && f.canonicalFile.parentFile == filesDirectory.canonicalFile) f else null
    }

    fun storedFileNames(): Set<String> = checkNotNull(filesDirectory.listFiles()) { "无法读取附件目录" }
        .filter { it.isFile }.mapTo(HashSet()) { it.name }

    fun clearAllFiles() = clearFiles(storedFileNames())

    fun clearFiles(names: Set<String>) {
        purgeThumbnailCache()
        for (name in names) {
            require(name.isNotBlank() && File(name).name == name && name != "." && name != "..")
            val f = File(filesDirectory, name)
            check(!f.exists() || f.isFile && f.delete()) { "附件清理未完成" }
        }
    }

    fun saveBytes(bytes: ByteArray, fileName: String, mimeType: String, settings: AppSettings? = null): FileAttachment {
        val isImage = isImageFile(fileName, mimeType)
        val normalized = if (isImage) normalizeImageBytes(bytes, fileName, mimeType, AttachmentPolicy.isRankAI(settings)) else Triple(bytes, fileName, mimeType)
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

    fun saveImageContentAddressed(bytes: ByteArray, hintName: String): String {
        val ext = sniffImageExtension(bytes) ?: safeExtension(hintName, "image/jpeg")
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
            val ext = sniffImageExtension(header) ?: safeExtension(hintName, "image/jpeg")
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

    fun validateFileSizeAndType(fileName: String, mimeType: String, bytes: ByteArray) {
        validateImport(fileName, mimeType, bytes.size.toLong(), null)
    }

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

    suspend fun loadDisplayImage(attachment: FileAttachment, maxPixels: Int = 2048): Bitmap? = withContext(Dispatchers.IO) {
        if (!attachment.isImage) return@withContext null
        val file = localFile(attachment) ?: return@withContext null
        decodeSampledBitmap(file, maxPixels)
    }

    fun readInlineTextFile(attachment: FileAttachment, maxBytes: Long = MAX_INLINE_TEXT_FILE_BYTES): String? {
        if (attachment.isImage) return null
        val file = localFile(attachment) ?: return null
        val fileLen = file.length()
        if (fileLen <= 0L) return null
        val ext = attachment.name.substringAfterLast('.', "").lowercase()
        val isKnownTextExt = ext.isNotEmpty() && ext in INLINE_TEXT_EXTS
        val safeCap = maxBytes.coerceIn(4_096L, MAX_INLINE_TEXT_FILE_BYTES).toInt()
        // Never call file.readBytes() on multi-MB novel files! Stream-read only bounded slices.
        val probeLen = minOf(fileLen, 4096L).toInt()
        val probeBytes = ByteArray(probeLen)
        val probeRead = runCatching {
            FileInputStream(file).use { it.read(probeBytes) }
        }.getOrDefault(-1)
        if (probeRead <= 0) return null
        for (i in 0 until probeRead) {
            if (probeBytes[i] == 0.toByte()) return null
        }
        if (!isKnownTextExt && fileLen > safeCap) return null

        val safeName = attachment.name.replace("\"", "'")
        if (fileLen <= safeCap) {
            val allBytes = runCatching {
                FileInputStream(file).use { fis ->
                    val buf = ByteArray(fileLen.toInt())
                    var off = 0
                    while (off < buf.size) {
                        val n = fis.read(buf, off, buf.size - off)
                        if (n <= 0) break
                        off += n
                    }
                    if (off == buf.size) buf else buf.copyOf(off)
                }
            }.getOrNull() ?: return null
            val text = runCatching { String(allBytes, Charsets.UTF_8) }.getOrNull() ?: return null
            return "<attached_file name=\"$safeName\">\n$text\n</attached_file>"
        }

        // Giant novel / log text file (> maxBytes): safely extract head (70%) + tail (30%) without OOM
        val headCap = (safeCap * 7) / 10
        val tailCap = safeCap - headCap
        val excerpt = runCatching {
            java.io.RandomAccessFile(file, "r").use { raf ->
                val headBuf = ByteArray(headCap)
                val headN = raf.read(headBuf).coerceAtLeast(0)
                val tailBuf = ByteArray(tailCap)
                raf.seek((fileLen - tailCap).coerceAtLeast(0L))
                val tailN = raf.read(tailBuf).coerceAtLeast(0)
                val headStr = String(headBuf, 0, headN, Charsets.UTF_8)
                val tailStr = String(tailBuf, 0, tailN, Charsets.UTF_8)
                val sizeLabel = formatFileSize(fileLen)
                "$headStr\n\n...[文件体积较大（共 $sizeLabel），中间部分已省略以确保流畅]...\n\n$tailStr"
            }
        }.getOrNull() ?: return null
        return "<attached_file name=\"$safeName\" truncated=\"true\" total_bytes=\"$fileLen\">\n$excerpt\n</attached_file>"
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
        val probeLen = minOf(fileLen, 4_096L).toInt()
        val probeBytes = ByteArray(probeLen)
        val probeRead = runCatching {
            FileInputStream(file).use { it.read(probeBytes) }
        }.getOrDefault(-1)
        if (probeRead <= 0) return null
        for (i in 0 until probeRead) {
            if (probeBytes[i] == 0.toByte()) return null
        }
        if (!isKnownTextExt && fileLen > byteCap) return null

        val rawText = if (fileLen <= byteCap) {
            runCatching {
                FileInputStream(file).use { fis ->
                    val buf = ByteArray(fileLen.toInt())
                    var off = 0
                    while (off < buf.size) {
                        val n = fis.read(buf, off, buf.size - off)
                        if (n <= 0) break
                        off += n
                    }
                    String(buf, 0, off, Charsets.UTF_8)
                }
            }.getOrNull()
        } else {
            val headBytes = (byteCap * 7) / 10
            val tailBytes = byteCap - headBytes
            runCatching {
                java.io.RandomAccessFile(file, "r").use { raf ->
                    val headBuf = ByteArray(headBytes)
                    val headN = raf.read(headBuf).coerceAtLeast(0)
                    val tailBuf = ByteArray(tailBytes)
                    raf.seek((fileLen - tailBytes).coerceAtLeast(0L))
                    val tailN = raf.read(tailBuf).coerceAtLeast(0)
                    val headStr = String(headBuf, 0, headN, Charsets.UTF_8)
                    val tailStr = String(tailBuf, 0, tailN, Charsets.UTF_8)
                    "$headStr\n...[中间内容已省略，原文件共 ${formatFileSize(fileLen)}]...\n$tailStr"
                }
            }.getOrNull()
        }?.trim() ?: return null
        if (rawText.isEmpty()) return null
        return if (rawText.length <= maxChars) rawText else rawText.take(maxChars) + "\n...[已截断]"
    }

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

    fun readRawBase64(attachment: FileAttachment, maxBytes: Int = MAX_GEMINI_INLINE_FILE_BYTES): Pair<String, String>? {
        val file = localFile(attachment) ?: return null
        if (file.length() > maxBytes) return null
        val bytes = runCatching { file.readBytes() }.getOrNull() ?: return null
        val mime = attachment.mimeType.ifBlank { mimeFromExtension(attachment.name) }
        return mime to Base64.encodeToString(bytes, Base64.NO_WRAP)
    }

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

    suspend fun loadRecentPhotoThumbnail(item: RecentPhotoItem, sizePx: Int = 180): Bitmap? = withContext(Dispatchers.IO) {
        val key = "recent_${item.id}@$sizePx"
        thumbCache.get(key)?.let { return@withContext it }
        val bmp = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                appContext.contentResolver.loadThumbnail(item.contentUri, android.util.Size(sizePx, sizePx), null)
            } else {
                appContext.contentResolver.openInputStream(item.contentUri)?.use { stream ->
                    BitmapFactory.decodeStream(stream)
                }
            }
        }.getOrNull()
        if (bmp != null) thumbCache.put(key, bmp)
        bmp
    }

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

    private fun applyExifOrientation(bmp: Bitmap, stream: java.io.InputStream): Bitmap {
        val orient = runCatching {
            ExifInterface(stream).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
        val matrix = Matrix()
        when (orient) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            else -> return bmp
        }
        return runCatching {
            Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, matrix, true).also {
                if (it !== bmp) bmp.recycle()
            }
        }.getOrDefault(bmp)
    }

    companion object {
        const val MAX_SIZE_MB = 64
        const val MAX_USER_DATA_SIZE_MB = 32
        const val MAX_COUNT = 50
        const val MAX_IMAGE_DIMENSION = 4096
        const val MAX_OPENAI_INLINE_IMAGE_BYTES = 20 * 1024 * 1024
        const val MAX_GEMINI_INLINE_FILE_BYTES = 18 * 1024 * 1024
        const val MAX_INLINE_TEXT_FILE_BYTES = 200 * 1024L
        const val MAX_COMPACTION_EXTRACT_CHARS = 6_000
        private const val MAX_DOCX_XML_BYTES = 512 * 1024

        /**
         * Single-pass O(N) streaming DOCX text extractor with strict early-exit once `maxChars`
         * decoded characters are collected (zero chained full-document regex passes, zero OOM).
         */
        fun extractDocxPlainText(file: File, maxChars: Int = MAX_COMPACTION_EXTRACT_CHARS): String? {
            if (!file.exists() || !file.isFile || file.length() <= 0L || maxChars <= 0) return null
            val xmlBytes = runCatching {
                ZipInputStream(FileInputStream(file).buffered()).use { zis ->
                    var found: ByteArray? = null
                    var entryCount = 0
                    while (entryCount < 512) {
                        val entry = zis.nextEntry ?: break
                        entryCount += 1
                        val entryName = entry.name.replace('\\', '/').trimStart('/')
                        if (entryName.equals("word/document.xml", ignoreCase = true)) {
                            val out = ByteArrayOutputStream(minOf(32_768, MAX_DOCX_XML_BYTES))
                            val buf = ByteArray(8_192)
                            var total = 0
                            while (total < MAX_DOCX_XML_BYTES) {
                                val toRead = minOf(buf.size, MAX_DOCX_XML_BYTES - total)
                                val n = zis.read(buf, 0, toRead)
                                if (n <= 0) break
                                out.write(buf, 0, n)
                                total += n
                            }
                            found = out.toByteArray()
                            break
                        }
                        zis.closeEntry()
                    }
                    found
                }
            }.getOrNull() ?: return null
            if (xmlBytes.isEmpty()) return null
            return extractPlainTextFromWordXml(String(xmlBytes, Charsets.UTF_8), maxChars)
        }

        internal fun extractPlainTextFromWordXml(xml: String, maxChars: Int = MAX_COMPACTION_EXTRACT_CHARS): String? {
            if (xml.isEmpty() || maxChars <= 0) return null
            val sb = StringBuilder(minOf(maxChars + 16, 4096))
            val len = xml.length
            var i = 0
            var consecutiveNewlines = 0
            var truncated = false

            fun appendNewline() {
                if (sb.isEmpty() || consecutiveNewlines >= 2) return
                sb.append('\n')
                consecutiveNewlines += 1
            }

            fun appendChar(ch: Char) {
                if (ch == '\r') return
                if (ch == '\n') {
                    appendNewline()
                    return
                }
                sb.append(ch)
                consecutiveNewlines = 0
            }

            while (i < len) {
                if (sb.length >= maxChars) {
                    truncated = true
                    break
                }
                val ch = xml[i]
                if (ch == '<') {
                    val closeIdx = xml.indexOf('>', i + 1)
                    if (closeIdx < 0) break
                    val tagStart = i + 1
                    val tagLen = closeIdx - tagStart
                    if (tagLen >= 3) {
                        val c0 = xml[tagStart]
                        if (c0 == '/') {
                            // </w:p> or </w:tr>
                            if ((tagLen >= 4 && xml.regionMatches(tagStart + 1, "w:p", 0, 3, ignoreCase = true) &&
                                    (tagLen == 4 || xml[tagStart + 4] == ' ' || xml[tagStart + 4] == '\t')) ||
                                (tagLen >= 5 && xml.regionMatches(tagStart + 1, "w:tr", 0, 4, ignoreCase = true) &&
                                    (tagLen == 5 || xml[tagStart + 5] == ' ' || xml[tagStart + 5] == '\t'))
                            ) {
                                appendNewline()
                            }
                        } else if (c0 == 'w' || c0 == 'W') {
                            if (tagLen >= 4 && (xml.regionMatches(tagStart, "w:br", 0, 4, ignoreCase = true) ||
                                    xml.regionMatches(tagStart, "w:cr", 0, 4, ignoreCase = true)) &&
                                (tagLen == 4 || xml[tagStart + 4] == ' ' || xml[tagStart + 4] == '/' || xml[tagStart + 4] == '\t')
                            ) {
                                appendNewline()
                            } else if (tagLen >= 5 && xml.regionMatches(tagStart, "w:tab", 0, 5, ignoreCase = true) &&
                                (tagLen == 5 || xml[tagStart + 5] == ' ' || xml[tagStart + 5] == '/' || xml[tagStart + 5] == '\t')
                            ) {
                                appendChar('\t')
                            }
                        }
                    }
                    i = closeIdx + 1
                } else if (ch == '&') {
                    val semi = xml.indexOf(';', i + 1)
                    if (semi > i + 1 && semi - i <= 12) {
                        val ent = xml.substring(i + 1, semi)
                        when (ent) {
                            "amp" -> appendChar('&')
                            "lt" -> appendChar('<')
                            "gt" -> appendChar('>')
                            "quot" -> appendChar('"')
                            "apos" -> appendChar('\'')
                            else -> {
                                val cp = if (ent.startsWith("#x", ignoreCase = true)) {
                                    ent.substring(2).toIntOrNull(16)
                                } else if (ent.startsWith("#")) {
                                    ent.substring(1).toIntOrNull(10)
                                } else null
                                if (cp != null && Character.isValidCodePoint(cp)) {
                                    for (c in Character.toChars(cp)) appendChar(c)
                                } else {
                                    appendChar('&')
                                    i += 1
                                    continue
                                }
                            }
                        }
                        i = semi + 1
                    } else {
                        appendChar(ch)
                        i += 1
                    }
                } else {
                    appendChar(ch)
                    i += 1
                }
            }
            val cleaned = sb.toString().trim()
            if (cleaned.isEmpty()) return null
            return if (truncated) "$cleaned\n...[已截断]" else cleaned
        }

        private val IMAGE_EXTS = setOf("jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif")
        private val LAYOUT_DOC_EXTS = setOf("pdf", "doc", "docx", "ppt", "pptx")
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

        fun isImageFile(name: String, mimeType: String): Boolean {
            if (mimeType.lowercase().startsWith("image/") && !mimeType.lowercase().contains("svg")) return true
            return name.substringAfterLast('.', "").lowercase() in IMAGE_EXTS
        }

        fun uploadPurpose(fileName: String, isImage: Boolean): String? {
            if (isImage) return null
            val ext = fileName.substringAfterLast('.', "").lowercase()
            return if (ext in LAYOUT_DOC_EXTS) "rich_layout_recognition" else "user_data"
        }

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
