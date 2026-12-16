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

class AttachmentPolicyTest {
    private val unit = AttachmentPolicy.MIB
    private val doc = FileAttachment(name = "data.txt", size = 1, isImage = false, mimeType = "text/plain")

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

    @Test fun typedTextCannotSilentlyReplaceAFailedAttachment() {
        val ready = DraftAttachment("one", doc)
        val draft = ComposerDraftState("本轮文字", listOf(ready))
        assertTrue(draft.canSend(false, false))
        assertFalse(draft.copy(pendingReads = 1).canSend(false, false))
        for (status in listOf(DraftAttachmentStatus.FAILED, DraftAttachmentStatus.UPLOADING)) {
            assertFalse(draft.copy(attachments = listOf(ready, ready.copy(id = "two", status = status))).canSend(false, false))
        }
    }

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
