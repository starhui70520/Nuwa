package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.nio.charset.Charset

/**
 * 有界文档首尾摘录器（`DocumentExcerpt`）与工坊 JSON 流读取器（`StudioInput`）单元测试。
 *
 * - 模块职责：验证 `DocumentExcerpt.read` 对 UTF-8 / GBK / UTF-16LE / UTF-16BE 多编码及 BOM 剥离、二进制伪文本拒绝、
 *   任意字节预算切分点零乱码且首尾双端保留、字符上限二次收敛，以及 `StudioInput.readJson` 在 `available() == 0` 流上的严格字节上限拦截。
 * - 调用链与依赖：被 `AttachmentStore`（内联文本附件与上下文压缩文档读取）及 `ChatViewModel` 工坊导入调用。
 * - 核心约束：
 *   1. 自动兼容中文 GBK 与带/不带 BOM 的 UTF-8/UTF-16，但含连续 NUL 字节或非法编码头部的二进制文件必须返回 `null`。
 *   2. 无论字节预算（`budget`）落在多字节字符或 Emoji 代理对的哪一字节边界上，输出摘录严禁出现 `\uFFFD` 替换符或半截代理项，且必须同时保住文件开头与结尾条款。
 *   3. `StudioInput.readJson` 不信任 `InputStream.available()`，读取到 `limit + 1` 字节立即中止抛错，同时拒绝 `PK` 开头的 ZIP 二进制流。
 */
class DocumentExcerptTest {
    /** 将字节数组写入临时文件后调用 `DocumentExcerpt.read` 执行有界解码并自动清理临时文件。 */
    private fun decode(bytes: ByteArray, budget: Int = 24_000, chars: Int = 6000): String? {
        val f = File.createTempFile("bounded", ".txt")
        return try {
            f.writeBytes(bytes)
            DocumentExcerpt.read(f, budget, chars, true)
        } finally { f.delete() }
    }

    /**
     * 验证 GBK、UTF-16LE/BE 与 UTF-8（含 `\uFEFF` BOM）文本均能无损还原并去除 BOM，而含 NUL 字节或损坏 UTF-16 尾部的二进制流返回 `null`。
     */
    @Test fun acceptsChineseEncodingsAndRemovesBomWithoutTurningBinaryIntoText() {
        val text = "标题\nABC行尾"
        assertEquals(text, decode(text.toByteArray(Charset.forName("GBK"))))
        assertEquals(text, decode(text.toByteArray(Charsets.UTF_16LE)))
        for (encoding in listOf(Charsets.UTF_16LE, Charsets.UTF_16BE, Charsets.UTF_8)) {
            for (sample in listOf(text, "纯中文规则")) {
                assertEquals(sample, decode(("\uFEFF" + sample).toByteArray(encoding)))
            }
        }
        assertNull(decode(byteArrayOf(65, 0, 0, 0, 1, 2)))
        assertNull(decode(byteArrayOf(-1, -2, 65)))
    }

    /**
     * 遍历连续 12 个字节预算边界（4096..4107）测试含 ASCII、汉字与 4 字节代理对 Emoji 的 UTF-8 / UTF-16LE / UTF-16BE 文件，确保首尾规则完好且零 `\uFFFD` 乱码。
     */
    @Test fun splitBoundariesNeverLeakMalformedBytesOrLoseTheLastRule() {
        val text = "开场" + "abc甲乙🌁".repeat(4100) + "不要漏掉结尾"
        for (encoding in listOf(Charsets.UTF_8, Charsets.UTF_16LE, Charsets.UTF_16BE)) {
            val bytes = ("\uFEFF" + text).toByteArray(encoding)
            for (budget in 4096..4107) {
                val excerpt = decode(bytes, budget, 888)!!
                assertTrue(excerpt.startsWith("开场") && excerpt.endsWith("不要漏掉结尾"))
                assertTrue(excerpt.length <= 888)
                assertFalse(excerpt.contains('\ufffd'))
                assertTrue(Charsets.UTF_8.newEncoder().canEncode(excerpt))
            }
        }
    }

    /**
     * 验证单字节 ASCII 文件即使字节体积未超 `budget`（24KB），当字符数超过 `chars`（6000）时仍按首尾保留策略精确裁剪至 6000 字符。
     */
    @Test fun boundedFileCanStillExceedCharacterLimit() {
        val text = "head" + "a".repeat(15_000) + "tail"
        val excerpt = decode(text.toByteArray())!!
        assertTrue(excerpt.startsWith("head") && excerpt.endsWith("tail"))
        assertEquals(6000, excerpt.length)
    }

    /**
     * 验证 `StudioInput.readJson` 在 `available()` 恒返回 0 的流上精确读取 `limit + 1`（4097）字节即熔断报错，正常剥离 UTF-8 BOM 并拦截误传入的 ZIP 流。
     */
    @Test fun limitIsEnforcedOnStreamsThatLieAboutAvailableBytes() {
        val input = object : java.io.ByteArrayInputStream(ByteArray(128 * 1024) { 65 }) {
            override fun available(): Int = 0
            fun consumed() = pos
        }
        assertTrue(runCatching { StudioInput.readJson(input, 4096) }.isFailure)
        assertEquals(4097, input.consumed())
        assertEquals("{}", StudioInput.readJson("\uFEFF{}".byteInputStream(), 5))
        assertTrue(runCatching { StudioInput.readJson("PK".byteInputStream()) }.isFailure)
    }

    /** 验证无 BOM 纯中文 UTF-16LE/BE（含低字节为 0x00 的汉字“一” U+4E00 及无 NUL 场景）、UTF-32 BOM 解码与二进制魔数拒绝。 */
    @Test fun decodesBomlessChineseUtf16IncludingLowZeroCjkAndRejectsBinaryMagic() {
        val novel = "第一章 月球上的花，风吹过荒芜的静海。\n".repeat(40)
        assertEquals(novel.trim(), decode(novel.toByteArray(Charsets.UTF_16LE)))
        assertEquals(novel.trim(), decode(novel.toByteArray(Charsets.UTF_16BE)))
        val noNulChinese = "月球上的花风吹过荒芜静海"
        assertEquals(noNulChinese, decode(noNulChinese.toByteArray(Charsets.UTF_16LE)))
        val utf32LeBom = byteArrayOf(0xFF.toByte(), 0xFE.toByte(), 0x00, 0x00) +
            "第一章规则".toByteArray(Charset.forName("UTF-32LE"))
        assertEquals("第一章规则", decode(utf32LeBom))

        assertNull(decode(byteArrayOf('P'.code.toByte(), 'K'.code.toByte(), 3, 4, 20, 0, 0, 0)))
        assertNull(decode("%PDF-1.7\n1 0 obj".toByteArray()))
        assertNull(decode(byteArrayOf(0x89.toByte(), 'P'.code.toByte(), 'N'.code.toByte(), 'G'.code.toByte(), 0x0D, 0x0A, 0x1A, 0x0A)))
    }

    /** 验证上传归一化器能无损转换无 BOM UTF-16、奇尾 UTF-16 BOM、GB18030、含偶发 NUL/坏字节 UTF-8，且严格拦截二进制伪装文本。 */
    @Test fun plainTextUploadNormalizerConvertsVerifiedTextAndRejectsBinary() {
        val novel = "第一章 月球上的花，风吹过荒芜的静海。\n".repeat(20)
        val utf16LeNorm = PlainTextUploadNormalizer.normalizeBytes(
            novel.toByteArray(Charsets.UTF_16LE),
            "novel.txt",
            "text/plain",
        )
        assertEquals(novel, utf16LeNorm?.toString(Charsets.UTF_8))

        val oddBomUtf16 = byteArrayOf(0xFF.toByte(), 0xFE.toByte()) +
            "第二章 归途\n".toByteArray(Charsets.UTF_16LE) + byteArrayOf(0x20)
        val oddNorm = PlainTextUploadNormalizer.normalizeBytes(oddBomUtf16, "odd.txt", "text/plain")
        assertEquals("第二章 归途\n", oddNorm?.toString(Charsets.UTF_8))

        // ASCII with a single stray NUL must stay ASCII UTF-8, never mis-decoded as UTF-16 CJK.
        val asciiWithNul = ("hello world from nuwa log line\n".repeat(6) + "\u0000tail line").toByteArray(Charsets.UTF_8)
        val asciiNorm = PlainTextUploadNormalizer.normalizeBytes(asciiWithNul, "app.log", "text/plain")
        assertEquals("hello world from nuwa log line\n".repeat(6) + "tail line", asciiNorm?.toString(Charsets.UTF_8))

        // UTF-8 Chinese text with a single corrupt byte must not mojibake into GB18030.
        val utf8Base = "第一章 月球上的花，风吹过荒芜的静海。\n".repeat(12).toByteArray(Charsets.UTF_8)
        val corruptUtf8 = utf8Base + byteArrayOf(0xFF.toByte()) + "结尾完整".toByteArray(Charsets.UTF_8)
        val corruptNorm = PlainTextUploadNormalizer.normalizeBytes(corruptUtf8, "corrupt.txt", "text/plain")
        val corruptText = corruptNorm?.toString(Charsets.UTF_8) ?: ""
        assertTrue(corruptText.contains("第一章 月球上的花") && corruptText.endsWith("结尾完整"))

        // Already clean UTF-8 + text/plain returns null to avoid pointless duplicate upload.
        assertNull(PlainTextUploadNormalizer.normalizeBytes(utf8Base, "clean.txt", "text/plain"))
        // Identical clean UTF-8 sent with octet-stream still normalizes to allow text/plain retry.
        assertNotNull(PlainTextUploadNormalizer.normalizeBytes(utf8Base, "clean.txt", "application/octet-stream"))

        // Binary magic and non-plain-text office files are strictly rejected.
        assertNull(PlainTextUploadNormalizer.normalizeBytes(byteArrayOf('P'.code.toByte(), 'K'.code.toByte(), 3, 4, 1, 2, 3, 4), "fake.txt", "text/plain"))
        assertNull(PlainTextUploadNormalizer.normalizeBytes("%PDF-1.7\nhello".toByteArray(), "fake.txt", "text/plain"))
        assertNull(PlainTextUploadNormalizer.normalizeBytes(novel.toByteArray(Charsets.UTF_16LE), "doc.pdf", "application/pdf"))
        val randomBinary = ByteArray(512) { i -> ((i * 73 + 17) and 0xFF).toByte() }
        assertNull(PlainTextUploadNormalizer.normalizeBytes(randomBinary, "rand.txt", "text/plain"))
    }
}
