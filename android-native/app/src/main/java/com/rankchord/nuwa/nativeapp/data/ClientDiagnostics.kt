package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.network.AiStreamException
import java.util.Locale

/**
 * Only typed counters and known failure classes enter issue reports. Server error bodies,
 * exception messages, file identifiers and transcripts may all contain personal information.
 * The same projection is applied when reading logs written by an older release.
 */
internal object ClientDiagnostics {
    private val sources = setOf(
        "chatStore.load", "chatStore.loadSession", "chatStore.stream", "chatStore.turn", "chatDb.save",
        "attachment.upload", "attachment.prepare", "attachment.expired", "attachment.scopeUpload",
        "request.attachments", "request.context", "compaction.start", "compaction.segment",
        "compaction.batch", "compaction.cancel", "history.batch", "history.cleanup", "history.delete",
        "import.file", "import.link", "memory.extract", "studio.load", "studio.saveCard",
        "studio.saveMemory", "studio.deleteMemory", "studio.saveGroup", "studio.deleteGroup",
        "studio.saveLore", "studio.deleteLore", "legacyMigration", "legacyMigration.vault",
        "legacyMigration.ls", "legacyMigration.file", "legacyMigration.sess", "legacyMigration.wv",
    )
    private val counters = setOf(
        "accepted", "total", "failed", "skipped", "beforeText", "afterText", "raw", "docs", "images",
        "summaryInput", "summaryOutput", "usageCount", "outputCount", "original", "summary", "input",
        "output", "historyText", "measured", "refs", "binary", "text", "omitted", "duplicate", "skip",
        "attempt", "rounds", "tail", "gaps", "previousInput", "files", "filesFailed", "idbSessions",
        "sessionsFailed", "vaultRescued", "vaultCorrupt", "cached", "retry", "truncated",
    )
    private val flags = setOf(
        "auto", "stored", "hasWebView", "needWv", "hasVault", "needVault", "settings", "webViewOk", "allDone",
    )
    private val categories = setOf(
        "SocketException", "SocketTimeoutException", "ConnectException", "UnknownHostException", "IOException",
        "SSLException", "SSLHandshakeException", "InterruptedIOException", "EOFException", "FileNotFoundException",
        "SQLiteException", "SQLiteFullException", "SQLiteDiskIOException", "SQLiteConstraintException",
        "SQLiteDatabaseCorruptException", "SecurityException", "IllegalStateException", "IllegalArgumentException",
        "AiStreamException", "ArchiveImportUserException", "JSONException", "ZipException", "CancellationException",
        "MissingCurrentAttachments", "InterruptedStream", "InvalidatedFiles", "TooManyImages", "UnsupportedImage",
        "Input32kLimit", "OpenAIFileBlockRejected", "OpenAIThinkingRejected", "OpenAISearchRejected",
        "deferred", "unclassified",
    )
    private val secondsUtc = Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z""")
    private val digits = Regex("""\d{1,12}""")
    private val range = Regex("""\d{1,7}-\d{1,7}""")
    private val run = Regex("""[a-f0-9]{8}""")
    private val legacyStatus = Regex("""(?i)\bHTTP\s+([45]\d\d)\b""")
    private val metricSources = setOf(
        "compaction.start", "compaction.segment", "compaction.batch", "compaction.cancel",
        "request.context", "request.attachments", "legacyMigration", "chatDb.save",
    )

    fun failure(error: Throwable): String {
        val type = (error as? AiStreamException)?.kind?.javaClass?.simpleName?.takeIf { it in categories }
            ?: error.javaClass.simpleName.takeIf { it in categories } ?: "unclassified"
        val status = (error as? AiStreamException)?.httpStatus?.takeIf { it in 400..599 }
        return if (status == null) type else "$type HTTP $status"
    }

    private fun approved(field: String, value: String): Boolean = when (field) {
        in counters -> value == "null" || digits.matches(value)
        in flags -> value == "true" || value == "false"
        "run" -> run.matches(value)
        "range" -> range.matches(value)
        "status" -> value.toIntOrNull() in 100..599 && value.length == 3
        "result" -> value in setOf("accepted", "failed", "split", "cancelled")
        "stage" -> value in setOf("reply", "director", "synthesis")
        "protocol" -> value.lowercase(Locale.ROOT) in setOf("openai", "anthropic", "gemini")
        "cause" -> value == "invalid-history-image"
        "error" -> value in categories
        else -> false
    }

    fun project(entry: AppLogEntry): AppLogEntry {
        val source = entry.source.takeIf { it in sources } ?: "client"
        val raw = entry.message.take(1200)
        val fields = if (source in metricSources) {
            raw.split(' ').mapNotNull { item ->
                val key = item.substringBefore('=')
                val value = item.substringAfter('=', "").trimEnd(',', ')')
                if (approved(key, value)) "$key=$value" else null
            }.take(32).joinToString(" ")
        } else ""
        val message = fields.ifBlank {
            val type = raw.substringBefore(':').substringBefore(' ').takeIf { it in categories }
            val status = legacyStatus.find(raw)?.groupValues?.get(1)
            listOfNotNull(type, status?.let { "HTTP $it" }).joinToString(" ").ifEmpty { "unclassified" }
        }
        return entry.copy(
            ts = entry.ts.takeIf { secondsUtc.matches(it) }.orEmpty(), source = source,
            message = message, detail = null,
        )
    }
}
