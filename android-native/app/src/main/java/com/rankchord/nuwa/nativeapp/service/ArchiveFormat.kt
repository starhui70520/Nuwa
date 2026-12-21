package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.util.LinkedHashMap
import java.util.Locale
import java.util.concurrent.CancellationException
import java.util.zip.ZipEntry
import java.util.zip.ZipFile

/**
 * 模块职责：备份归档文件格式嗅探（Magic Bytes / 文本签名 / 前导包裹扫描）与 ZIP 目录布局单趟扫描器。
 * 调用链与依赖：上游由 [DeepSeekArchiveCodec]、[HistoryFileReader]、[HistoryJsonStream]、[ArchiveOutput] 调用；下游依赖 [ArchivePath] 做路径规范化。
 * 核心约束与容错边界：
 * 1. 单条目解压硬上限为 [ArchiveFormat.MAX_SINGLE_ENTRY_BYTES]（180 MiB），防止畸形归档或 ZIP 炸弹耗尽堆内存。
 * 2. 格式探测复用同一个 [FileInputStream] 句柄并在前 1 MiB 范围内用 3 字节跨块滑窗查找内嵌 `PK\x03\x04` 头，兼容带自解压或网关前缀的 ZIP。
 * 3. 超大归档（>= 65536 条目）在 IO 调度器上每 1024 条检查协程取消与堆内存水位（过半时 `delay(1)` 让出 GC）。
 */
enum class DetectedArchiveFormat {
    EMPTY,
    ZIP,
    ZIP_WITH_PREAMBLE,
    JSON,
    GZIP,
    HTML_OR_XML,
    RAR,
    SEVEN_ZIP,
    UNKNOWN,
}

/**
 * 归档文件头部嗅探结果快照。
 *
 * @property format 识别出的归档容器或文本格式。
 * @property sizeBytes 探测时的物理文件字节长度（缺失或空文件为 0）。
 * @property magicHex 文件起始最多 8 字节的小写十六进制签名，供诊断日志输出。
 * @property zipStartOffset 若为 [DetectedArchiveFormat.ZIP_WITH_PREAMBLE]，记录首个本地 ZIP 条目头的字节偏移；否则为 0。
 */
data class ArchiveFileProbe(
    val format: DetectedArchiveFormat,
    val sizeBytes: Long,
    val magicHex: String,
    val zipStartOffset: Long = 0L,
)

/**
 * 归档内容签名探测与跨导入、修复、导出校验共用的 ZIP 目录结构分析工具。
 */
internal object ArchiveFormat {
    /** 单个归档条目或独立备份 JSON 允许读取的最大字节上限（180 MiB）。 */
    internal const val MAX_SINGLE_ENTRY_BYTES = 180L * 1024L * 1024L

    /**
     * 头部探测结果是一个纯文件元数据函数，但历史列表刷新会在同一批文件上重复调用它。
     * 在 Android 的应用沙盒中，反复打开文件的成本远高于读取 512 字节，尤其在低端机上会
     * 造成明显的滚动和导入抖动。缓存只保存很小的不可变结果，并把路径、长度和修改时间纳入
     * 键值。小型可变文件额外绑定前 8 字节，规避粗粒度时间戳下的同长度重写误命中。空文件不入缓存，
     * 避免文件刚创建后又写入内容时命中旧的 EMPTY 结果。
     */
    private data class ProbeCacheKey(
        val path: String,
        val size: Long,
        val lastModified: Long,
        /** First eight bytes, retained so a same-size rewrite cannot reuse a stale format result. */
        val prefixSignature: Long,
    )

    private const val PROBE_CACHE_CAPACITY = 32
    private val probeCache = object : LinkedHashMap<ProbeCacheKey, ArchiveFileProbe>(
        PROBE_CACHE_CAPACITY, 0.75f, true,
    ) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<ProbeCacheKey, ArchiveFileProbe>?): Boolean =
            size > PROBE_CACHE_CAPACITY
    }

    private fun cachedProbe(key: ProbeCacheKey): ArchiveFileProbe? = synchronized(probeCache) { probeCache[key] }

    private fun rememberProbe(key: ProbeCacheKey, probe: ArchiveFileProbe) {
        synchronized(probeCache) { probeCache[key] = probe }
    }

    /** Reused readers for the bounded content-fingerprint path. */
    private data class PrefixReader(
        val size: Long,
        val lastModified: Long,
        val input: FileInputStream,
    )

    private const val PREFIX_READER_CAPACITY = 32
    private val prefixReaders = LinkedHashMap<String, PrefixReader>(PREFIX_READER_CAPACITY, 0.75f, true)

    /**
     * 对本地文件执行一次安全的头部魔数与前导区扫描，识别实际容器类型。
     */
    fun probeArchiveFile(file: File): ArchiveFileProbe {
        // File.length() already returns zero for a missing file. Use one open handle for
        // both format detection and an optional preamble scan, even if the path changes.
        val size = file.length()
        if (size <= 0L) return ArchiveFileProbe(DetectedArchiveFormat.EMPTY, 0L, "")
        // File timestamps can have coarse resolution on Android filesystems. Reuse a bounded
        // reader per path so every probe still validates the first eight bytes without reopening
        // the file on the history-row hot path.
        val prefixSignature = readPrefixSignature(file, size, file.lastModified())
        val key = ProbeCacheKey(file.absolutePath, size, file.lastModified(), prefixSignature)
        cachedProbe(key)?.let { return it }
        val probe = FileInputStream(file).use { input -> probeArchiveHeader(input, size) }
        rememberProbe(key, probe)
        return probe
    }

    /** Read a tiny content fingerprint before consulting the metadata cache.
     * File timestamps can have coarse resolution on Android filesystems, so path, size, and
     * modification time alone can return a stale ZIP result after a same-size rewrite to JSON.
     */
    private fun readPrefixSignature(file: File, size: Long, lastModified: Long): Long = synchronized(prefixReaders) {
        val path = file.absolutePath
        val cached = prefixReaders[path]
        val reader = if (cached == null || cached.size != size || cached.lastModified != lastModified) {
            cached?.input?.close()
            FileInputStream(file).also { input ->
                prefixReaders[path] = PrefixReader(size, lastModified, input)
                while (prefixReaders.size > PREFIX_READER_CAPACITY) {
                    val eldestPath = prefixReaders.entries.first().key
                    prefixReaders.remove(eldestPath)?.input?.close()
                }
            }
        } else {
            cached.input
        }
        reader.channel.position(0L)
        val bytes = ByteArray(8)
        var read = 0
        while (read < bytes.size) {
            val n = reader.read(bytes, read, bytes.size - read)
            if (n <= 0) break
            read += n
        }
        var signature = read.toLong() shl 56
        for (index in 0 until read) {
            signature = signature or ((bytes[index].toLong() and 0xFFL) shl ((7 - index) * 8))
        }
        return signature
    }


    /**
     * 按「二进制魔数 -> 去 BOM 文本首字符签名 -> 前 1 MiB 内嵌 PK 本地头扫描」三级流水线判定文件格式。
     */
    private fun probeArchiveHeader(input: FileInputStream, size: Long): ArchiveFileProbe {
        val head = ByteArray(minOf(size, 512L).toInt())
        var readLen = 0
        while (readLen < head.size) {
            val n = input.read(head, readLen, head.size - readLen)
            if (n <= 0) break
            readLen += n
        }
        if (readLen == 0) return ArchiveFileProbe(DetectedArchiveFormat.EMPTY, 0L, "")
        val magicLen = minOf(readLen, 8)
        val magicHex = buildString(magicLen * 2) {
            for (i in 0 until magicLen) {
                val b = head[i].toInt() and 0xFF
                append("0123456789abcdef"[b ushr 4])
                append("0123456789abcdef"[b and 0x0F])
            }
        }

        // 1. Direct binary magic signatures
        if (readLen >= 4 && head[0] == 0x50.toByte() && head[1] == 0x4B.toByte() &&
            ((head[2] == 0x03.toByte() && head[3] == 0x04.toByte()) ||
                (head[2] == 0x05.toByte() && head[3] == 0x06.toByte()) ||
                (head[2] == 0x07.toByte() && head[3] == 0x08.toByte()))
        ) {
            return ArchiveFileProbe(DetectedArchiveFormat.ZIP, size, magicHex, 0L)
        }
        if (readLen >= 2 && head[0] == 0x1F.toByte() && head[1] == 0x8B.toByte()) {
            return ArchiveFileProbe(DetectedArchiveFormat.GZIP, size, magicHex)
        }
        if (readLen >= 4 && head[0] == 0x52.toByte() && head[1] == 0x61.toByte() &&
            head[2] == 0x72.toByte() && head[3] == 0x21.toByte()
        ) {
            return ArchiveFileProbe(DetectedArchiveFormat.RAR, size, magicHex)
        }
        if (readLen >= 6 && head[0] == 0x37.toByte() && head[1] == 0x7A.toByte() &&
            head[2] == 0xBC.toByte() && head[3] == 0xAF.toByte() &&
            head[4] == 0x27.toByte() && head[5] == 0x1C.toByte()
        ) {
            return ArchiveFileProbe(DetectedArchiveFormat.SEVEN_ZIP, size, magicHex)
        }

        // 2. Text signatures (skip optional UTF-8 BOM EF BB BF and leading whitespace)
        var textIdx = 0
        if (readLen >= 3 && head[0] == 0xEF.toByte() && head[1] == 0xBB.toByte() && head[2] == 0xBF.toByte()) {
            textIdx = 3
        }
        while (textIdx < readLen) {
            val c = head[textIdx].toInt() and 0xFF
            if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) textIdx += 1 else break
        }
        if (textIdx < readLen) {
            val firstByte = head[textIdx].toInt() and 0xFF
            if (firstByte == '{'.code || firstByte == '['.code) {
                return ArchiveFileProbe(DetectedArchiveFormat.JSON, size, magicHex)
            }
            if (firstByte == '<'.code) {
                val snippet = String(head, textIdx, minOf(readLen - textIdx, 64), Charsets.US_ASCII).lowercase(Locale.US)
                if (snippet.startsWith("<!doctype") ||
                    snippet.startsWith("<html") ||
                    snippet.startsWith("<head") ||
                    snippet.startsWith("<body") ||
                    snippet.startsWith("<?xml") ||
                    snippet.startsWith("<error") ||
                    snippet.startsWith("<script")
                ) {
                    return ArchiveFileProbe(DetectedArchiveFormat.HTML_OR_XML, size, magicHex)
                }
            }
        }

        // 3. Scan first 1 MB for embedded PK\x03\x04 local header (preamble / SFX / wrapper prefix)
        val scanLimit = minOf(size, 1024L * 1024L)
        val zipOffset = findZipLocalHeaderOffset(input, head, readLen, scanLimit)
        if (zipOffset >= 0L) {
            return ArchiveFileProbe(
                format = if (zipOffset == 0L) DetectedArchiveFormat.ZIP else DetectedArchiveFormat.ZIP_WITH_PREAMBLE,
                sizeBytes = size,
                magicHex = magicHex,
                zipStartOffset = zipOffset,
            )
        }
        return ArchiveFileProbe(DetectedArchiveFormat.UNKNOWN, size, magicHex)
    }

    /**
     * 在已读头部 [head] 及后续流（上限 [maxScanBytes]）中扫描首个 `PK\x03\x04` 本地文件头偏移；
     * 每次块切换保留末尾 3 字节（carry），避免 4 字节签名跨越缓冲边界漏检。
     */
    private fun findZipLocalHeaderOffset(
        input: FileInputStream, head: ByteArray, readLen: Int, maxScanBytes: Long,
    ): Long {
        var buffer = head
        var valid = readLen
        var position = readLen.toLong()
        while (true) {
            for (i in 0..(valid - 4)) {
                if (buffer[i] == 0x50.toByte() && buffer[i + 1] == 0x4B.toByte() &&
                    buffer[i + 2] == 0x03.toByte() && buffer[i + 3] == 0x04.toByte()
                ) return position - valid + i
            }
            if (position >= maxScanBytes) return -1L
            // A four-byte local header can span either the initial read or a scan block.
            val carry = minOf(3, valid)
            val next = if (buffer === head) ByteArray(32 * 1024) else buffer
            buffer.copyInto(next, 0, valid - carry, valid)
            val limit = minOf((next.size - carry).toLong(), maxScanBytes - position).toInt()
            val n = input.read(next, carry, limit)
            if (n <= 0) return -1L
            buffer = next
            valid = carry + n
            position += n
        }
    }

    /**
     * ZIP 归档目录布局摘要，兼容根目录直铺与外层套单层文件夹（wrapper prefix）两种导出结构。
     *
     * @property prefix 剥离外层公共包装目录后的相对前缀（无包装时为空串，有包装时以 `/` 结尾）。
     * @property sessions `chat_sessions/` 下顶层会话 JSON 文件计数。
     * @property files 剔除目录项与 macOS 元数据文件后的有效文件总数。
     * @property manifest 是否存在 `manifest.json`。
     * @property legacy 旧版 DeepSeek 官方单文件 `conversations.json` 条目引用（若存在）。
     * @property index v3 归档 `chat_session_index.json` 索引条目引用（若存在）。
     */
    internal data class ZipLayout(
        val prefix: String,
        val sessions: Int,
        val files: Int,
        val manifest: Boolean,
        val legacy: ZipEntry?,
        val index: ZipEntry?,
    )

    /** 过滤掉目录项、反斜杠伪目录以及 macOS 打包附带的 `__MACOSX` 与 `.DS_Store` 噪音条目。 */
    private fun isArchiveFile(entry: ZipEntry) =
        !entry.isDirectory && !entry.name.endsWith('\\') && !entry.name.contains("__MACOSX") && !entry.name.endsWith(".DS_Store")

    /** 返回 ZIP 中所有有效业务文件条目的惰性序列。 */
    internal fun files(zip: ZipFile): Sequence<ZipEntry> = zip.entries().asSequence().filter(::isArchiveFile)

    /** 同步单趟扫描整个 [ZipFile] 的布局信息。 */
    internal fun inspectZip(zip: ZipFile): ZipLayout = inspectZip(zip) {}

    /**
     * 面向大包导入的挂起式目录扫描：条目数达 65536 时切入 IO 线程并在遍历中做取消检查与内存背压礼让。
     */
    internal suspend fun inspectImportZip(zip: ZipFile): ZipLayout {
        if (zip.size() < 65_536) return inspectZip(zip)
        return withContext(Dispatchers.IO) {
            val heap = Runtime.getRuntime()
            val pressure = heap.maxMemory() / 2
            inspectZip(zip) {
                ensureActive()
                if (Thread.currentThread().isInterrupted) throw CancellationException("压缩包目录读取被中断")
                // ZipFile can leave a large temporary name table behind. On one core,
                // let the collector run before a burst of ZipEntry allocations fills the heap.
                if (heap.totalMemory() - heap.freeMemory() > pressure) delay(1)
            }
        }
    }

    internal inline fun inspectZip(zip: ZipFile, checkpoint: () -> Unit): ZipLayout {
        val scan = ZipLayoutScan()
        var visited = 0
        for (entry in zip.entries()) {
            if (visited++ % 1024 == 0) checkpoint()
            if (isArchiveFile(entry)) scan.add(entry)
        }
        return scan.result()
    }

    /** 判断规范化相对路径是否为 `chat_sessions/` 下的直接子级 `.json` 会话正文文件（排除 `_files/` 子目录）。 */
    internal fun isSessionPath(name: String) =
        name.startsWith("chat_sessions/") && isSessionBody(name, 0)

    private fun isSessionBody(name: String, offset: Int) =
        name.endsWith(".json") && name.indexOf('/', offset + "chat_sessions/".length) < 0

    /**
     * 单趟同时统计根目录与潜在单层包装目录（nested wrapper）两套候选视图。
     * 即使最后一个条目推翻了公共前缀假设，或顶层目录恰好名为 `chat_sessions/`，也能无回溯选出真实归档根。
     * 遍历期间仅保留 `index` 与 `legacy` 两个关键 [ZipEntry] 引用以维持 O(1) 内存占用。
     */
    internal class ZipLayoutScan {
        private val root = Contents("")
        private var nested: Contents? = null
        private var files = 0

        fun add(entry: ZipEntry) {
            val name = ArchivePath.normalized(entry.name)
            if (files++ == 0) {
                val slash = name.indexOf('/')
                if (slash > 0) nested = Contents(name.substring(0, slash + 1))
            }
            root.add(name, entry)
            val candidate = nested ?: return
            if (!name.startsWith(candidate.prefix)) nested = null
            else candidate.add(name, entry)
        }

        fun result(): ZipLayout {
            val chosen = nested?.takeIf {
                it.prefix != "chat_sessions/" || it.manifest || it.legacy != null || it.hasSessionFolder
            } ?: root
            return ZipLayout(chosen.prefix, chosen.sessions, files, chosen.manifest, chosen.legacy, chosen.index)
        }

        private class Contents(val prefix: String) {
            private val manifestPath = prefix + "manifest.json"
            private val legacyPath = prefix + "conversations.json"
            private val indexPath = prefix + "chat_session_index.json"
            var sessions = 0
            var hasSessionFolder = false
            var manifest = false
            var legacy: ZipEntry? = null
            var index: ZipEntry? = null

            fun add(name: String, entry: ZipEntry) {
                when (name) {
                    manifestPath -> manifest = true
                    legacyPath -> legacy = entry
                    indexPath -> index = entry
                    else -> if (name.startsWith("chat_sessions/", prefix.length)) {
                        hasSessionFolder = true
                        if (isSessionBody(name, prefix.length)) sessions++
                    }
                }
            }
        }
    }
}
