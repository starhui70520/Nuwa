package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import com.rankchord.nuwa.nativeapp.service.ContextDiagnostics
import org.junit.Assert.*
import org.junit.Test

class ClientDiagnosticsTest {
    private val timestamp = "2026-12-12T01:02:03Z"
    private val secret = "私有内容 file-secret apiKey=abcd https://host.invalid/?key=abcdef name=private.pdf"

    private fun projected(source: String, message: String) = ClientDiagnostics.project(
        AppLogEntry(timestamp, AppLogLevel.ERROR, source, message, secret),
    )

    @Test fun legacyLogsAndUntrustedSourcesAreSanitizedOnEveryRead() {
        for (old in listOf(
            projected("chatStore.stream", "SocketException: $secret"),
            projected("import.file", "$secret measured=123"),
            projected("legacyMigration.$secret", "$secret"),
            projected("compaction.segment", "run=a001beef $secret status=504 original=30000 range=1-40"),
            projected("request.context", "protocol=$secret prompt=private stage=malicious input=-1"),
        )) {
            assertNull(old.detail)
            assertEquals(old, ClientDiagnostics.project(old))
            for (forbidden in listOf("私有", "secret", "abcd", "host", "private", "malicious", "apiKey")) {
                assertFalse(old.toString(), old.toString().contains(forbidden))
            }
        }
        assertEquals("SocketException", projected("chatStore.stream", "SocketException: $secret").message)
        assertEquals("HTTP 504", projected("chatStore.stream", "服务繁忙（HTTP 504）$secret").message)
        assertEquals("unclassified", projected("import.file", "$secret measured=123").message)
        assertEquals("AiStreamException HTTP 504", ClientDiagnostics.failure(AiStreamException(secret, 504)))
    }

    @Test fun compactionFieldsDistinguishFailedAndUnreportedUsage() {
        val segment = "run=a001beef range=31-60 result=failed status=504 original=29575"
        val batch = "run=a001beef auto=false accepted=5 stored=true total=6 failed=1 skipped=0 " +
            "beforeText=725000 afterText=697000 raw=48 docs=0 images=0 tail=8 gaps=1 " +
            "usageCount=0 outputCount=0 summaryInput=null summaryOutput=null"
        assertEquals(segment, projected("compaction.segment", segment + " " + secret).message)
        assertEquals(batch, projected("compaction.batch", batch).message)
        assertFalse(projected("compaction.segment", "run=a001beef status=0").message.contains("status="))
    }

    @Test fun revisionChangeOrDeletionSeversAnonymousLinkAndMeterDoesNotUseAccumulatedUsage() {
        val trace = ContextDiagnostics()
        val session = ChatSession(id = "secret-session", title = secret, compactionsUpdatedAt = 123)
        val usage = MessageTokenUsage(inputTokens = 890000, contextInputTokens = 500000, contextVersion = 123)
        val wire = RequestAttachments(emptyMap(), 1, 1, 2)
        fun describe(s: ChatSession): String {
            val text = trace.describe(s, 697000, usage, wire, ApiProtocol.OPENAI, "synthesis")!!
            return projected("request.context", text).message
        }
        trace.noteBatch(session, "1db98a7b")
        val linked = describe(session)
        assertTrue(linked, linked.contains("run=1db98a7b stage=synthesis historyText=697000 measured=500000"))
        assertTrue(linked.contains("omitted=1 duplicate=2"))
        assertFalse(linked.contains("890000") || linked.contains("secret"))
        assertFalse(describe(session.copy(compactionsUpdatedAt = 124)).contains("run="))
        assertFalse(describe(session.copy(id = "other")).contains("run="))
        trace.forget(setOf(session.id))
        assertFalse(describe(session).contains("run="))
    }
}
