package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.DraftAttachment
import com.rankchord.nuwa.nativeapp.model.DraftAttachmentStatus
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.viewmodel.ComposerDraftState
import com.rankchord.nuwa.nativeapp.viewmodel.DraftReads
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.CancellationException

/**
 * 附件上传策略、有界流拷贝与输入框草稿读取门禁测试套件（`AttachmentPolicyTest`）。
 *
 * - 模块职责：验证 `AttachmentPolicy` 对 RankAI 官方端点识别、文件选择与处理后上传体积双阶段限额、
 *   无声明长度流的有界拷贝（`copyBounded`），以及 `ComposerDraftState.canSend` 与 `DraftReads` 跨会话草稿读取隔离。
 * - 调用链与依赖：上游服务于 `AttachmentStore` 文件导入及 `ChatViewModel` 附件选择/发送链路，下游约束 `AiStreamClient` 请求构造。
 * - 核心约束：
 *   1. `isRankAI` 仅在 OpenAI 协议、非账号模式且精确匹配 `https://api.rankai.rankchord.com`（默认 443 端口、无认证前缀）时成立。
 *   2. 选取原图上限（64 MiB）与压缩后视觉上传上限（20 MiB）、RankAI 文档（50 MiB）与通用渠道文档（32 MiB）严格分离校验，且拒绝 0 字节文件。
 *   3. `copyBounded` 在超出上限的第 1 个字节处立即中止抛错，不预先分配超大内存；草稿中存在未完成读取、上传中或失败附件时严禁直接发送纯文本。
 */
class AttachmentPolicyTest {
    private val unit = AttachmentPolicy.MIB
    private val doc = FileAttachment(name = "data.txt", size = 1, isImage = false, mimeType = "text/plain")

    /**
     * 验证 `AttachmentPolicy.isRankAI` 严格校验协议、HTTPS 协议头、默认端口与精确主机名，拒绝明文 HTTP、伪造子域、用户信息前缀及非 OpenAI 协议。
     */
    @Test fun rankAIIsScopedToItsConfiguredEndpoint() {
        val host = "api.rankai.rankchord.com"
        fun rank(url: String) = AttachmentPolicy.isRankAI(ApiProtocol.OPENAI, url, false)
        assertTrue(rank("https://$host/v1"))
        assertTrue(rank("https://$host:443/v1/"))
        for (url in listOf("http://$host", "https://$host.other.invalid", "https://$host:8080",
            "https://user@$host", "https://$host@other.invalid", "https://example.invalid/$host", "broken")) {
            assertFalse(url, rank(url))
        }
        assertFalse(AttachmentPolicy.isRankAI(ApiProtocol.OPENAI, "https://$host", true))
        assertFalse(AttachmentPolicy.isRankAI(ApiProtocol.GEMINI, "https://$host", false))
    }

    /**
     * 验证文档（50 MiB vs 32 MiB）、原图选取上限（64 MiB）与归一化后上传图片上限（20 MiB）独立生效，并拦截 0 字节空文件。
     */
    @Test fun evaluateActualUploadAndProcessedImageSeparately() {
        val image = doc.copy(name = "photo.jpg", isImage = true, mimeType = "image/jpeg")
        for (name in listOf("small.txt", "wide.xlsx", "large.pdf")) {
            val f = doc.copy(name = name)
            assertEquals(50 * unit, AttachmentPolicy.selectionLimit(name, false, true))
            AttachmentPolicy.validateUpload(f, 50 * unit, true)
            assertThrows(AttachmentPolicy.LimitExceeded::class.java) {
                AttachmentPolicy.validateUpload(f, 50 * unit + 1, true)
            }
        }
        assertThrows(AttachmentPolicy.LimitExceeded::class.java) {
            AttachmentPolicy.validateUpload(doc, 32 * unit + 1, false)
        }
        assertThrows(AttachmentPolicy.LimitExceeded::class.java) { AttachmentPolicy.validateUpload(doc, 0, true) }
        assertEquals(64 * unit, AttachmentPolicy.selectionLimit(image.name, true, true))
        AttachmentPolicy.validateUpload(image, 20 * unit, true)
        assertThrows(AttachmentPolicy.LimitExceeded::class.java) {
            AttachmentPolicy.validateUpload(image, 20 * unit + 1, true)
        }
    }

    /**
     * 验证 `copyBounded` 按 <= 32 KiB 缓冲块流式读取，在读取到 `limit + 1` 字节时立即抛出 `LimitExceeded` 且最多只向目标流写入 `limit` 字节，并支持即时取消。
     */
    @Test fun missingOrWrongLengthStopsAtOneByteOverLimitWithoutOversizedAllocation() {
        val unlimited = object : InputStream() {
            var readCount = 0L
            override fun read(): Int = error("expected chunked reads")
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                assertTrue(len in 1..32768)
                readCount += len
                return len
            }
        }
        val sink = object : OutputStream() {
            var count = 0L
            override fun write(b: Int) = error("expected chunked writes")
            override fun write(b: ByteArray, off: Int, len: Int) { count += len }
        }
        val limit = 50 * unit
        assertThrows(AttachmentPolicy.LimitExceeded::class.java) { AttachmentPolicy.copyBounded(unlimited, sink, limit) }
        assertEquals(limit + 1L, unlimited.readCount)
        assertEquals(limit, sink.count)
        assertThrows(CancellationException::class.java) {
            AttachmentPolicy.copyBounded(unlimited, sink, limit) { throw CancellationException() }
        }
        assertEquals(limit + 1L, unlimited.readCount)
        val bytes = byteArrayOf(1, 2, 3)
        val output = ByteArrayOutputStream()
        assertEquals(3L, AttachmentPolicy.copyBounded(bytes.inputStream(), output, 3L))
        assertArrayEquals(bytes, output.toByteArray())
    }

    /**
     * 验证当输入框草稿存在异步读取中（`pendingReads > 0`）、上传中（`UPLOADING`）或失败（`FAILED`）附件时，`canSend` 必须返回 `false` 以防漏发附件。
     */
    @Test fun typedTextCannotSilentlyReplaceAFailedAttachment() {
        val ready = DraftAttachment("one", doc)
        val draft = ComposerDraftState("本轮文字", listOf(ready))
        assertTrue(draft.canSend(false, false))
        assertFalse(draft.copy(pendingReads = 1).canSend(false, false))
        for (status in listOf(DraftAttachmentStatus.FAILED, DraftAttachmentStatus.UPLOADING)) {
            assertFalse(draft.copy(attachments = listOf(ready, ready.copy(id = "two", status = status))).canSend(false, false))
        }
    }

    /**
     * 验证 `DraftReads` 按会话/角色/企划绑定生成正交草稿键，强制限制单草稿总附件上限（50 个），且清空草稿后迟到的文件读取回调绝不能复活已作废的预留槽位。
     */
    @Test fun lateFileReadsStayInTheSelectedDraftAndCannotReviveAfterClear() {
        val pending = DraftReads()
        val role = SessionCreationBinding("new", SessionRoleMode.CHARACTER_CHAT, characterId = "a")
        val project = SessionCreationBinding("new", SessionRoleMode.CREATION_SESSION, groupId = "a")
        val keys = listOf(DraftReads.key(null, null), DraftReads.key(null, role), DraftReads.key(null, project),
            DraftReads.key(null, role.copy(characterId = "b")), DraftReads.key("persisted", null))
        assertEquals(keys.size, keys.distinct().size)
        val first = pending.reserve(keys[0], 49, 1)!!
        assertNull(pending.reserve(keys[0], 49, 1))
        val second = pending.reserve(keys[1], 0, 2)!!
        assertEquals(0, pending.pending(keys[2]))
        pending.clear(keys[0])
        val newer = pending.reserve(keys[0], 0, 1)!!
        pending.finish(first)
        assertFalse(pending.isCurrent(first))
        assertTrue(pending.isCurrent(newer))
        assertEquals(2, pending.pending(second.key))
        pending.clear()
        assertFalse(pending.isCurrent(second))
        assertFalse(pending.isCurrent(newer))
    }
}
