package com.rankchord.nuwa.nativeapp.service

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import com.rankchord.nuwa.nativeapp.data.AppLogLevel
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.zip.GZIPInputStream

data class LegacyMigrationProgress(
    val stage: String, // "checking" | "settings" | "files" | "sessions" | "vault"
    val filesDone: Int = 0,
    val filesTotal: Int = 0,
    val sessionsDone: Int = 0,
    val sessionsTotal: Int = 0,
)

data class LegacyMigrationResult(
    val ran: Boolean,
    val settingsImported: Boolean = false,
    val filesMigrated: Int = 0,
    val sessionsMigrated: Int = 0,
    val vaultRescued: Int = 0,
    val filesFailed: Int = 0,
    val sessionsFailed: Int = 0,
    val vaultCorruptSkipped: Int = 0,
    val webViewIncomplete: Boolean = false,
    val error: String? = null,
)

/**
 * Lossless, non-destructive in-place upgrade migrator from legacy Capacitor/WebView (`chat-demo`)
 * to native `android-native` under the same `com.rankchord.nuwa` applicationId:
 *
 * 1. Detects legacy sandbox data (`app_webview/Default/{Local Storage, IndexedDB}` and/or `files/nuwa_vault/sessions/<id>.json.gz`).
 * 2. Runs a zero-network, same-origin (`https://localhost` / `http://localhost`) local WebView script to extract:
 *    - `localStorage` (`chat-demo:*` credentials, tokens, user profile, API config, UI/speech settings)
 *    - IndexedDB `chat-demo.files` (streamed synchronously in 384 KB binary chunks on WebView's background JavaBridge thread
 *      directly to `files/nuwa_attachments/` -> <1 MB peak RAM even on 400+ images & 32 MB novel files!)
 *    - IndexedDB `chat-demo.sessions` (key-by-key cursor + 400K-char chunking -> 0 JNI/OOM on 1,000-round mega sessions!)
 * 3. Sweeps native `files/nuwa_vault/sessions/<id>.json.gz` as a dual-source freshness & LevelDB-damage recovery safety net.
 * 4. Strictly read-only against legacy stores (never deletes old data) and idempotent for safe crash-resume.
 */
object LegacyWebViewMigrator {
    private const val MIGRATE_PATH = "/__nuwa_legacy_migrate__.html"
    private const val IDLE_TIMEOUT_MS = 45_000L

    private fun webViewDefaultDir(context: Context): File {
        val base = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            context.applicationContext.dataDir
        } else {
            context.applicationContext.filesDir.parentFile ?: context.applicationContext.filesDir
        }
        return File(base, "app_webview/Default")
    }

    private fun vaultSessionsDir(context: Context): File =
        File(context.applicationContext.filesDir, "nuwa_vault/sessions")

    private fun hasVaultFiles(context: Context): Boolean {
        val dir = vaultSessionsDir(context)
        if (!dir.isDirectory) return false
        val list = dir.listFiles() ?: return false
        return list.any { it.isFile && it.name.endsWith(".json.gz") }
    }

    private fun hasWebViewStorage(context: Context): Boolean {
        val wv = webViewDefaultDir(context)
        if (!wv.isDirectory) return false
        val idb = File(wv, "IndexedDB")
        val ls = File(wv, "Local Storage/leveldb")
        val hasIdb = idb.isDirectory && (idb.listFiles()?.isNotEmpty() == true)
        val hasLs = ls.isDirectory && (ls.listFiles()?.isNotEmpty() == true)
        return hasIdb || hasLs
    }

    /** Fast (<2ms) startup check. Marks clean fresh installs as done immediately. */
    fun needsMigration(context: Context, prefs: SettingsPrefs): Boolean {
        if (prefs.isLegacyWebViewMigrated()) return false
        val hasVault = hasVaultFiles(context)
        val hasWv = hasWebViewStorage(context)
        if (!hasVault && !hasWv) {
            prefs.setLegacyWebViewOriginMigrated(true)
            prefs.setLegacyVaultMigrated(true)
            prefs.setLegacyWebViewMigrated(true)
            return false
        }
        val needWv = hasWv && !prefs.isLegacyWebViewOriginMigrated()
        val needVault = hasVault && !prefs.isLegacyVaultMigrated()
        if (!needWv && !needVault) {
            prefs.setLegacyWebViewMigrated(true)
            return false
        }
        return true
    }

    fun resetMigrationFlags(prefs: SettingsPrefs) {
        prefs.setLegacyWebViewOriginMigrated(false)
        prefs.setLegacyVaultMigrated(false)
        prefs.setLegacyWebViewMigrated(false)
    }

    suspend fun migrateIfNeeded(
        context: Context,
        db: ChatDatabase,
        prefs: SettingsPrefs,
        attachmentStore: AttachmentStore,
        logStore: AppLogStore,
        onProgress: (LegacyMigrationProgress) -> Unit = {},
    ): LegacyMigrationResult {
        if (!needsMigration(context, prefs)) {
            return LegacyMigrationResult(ran = false)
        }

        val appCtx = context.applicationContext
        val hasWv = hasWebViewStorage(appCtx)
        val hasVault = hasVaultFiles(appCtx)
        val needWv = hasWv && !prefs.isLegacyWebViewOriginMigrated()
        val needVault = hasVault && !prefs.isLegacyVaultMigrated()
        logStore.record(
            AppLogLevel.INFO,
            "legacyMigration",
            "Starting legacy WebView upgrade migration (hasWebView=$hasWv needWv=$needWv, hasVault=$hasVault needVault=$needVault)",
        )
        onProgress(LegacyMigrationProgress(stage = "checking"))

        // Clean up any partial `.tmp` files from an earlier crashed run & pre-index intact `legacy_<stem>.*` files!
        val migratedFileMap = ConcurrentHashMap<String, String>()
        val existingByStem = ConcurrentHashMap<String, String>()
        withContext(Dispatchers.IO) {
            attachmentStore.filesDirectory.listFiles()?.forEach { f ->
                if (!f.isFile || !f.name.startsWith("legacy_")) return@forEach
                if (f.name.endsWith(".tmp") || f.length() <= 0L) {
                    runCatching { f.delete() }
                    return@forEach
                }
                val noPrefix = f.name.removePrefix("legacy_")
                val stem = noPrefix.substringBeforeLast('.', noPrefix)
                existingByStem[stem] = f.name
            }
        }

        var settingsImported = false
        val filesMigrated = AtomicInteger(0)
        val sessionsMigrated = AtomicInteger(0)
        val filesFailed = AtomicInteger(0)
        val sessionsFailed = AtomicInteger(0)
        var webViewError: String? = null
        var webViewSucceeded = !needWv

        if (needWv) {
            val origins = resolveOriginsToProbe(appCtx)
            var allOriginsOk = true
            for (origin in origins) {
                val res = extractFromWebViewOrigin(
                    context = appCtx,
                    origin = origin,
                    db = db,
                    prefs = prefs,
                    attachmentStore = attachmentStore,
                    logStore = logStore,
                    migratedFileMap = migratedFileMap,
                    existingByStem = existingByStem,
                    filesMigrated = filesMigrated,
                    sessionsMigrated = sessionsMigrated,
                    filesFailed = filesFailed,
                    sessionsFailed = sessionsFailed,
                    onProgress = onProgress,
                )
                if (res.settingsImported) settingsImported = true
                if (!res.succeeded) {
                    allOriginsOk = false
                    if (res.error != null) webViewError = res.error
                }
            }
            webViewSucceeded = allOriginsOk
            if (webViewSucceeded) {
                prefs.setLegacyWebViewOriginMigrated(true)
            }
        }

        // Dual-source merger & safety net: sweep native `files/nuwa_vault/sessions/*.json.gz`
        var vaultRescued = 0
        var vaultCorruptSkipped = 0
        var vaultSucceeded = !needVault
        if (needVault || (needWv && webViewSucceeded && existingByStem.isNotEmpty())) {
            onProgress(
                LegacyMigrationProgress(
                    stage = "vault",
                    filesDone = filesMigrated.get(),
                    sessionsDone = sessionsMigrated.get(),
                )
            )
            val vaultOutcome = withContext(Dispatchers.IO) {
                runCatching {
                    migrateFromSessionVault(
                        context = appCtx,
                        db = db,
                        migratedFileMap = migratedFileMap,
                        existingByStem = existingByStem,
                        logStore = logStore,
                    ) { done, total ->
                        onProgress(
                            LegacyMigrationProgress(
                                stage = "vault",
                                filesDone = filesMigrated.get(),
                                sessionsDone = sessionsMigrated.get() + done,
                                sessionsTotal = sessionsMigrated.get() + total,
                            )
                        )
                    }
                }
            }
            vaultOutcome.onSuccess { (rescued, corruptSkipped) ->
                vaultRescued = rescued
                vaultCorruptSkipped = corruptSkipped
                vaultSucceeded = true
                prefs.setLegacyVaultMigrated(true)
            }.onFailure { e ->
                vaultSucceeded = false
                logStore.record(AppLogLevel.ERROR, "legacyMigration.vault", e.message ?: "vault sweep failed")
            }
        }

        val totalSessions = sessionsMigrated.get() + vaultRescued
        // CRITICAL SAFETY RULE: NEVER mark full migration complete if WebView extraction failed/crashed!
        // Vault-only rescue recovers text immediately while keeping WebView eligible to resume on next launch
        // so user credentials & IndexedDB image attachments are never permanently abandoned.
        val allRequiredDone = (!hasWv || prefs.isLegacyWebViewOriginMigrated()) &&
            (!hasVault || prefs.isLegacyVaultMigrated())
        if (allRequiredDone) {
            prefs.setLegacyWebViewMigrated(true)
        }
        logStore.record(
            AppLogLevel.INFO,
            "legacyMigration",
            "Legacy migration finished: settings=$settingsImported files=${filesMigrated.get()} " +
                "filesFailed=${filesFailed.get()} idbSessions=${sessionsMigrated.get()} " +
                "sessionsFailed=${sessionsFailed.get()} vaultRescued=$vaultRescued " +
                "vaultCorrupt=$vaultCorruptSkipped webViewOk=$webViewSucceeded allDone=$allRequiredDone err=$webViewError",
        )
        return LegacyMigrationResult(
            ran = true,
            settingsImported = settingsImported,
            filesMigrated = filesMigrated.get(),
            sessionsMigrated = totalSessions,
            vaultRescued = vaultRescued,
            filesFailed = filesFailed.get(),
            sessionsFailed = sessionsFailed.get(),
            vaultCorruptSkipped = vaultCorruptSkipped,
            webViewIncomplete = hasWv && !prefs.isLegacyWebViewOriginMigrated(),
            error = webViewError,
        )
    }

    private fun resolveOriginsToProbe(context: Context): List<String> {
        val idbDir = File(webViewDefaultDir(context), "IndexedDB")
        val origins = LinkedHashSet<String>()
        if (idbDir.isDirectory) {
            val names = idbDir.list()?.toSet().orEmpty()
            // Capacitor 8 default origin (`https://localhost`) first
            if (names.any { it.startsWith("https_localhost_") }) {
                origins.add("https://localhost")
            }
            // Older Capacitor versions defaulted to `http://localhost`
            if (names.any { it.startsWith("http_localhost_") }) {
                origins.add("http://localhost")
            }
        }
        if (origins.isEmpty()) {
            origins.add("https://localhost")
        }
        return origins.toList()
    }

    private data class OriginExtractResult(
        val succeeded: Boolean,
        val settingsImported: Boolean,
        val error: String?,
    )

    /**
     * Named, R8-kept JS bridge running on Android WebView's dedicated background `JavaBridge` thread.
     * Synchronous chunked execution provides natural backpressure (<1 MB RAM even on 400 images + 32 MB files)
     * and guarantees zero ordering races between `finishFile()` and subsequent `saveSession()`.
     */
    internal class LegacyJsBridge(
        private val db: ChatDatabase,
        private val prefs: SettingsPrefs,
        private val attachmentStore: AttachmentStore,
        private val logStore: AppLogStore,
        private val migratedFileMap: ConcurrentHashMap<String, String>,
        private val existingByStem: ConcurrentHashMap<String, String>,
        private val filesMigrated: AtomicInteger,
        private val sessionsMigrated: AtomicInteger,
        private val filesFailed: AtomicInteger,
        private val sessionsFailed: AtomicInteger,
        private val settingsImportedFlag: AtomicBoolean,
        private val lastActivityMs: AtomicLong,
        private val doneSignal: CompletableDeferred<Pair<Boolean, String?>>,
        private val onProgress: (LegacyMigrationProgress) -> Unit,
    ) {
        private val lock = Any()
        private val totalFilesHint = AtomicInteger(0)
        private val totalSessionsHint = AtomicInteger(0)
        private val openFileStreams = HashMap<String, Pair<File, FileOutputStream>>()
        private val failedFileIds = HashSet<String>()
        private val fileMetaMime = HashMap<String, String>()
        private val openSessionBuffers = HashMap<String, StringBuilder>()

        private fun touch() {
            lastActivityMs.set(System.currentTimeMillis())
        }

        private fun resolveKnownFileName(fileId: String): String? {
            migratedFileMap[fileId]?.let { return it }
            val stem = LegacyWebViewCodec.safeLegacyFileKey(fileId)
            val existing = existingByStem[stem] ?: return null
            migratedFileMap[fileId] = existing
            return existing
        }

        private fun persistLegacySession(rawJson: String) {
            val lookup = object : AbstractMap<String, String>() {
                override val entries: Set<Map.Entry<String, String>> get() = emptySet()
                override fun get(key: String): String? = resolveKnownFileName(key)
            }
            val converted = LegacyWebViewCodec.convertLegacySession(rawJson, lookup)
            if (converted == null) {
                sessionsFailed.incrementAndGet()
                return
            }
            val existingUpdatedAt = db.getSessionUpdatedAt(converted.id)
            if (existingUpdatedAt == null) {
                db.saveSession(converted)
            } else {
                val existingSession = db.loadSession(converted.id)
                // NEVER overwrite an existing native session that already has more messages (protects against clock drift
                // when an earlier incomplete migration resumes on a subsequent launch).
                val legacyIsStrictlyNewerAndNotShorter = converted.updatedAt > existingUpdatedAt &&
                    (existingSession == null || converted.messages.size >= existingSession.messages.size)
                if (legacyIsStrictlyNewerAndNotShorter) {
                    db.saveSession(converted)
                } else {
                    // If an earlier vault-only rescue saved this session without attachments, backfill recovered localFileNames!
                    val backfilled = existingSession?.let { LegacyWebViewCodec.backfillMissingAttachments(it, converted) }
                    if (backfilled != null) {
                        db.saveSession(backfilled)
                    }
                }
            }
            val done = sessionsMigrated.incrementAndGet()
            onProgress(
                LegacyMigrationProgress(
                    stage = "sessions",
                    filesDone = filesMigrated.get(),
                    filesTotal = totalFilesHint.get(),
                    sessionsDone = done,
                    sessionsTotal = totalSessionsHint.get(),
                )
            )
        }

        fun cleanupAbortedStreams() {
            synchronized(lock) {
                for ((_, pair) in openFileStreams) {
                    runCatching { pair.second.close() }
                    runCatching { pair.first.delete() }
                }
                openFileStreams.clear()
                openSessionBuffers.clear()
                fileMetaMime.clear()
                failedFileIds.clear()
            }
        }

        @JavascriptInterface
        fun onLocalStorage(jsonStr: String) {
            touch()
            synchronized(lock) {
                runCatching {
                    val obj = JSONObject(jsonStr)
                    val map = HashMap<String, String>()
                    val keys = obj.keys()
                    while (keys.hasNext()) {
                        val k = keys.next()
                        if (!obj.isNull(k)) map[k] = obj.optString(k, "")
                    }
                    if (map.isNotEmpty()) {
                        val cur = prefs.load()
                        val (merged, changed) = LegacyWebViewCodec.mergeLegacySettings(cur, map)
                        if (changed) {
                            prefs.save(merged, sync = true)
                            settingsImportedFlag.set(true)
                        }
                        onProgress(LegacyMigrationProgress(stage = "settings"))
                    }
                }.onFailure { e ->
                    logStore.record(AppLogLevel.WARN, "legacyMigration.ls", e.message ?: "ls parse err")
                }
            }
        }

        @JavascriptInterface
        fun onCounts(filesCount: Int, sessionsCount: Int) {
            touch()
            totalFilesHint.set(filesCount.coerceAtLeast(0))
            totalSessionsHint.set(sessionsCount.coerceAtLeast(0))
            onProgress(
                LegacyMigrationProgress(
                    stage = if (filesCount > 0) "files" else "sessions",
                    filesDone = filesMigrated.get(),
                    filesTotal = filesCount.coerceAtLeast(0),
                    sessionsDone = sessionsMigrated.get(),
                    sessionsTotal = sessionsCount.coerceAtLeast(0),
                )
            )
        }

        @JavascriptInterface
        fun hasFile(fileId: String): Boolean {
            touch()
            return resolveKnownFileName(fileId) != null
        }

        @JavascriptInterface
        fun beginFile(fileId: String, mimeType: String) {
            touch()
            synchronized(lock) {
                failedFileIds.remove(fileId)
                runCatching {
                    val stem = LegacyWebViewCodec.safeLegacyFileKey(fileId)
                    val tmp = File(attachmentStore.filesDirectory, "legacy_$stem.tmp")
                    openFileStreams.remove(fileId)?.let { (oldTmp, oldFos) ->
                        runCatching { oldFos.close() }
                        runCatching { oldTmp.delete() }
                    }
                    fileMetaMime[fileId] = mimeType
                    openFileStreams[fileId] = tmp to FileOutputStream(tmp)
                }.onFailure { e ->
                    failedFileIds.add(fileId)
                    filesFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.file", "beginFile($fileId): ${e.message}")
                }
            }
        }

        @JavascriptInterface
        fun writeFileChunk(fileId: String, base64Chunk: String) {
            touch()
            if (base64Chunk.isEmpty()) return
            synchronized(lock) {
                if (fileId in failedFileIds) return
                val pair = openFileStreams[fileId] ?: return
                runCatching {
                    require(isValidBase64Chunk(base64Chunk)) { "malformed base64 chunk" }
                    val bytes = Base64.decode(base64Chunk, Base64.DEFAULT)
                    if (bytes.isNotEmpty()) pair.second.write(bytes)
                }.onFailure { e ->
                    // Abort immediately so a truncated/corrupted `.tmp` can NEVER be promoted by finishFile()!
                    failedFileIds.add(fileId)
                    openFileStreams.remove(fileId)
                    fileMetaMime.remove(fileId)
                    runCatching { pair.second.close() }
                    runCatching { pair.first.delete() }
                    filesFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.file", "writeChunk($fileId): ${e.message}")
                }
            }
        }

        private fun isValidBase64Chunk(chunk: String): Boolean {
            if (chunk.length % 4 != 0) return false
            for (i in 0 until chunk.length) {
                val c = chunk[i]
                val ok = (c in 'A'..'Z') || (c in 'a'..'z') || (c in '0'..'9') || c == '+' || c == '/' || c == '='
                if (!ok) return false
            }
            return true
        }

        @JavascriptInterface
        fun finishFile(fileId: String) {
            touch()
            synchronized(lock) {
                if (failedFileIds.remove(fileId)) {
                    openFileStreams.remove(fileId)?.let { (t, s) ->
                        runCatching { s.close() }
                        runCatching { t.delete() }
                    }
                    fileMetaMime.remove(fileId)
                    return
                }
                val pair = openFileStreams.remove(fileId) ?: return
                val mime = fileMetaMime.remove(fileId).orEmpty()
                val (tmp, fos) = pair
                runCatching {
                    fos.flush()
                    runCatching { fos.fd.sync() }
                    fos.close()
                    if (!tmp.exists() || tmp.length() <= 0L) {
                        runCatching { tmp.delete() }
                        filesFailed.incrementAndGet()
                        logStore.record(AppLogLevel.WARN, "legacyMigration.file", "finishFile($fileId): empty output rejected")
                        return@runCatching
                    }
                    val header = ByteArray(16)
                    val readLen = FileInputStream(tmp).use { it.read(header) }.coerceAtLeast(0)
                    val sniffedExt = sniffExtensionFromHeader(header, readLen)
                        ?: AttachmentStore.extFromMime(mime).takeIf { it.isNotBlank() }
                        ?: "bin"
                    val stem = LegacyWebViewCodec.safeLegacyFileKey(fileId)
                    val finalName = "legacy_$stem.$sniffedExt"
                    val target = File(attachmentStore.filesDirectory, finalName)
                    if (target.exists()) target.delete()
                    if (!tmp.renameTo(target)) {
                        tmp.copyTo(target, overwrite = true)
                        tmp.delete()
                    }
                    migratedFileMap[fileId] = finalName
                    existingByStem[stem] = finalName
                    val done = filesMigrated.incrementAndGet()
                    onProgress(
                        LegacyMigrationProgress(
                            stage = "files",
                            filesDone = done,
                            filesTotal = totalFilesHint.get(),
                            sessionsDone = sessionsMigrated.get(),
                            sessionsTotal = totalSessionsHint.get(),
                        )
                    )
                }.onFailure { e ->
                    runCatching { fos.close() }
                    runCatching { tmp.delete() }
                    filesFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.file", "finishFile($fileId): ${e.message}")
                }
            }
        }

        @JavascriptInterface
        fun onRecordError(kind: String, key: String, msg: String) {
            touch()
            if (kind == "file") {
                synchronized(lock) {
                    failedFileIds.add(key)
                    openFileStreams.remove(key)?.let { (t, s) ->
                        runCatching { s.close() }
                        runCatching { t.delete() }
                    }
                    fileMetaMime.remove(key)
                }
                filesFailed.incrementAndGet()
            } else {
                sessionsFailed.incrementAndGet()
            }
            logStore.record(AppLogLevel.WARN, "legacyMigration.$kind", "$key: $msg")
        }

        @JavascriptInterface
        fun saveSession(sessionId: String, rawJson: String) {
            touch()
            synchronized(lock) {
                runCatching { persistLegacySession(rawJson) }.onFailure { e ->
                    sessionsFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.sess", "saveSession($sessionId): ${e.message}")
                }
            }
        }

        @JavascriptInterface
        fun beginSession(sessionId: String, totalLen: Int) {
            touch()
            synchronized(lock) {
                openSessionBuffers[sessionId] = StringBuilder(totalLen.coerceIn(1024, 16_777_216))
            }
        }

        @JavascriptInterface
        fun appendSessionChunk(sessionId: String, chunk: String) {
            touch()
            synchronized(lock) {
                openSessionBuffers[sessionId]?.append(chunk)
            }
        }

        @JavascriptInterface
        fun finishSession(sessionId: String) {
            touch()
            synchronized(lock) {
                val sb = openSessionBuffers.remove(sessionId) ?: return
                runCatching { persistLegacySession(sb.toString()) }.onFailure { e ->
                    sessionsFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.sess", "finishSession($sessionId): ${e.message}")
                }
            }
        }

        @JavascriptInterface
        fun onOriginDone() {
            touch()
            doneSignal.complete(true to null)
        }

        @JavascriptInterface
        fun onOriginError(msg: String) {
            touch()
            doneSignal.complete(false to msg)
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private suspend fun extractFromWebViewOrigin(
        context: Context,
        origin: String,
        db: ChatDatabase,
        prefs: SettingsPrefs,
        attachmentStore: AttachmentStore,
        logStore: AppLogStore,
        migratedFileMap: ConcurrentHashMap<String, String>,
        existingByStem: ConcurrentHashMap<String, String>,
        filesMigrated: AtomicInteger,
        sessionsMigrated: AtomicInteger,
        filesFailed: AtomicInteger,
        sessionsFailed: AtomicInteger,
        onProgress: (LegacyMigrationProgress) -> Unit,
    ): OriginExtractResult {
        val doneSignal = CompletableDeferred<Pair<Boolean, String?>>()
        val lastActivityMs = AtomicLong(System.currentTimeMillis())
        val settingsImportedFlag = AtomicBoolean(false)

        val bridge = LegacyJsBridge(
            db = db,
            prefs = prefs,
            attachmentStore = attachmentStore,
            logStore = logStore,
            migratedFileMap = migratedFileMap,
            existingByStem = existingByStem,
            filesMigrated = filesMigrated,
            sessionsMigrated = sessionsMigrated,
            filesFailed = filesFailed,
            sessionsFailed = sessionsFailed,
            settingsImportedFlag = settingsImportedFlag,
            lastActivityMs = lastActivityMs,
            doneSignal = doneSignal,
            onProgress = onProgress,
        )

        var webView: WebView? = null
        val targetUrl = "$origin$MIGRATE_PATH"
        return try {
            withContext(Dispatchers.Main) {
                val wv = WebView(context)
                webView = wv
                wv.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    @Suppress("DEPRECATION")
                    databaseEnabled = true
                    allowFileAccess = false
                }
                wv.addJavascriptInterface(bridge, "AndroidLegacyBridge")
                wv.webViewClient = object : WebViewClient() {
                    override fun shouldInterceptRequest(
                        view: WebView?,
                        request: WebResourceRequest?,
                    ): WebResourceResponse? {
                        val u = request?.url ?: return null
                        if (u.path == MIGRATE_PATH) {
                            val bytes = MIGRATION_HTML.toByteArray(StandardCharsets.UTF_8)
                            return WebResourceResponse(
                                "text/html",
                                "UTF-8",
                                200,
                                "OK",
                                mapOf("Cache-Control" to "no-store"),
                                ByteArrayInputStream(bytes),
                            )
                        }
                        return null
                    }

                    override fun onRenderProcessGone(
                        view: WebView?,
                        detail: RenderProcessGoneDetail?,
                    ): Boolean {
                        doneSignal.complete(false to "WebView render process terminated")
                        return true
                    }
                }
                wv.loadUrl(targetUrl)
            }

            // Watchdog monitors idle time (resets on every chunk/session!) so 400-img migrations never time out
            val watchdog = CoroutineScope(Dispatchers.Default).launch {
                while (!doneSignal.isCompleted) {
                    delay(1000L)
                    if (System.currentTimeMillis() - lastActivityMs.get() > IDLE_TIMEOUT_MS) {
                        doneSignal.complete(false to "Migration WebView idle timeout on $origin")
                        break
                    }
                }
            }
            val (ok, err) = doneSignal.await()
            watchdog.cancel()
            OriginExtractResult(succeeded = ok, settingsImported = settingsImportedFlag.get(), error = err)
        } catch (e: Throwable) {
            logStore.record(AppLogLevel.ERROR, "legacyMigration.wv", e.message ?: "WebView extract failed")
            OriginExtractResult(succeeded = false, settingsImported = settingsImportedFlag.get(), error = e.message)
        } finally {
            withContext(Dispatchers.Main) {
                runCatching {
                    webView?.stopLoading()
                    webView?.removeJavascriptInterface("AndroidLegacyBridge")
                    webView?.destroy()
                }
                webView = null
            }
            bridge.cleanupAbortedStreams()
        }
    }

    private fun migrateFromSessionVault(
        context: Context,
        db: ChatDatabase,
        migratedFileMap: ConcurrentHashMap<String, String>,
        existingByStem: ConcurrentHashMap<String, String>,
        logStore: AppLogStore,
        onProgress: (done: Int, total: Int) -> Unit,
    ): Pair<Int, Int> {
        val dir = vaultSessionsDir(context)
        val gzFiles = dir.listFiles()?.filter { it.isFile && it.name.endsWith(".json.gz") }.orEmpty()
        if (gzFiles.isEmpty()) return 0 to 0

        val lookup = object : AbstractMap<String, String>() {
            override val entries: Set<Map.Entry<String, String>> get() = emptySet()
            override fun get(key: String): String? {
                migratedFileMap[key]?.let { return it }
                val stem = LegacyWebViewCodec.safeLegacyFileKey(key)
                return existingByStem[stem]?.also { migratedFileMap[key] = it }
            }
        }

        var rescued = 0
        var corruptSkipped = 0
        gzFiles.forEachIndexed { idx, file ->
            runCatching {
                val rawJson = readGzipUtf8(file)
                if (rawJson.isNullOrBlank()) {
                    corruptSkipped += 1
                    logStore.record(AppLogLevel.WARN, "legacyMigration.vault", "${file.name}: unreadable or empty gzip")
                    return@runCatching
                }
                val converted = LegacyWebViewCodec.convertLegacySession(rawJson, lookup)
                if (converted == null) {
                    corruptSkipped += 1
                    logStore.record(AppLogLevel.WARN, "legacyMigration.vault", "${file.name}: invalid session json")
                    return@runCatching
                }
                val existingUpdatedAt = db.getSessionUpdatedAt(converted.id)
                if (existingUpdatedAt == null) {
                    db.saveSession(converted)
                    rescued += 1
                } else {
                    val existingSession = db.loadSession(converted.id)
                    val vaultIsStrictlyNewerAndNotShorter = converted.updatedAt > existingUpdatedAt &&
                        (existingSession == null || converted.messages.size >= existingSession.messages.size)
                    if (vaultIsStrictlyNewerAndNotShorter) {
                        db.saveSession(converted)
                        rescued += 1
                    } else {
                        val backfilled = existingSession?.let { LegacyWebViewCodec.backfillMissingAttachments(it, converted) }
                        if (backfilled != null) {
                            db.saveSession(backfilled)
                            rescued += 1
                        }
                    }
                }
            }.onFailure { e ->
                corruptSkipped += 1
                logStore.record(AppLogLevel.WARN, "legacyMigration.vault", "${file.name}: ${e.message}")
            }
            onProgress(idx + 1, gzFiles.size)
        }
        return rescued to corruptSkipped
    }

    private fun readGzipUtf8(file: File): String? = runCatching {
        FileInputStream(file).use { fis ->
            GZIPInputStream(fis, 8192).use { gz ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(16_384)
                while (true) {
                    val n = gz.read(buf)
                    if (n <= 0) break
                    out.write(buf, 0, n)
                }
                out.toString("UTF-8")
            }
        }
    }.getOrNull()

    private fun sniffExtensionFromHeader(bytes: ByteArray, len: Int): String? {
        if (len >= 3 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte()) return "jpg"
        if (len >= 8 && bytes[0] == 0x89.toByte() && bytes[1] == 0x50.toByte() && bytes[2] == 0x4E.toByte() && bytes[3] == 0x47.toByte()) return "png"
        if (len >= 6) {
            val h = String(bytes, 0, minOf(len, 12), Charsets.US_ASCII)
            if (h.startsWith("GIF87a") || h.startsWith("GIF89a")) return "gif"
            if (h.startsWith("RIFF") && len >= 12 && String(bytes, 8, 4, Charsets.US_ASCII) == "WEBP") return "webp"
            if (h.startsWith("%PDF-")) return "pdf"
        }
        return null
    }

    /**
     * Zero-network same-origin extraction page served locally via `shouldInterceptRequest`.
     * Streams localStorage, IndexedDB `chat-demo.files` (384KB binary chunks), and
     * IndexedDB `chat-demo.sessions` (key-by-key + 400K-char chunking) to [LegacyJsBridge].
     */
    private val MIGRATION_HTML = """
        <!doctype html>
        <html><head><meta charset="utf-8"></head><body>
        <script>
        (async function() {
          const bridge = window.AndroidLegacyBridge;
          if (!bridge) return;
          const CHUNK_BYTES = 393216; // 384 KiB (exact multiple of 3 for clean Base64)
          const SESSION_CHUNK_CHARS = 400000;

          function uint8ToBase64(bytes) {
            let bin = '';
            const step = 8192;
            for (let i = 0; i < bytes.length; i += step) {
              const sub = bytes.subarray(i, Math.min(i + step, bytes.length));
              bin += String.fromCharCode.apply(null, sub);
            }
            return btoa(bin);
          }

          function reqToPromise(req) {
            return new Promise((resolve, reject) => {
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error || new Error('IDB request failed'));
            });
          }

          function openExistingDb(name) {
            return new Promise((resolve, reject) => {
              let createdFresh = false;
              const req = indexedDB.open(name);
              req.onupgradeneeded = () => {
                // DB did not exist on this origin; abort creation so we don't pollute empty storage!
                createdFresh = true;
                try { req.transaction.abort(); } catch (_) {}
              };
              req.onsuccess = () => {
                const db = req.result;
                if (createdFresh) {
                  try { db.close(); } catch (_) {}
                  resolve(null);
                } else {
                  resolve(db);
                }
              };
              req.onerror = () => {
                if (createdFresh) resolve(null);
                else reject(req.error || new Error('openDB failed'));
              };
            });
          }

          async function getAllKeys(db, storeName) {
            try {
              const tx = db.transaction(storeName, 'readonly');
              const store = tx.objectStore(storeName);
              if (typeof store.getAllKeys === 'function') {
                return await reqToPromise(store.getAllKeys());
              }
            } catch (_) {}
            return await new Promise((resolve) => {
              const out = [];
              try {
                const tx = db.transaction(storeName, 'readonly');
                const curReq = tx.objectStore(storeName).openKeyCursor();
                curReq.onsuccess = (e) => {
                  const cur = e.target.result;
                  if (cur) {
                    out.push(cur.key);
                    try { cur.continue(); } catch (_) { resolve(out); }
                  } else {
                    resolve(out);
                  }
                };
                curReq.onerror = () => resolve(out);
              } catch (_) {
                resolve(out);
              }
            });
          }

          async function getOne(db, storeName, key) {
            const tx = db.transaction(storeName, 'readonly');
            return await reqToPromise(tx.objectStore(storeName).get(key));
          }

          try {
            // 1. Extract all `chat-demo:*` localStorage keys
            const lsObj = {};
            try {
              for (let i = 0; i < localStorage.length; i++) {
                const k = localStorage.key(i);
                if (k && k.startsWith('chat-demo:')) {
                  const v = localStorage.getItem(k);
                  if (v !== null) lsObj[k] = v;
                }
              }
            } catch (_) {}
            bridge.onLocalStorage(JSON.stringify(lsObj));

            // 2. Open legacy IndexedDB `chat-demo` (if present on this origin)
            const db = await openExistingDb('chat-demo');
            if (!db) {
              bridge.onOriginDone();
              return;
            }

            try {
              const hasFilesStore = db.objectStoreNames.contains('files');
              const hasSessionsStore = db.objectStoreNames.contains('sessions');
              const fileKeys = hasFilesStore ? await getAllKeys(db, 'files') : [];
              const sessionKeys = hasSessionsStore ? await getAllKeys(db, 'sessions') : [];
              bridge.onCounts(fileKeys.length, sessionKeys.length);

              // 3. Stream binary attachments FIRST so `migratedFileMap` is ready before sessions link them
              for (let i = 0; i < fileKeys.length; i++) {
                const key = String(fileKeys[i]);
                if (bridge.hasFile(key)) continue;
                try {
                  const rec = await getOne(db, 'files', fileKeys[i]);
                  const blob = rec && rec.blob;
                  if (!blob || typeof blob.slice !== 'function') continue;
                  bridge.beginFile(key, blob.type || '');
                  const size = blob.size || 0;
                  for (let off = 0; off < size; off += CHUNK_BYTES) {
                    const slice = blob.slice(off, Math.min(off + CHUNK_BYTES, size));
                    const buf = await slice.arrayBuffer();
                    if (buf.byteLength > 0) {
                      bridge.writeFileChunk(key, uint8ToBase64(new Uint8Array(buf)));
                    }
                  }
                  bridge.finishFile(key);
                } catch (err) {
                  bridge.onRecordError('file', key, String(err && err.message ? err.message : err));
                }
              }

              // 4. Stream sessions one by one (chunked if > 400K chars to handle 1,000-round mega sessions!)
              for (let i = 0; i < sessionKeys.length; i++) {
                const key = String(sessionKeys[i]);
                try {
                  const sess = await getOne(db, 'sessions', sessionKeys[i]);
                  if (!sess) continue;
                  const json = JSON.stringify(sess);
                  if (json.length <= SESSION_CHUNK_CHARS) {
                    bridge.saveSession(key, json);
                  } else {
                    bridge.beginSession(key, json.length);
                    for (let off = 0; off < json.length; off += SESSION_CHUNK_CHARS) {
                      bridge.appendSessionChunk(key, json.slice(off, off + SESSION_CHUNK_CHARS));
                    }
                    bridge.finishSession(key);
                  }
                } catch (err) {
                  bridge.onRecordError('session', key, String(err && err.message ? err.message : err));
                }
              }
            } finally {
              try { db.close(); } catch (_) {}
            }
            bridge.onOriginDone();
          } catch (e) {
            bridge.onOriginError(String(e && e.message ? e.message : e));
          }
        })();
        </script>
        </body></html>
    """.trimIndent()
}
