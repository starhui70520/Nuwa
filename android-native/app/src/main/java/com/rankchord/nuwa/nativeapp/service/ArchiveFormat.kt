package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.util.Locale
import java.util.concurrent.CancellationException
import java.util.zip.ZipEntry
import java.util.zip.ZipFile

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

data class ArchiveFileProbe(
    val format: DetectedArchiveFormat,
    val sizeBytes: Long,
    val magicHex: String,
    val zipStartOffset: Long = 0L,
)

/** Content signatures and archive-wide entry layout shared by import, repair and verification. */
internal object ArchiveFormat {
    internal const val MAX_SINGLE_ENTRY_BYTES = 180L * 1024L * 1024L

    fun probeArchiveFile(file: File): ArchiveFileProbe {
        // File.length() already returns zero for a missing file. Use one open handle for
        // both format detection and an optional preamble scan, even if the path changes.
        val size = file.length()
        if (size <= 0L) return ArchiveFileProbe(DetectedArchiveFormat.EMPTY, 0L, "")
        return FileInputStream(file).use { input -> probeArchiveHeader(input, size) }
    }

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

    internal data class ZipLayout(
        val prefix: String,
        val sessions: Int,
        val files: Int,
        val manifest: Boolean,
        val legacy: ZipEntry?,
        val index: ZipEntry?,
    )

    private fun isArchiveFile(entry: ZipEntry) =
        !entry.isDirectory && !entry.name.endsWith('\\') && !entry.name.contains("__MACOSX") && !entry.name.endsWith(".DS_Store")

    internal fun files(zip: ZipFile): Sequence<ZipEntry> = zip.entries().asSequence().filter(::isArchiveFile)

    internal fun inspectZip(zip: ZipFile): ZipLayout = inspectZip(zip) {}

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

    internal fun isSessionPath(name: String) =
        name.startsWith("chat_sessions/") && isSessionBody(name, 0)

    private fun isSessionBody(name: String, offset: Int) =
        name.endsWith(".json") && name.indexOf('/', offset + "chat_sessions/".length) < 0

    /**
     * Count both possible roots in one pass. A final entry can still disprove a
     * common wrapper, or identify a wrapper which is itself named chat_sessions.
     * Only the index and legacy JSON need to survive the iteration.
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
