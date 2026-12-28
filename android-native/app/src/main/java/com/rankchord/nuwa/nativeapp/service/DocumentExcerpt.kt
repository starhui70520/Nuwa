package com.rankchord.nuwa.nativeapp.service

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.Charset

/**
 * 模块职责：面向提示词内联与上下文压缩摘要的有界头尾双窗口文本摘录读取器（支持 UTF-8 / UTF-16LE / UTF-16BE / GBK）。
 * 调用链与依赖：由 [AttachmentStore.readInlineTextFile]、[AttachmentStore.readTextForCompaction] 及 [AttachmentStore.extractDocxPlainText] 调用。
 * 核心约束与容错边界：
 * 1. 前 70% + 后 30% 保尾策略：无论是磁盘字节级切片（[read]）还是字符级裁剪（[fit]），均保留前 70% 与末尾 30% 并插入显式省略标记，确保日志文件尾部报错或文档结论不丢失。
 * 2. 严格边界对齐：字符裁剪自动避开 UTF-16 代理对（Surrogate Pair）中间裂口；磁盘尾部字节窗口自动跳过左边界残缺的 UTF-8 续字节或 UTF-16 低代理项，非截断边界处一律严格解码。
 * 3. 二进制防误判：非 UTF-16 文件凡含 `0x00` 字节或解码后含非法控制字符一律返回 `null`，且未知扩展名文件禁止在超出 `byteCap` 时强行切片读取。
 */
internal object DocumentExcerpt {
    private const val UTF16_MIN_COMMON_RATIO_PERCENT = 85
    private const val MARKER = "\n...[已截断，中间内容已省略]...\n"

    /**
     * 将字符串 [value] 按前 70% + 省略标记 + 后 30% 裁剪至不超过 [cap] 个 `Char`，自动保护 Emoji/生僻字 UTF-16 代理对完整性。
     */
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

    /**
     * 从本地文件 [file] 读取最多 [byteCap] 字节（超限时按 7:3 寻址读取首尾切片）并严格解码为最多 [charCap] 字符的纯文本；若疑似二进制或解码失败返回 `null`。
     */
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

    /** 检测 BOM 或对齐字符特征，依次尝试 UTF-16、UTF-8 与（仅限已知无 BOM 文本扩展名）GB18030/GBK 解码并拦截二进制魔数与非法控制字符。 */
    private fun decode(head: ByteArray, tail: ByteArray?, size: Long, known: Boolean): String? {
        if (hasBinaryMagic(head)) return null
        val bom = if (head.size >= 2) (head[0].toInt() and 255) * 256 + (head[1].toInt() and 255) else -1
        val utf32LeBom = head.size >= 4 && bom == 0xfffe && head[2].toInt() == 0 && head[3].toInt() == 0
        val utf32BeBom = head.size >= 4 && bom == 0x0000 && (head[2].toInt() and 255) == 0xfe && (head[3].toInt() and 255) == 0xff
        if (utf32LeBom || utf32BeBom) {
            if (size % 4L != 0L) return null
            val charset = runCatching { Charset.forName(if (utf32LeBom) "UTF-32LE" else "UTF-32BE") }.getOrNull() ?: return null
            val left = decodeSlice(head, 4, charset, tail == null) ?: return null
            val combined = if (tail == null) left else {
                val start = tail.size % 4
                val right = decodeSlice(tail, start, charset, true) ?: return null
                left + MARKER + right
            }
            return combined.takeUnless { s -> s.any { it < ' ' && it !in "\t\n\r\u000c" } }
        }
        val utf8Bom = bom == 0xefbb && head.size > 2 && head[2] == 0xbf.toByte()
        val hasNul = 0.toByte() in head || (tail != null && 0.toByte() in tail)
        val bomUtf16 = when (bom) {
            0xfffe -> Charsets.UTF_16LE
            0xfeff -> Charsets.UTF_16BE
            else -> null
        }
        val offset = when {
            utf8Bom -> 3
            bomUtf16 != null -> 2
            else -> 0
        }
        if (bomUtf16 != null && size % 2L != 0L) return null

        fun attempt(charset: Charset, isUtf16: Boolean): String? {
            val left = decodeSlice(head, offset, charset, tail == null) ?: return null
            if (tail == null) return left
            // Skip only incomplete code units at the left boundary of a tail.
            val right = when {
                charset == Charsets.UTF_8 -> {
                    var start = 0
                    while (start < minOf(3, tail.size) && tail[start].toInt() and 0xc0 == 0x80) start++
                    decodeSlice(tail, start, charset, true)
                }
                isUtf16 -> {
                    val start = tail.size % 2
                    val unit = ByteBuffer.wrap(tail, start, tail.size - start)
                    if (charset == Charsets.UTF_16LE) unit.order(java.nio.ByteOrder.LITTLE_ENDIAN)
                    val skip = if (unit.remaining() >= 2 && unit.char.isLowSurrogate()) 2 else 0
                    decodeSlice(tail, start + skip, charset, true)
                }
                else -> decodeSlice(tail, 0, charset, true) ?: decodeSlice(tail, 1, charset, true)
            } ?: return null
            return left + MARKER + right
        }

        fun validControls(value: String?): String? =
            value?.takeUnless { s -> s.any { it < ' ' && it !in "\t\n\r\u000c" } }

        if (bomUtf16 != null) {
            return validControls(attempt(bomUtf16, isUtf16 = true))
        }
        if (!hasNul) {
            validControls(attempt(Charsets.UTF_8, isUtf16 = false))?.let { return it }
            if (known && !utf8Bom) {
                val gb = gbkFamilyCharset()
                validControls(attempt(gb, isUtf16 = false))?.let { return it }
            }
        }
        if (known && !utf8Bom && size % 2L == 0L) {
            val guessed = detectUtf16WithoutBom(head)
            if (guessed != null) {
                return validControls(attempt(guessed, isUtf16 = true))
            }
        }
        return null
    }

    internal fun gbkFamilyCharset(): Charset =
        if (Charset.isSupported("GB18030")) Charset.forName("GB18030") else Charset.forName("GBK")

    internal fun hasBinaryMagic(bytes: ByteArray): Boolean {
        if (bytes.size >= 5 &&
            bytes[0] == '%'.code.toByte() && bytes[1] == 'P'.code.toByte() &&
            bytes[2] == 'D'.code.toByte() && bytes[3] == 'F'.code.toByte() && bytes[4] == '-'.code.toByte()
        ) return true
        if (bytes.size >= 4 &&
            bytes[0] == 'P'.code.toByte() && bytes[1] == 'K'.code.toByte() &&
            ((bytes[2].toInt() == 3 && bytes[3].toInt() == 4) ||
                (bytes[2].toInt() == 5 && bytes[3].toInt() == 6) ||
                (bytes[2].toInt() == 7 && bytes[3].toInt() == 8))
        ) return true
        if (bytes.size >= 8 &&
            (bytes[0].toInt() and 0xff) == 0xD0 && (bytes[1].toInt() and 0xff) == 0xCF &&
            (bytes[2].toInt() and 0xff) == 0x11 && (bytes[3].toInt() and 0xff) == 0xE0 &&
            (bytes[4].toInt() and 0xff) == 0xA1 && (bytes[5].toInt() and 0xff) == 0xB1 &&
            (bytes[6].toInt() and 0xff) == 0x1A && (bytes[7].toInt() and 0xff) == 0xE1
        ) return true
        if (bytes.size >= 8 &&
            (bytes[0].toInt() and 0xff) == 0x89 && bytes[1] == 'P'.code.toByte() &&
            bytes[2] == 'N'.code.toByte() && bytes[3] == 'G'.code.toByte() &&
            bytes[4].toInt() == 0x0D && bytes[5].toInt() == 0x0A &&
            bytes[6].toInt() == 0x1A && bytes[7].toInt() == 0x0A
        ) return true
        if (bytes.size >= 3 &&
            (bytes[0].toInt() and 0xff) == 0xFF && (bytes[1].toInt() and 0xff) == 0xD8 &&
            (bytes[2].toInt() and 0xff) == 0xFF
        ) return true
        if (bytes.size >= 6 &&
            bytes[0] == 'G'.code.toByte() && bytes[1] == 'I'.code.toByte() && bytes[2] == 'F'.code.toByte() &&
            bytes[3] == '8'.code.toByte() && (bytes[4] == '7'.code.toByte() || bytes[4] == '9'.code.toByte()) &&
            bytes[5] == 'a'.code.toByte()
        ) return true
        if (bytes.size >= 12 &&
            bytes[0] == 'R'.code.toByte() && bytes[1] == 'I'.code.toByte() &&
            bytes[2] == 'F'.code.toByte() && bytes[3] == 'F'.code.toByte() &&
            ((bytes[8] == 'W'.code.toByte() && bytes[9] == 'E'.code.toByte() && bytes[10] == 'B'.code.toByte() && bytes[11] == 'P'.code.toByte()) ||
                (bytes[8] == 'W'.code.toByte() && bytes[9] == 'A'.code.toByte() && bytes[10] == 'V'.code.toByte() && bytes[11] == 'E'.code.toByte()) ||
                (bytes[8] == 'A'.code.toByte() && bytes[9] == 'V'.code.toByte() && bytes[10] == 'I'.code.toByte() && bytes[11] == ' '.code.toByte()))
        ) return true
        if (bytes.size >= 6 &&
            bytes[0] == 'R'.code.toByte() && bytes[1] == 'a'.code.toByte() &&
            bytes[2] == 'r'.code.toByte() && bytes[3] == '!'.code.toByte() &&
            bytes[4].toInt() == 0x1A && bytes[5].toInt() == 0x07
        ) return true
        if (bytes.size >= 6 &&
            (bytes[0].toInt() and 0xff) == 0x37 && (bytes[1].toInt() and 0xff) == 0x7A &&
            (bytes[2].toInt() and 0xff) == 0xBC && (bytes[3].toInt() and 0xff) == 0xAF &&
            (bytes[4].toInt() and 0xff) == 0x27 && (bytes[5].toInt() and 0xff) == 0x1C
        ) return true
        if (bytes.size >= 3 &&
            (bytes[0].toInt() and 0xff) == 0x1F && (bytes[1].toInt() and 0xff) == 0x8B &&
            (bytes[2].toInt() and 0xff) == 0x08
        ) return true
        if (bytes.size >= 6 &&
            (bytes[0].toInt() and 0xff) == 0xFD && (bytes[1].toInt() and 0xff) == 0x37 &&
            (bytes[2].toInt() and 0xff) == 0x7A && (bytes[3].toInt() and 0xff) == 0x58 &&
            (bytes[4].toInt() and 0xff) == 0x5A && bytes[5].toInt() == 0x00
        ) return true
        if (bytes.size >= 4 &&
            (bytes[0].toInt() and 0xff) == 0x28 && (bytes[1].toInt() and 0xff) == 0xB5 &&
            (bytes[2].toInt() and 0xff) == 0x2F && (bytes[3].toInt() and 0xff) == 0xFD
        ) return true
        if (bytes.size >= 4 &&
            (bytes[0].toInt() and 0xff) == 0x7F && bytes[1] == 'E'.code.toByte() &&
            bytes[2] == 'L'.code.toByte() && bytes[3] == 'F'.code.toByte()
        ) return true
        if (bytes.size >= 16 &&
            bytes[0] == 'S'.code.toByte() && bytes[1] == 'Q'.code.toByte() &&
            bytes[2] == 'L'.code.toByte() && bytes[3] == 'i'.code.toByte() &&
            bytes[4] == 't'.code.toByte() && bytes[5] == 'e'.code.toByte() && bytes[15].toInt() == 0
        ) return true
        if (bytes.size >= 12 &&
            bytes[4] == 'f'.code.toByte() && bytes[5] == 't'.code.toByte() &&
            bytes[6] == 'y'.code.toByte() && bytes[7] == 'p'.code.toByte()
        ) return true
        if (bytes.size >= 14 &&
            bytes[0] == 'B'.code.toByte() && bytes[1] == 'M'.code.toByte() &&
            bytes[6].toInt() == 0 && bytes[7].toInt() == 0 && bytes[8].toInt() == 0 && bytes[9].toInt() == 0
        ) return true
        if (bytes.size >= 4 &&
            (((bytes[0].toInt() and 0xff) == 0x49 && (bytes[1].toInt() and 0xff) == 0x49 && (bytes[2].toInt() and 0xff) == 0x2A && bytes[3].toInt() == 0x00) ||
                ((bytes[0].toInt() and 0xff) == 0x4D && (bytes[1].toInt() and 0xff) == 0x4D && bytes[2].toInt() == 0x00 && (bytes[3].toInt() and 0xff) == 0x2A))
        ) return true
        return false
    }

    private fun decodeSlice(bytes: ByteArray, start: Int, charset: Charset, complete: Boolean): String? {
        val input = ByteBuffer.wrap(bytes, start, bytes.size - start)
        val out = CharBuffer.allocate(bytes.size)
        val status = charset.newDecoder().decode(input, out, complete)
        if (status.isError || status.isOverflow || complete && input.hasRemaining()) return null
        out.flip()
        return out.toString()
    }

    private data class Utf16Score(val alignedAscii: Int, val commonRatioPct: Int, val weightedScore: Int)

    /**
     * 面向中英文混合与纯中文文档的无 BOM UTF-16LE / UTF-16BE 探测：
     * 严格排除二进制魔数、带少量偶发 NUL 的合法 UTF-8（防 ASCII 双字节撞入 CJK 区间）、孤立代理项、非法控制符及 PUA 区域，
     * 并兼容低字节为 `0x00` 的常见汉字（如 `'一'` U+4E00 在 LE 下编码为 `00 4E`）。
     */
    internal fun detectUtf16WithoutBom(sample: ByteArray): Charset? {
        val sampleLen = minOf(sample.size, 4096) and 1.inv()
        if (sampleLen < 4 || hasBinaryMagic(sample)) return null
        // Guard: if sample is clean UTF-8 with at most 1% stray NUL bytes (e.g. ASCII log with one NUL),
        // never misclassify lowercase ASCII pairs (0x6161..0x7A7A) as UTF-16 CJK.
        var nulCount = 0
        for (i in 0 until sampleLen) if (sample[i].toInt() == 0) nulCount++
        if (nulCount > 0 && nulCount * 100 <= sampleLen) {
            val stripped = ByteArray(sampleLen - nulCount)
            var w = 0
            for (i in 0 until sampleLen) if (sample[i].toInt() != 0) stripped[w++] = sample[i]
            val utf8 = decodeSlice(stripped, 0, Charsets.UTF_8, sampleLen == sample.size)
            if (utf8 != null && utf8.none { it < ' ' && it !in "\t\n\r\u000c" }) return null
        }

        val le = scoreUtf16(sample, sampleLen, littleEndian = true)
        val be = scoreUtf16(sample, sampleLen, littleEndian = false)
        return when {
            le == null && be == null -> null
            le != null && be == null -> Charsets.UTF_16LE
            be != null && le == null -> Charsets.UTF_16BE
            else -> {
                val l = le!!
                val b = be!!
                when {
                    (l.alignedAscii >= 2 || b.alignedAscii >= 2) && l.alignedAscii != b.alignedAscii ->
                        if (l.alignedAscii > b.alignedAscii) Charsets.UTF_16LE else Charsets.UTF_16BE
                    l.weightedScore * 100 >= b.weightedScore * 115 -> Charsets.UTF_16LE
                    b.weightedScore * 100 >= l.weightedScore * 115 -> Charsets.UTF_16BE
                    else -> null
                }
            }
        }
    }

    private fun scoreUtf16(sample: ByteArray, sampleLen: Int, littleEndian: Boolean): Utf16Score? {
        val pairs = sampleLen / 2
        var totalUnits = 0
        var alignedAscii = 0
        var cjkCommon = 0
        var latinCommon = 0
        var validSurrogates = 0
        var pua = 0
        var i = 0
        while (i < pairs) {
            val a = sample[2 * i].toInt() and 0xff
            val b = sample[2 * i + 1].toInt() and 0xff
            val unit = if (littleEndian) (a or (b shl 8)) else ((a shl 8) or b)
            if (unit == 0x0000 || unit == 0xFFFE || unit == 0xFFFF) return null
            if (unit in 0xD800..0xDBFF) {
                if (i + 1 >= pairs) break
                val na = sample[2 * (i + 1)].toInt() and 0xff
                val nb = sample[2 * (i + 1) + 1].toInt() and 0xff
                val low = if (littleEndian) (na or (nb shl 8)) else ((na shl 8) or nb)
                if (low !in 0xDC00..0xDFFF) return null
                totalUnits++
                validSurrogates++
                i += 2
                continue
            }
            if (unit in 0xDC00..0xDFFF) return null
            if ((unit < 0x20 && unit != 0x09 && unit != 0x0A && unit != 0x0D && unit != 0x0C) || unit in 0x7F..0x9F) {
                return null
            }
            totalUnits++
            when {
                unit in 0xE000..0xF8FF -> pua++
                unit in 0x20..0x7E || unit == 0x09 || unit == 0x0A || unit == 0x0D -> alignedAscii++
                unit in 0x4E00..0x9FFF || unit in 0x3400..0x4DBF || unit in 0x3000..0x303F ||
                    unit in 0xFF01..0xFF60 || unit in 0xFFE0..0xFFEE || unit in 0x2010..0x203B ||
                    unit in 0x3040..0x30FF || unit in 0xAC00..0xD7AF -> cjkCommon++
                unit in 0x00A0..0x024F -> latinCommon++
            }
            i++
        }
        if (totalUnits < 2 || pua * 50 > totalUnits) return null
        val common = alignedAscii + cjkCommon + latinCommon + validSurrogates
        val ratioPct = common * 100 / totalUnits
        if (ratioPct < UTF16_MIN_COMMON_RATIO_PERCENT) return null
        val weighted = alignedAscii * 3 + cjkCommon * 2 + latinCommon * 2 + validSurrogates * 2
        return Utf16Score(alignedAscii, ratioPct, weighted)
    }
}
