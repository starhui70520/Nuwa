package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.service.ArchiveImportUserException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.net.SocketTimeoutException
import java.util.concurrent.CancellationException

class DiagnosticsClassificationTest {
    private fun project(source: String, message: String) = ClientDiagnostics.project(
        AppLogEntry("2026-01-01T00:00:00Z", AppLogLevel.ERROR, source, message, "private detail"),
    )

    @Test fun everyStreamFailureProducesAStableSafeCategory() {
        val cases = listOf(
            AiFailureKind.Generic to "AiStreamException",
            AiFailureKind.MissingCurrentAttachments to "MissingCurrentAttachments",
            AiFailureKind.InterruptedStream to "InterruptedStream",
            AiFailureKind.Input32kLimit to "Input32kLimit",
            AiFailureKind.OpenAISearchRejected to "OpenAISearchRejected",
            AiFailureKind.OpenAIThinkingRejected to "OpenAIThinkingRejected",
            AiFailureKind.OpenAIFileBlockRejected to "OpenAIFileBlockRejected",
            AiFailureKind.TooManyImages(7) to "TooManyImages",
            AiFailureKind.UnsupportedImage(8, 11) to "UnsupportedImage",
            AiFailureKind.InvalidatedFiles(setOf("private-id")) to "InvalidatedFiles",
        )
        for ((kind, category) in cases) {
            val label = ClientDiagnostics.failure(AiStreamException("private", 422, kind))
            assertEquals("$category HTTP 422", label)
            assertEquals(label, project("chatStore.stream", label).message)
            assertEquals(category, ClientDiagnostics.failure(AiStreamException("private", 200, kind)))
        }
    }

    @Test fun specificCategoriesPrecedeParentTypesAndUnknownErrorsStayAnonymous() {
        val archive = ArchiveImportUserException("private", "private detail")
        assertEquals("ArchiveImportUserException", ClientDiagnostics.failure(archive))
        assertEquals("CancellationException", ClientDiagnostics.failure(CancellationException("private")))
        assertEquals("SocketTimeoutException", ClientDiagnostics.failure(SocketTimeoutException("private")))
        assertEquals("unclassified", ClientDiagnostics.failure(object : Exception("private") {}))
    }

    @Test fun activeSourcesKeepTheirNamesButDropDetailsAndUnexpectedMessages() {
        val known = listOf(
            "history.backfill", "history.index", "history.page", "history.refresh", "history.search",
            "history.media", "studio.cardImport",
            "import.detach", "memory.extractManual", "studio.character", "studio.page", "legacyMigration.record",
        )
        for (source in known) {
            val entry = project(source, "unrecognized private text")
            assertEquals(source, entry.source)
            assertEquals("unclassified", entry.message)
            assertNull(entry.detail)
            assertEquals(entry, ClientDiagnostics.project(entry))
        }
        val deferred = project("legacyMigration.record", "Legacy record deferred")
        assertEquals("deferred", deferred.message)
        assertEquals(deferred, ClientDiagnostics.project(deferred))
        assertEquals("client", project("history.unknown", "unrecognized").source)
    }
}
