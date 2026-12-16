package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.nio.charset.Charset

class DocumentExcerptTest {
    private fun decode(bytes: ByteArray, budget: Int = 24_000, chars: Int = 6000): String? {
        val f = File.createTempFile("bounded", ".txt")
        return try {
            f.writeBytes(bytes)
            DocumentExcerpt.read(f, budget, chars, true)
        } finally { f.delete() }
    }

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

    @Test fun boundedFileCanStillExceedCharacterLimit() {
        val text = "head" + "a".repeat(15_000) + "tail"
        val excerpt = decode(text.toByteArray())!!
        assertTrue(excerpt.startsWith("head") && excerpt.endsWith("tail"))
        assertEquals(6000, excerpt.length)
    }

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
}
