package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * `.docx` 原始 ZIP 字节门控豁免（FL-18）纯 JVM 回归测试。
 *
 * - 模块职责：验证三协议内联发包共用的 `AttachmentPolicy` 门控判定：`>200 KiB` 的 `.docx` 在草稿校验、三协议当前轮/历史轮内联读取
 *   与上传失败内联降级路径均不再因原始压缩体积被拒，统一交由解出文本字数的总预算把关。
 * - 核心约束：普通纯文本仍受 200 KiB 原始字节限制；`.docx` 识别覆盖扩展名（含大写）与 MIME-only；剩余字符预算为 0 时一律不允许读取。
 */
class DocxInlineGateTest {
    private val docxMime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    private val over200KiB = 350L * 1024L

    private fun file(name: String, mime: String, size: Long = over200KiB) = FileAttachment(
        id = "att-1", name = name, size = size, isImage = false, mimeType = mime, localFileName = "sample-att",
    )

    /** 超过 200 KiB 的常见 `.docx` 必须通过草稿来源校验与三协议内联读取门控（当前轮/历史轮均放行）。 */
    @Test
    fun docxOver200KiBIsExemptFromRawZipByteGateAcrossInlinePaths() {
        val bigDocx = file("长篇设定.docx", docxMime)
        assertTrue(AttachmentPolicy.isDocxAttachment(bigDocx))
        // DraftAttachmentCheck 的来源校验
        assertTrue(AttachmentPolicy.inlineTextSourceAllowed(bigDocx, over200KiB))
        assertTrue(AttachmentPolicy.inlineTextSourceAllowed(bigDocx, 8L * 1024 * 1024))
        // Anthropic / OpenAI 标准内联：当前轮 perFileBytes 上限 200 KiB，docx 豁免原始字节但仍消耗剩余字符预算
        assertTrue(AttachmentPolicy.inlineTextReadAllowed(bigDocx, over200KiB, current = true, remainingChars = 320_000, perFileBytes = 200L * 1024L))
        // Gemini 内联分支：同样以 200 KiB perFileBytes 传入
        assertTrue(AttachmentPolicy.inlineTextReadAllowed(bigDocx, over200KiB, current = true, remainingChars = 320_000, perFileBytes = AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES))
        // 历史轮附件仅受剩余预算约束
        assertTrue(AttachmentPolicy.inlineTextReadAllowed(bigDocx, over200KiB, current = false, remainingChars = 100, perFileBytes = 200L * 1024L))
        // 剩余字符预算耗尽时任何附件均不可读取
        assertFalse(AttachmentPolicy.inlineTextReadAllowed(bigDocx, over200KiB, current = true, remainingChars = 0, perFileBytes = 200L * 1024L))
        assertFalse(AttachmentPolicy.inlineTextReadAllowed(bigDocx, over200KiB, current = false, remainingChars = 0, perFileBytes = 200L * 1024L))
    }

    /** `.docx` 识别覆盖大小写扩展名、MIME-only 与空扩展名；其他文本格式不误判。 */
    @Test
    fun docxDetectionCoversExtensionCaseAndMimeOnly() {
        assertTrue(AttachmentPolicy.isDocxAttachment(file("RULES.DOCX", "application/octet-stream")))
        assertTrue(AttachmentPolicy.isDocxAttachment(file("无扩展名", docxMime.uppercase())))
        assertTrue(AttachmentPolicy.isDocxAttachment(file("report.docx", "")))
        assertFalse(AttachmentPolicy.isDocxAttachment(file("notes.txt", "text/plain")))
        assertFalse(AttachmentPolicy.isDocxAttachment(file("fake.docx.txt", "text/plain")))
        assertFalse(AttachmentPolicy.isDocxAttachment(file("archive.zip", "application/zip")))
    }

    /** 普通纯文本超过 200 KiB 仍被原始字节门控拦截；边界值 200 KiB 放行。 */
    @Test
    fun ordinaryLongTextOver200KiBIsStillBlockedByRawByteGate() {
        val longTxt = file("长篇参考.txt", "text/plain")
        assertFalse(AttachmentPolicy.isDocxAttachment(longTxt))
        assertFalse(AttachmentPolicy.inlineTextSourceAllowed(longTxt, 200L * 1024L + 1L))
        assertTrue(AttachmentPolicy.inlineTextSourceAllowed(longTxt, 200L * 1024L))
        assertFalse(AttachmentPolicy.inlineTextReadAllowed(longTxt, 200L * 1024L + 1L, current = true, remainingChars = 320_000, perFileBytes = 200L * 1024L))
        assertTrue(AttachmentPolicy.inlineTextReadAllowed(longTxt, 100L * 1024L, current = true, remainingChars = 320_000, perFileBytes = 200L * 1024L))
        // 历史轮普通文本与旧实现一致：仅受剩余字符预算约束（超出内容本身会被截断/跳过）
        assertTrue(AttachmentPolicy.inlineTextReadAllowed(longTxt, 10L * 1024 * 1024, current = false, remainingChars = 320_000, perFileBytes = 200L * 1024L))
        assertFalse(AttachmentPolicy.inlineTextReadAllowed(longTxt, 100L * 1024L, current = true, remainingChars = 0, perFileBytes = 200L * 1024L))
    }
}
