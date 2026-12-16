package com.rankchord.nuwa.nativeapp.service

import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.zip.CRC32
import java.util.zip.CheckedInputStream
import java.util.zip.CheckedOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipException
import java.util.zip.ZipOutputStream

/**
 * A normal ZipOutputStream retains every entry and every name until finish(). For large
 * backups rotate that stream between entries. The JDK still produces every local header,
 * payload, data descriptor and central record. Only the central directory is redirected,
 * rebased and replayed. Small exports never create an extra file.
 */
internal class ArchiveZipWriter private constructor(
    private val out: OutputStream,
    private val cache: File?,
) : Closeable {
    private val sink = ChunkOutput(out)
    private var zip: ZipOutputStream? = ZipOutputStream(sink)
    private var directory: File? = null
    private val checksum = CRC32()
    private val names = ArchivePathRuns()
    private var entries = 0L
    private var base = 0L
    private var batchCount = 0
    private var batchChars = 0

    fun write(entry: ZipEntry, writeBody: (OutputStream) -> Unit) {
        val full = batchCount >= 2048 || batchChars >= 256 * 1024 || sink.written - base >= UINT_MAX
        if (cache != null && full) {
            if (directory == null) directory = File.createTempFile("nuwa-export-", ".part", cache)
            spill()
            zip = ZipOutputStream(sink)
        }
        val active = checkNotNull(zip)
        active.putNextEntry(entry)
        writeBody(active)
        active.closeEntry()
        batchCount++
        batchChars += entry.name.length
        entries++
    }

    /** All entries are closed explicitly, so close() emits just this batch's directory and trailer. */
    private fun spill() {
        val current = checkNotNull(zip)
        zip = null
        val encoded = ByteArrayOutputStream()
        sink.target = encoded
        current.close()
        sink.target = out
        val records = ByteBuffer.wrap(encoded.toByteArray()).order(ByteOrder.LITTLE_ENDIAN)
        val file = checkNotNull(directory)
        val scratch = checkNotNull(cache)
        CheckedOutputStream(FileOutputStream(file, true).buffered(), checksum).use { data ->
            repeat(batchCount) {
                val start = records.position()
                if (records.int != 0x02014b50) throw ZipException("Missing central directory header")
                val nameSize = records.u16(start + 28)
                val extraSize = records.u16(start + 30)
                val endName = start + 46 + nameSize
                val end = endName + extraSize + records.u16(start + 32)
                if (end > records.limit()) throw ZipException("Truncated central directory record")
                names.add(scratch, String(records.array(), start + 46, nameSize, Charsets.UTF_8))
                val relative = records.getInt(start + 42).toLong() and UINT_MAX
                if (relative == UINT_MAX) throw ZipException("Unbounded batch offset")
                val absolute = base + relative
                if (absolute < UINT_MAX) {
                    records.putInt(start + 42, absolute.toInt())
                    data.write(records.array(), start, end - start)
                } else {
                    writeLargeOffset(data, records, start, endName, end, extraSize, absolute)
                }
                records.position(end)
            }
        }
        base = sink.written
        batchCount = 0
        batchChars = 0
    }

    /** The ZIP64 offset follows any ZIP64 size fields in extra field 0x0001. */
    private fun writeLargeOffset(
        data: OutputStream, records: ByteBuffer, start: Int, endName: Int,
        end: Int, extra: Int, offset: Long,
    ) {
        val largeSizes = (if (records.getInt(start + 20) == -1) 8 else 0) +
            (if (records.getInt(start + 24) == -1) 8 else 0)
        if (largeSizes > 0 && (extra < 4 + largeSizes ||
                records.u16(endName) != 1 || records.u16(endName + 2) != largeSizes)) {
            throw ZipException("Unexpected ZIP64 size fields")
        }
        val addition = if (largeSizes > 0) 8 else 12
        if (end - start + addition > USHORT_MAX) throw ZipException("Oversized ZIP64 directory record")
        // ZIP specification version 4.5, keeping the host OS byte.
        records.put(start + 4, 45)
        records.put(start + 6, 45)
        records.putShort(start + 30, (extra + addition).toShort())
        records.putInt(start + 42, -1)
        data.write(records.array(), start, endName - start)
        val tag = ByteBuffer.allocate(12 + largeSizes).order(ByteOrder.LITTLE_ENDIAN)
        tag.putShort(1).putShort((largeSizes + 8).toShort())
        if (largeSizes > 0) tag.put(records.array(), endName + 4, largeSizes)
        data.write(tag.putLong(offset).array())
        val rest = if (largeSizes == 0) endName else endName + 4 + largeSizes
        data.write(records.array(), rest, end - rest)
    }

    private fun finish() {
        val file = directory
        if (file == null) {
            val active = checkNotNull(zip)
            zip = null
            active.close()
            return
        }
        spill()
        names.verify()
        val crc = CRC32()
        val size = CheckedInputStream(file.inputStream().buffered(), crc).use { it.copyTo(out, 32 * 1024) }
        if (crc.value != checksum.value) throw IOException("导出目录缓存损坏")
        // ZIP64 EOCD (56) and locator (20) precede the classic EOCD (22).
        val tail = ByteBuffer.allocate(98).order(ByteOrder.LITTLE_ENDIAN)
        if (entries >= USHORT_MAX || size >= UINT_MAX || base >= UINT_MAX) {
            tail.putInt(0x06064b50).putLong(44).putShort(45).putShort(45)
            tail.putInt(0).putInt(0).putLong(entries).putLong(entries).putLong(size).putLong(base)
            tail.putInt(0x07064b50).putInt(0).putLong(base + size).putInt(1)
        }
        val count = minOf(entries, USHORT_MAX.toLong()).toShort()
        tail.putInt(0x06054b50).putShort(0).putShort(0).putShort(count).putShort(count)
        tail.putInt(minOf(size, UINT_MAX).toInt()).putInt(minOf(base, UINT_MAX).toInt()).putShort(0)
        out.write(tail.array(), 0, tail.position())
    }

    override fun close() {
        // After cancellation or a failed write the JDK may still try to emit a directory.
        sink.target = null
        try {
            names.use { zip?.close() }
        } finally {
            directory?.let { if (!it.delete() && it.exists()) throw IOException("导出目录缓存清理失败") }
        }
    }

    private class ChunkOutput(private val out: OutputStream) : OutputStream() {
        var target: OutputStream? = out
        var written = 0L
        override fun write(b: Int) {
            target?.write(b)
            if (target === out) written++
        }
        override fun write(bytes: ByteArray, offset: Int, length: Int) {
            target?.write(bytes, offset, length)
            if (target === out) written += length
        }
    }

    companion object {
        private const val UINT_MAX = 0xffffffffL
        private const val USHORT_MAX = 0xffff
        private fun ByteBuffer.u16(at: Int): Int = getShort(at).toInt() and USHORT_MAX

        fun <T> writeTo(output: OutputStream, cache: File?, body: (ArchiveZipWriter) -> T): T =
            BufferedOutputStream(output, 32 * 1024).use { buffered ->
                ArchiveZipWriter(buffered, cache).use { writer ->
                    val result = body(writer)
                    writer.finish()
                    result
                }
            }
    }
}
