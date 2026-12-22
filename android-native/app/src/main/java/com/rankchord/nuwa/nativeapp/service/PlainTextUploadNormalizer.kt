package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.io.File
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction

/**
 * 模块职责：当上游 `/v1/files` 因编码/控制字符问题返回 `unsupported_file_type` 时，对经严格验证的纯文本本地文件执行一次性内存级 UTF-8 归一化（绝不改写本地磁盘原件）。
 * 调用链与依赖：仅由 [com.rankchord.nuwa.nativeapp.network.AiStreamClient.uploadFile] 在收到单文件 `UnsupportedFileType` 拒收后按需触发；复用 [DocumentExcerpt.hasBinaryMagic] 与 [DocumentExcerpt.detectUtf16WithoutBom]。
 * 核心约束与容错边界：
 * 1. 仅限明确属于纯文本候选（已知文本扩展名或文本类 MIME 且非 Office/二进制格式）且体积不超过 16 MiB 的文件，严禁对伪装成 `.txt` 的二进制压缩包、PDF、图片或随机字节做猜测性转码。
 * 2. 支持 UTF-32 BOM、UTF-16 BOM（含单字节奇尾容错）、无 BOM 中英文 UTF-16LE/BE、GB18030/GBK，以及含极少量偶发 NUL/损坏字节的 UTF-8 文本；解码后必须通过可读文本比例与控制字符阈值复核。
 * 3. 永不修改用户保存在磁盘上的原文件，且若归一化产物与原始字节及 `text/plain` 类型完全一致则返回 `null`，避免无意义重复请求。
 */
internal object PlainTextUploadNormalizer {
    internal const val MAX_NORMALIZE_BYTES = 16L * 1024L * 1024L

    fun normalizeToUtf8(file: File, attachment: FileAttachment): ByteArray? {
        if (attachment.isImage) return null
        if (!AttachmentStore.isPlainTextUploadCandidate(attachment.name, attachment.mimeType)) return null
        val size = file.length()
        if (size <= 0L || size > MAX_NORMALIZE_BYTES) return null
        val raw = runCatching { file.readBytes() }.getOrNull() ?: return null
        return normalizeBytes(raw, attachment.name, attachment.mimeType)
    }

    internal fun normalizeBytes(raw: ByteArray, fileName: String, mimeType: String): ByteArray? {
        if (raw.isEmpty() || raw.size > MAX_NORMALIZE_BYTES) return null
        if (!AttachmentStore.isPlainTextUploadCandidate(fileName, mimeType)) return null
        if (DocumentExcerpt.hasBinaryMagic(raw)) return null

        val decoded = decodePlainText(raw) ?: return null
        val sanitized = sanitizeAndVerifyText(decoded) ?: return null
        val normalized = sanitized.toByteArray(Charsets.UTF_8)
        if (normalized.isEmpty()) return null
        val baseMime = mimeType.substringBefore(';').trim().lowercase()
        if (normalized.contentEquals(raw) && baseMime == "text/plain") return null
        return normalized
    }

    private fun decodePlainText(raw: ByteArray): String? {
        // 1. Explicit BOM checks (4-byte UTF-32 before 2-byte UTF-16)
        if (raw.size >= 4) {
            val b0 = raw[0].toInt() and 0xff
            val b1 = raw[1].toInt() and 0xff
            val b2 = raw[2].toInt() and 0xff
            val b3 = raw[3].toInt() and 0xff
            if (b0 == 0xFF && b1 == 0xFE && b2 == 0x00 && b3 == 0x00) {
                return decodeBomMultiByte(raw, 4, 4, "UTF-32LE")
            }
            if (b0 == 0x00 && b1 == 0x00 && b2 == 0xFE && b3 == 0xFF) {
                return decodeBomMultiByte(raw, 4, 4, "UTF-32BE")
            }
        }
        if (raw.size >= 2) {
            val b0 = raw[0].toInt() and 0xff
            val b1 = raw[1].toInt() and 0xff
            if (b0 == 0xFF && b1 == 0xFE) {
                return decodeBomMultiByte(raw, 2, 2, "UTF-16LE")
            }
            if (b0 == 0xFE && b1 == 0xFF) {
                return decodeBomMultiByte(raw, 2, 2, "UTF-16BE")
            }
        }
        val hasUtf8Bom = raw.size >= 3 &&
            (raw[0].toInt() and 0xff) == 0xEF &&
            (raw[1].toInt() and 0xff) == 0xBB &&
            (raw[2].toInt() and 0xff) == 0xBF
        val bodyOffset = if (hasUtf8Bom) 3 else 0
        if (bodyOffset >= raw.size) return null

        val nulCount = raw.count { it.toInt() == 0 }
        // 2. BOM-less UTF-16LE / UTF-16BE (prefer before NUL-stripping when NUL bytes exist)
        if (!hasUtf8Bom && raw.size >= 4) {
            val evenLen = raw.size and 1.inv()
            val probe = if (raw.size % 2 == 0) raw else raw.copyOf(evenLen)
            if (nulCount > 0) {
                DocumentExcerpt.detectUtf16WithoutBom(probe)?.let { charset ->
                    decodeStrict(probe, 0, probe.size, charset)?.let { return it }
                    decodeLossy(probe, 0, probe.size, charset)?.let { return it }
                }
            }
        }

        // 3. Clean strict UTF-8 / GB18030 (when no NUL bytes or <= 1% stray NUL bytes)
        val working = if (nulCount == 0) {
            if (bodyOffset == 0) raw else raw.copyOfRange(bodyOffset, raw.size)
        } else if (nulCount * 100 <= raw.size && raw.size >= 16) {
            stripNulBytes(raw, bodyOffset)
        } else {
            return null
        }
        if (working.isEmpty()) return null

        decodeStrict(working, 0, working.size, Charsets.UTF_8)?.takeIf(::passesControlCheck)?.let { return it }
        val utf8Lossy = decodeLossy(working, 0, working.size, Charsets.UTF_8)
        if (hasUtf8Bom) return utf8Lossy
        if (utf8Lossy != null && isNearValidMultibyteUtf8(working, utf8Lossy)) return utf8Lossy

        val gbCharset = DocumentExcerpt.gbkFamilyCharset()
        decodeStrict(working, 0, working.size, gbCharset)?.takeIf(::passesControlCheck)?.let { return it }
        // Pure-CJK BOM-less UTF-16 with zero NUL bytes (failed both clean UTF-8 and clean GB18030)
        if (nulCount == 0 && raw.size >= 4 && raw.size % 2 == 0) {
            DocumentExcerpt.detectUtf16WithoutBom(raw)?.let { charset ->
                decodeStrict(raw, 0, raw.size, charset)?.let { return it }
            }
        }

        // 4. Controlled lossy fallback for slightly corrupted UTF-8 / GB18030 text files
        val gbLossy = decodeLossy(working, 0, working.size, gbCharset)
        if (utf8Lossy == null) return gbLossy
        if (gbLossy == null) return utf8Lossy
        val utf8Bad = utf8Lossy.count { it == '\uFFFD' }
        val gbBad = gbLossy.count { it == '\uFFFD' }
        return if (gbBad < utf8Bad) gbLossy else utf8Lossy
    }

    private fun passesControlCheck(text: String): Boolean {
        if (text.isEmpty()) return false
        var bad = 0
        for (i in text.indices) {
            val code = text[i].code
            if ((code < 0x20 && code != 0x09 && code != 0x0A && code != 0x0D && code != 0x0C) ||
                code == 0x7F || code in 0x80..0x9F
            ) {
                bad += 1
            }
        }
        return bad * 100 <= text.length
    }

    private fun isNearValidMultibyteUtf8(raw: ByteArray, utf8Lossy: String): Boolean {
        if (utf8Lossy.length < 32 || !passesControlCheck(utf8Lossy)) return false
        var replacements = 0
        var nonAscii = 0
        for (i in utf8Lossy.indices) {
            val ch = utf8Lossy[i]
            if (ch == '\uFFFD') replacements += 1
            else if (ch.code >= 0x80) nonAscii += 1
        }
        return nonAscii >= 8 && replacements * 200 <= utf8Lossy.length && raw.any { (it.toInt() and 0x80) != 0 }
    }

    private fun decodeBomMultiByte(raw: ByteArray, offset: Int, unitBytes: Int, charsetName: String): String? {
        val available = raw.size - offset
        if (available < unitBytes) return null
        // Reject tiny truncated garbage like FF FE 41 (3 bytes total), allow 1 stray trailing byte on real exports.
        if (available % unitBytes != 0 && available < unitBytes * 2) return null
        val alignedLen = available - (available % unitBytes)
        val charset = runCatching { Charset.forName(charsetName) }.getOrNull() ?: return null
        return decodeStrict(raw, offset, alignedLen, charset) ?: decodeLossy(raw, offset, alignedLen, charset)
    }

    private fun stripNulBytes(raw: ByteArray, start: Int): ByteArray {
        val out = ByteArray(raw.size - start)
        var w = 0
        for (i in start until raw.size) {
            if (raw[i].toInt() != 0) out[w++] = raw[i]
        }
        return if (w == out.size) out else out.copyOf(w)
    }

    private fun decodeStrict(bytes: ByteArray, offset: Int, length: Int, charset: Charset): String? {
        if (length <= 0) return null
        return runCatching {
            val decoder = charset.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
            val cb: CharBuffer = decoder.decode(ByteBuffer.wrap(bytes, offset, length))
            cb.toString()
        }.getOrNull()
    }

    private fun decodeLossy(bytes: ByteArray, offset: Int, length: Int, charset: Charset): String? {
        if (length <= 0) return null
        return runCatching {
            val decoder = charset.newDecoder()
                .onMalformedInput(CodingErrorAction.REPLACE)
                .onUnmappableCharacter(CodingErrorAction.REPLACE)
            val cb: CharBuffer = decoder.decode(ByteBuffer.wrap(bytes, offset, length))
            cb.toString()
        }.getOrNull()
    }

    private fun sanitizeAndVerifyText(decoded: String): String? {
        if (decoded.isEmpty()) return null
        val withoutBom = if (decoded.startsWith('\uFEFF')) decoded.substring(1) else decoded
        if (withoutBom.isEmpty()) return null

        var total = 0
        var disallowedControls = 0
        var replacements = 0
        var sampleChecked = 0
        var sampleReadable = 0
        val sb = StringBuilder(withoutBom.length)

        var i = 0
        while (i < withoutBom.length) {
            val ch = withoutBom[i]
            val code = ch.code
            // Drop any lone surrogates safely
            if (ch.isHighSurrogate()) {
                if (i + 1 < withoutBom.length && withoutBom[i + 1].isLowSurrogate()) {
                    sb.append(ch).append(withoutBom[i + 1])
                    total += 1
                    if (sampleChecked < 8192) {
                        sampleChecked += 1
                        sampleReadable += 1
                    }
                    i += 2
                    continue
                } else {
                    total += 1
                    replacements += 1
                    i += 1
                    continue
                }
            }
            if (ch.isLowSurrogate()) {
                total += 1
                replacements += 1
                i += 1
                continue
            }
            total += 1
            if (ch == '\uFFFD') {
                replacements += 1
                sb.append(ch)
                if (sampleChecked < 8192) sampleChecked += 1
                i += 1
                continue
            }
            val isDisallowedControl = (code < 0x20 && code != 0x09 && code != 0x0A && code != 0x0D && code != 0x0C) ||
                code == 0x7F || code in 0x80..0x9F
            if (isDisallowedControl) {
                disallowedControls += 1
                if (sampleChecked < 8192) sampleChecked += 1
                i += 1
                continue
            }
            sb.append(ch)
            if (sampleChecked < 8192) {
                sampleChecked += 1
                if (isReadableTextChar(ch)) sampleReadable += 1
            }
            i += 1
        }

        if (total == 0) return null
        if (disallowedControls * 100 > total) return null
        if (total < 100 && replacements > 0) return null
        if (replacements * 50 > total) return null
        if (sampleChecked > 0 && sampleReadable * 100 < sampleChecked * 80) return null

        val result = sb.toString()
        if (result.isBlank()) return null
        return result
    }

    private fun isReadableTextChar(ch: Char): Boolean {
        val code = ch.code
        if (code in 0x20..0x7E || code == 0x09 || code == 0x0A || code == 0x0D || code == 0x0C) return true
        if (code in 0xE000..0xF8FF) return false
        return Character.isLetterOrDigit(ch) || Character.isWhitespace(ch) ||
            Character.getType(ch).let { t ->
                t == Character.CONNECTOR_PUNCTUATION.toInt() ||
                    t == Character.DASH_PUNCTUATION.toInt() ||
                    t == Character.START_PUNCTUATION.toInt() ||
                    t == Character.END_PUNCTUATION.toInt() ||
                    t == Character.INITIAL_QUOTE_PUNCTUATION.toInt() ||
                    t == Character.FINAL_QUOTE_PUNCTUATION.toInt() ||
                    t == Character.OTHER_PUNCTUATION.toInt() ||
                    t == Character.MATH_SYMBOL.toInt() ||
                    t == Character.CURRENCY_SYMBOL.toInt() ||
                    t == Character.OTHER_SYMBOL.toInt() ||
                    t == Character.NON_SPACING_MARK.toInt()
            }
    }
}
