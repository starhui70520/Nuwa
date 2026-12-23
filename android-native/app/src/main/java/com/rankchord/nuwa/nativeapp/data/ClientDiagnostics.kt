package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteConstraintException
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.database.sqlite.SQLiteDiskIOException
import android.database.sqlite.SQLiteException
import android.database.sqlite.SQLiteFullException
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.service.ArchiveImportUserException
import org.json.JSONException
import java.io.EOFException
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InterruptedIOException
import java.net.ConnectException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.Locale
import java.util.concurrent.CancellationException
import java.util.zip.ZipException
import javax.net.ssl.SSLException
import javax.net.ssl.SSLHandshakeException

/**
 * 模块职责：客户端诊断日志隐私脱敏投影器与异常分类器。
 * 调用链与依赖：被 [AppLogStore]（读写双向过滤）及各业务层的错误记录点（[HistoryStorage] 等）调用，
 * 识别 [AiStreamException]、[ArchiveImportUserException]、SQLite 异常与网络传输异常。
 * 核心约束：
 * 1. 采用严格白名单机制（`sources`、`counters`、`flags`、`categories`）：任何未获批准的键值、异常原始 `message`、文件 ID、对话内容及 `detail` 字段一律剥离，防止 PII（个人隐私数据）或密钥进入上报载荷。
 * 2. 异常分类标签均为硬编码稳定字符串，确保开启 R8 代码混淆后线协议标签依然可读且一致。
 */
internal object ClientDiagnostics {
    private val sources = setOf(
        "chatStore.load", "chatStore.loadSession", "chatStore.stream", "chatStore.turn", "chatStore.autoTitle", "chatDb.save",
        "attachment.upload", "attachment.prepare", "attachment.expired", "attachment.scopeUpload",
        "request.attachments", "request.context", "compaction.start", "compaction.segment",
        "compaction.batch", "compaction.cancel", "history.batch", "history.cleanup", "history.delete",
        "history.backfill", "history.index", "history.page", "history.refresh", "history.search",
        "history.media", "studio.cardImport", "studio.avatar",
        "import.file", "import.link", "import.detach", "memory.extract", "memory.extractManual",
        "studio.character", "studio.page", "studio.load", "studio.saveCard",
        "studio.saveMemory", "studio.deleteMemory", "studio.saveGroup", "studio.deleteGroup",
        "studio.saveLore", "studio.deleteLore", "legacyMigration", "legacyMigration.vault",
        "legacyMigration.ls", "legacyMigration.file", "legacyMigration.sess", "legacyMigration.wv",
        "legacyMigration.record",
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
        "Input32kLimit", "OpenAIFileBlockRejected", "OpenAIFilesEndpointUnsupported", "UnsupportedFileType",
        "ModelUnavailable", "OpenAIThinkingRejected", "OpenAISearchRejected",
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

    // Stable wire labels survive R8. Never copy messages, file IDs or class names into a report.
    private fun streamCategory(kind: AiFailureKind): String = when (kind) {
        AiFailureKind.Generic -> "AiStreamException"
        AiFailureKind.MissingCurrentAttachments -> "MissingCurrentAttachments"
        AiFailureKind.InterruptedStream -> "InterruptedStream"
        AiFailureKind.Input32kLimit -> "Input32kLimit"
        AiFailureKind.OpenAISearchRejected -> "OpenAISearchRejected"
        AiFailureKind.OpenAIThinkingRejected -> "OpenAIThinkingRejected"
        AiFailureKind.OpenAIFileBlockRejected -> "OpenAIFileBlockRejected"
        AiFailureKind.OpenAIFilesEndpointUnsupported -> "OpenAIFilesEndpointUnsupported"
        AiFailureKind.UnsupportedFileType -> "UnsupportedFileType"
        AiFailureKind.ModelUnavailable -> "ModelUnavailable"
        is AiFailureKind.TooManyImages -> "TooManyImages"
        is AiFailureKind.UnsupportedImage -> "UnsupportedImage"
        is AiFailureKind.InvalidatedFiles -> "InvalidatedFiles"
    }

    /** 将任意 [Throwable] 映射为不含堆栈与敏感上下文的稳定类型标签（附带可选的 4xx/5xx HTTP 状态码）。 */
    fun failure(error: Throwable): String {
        val type = when (error) {
            is AiStreamException -> streamCategory(error.kind)
            is ArchiveImportUserException -> "ArchiveImportUserException"
            is CancellationException -> "CancellationException"
            is SocketTimeoutException -> "SocketTimeoutException"
            is ConnectException -> "ConnectException"
            is UnknownHostException -> "UnknownHostException"
            is SocketException -> "SocketException"
            is SSLHandshakeException -> "SSLHandshakeException"
            is SSLException -> "SSLException"
            is InterruptedIOException -> "InterruptedIOException"
            is EOFException -> "EOFException"
            is FileNotFoundException -> "FileNotFoundException"
            is ZipException -> "ZipException"
            is IOException -> "IOException"
            is SQLiteFullException -> "SQLiteFullException"
            is SQLiteDiskIOException -> "SQLiteDiskIOException"
            is SQLiteDatabaseCorruptException -> "SQLiteDatabaseCorruptException"
            is SQLiteConstraintException -> "SQLiteConstraintException"
            is SQLiteException -> "SQLiteException"
            is JSONException -> "JSONException"
            is SecurityException -> "SecurityException"
            is IllegalStateException -> "IllegalStateException"
            is IllegalArgumentException -> "IllegalArgumentException"
            else -> "unclassified"
        }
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

    /** 对单条 [AppLogEntry] 执行白名单字段过滤、UTC 时间戳校验并强制清空 `detail`，产出可安全落盘与上报的条目。 */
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
            val type = if (source == "legacyMigration.record" && raw == "Legacy record deferred") {
                "deferred"
            } else {
                raw.substringBefore(':').substringBefore(' ').takeIf { it in categories }
            }
            val status = legacyStatus.find(raw)?.groupValues?.get(1)
            listOfNotNull(type, status?.let { "HTTP $it" }).joinToString(" ").ifEmpty { "unclassified" }
        }
        return entry.copy(
            ts = entry.ts.takeIf { secondsUtc.matches(it) }.orEmpty(), source = source,
            message = message, detail = null,
        )
    }
}
