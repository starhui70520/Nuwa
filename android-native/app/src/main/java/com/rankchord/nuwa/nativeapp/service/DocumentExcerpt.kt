package com.rankchord.nuwa.nativeapp.service

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.Charset

/** Limits apply to bytes read and to characters emitted. Neither limit removes the
 * ending of a text attachment. Decoding is strict at every non-truncated boundary.
 */
internal object DocumentExcerpt {
    private const val MARKER = "\n...[已截断，中间内容已省略]...\n"

    fun fit(value: String, cap: Int): String {
        if (cap <= 0) return ""
        if (value.length <= cap) return value
        val marker = if (cap >= MARKER.length + 8) MARKER else if (cap >= 3) "…" else ""
        val remaining = cap - marker.length
        var left = (remaining * 7L / 10).toInt()
        var right = value.length - (remaining - left)
        if (left > 0 && value[left - 1].isHighSurrogate()) left--
        if (right < value.length && value[right].isLowSurrogate()) right++
        return value.substring(0, left) + marker + value.substring(right)
    }

    fun read(file: File, byteCap: Int, charCap: Int, knownText: Boolean): String? {
        if (byteCap < 8 || charCap <= 0) return null
        return try {
            RandomAccessFile(file, "r").use { source ->
                val length = source.length()
                val sliced = length > byteCap
                if (length <= 0 || sliced && !knownText) return null
                val headLength = if (sliced) (byteCap * 7L / 10).toInt() else length.toInt()
                val head = ByteArray(headLength).also(source::readFully)
                val tail = if (sliced) ByteArray(byteCap - headLength).also {
                    source.seek(length - it.size)
                    source.readFully(it)
                } else null
                decode(head, tail, length, knownText)?.trim()?.takeIf { it.isNotEmpty() }
                    ?.let { fit(it, charCap) }
            }
        } catch (_: IOException) {
            null
        }
    }

    private fun decode(head: ByteArray, tail: ByteArray?, size: Long, known: Boolean): String? {
        val bom = if (head.size >= 2) (head[0].toInt() and 255) * 256 + (head[1].toInt() and 255) else -1
        val utf8Bom = bom == 0xefbb && head.size > 2 && head[2] == 0xbf.toByte()
        val utf16 = when (bom) {
            0xfffe -> Charsets.UTF_16LE
            0xfeff -> Charsets.UTF_16BE
            else -> if (known && !utf8Bom && size % 2L == 0L) guessUtf16(head) else null
        }
        val offset = when {
            utf8Bom -> 3
            bom == 0xfffe || bom == 0xfeff -> 2
            else -> 0
        }
        if (utf16 == null && (0.toByte() in head || tail != null && 0.toByte() in tail)) return null
        if (utf16 != null && size % 2L != 0L) return null

        fun attempt(charset: Charset): String? {
            val left = decodeSlice(head, offset, charset, tail == null) ?: return null
            if (tail == null) return left
            // Skip only incomplete code units at the left boundary of a tail.
            val right = when {
                charset == Charsets.UTF_8 -> {
                    var start = 0
                    while (start < minOf(3, tail.size) && tail[start].toInt() and 0xc0 == 0x80) start++
                    decodeSlice(tail, start, charset, true)
                }
                utf16 != null -> {
                    val start = tail.size % 2
                    val unit = ByteBuffer.wrap(tail, start, tail.size - start)
                    if (utf16 == Charsets.UTF_16LE) unit.order(java.nio.ByteOrder.LITTLE_ENDIAN)
                    val skip = if (unit.remaining() >= 2 && unit.char.isLowSurrogate()) 2 else 0
                    decodeSlice(tail, start + skip, charset, true)
                }
                else -> decodeSlice(tail, 0, charset, true) ?: decodeSlice(tail, 1, charset, true)
            } ?: return null
            return left + MARKER + right
        }
        val text = if (utf16 != null) attempt(utf16) else {
            attempt(Charsets.UTF_8) ?: if (known && !utf8Bom) attempt(Charset.forName("GBK")) else null
        }
        return text?.takeUnless { s -> s.any { it < ' ' && it !in "\t\n\r\u000c" } }
    }

    private fun decodeSlice(bytes: ByteArray, start: Int, charset: Charset, complete: Boolean): String? {
        val input = ByteBuffer.wrap(bytes, start, bytes.size - start)
        val out = CharBuffer.allocate(bytes.size)
        val status = charset.newDecoder().decode(input, out, complete)
        if (status.isError || status.isOverflow || complete && input.hasRemaining()) return null
        out.flip()
        return out.toString()
    }

    // No inference for ambiguous BOM-less CJK. Require a pattern of aligned ASCII.
    private fun guessUtf16(sample: ByteArray): Charset? {
        var little = 0
        var big = 0
        for (i in 0 until minOf(sample.size / 2, 2048)) {
            val a = sample[2 * i].toInt()
            val b = sample[2 * i + 1].toInt()
            if (a == 0 && b == 0) return null
            if (a == 0 && b in 9..126) big++
            if (b == 0 && a in 9..126) little++
        }
        return when {
            little >= 2 && big == 0 -> Charsets.UTF_16LE
            big >= 2 && little == 0 -> Charsets.UTF_16BE
            else -> null
        }
    }
}
