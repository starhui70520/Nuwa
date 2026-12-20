package com.rankchord.nuwa.nativeapp.service

import android.content.Context
import android.content.SharedPreferences
import android.util.Base64
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.data.AppLogLevel
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.ClientDiagnostics
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.BasicFileAttributes
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.zip.GZIPInputStream
import java.util.zip.ZipException

/**
 * 模块职责：同包名（`com.rankchord.nuwa`）从旧版 Capacitor/WebView 升级至原生客户端的双源（离屏同源 WebView + 原生 `nuwa_vault` GZIP 保险库）只读幂等原地迁移总控器。
 * 调用链与依赖：在应用启动初始化阶段由后台迁移协程调用 [migrateIfNeeded]（或由工作线程调用 [needsMigration] 探测）；
 * 下游协同 [LegacyMigrationPage]、[LegacyMigrationDocument]、[LegacyMigrationChannel]、[LegacyWebViewCodec]、[ChatDatabase]、[SettingsPrefs]、[AttachmentStore] 与 [AppLogStore]。
 * 核心约束与容错边界：
 * 1. 只读不毁源与防幽灵复活（[SessionRetries]）：全程对旧版 LevelDB 与 `nuwa_vault` 只读不删；首次全量扫描后仅持久化失败记录键集合，且已存在原生会话标记 `existingOnly`，防止重跑时将用户已主动删除的会话“借尸还魂”。
 * 2. 双源互补与永不弃权铁律：即使 WebView 渲染进程崩溃，仍立即扫描 `nuwa_vault` 抢救对话正文，但此时绝不置位全局 `LegacyWebViewMigrated` 完成标志，确保下次启动继续尝试恢复旧版登录凭据与 IndexedDB 图片附件，并通过 `backfillMissingAttachments` 无缝补齐。
 * 3. 附件分块原子落盘：每块 384 KiB Base64 严格校验字符集、累计长度与 128 MiB 剩余磁盘空间，`fd.sync()` 并嗅探魔数扩展名后以 `ATOMIC_MOVE` 发布为 `legacy_<stem>.<ext>`。
 */
data class LegacyMigrationProgress(
    val stage: String, // "checking" | "settings" | "files" | "sessions" | "vault"
    val filesDone: Int = 0,
    val filesTotal: Int = 0,
    val sessionsDone: Int = 0,
    val sessionsTotal: Int = 0,
)

/** 旧版数据升级迁移执行结果统计与未完成分项状态快照。 */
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
    val vaultIncomplete: Boolean = false,
)

/**
 * Lossless, non-destructive in-place upgrade migrator from legacy Capacitor/WebView (`chat-demo`)
 * to native `android-native` under the same `com.rankchord.nuwa` applicationId:
 *
 * 1. Detects legacy sandbox data (`app_webview/Default/{Local Storage, IndexedDB}` and/or `files/nuwa_vault/sessions/<id>.json.gz`).
 * 2. Runs a zero-network, same-origin (`https://localhost` / `http://localhost`) local WebView script to extract:
 *    - `localStorage` (`chat-demo:*` credentials, tokens, user profile, API config, UI/speech settings)
 *    - IndexedDB attachments, acknowledged one 384 KiB chunk at a time after each disk write
 *    - IndexedDB sessions, scanned in key batches and transferred in 400,000-character slices
 * 3. Sweeps native `files/nuwa_vault/sessions/<id>.json.gz` as a dual-source freshness & LevelDB-damage recovery safety net.
 * 4. Strictly read-only against legacy stores (never deletes old data) and idempotent for safe crash-resume.
 */
object LegacyWebViewMigrator {
    private const val VAULT_PROGRESS_ROWS = 64

    /**
     * After a complete scan, retry only the records that failed to reach SQLite.
     * Replaying a successful import could otherwise resurrect a subsequently deleted chat.
     * No session payloads, credentials or attachment data are kept here.
     */
    internal class SessionRetries(
        private val prefs: SharedPreferences? = null,
        private val source: String = "",
    ) {
        private val previous = prefs?.getStringSet(source, null)
        private val pending = previous.orEmpty().toMutableSet()
        private val existingOnly = prefs?.getStringSet("$source.existing", null).orEmpty().toMutableSet()

        val resuming get() = previous != null
        val needsSettings = !resuming || prefs?.getBoolean("$source.settings", false) == true
        fun accepts(key: String) = previous?.contains(key) != false
        fun canInsert(key: String) = key !in existingOnly
        fun requireExisting(key: String) { existingOnly.add(key) }
        fun defer(key: String) { pending.add(key) }
        fun resolved(key: String) {
            pending.remove(key)
            existingOnly.remove(key)
        }

        fun finish(settingsFailed: Boolean = false): Boolean {
            if (prefs != null && (previous != null || pending.isNotEmpty() || settingsFailed)) {
                val edit = prefs.edit()
                // An empty set while settings are pending means every session was committed.
                if (pending.isEmpty() && !settingsFailed) edit.remove(source)
                else edit.putStringSet(source, pending.toSet())
                if (settingsFailed) edit.putBoolean("$source.settings", true)
                else edit.remove("$source.settings")
                if (existingOnly.isEmpty()) edit.remove("$source.existing")
                else edit.putStringSet("$source.existing", existingOnly)
                if (!edit.commit()) return false
            }
            return pending.isEmpty() && !settingsFailed
        }
    }

    private fun sessionRetries(context: Context, source: String) = SessionRetries(
        context.getSharedPreferences("nuwa_legacy_session_retries", Context.MODE_PRIVATE), source,
    )

    private data class CandidateResult(val session: ChatSession?, val retryable: Boolean)

    // The native strict decoder rejects malformed child records. Duplicate IDs
    // are a permanent source error and must not be replayed forever.
    private fun candidate(raw: String, files: Map<String, String>): CandidateResult {
        // Migration must be lossless. A malformed child record makes the whole
        // candidate retryable so a partial conversation is never committed as
        // if it were complete.
        val converted = LegacyWebViewCodec.convertLegacySession(raw, files, strict = true)
            ?: return CandidateResult(null, retryable = true)
        val ids = hashSetOf<String>()
        return if (converted.messages.all { message -> ids.add(message.id) }) {
            CandidateResult(converted, retryable = false)
        } else {
            CandidateResult(null, retryable = false)
        }
    }

    /** Keep the existence check, strict decode, freshness check and write in one WAL transaction. */
    private fun mergeLegacySession(
        db: ChatDatabase, candidate: ChatSession, retries: SessionRetries, key: String,
    ): Boolean =
        db.writableDatabase.transaction(exclusive = false) {
            val timestamp = db.getSessionUpdatedAt(candidate.id)
            val next = if (timestamp == null) {
                // The user may have explicitly deleted a damaged native chat between attempts.
                if (!retries.canInsert(key)) return@transaction false
                candidate
            } else {
                // A failed decode does not establish that the native conversation is empty.
                retries.requireExisting(key)
                val current = checkNotNull(db.loadSession(candidate.id)) { "Native session unreadable" }
                if (candidate.updatedAt > maxOf(timestamp, current.updatedAt) &&
                    candidate.messages.size >= current.messages.size
                ) candidate else LegacyWebViewCodec.backfillMissingAttachments(current, candidate)
            } ?: return@transaction false
            // SearchJournal is populated by the primary write, including an attachment-only repair.
            db.saveSession(next, updateSearchIndex = false)
            true
        }

    private fun webViewDefaultDir(context: Context): File =
        File(context.applicationContext.dataDir, "app_webview/Default")

    private fun vaultSessionsDir(context: Context): File =
        File(context.applicationContext.filesDir, "nuwa_vault/sessions")

    // A missing optional directory is normal on a fresh install. Other failures must not
    // be taken as evidence that there is nothing to migrate.
    private fun entriesIfPresent(directory: File) = try {
        Files.newDirectoryStream(directory.toPath())
    } catch (_: NoSuchFileException) {
        null
    }

    private fun hasVaultFiles(context: Context, job: Job?): Boolean =
        entriesIfPresent(vaultSessionsDir(context))?.use { entries ->
            entries.any { path ->
                job?.ensureActive()
                path.fileName.toString().endsWith(".json.gz") &&
                    Files.readAttributes(path, BasicFileAttributes::class.java).isRegularFile
            }
        } == true

    private fun hasWebViewStorage(context: Context): Boolean {
        val wv = webViewDefaultDir(context)
        fun populated(name: String) = entriesIfPresent(File(wv, name))?.use { it.iterator().hasNext() } == true
        return populated("IndexedDB") || populated("Local Storage/leveldb")
    }

    private data class MigrationPlan(
        val hasWv: Boolean, val hasVault: Boolean, val needWv: Boolean, val needVault: Boolean,
    )

    /** Synchronous probe for callers already on a worker thread. */
    fun needsMigration(context: Context, prefs: SettingsPrefs): Boolean =
        migrationPlan(context, prefs, null) != null

    private fun migrationPlan(context: Context, prefs: SettingsPrefs, job: Job?): MigrationPlan? {
        if (prefs.isLegacyWebViewMigrated()) return null
        val hasVault = hasVaultFiles(context, job)
        val hasWv = hasWebViewStorage(context)
        job?.ensureActive()
        if (!hasVault && !hasWv) {
            prefs.setAllLegacyMigrationFlags(true)
            return null
        }
        val needWv = hasWv && !prefs.isLegacyWebViewOriginMigrated()
        val needVault = hasVault && !prefs.isLegacyVaultMigrated()
        if (!needWv && !needVault) {
            prefs.setLegacyWebViewMigrated(true)
            return null
        }
        return MigrationPlan(hasWv, hasVault, needWv, needVault)
    }

    /** 重置所有旧版迁移完成标记（供设置页手动重新触发历史数据扫描恢复使用）。 */
    fun resetMigrationFlags(prefs: SettingsPrefs) {
        prefs.setAllLegacyMigrationFlags(false)
    }

    /**
     * 按需执行双源增量升级迁移：清理上次崩溃残留 `.tmp`、预索引已迁移 `legacy_*` 附件、按 `https://localhost` -> `http://localhost` 顺序提取 WebView 存储，并以 `nuwa_vault` GZIP 会话库做新鲜度合并与兜底抢救。
     */
    suspend fun migrateIfNeeded(
        context: Context,
        db: ChatDatabase,
        prefs: SettingsPrefs,
        attachmentStore: AttachmentStore,
        logStore: AppLogStore,
        onProgress: (LegacyMigrationProgress) -> Unit = {},
    ): LegacyMigrationResult = withContext(Dispatchers.IO) {
        val appCtx = context.applicationContext
        val job = coroutineContext.job
        val (hasWv, hasVault, needWv, needVault) = migrationPlan(appCtx, prefs, job)
            ?: return@withContext LegacyMigrationResult(ran = false)
        logStore.record(
            AppLogLevel.INFO,
            "legacyMigration",
            "Starting legacy WebView upgrade migration (hasWebView=$hasWv needWv=$needWv, hasVault=$hasVault needVault=$needVault)",
        )
        onProgress(LegacyMigrationProgress(stage = "checking"))

        // Clean up any partial `.tmp` files from an earlier crashed run & pre-index intact `legacy_<stem>.*` files!
        val migratedFileMap = ConcurrentHashMap<String, String>()
        val existingByStem = ConcurrentHashMap<String, String>()
        Files.newDirectoryStream(attachmentStore.filesDirectory.toPath()).use { entries ->
            for (path in entries) {
                job.ensureActive()
                val name = path.fileName.toString()
                if (!name.startsWith("legacy_")) continue
                val attrs = Files.readAttributes(path, BasicFileAttributes::class.java)
                if (!attrs.isRegularFile) continue
                if (name.endsWith(".tmp") || attrs.size() <= 0L) {
                    runCatching { Files.deleteIfExists(path) }
                    continue
                }
                existingByStem[name.removePrefix("legacy_").substringBeforeLast('.')] = name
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
            val origins = resolveOriginsToProbe(appCtx, job)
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
                job.ensureActive()
                prefs.setLegacyWebViewOriginMigrated(true)
            }
        }

        // Dual-source merger & safety net: sweep native `files/nuwa_vault/sessions/*.json.gz`
        var vaultRescued = 0
        var vaultCorruptSkipped = 0
        var vaultSucceeded = !needVault
        if (needVault || (hasVault && needWv && webViewSucceeded && existingByStem.isNotEmpty())) {
            onProgress(
                LegacyMigrationProgress(
                    stage = "vault",
                    filesDone = filesMigrated.get(),
                    sessionsDone = sessionsMigrated.get(),
                )
            )
            val vaultOutcome = runCatching {
                migrateFromSessionVault(
                    context = appCtx,
                    job = job,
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
                            sessionsTotal = if (total == 0) 0 else sessionsMigrated.get() + total,
                        )
                    )
                }
            }
            vaultOutcome.onSuccess { result ->
                vaultRescued = result.rescued
                vaultCorruptSkipped = result.corruptSkipped
                sessionsFailed.addAndGet(result.deferred)
                vaultSucceeded = result.complete
            }.onFailure { e ->
                if (e is CancellationException) throw e
                vaultSucceeded = false
                logStore.record(AppLogLevel.ERROR, "legacyMigration.vault", ClientDiagnostics.failure(e))
            }
            prefs.setLegacyVaultMigrated(vaultSucceeded)
        }

        val totalSessions = sessionsMigrated.get() + vaultRescued
        // CRITICAL SAFETY RULE: NEVER mark full migration complete if WebView extraction failed/crashed!
        // Vault-only rescue recovers text immediately while keeping WebView eligible to resume on next launch
        // so user credentials & IndexedDB image attachments are never permanently abandoned.
        val allRequiredDone = webViewSucceeded && vaultSucceeded && (!hasWv || prefs.isLegacyWebViewOriginMigrated()) &&
            (!hasVault || prefs.isLegacyVaultMigrated())
        if (allRequiredDone) {
            job.ensureActive()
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
        LegacyMigrationResult(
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
            vaultIncomplete = !vaultSucceeded,
        )
    }

    private fun resolveOriginsToProbe(context: Context, job: Job): List<String> {
        var https = false
        var http = false
        entriesIfPresent(File(webViewDefaultDir(context), "IndexedDB"))?.use { entries ->
            for (path in entries) {
                job.ensureActive()
                val name = path.fileName.toString()
                if (name.startsWith("https_localhost_")) https = true
                if (name.startsWith("http_localhost_")) http = true
                if (https && http) break
            }
        }
        // Capacitor 8 default first, even if the older origin appeared first on disk.
        return buildList {
            if (https || !http) add("https://localhost")
            if (http) add("http://localhost")
        }
    }

    private data class OriginExtractResult(
        val succeeded: Boolean,
        val settingsImported: Boolean,
        val error: String?,
    )

    /** IO-side receiver. No methods are published to a JavaScript frame. */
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
        private val retries: SessionRetries = SessionRetries(),
        private val job: Job? = null,
        private val onProgress: (LegacyMigrationProgress) -> Unit,
    ) {
        private val lock = Any()
        private val totalFilesHint = AtomicInteger(0)
        private val totalSessionsHint = AtomicInteger(0)
        private var sessionsExamined = 0
        private var settingsFailed = false
        private val openFileStreams = HashMap<String, Pair<File, FileOutputStream>>()
        private val failedFileIds = HashSet<String>()
        private val fileMetaMime = HashMap<String, String>()
        private val openSessionBuffers = HashMap<String, LegacySessionBuffer>()
        private val declaredFileSizes = HashMap<String, Long>()
        private var incompleteFiles = false
        @Volatile private var closed = false

        private fun touch() {
            job?.ensureActive()
            check(!closed)
            lastActivityMs.set(System.currentTimeMillis())
        }

        fun receive(raw: String): Boolean {
            touch()
            val message = JSONArray(raw)
            fun text(index: Int) = message.getString(index)
            when (text(0)) {
                "settings" -> onLocalStorage(text(1))
                "counts" -> onCounts(message.getInt(1), message.getInt(2))
                "known" -> return hasFile(text(1))
                "file", "bytes" -> {
                    val key = text(1)
                    if (text(0) == "file") beginFile(key, text(2), message.getLong(3))
                    else writeFileChunk(key, text(2))
                    // A failed write ends this attachment immediately. Other records can still migrate.
                    return synchronized(lock) { key in openFileStreams && key !in failedFileIds }
                }
                "finishFile" -> finishFile(text(1))
                "wanted" -> return wantsSession(text(1))
                "session" -> saveSession(text(1), text(2))
                "beginSession" -> beginSession(text(1), message.getInt(2))
                "text" -> appendSessionChunk(text(1), text(2))
                "finishSession" -> finishSession(text(1))
                "failed" -> onRecordError(text(1), text(2), "Deferred")
                "done" -> onOriginDone()
                "error" -> onOriginError("Legacy extraction failed")
                else -> error("Unknown legacy migration message")
            }
            return true
        }

        private fun resolveKnownFileName(fileId: String): String? {
            migratedFileMap[fileId]?.let { return it }
            val stem = LegacyWebViewCodec.safeLegacyFileKey(fileId)
            val existing = existingByStem[stem] ?: return null
            migratedFileMap[fileId] = existing
            return existing
        }

        private fun persistLegacySession(key: String, rawJson: String) {
            val lookup = object : AbstractMap<String, String>() {
                override val entries: Set<Map.Entry<String, String>> get() = emptySet()
                override fun get(key: String): String? = resolveKnownFileName(key)
            }
            val candidate = candidate(rawJson, lookup)
            if (candidate.session == null) {
                if (candidate.retryable) retries.defer(key)
                sessionsFailed.incrementAndGet()
            } else {
                try {
                    job?.ensureActive()
                    if (mergeLegacySession(db, candidate.session, retries, key)) sessionsMigrated.incrementAndGet()
                    if (incompleteFiles) {
                        // Retry attachment backfill without resurrecting a chat deleted after this import.
                        retries.requireExisting(key)
                        retries.defer(key)
                    } else retries.resolved(key)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    retries.defer(key)
                    sessionsFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.sess", ClientDiagnostics.failure(error))
                }
            }
            onProgress(
                LegacyMigrationProgress(
                    stage = "sessions",
                    filesDone = filesMigrated.get(),
                    filesTotal = totalFilesHint.get(),
                    sessionsDone = ++sessionsExamined,
                    sessionsTotal = totalSessionsHint.get(),
                )
            )
        }

        fun cleanupAbortedStreams() {
            closed = true
            synchronized(lock) {
                for ((_, pair) in openFileStreams) {
                    runCatching { pair.second.close() }
                    runCatching { pair.first.delete() }
                }
                openFileStreams.clear()
                openSessionBuffers.clear()
                fileMetaMime.clear()
                declaredFileSizes.clear()
                failedFileIds.clear()
            }
        }

        fun onLocalStorage(jsonStr: String) {
            touch()
            if (!retries.needsSettings) return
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
                        val (merged, changed) = LegacyWebViewCodec.mergeLegacySettings(
                            cur, map, hasNativeAccountProfile = prefs.hasNativeAccountProfile(),
                        )
                        if (changed) {
                            check(prefs.save(merged, sync = true)) { "Settings migration deferred" }
                            settingsImportedFlag.set(true)
                        }
                        onProgress(LegacyMigrationProgress(stage = "settings"))
                    }
                }.onFailure { e ->
                    if (e is CancellationException) throw e
                    settingsFailed = true
                    logStore.record(AppLogLevel.WARN, "legacyMigration.ls", ClientDiagnostics.failure(e))
                }
            }
        }

        fun onCounts(filesCount: Int, sessionsCount: Int) {
            touch()
            totalFilesHint.set(filesCount.coerceAtLeast(0))
            totalSessionsHint.set(sessionsCount.coerceAtLeast(0))
            onProgress(
                LegacyMigrationProgress(
                    stage = if (filesCount > 0) "files" else "sessions",
                    filesDone = filesMigrated.get(),
                    filesTotal = filesCount.coerceAtLeast(0),
                    sessionsDone = 0,
                    sessionsTotal = sessionsCount.coerceAtLeast(0),
                )
            )
        }

        fun hasFile(fileId: String): Boolean {
            touch()
            return resolveKnownFileName(fileId) != null
        }

        fun beginFile(fileId: String, mimeType: String, expected: Long = -1L) {
            touch()
            synchronized(lock) {
                failedFileIds.remove(fileId)
                runCatching {
                    val dir = attachmentStore.filesDirectory
                    require(expected == -1L || expected in 1L..LegacyMigrationChannel.MAX_FILE_BYTES)
                    check(dir.usableSpace >= LegacyMigrationChannel.SPACE_RESERVE + expected.coerceAtLeast(1))
                    check(openFileStreams.isEmpty() || openFileStreams.containsKey(fileId))
                    val stem = LegacyWebViewCodec.safeLegacyFileKey(fileId)
                    val tmp = File(dir, "legacy_$stem.tmp")
                    openFileStreams.remove(fileId)?.let { (oldTmp, oldFos) ->
                        runCatching { oldFos.close() }
                        runCatching { oldTmp.delete() }
                    }
                    declaredFileSizes[fileId] = expected
                    fileMetaMime[fileId] = mimeType
                    openFileStreams[fileId] = tmp to FileOutputStream(tmp)
                }.onFailure { e ->
                    if (e is CancellationException) throw e
                    incompleteFiles = true
                    failedFileIds.add(fileId)
                    filesFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.file", ClientDiagnostics.failure(e))
                }
            }
        }

        fun writeFileChunk(fileId: String, base64Chunk: String) {
            touch()
            if (base64Chunk.isEmpty()) return
            synchronized(lock) {
                if (fileId in failedFileIds) return
                val pair = openFileStreams[fileId] ?: return
                runCatching {
                    require(base64Chunk.length <= LegacyMigrationChannel.FILE_SLICE_BYTES / 3 * 4)
                    require(isValidBase64Chunk(base64Chunk)) { "malformed base64 chunk" }
                    val bytes = Base64.decode(base64Chunk, Base64.DEFAULT)
                    val maximum = declaredFileSizes[fileId]?.takeIf { it > 0 } ?: LegacyMigrationChannel.MAX_FILE_BYTES
                    check(bytes.isNotEmpty() && pair.second.channel.position() <= maximum - bytes.size)
                    check(pair.first.parentFile!!.usableSpace >= LegacyMigrationChannel.SPACE_RESERVE + bytes.size)
                    pair.second.write(bytes)
                }.onFailure { e ->
                    if (e is CancellationException) throw e
                    incompleteFiles = true
                    // Abort immediately so a truncated/corrupted `.tmp` can NEVER be promoted by finishFile()!
                    failedFileIds.add(fileId)
                    openFileStreams.remove(fileId)
                    fileMetaMime.remove(fileId)
                    runCatching { pair.second.close() }
                    runCatching { pair.first.delete() }
                    filesFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.file", ClientDiagnostics.failure(e))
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

        fun finishFile(fileId: String) {
            touch()
            synchronized(lock) {
                val expected = declaredFileSizes.remove(fileId) ?: -1L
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
                    fos.fd.sync()
                    fos.close()
                    if (!tmp.exists() || tmp.length() <= 0L || (expected >= 0 && tmp.length() != expected)) {
                        incompleteFiles = true
                        runCatching { tmp.delete() }
                        filesFailed.incrementAndGet()
                        logStore.record(AppLogLevel.WARN, "legacyMigration.file", "Incomplete legacy attachment")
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
                    job?.ensureActive()
                    check(!target.exists())
                    Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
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
                    if (e is CancellationException) throw e
                    incompleteFiles = true
                    filesFailed.incrementAndGet()
                    logStore.record(AppLogLevel.WARN, "legacyMigration.file", ClientDiagnostics.failure(e))
                }
            }
        }

        fun onRecordError(kind: String, key: String, msg: String) {
            touch()
            if (kind == "file") {
                synchronized(lock) {
                    incompleteFiles = true
                    declaredFileSizes.remove(key)
                    failedFileIds.remove(key)
                    openFileStreams.remove(key)?.let { (t, s) ->
                        runCatching { s.close() }
                        runCatching { t.delete() }
                    }
                    fileMetaMime.remove(key)
                }
                filesFailed.incrementAndGet()
            } else {
                synchronized(lock) {
                    openSessionBuffers.remove(key)
                    if (retries.accepts(key)) retries.defer(key)
                }
                sessionsFailed.incrementAndGet()
            }
            logStore.record(AppLogLevel.WARN, "legacyMigration.record", "Legacy record deferred")
        }

        fun wantsSession(key: String): Boolean {
            touch()
            return retries.accepts(key)
        }

        fun saveSession(sessionId: String, rawJson: String) {
            touch()
            synchronized(lock) {
                require(rawJson.length <= LegacyMigrationChannel.MAX_SESSION_CHARS)
                if (retries.accepts(sessionId)) persistLegacySession(sessionId, rawJson)
                else sessionsExamined++
            }
        }

        fun beginSession(sessionId: String, totalLen: Int) {
            touch()
            synchronized(lock) {
                if (!retries.accepts(sessionId)) {
                    sessionsExamined++
                    return
                }
                check(openSessionBuffers.isEmpty())
                openSessionBuffers[sessionId] = LegacySessionBuffer(totalLen)
            }
        }

        fun appendSessionChunk(sessionId: String, chunk: String) {
            touch()
            synchronized(lock) {
                checkNotNull(openSessionBuffers[sessionId]).append(chunk)
            }
        }

        fun finishSession(sessionId: String) {
            touch()
            synchronized(lock) {
                val sb = openSessionBuffers.remove(sessionId) ?: return
                persistLegacySession(sessionId, sb.finish())
            }
        }

        fun onOriginDone() {
            touch()
            val complete = synchronized(lock) {
                openFileStreams.isEmpty() && openSessionBuffers.isEmpty() &&
                    retries.finish(settingsFailed) && !incompleteFiles
            }
            if (complete) doneSignal.complete(true to null)
            else doneSignal.complete(false to "Session migration deferred")
        }

        fun onOriginError(msg: String) {
            touch()
            doneSignal.complete(false to msg)
        }
    }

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
            retries = withContext(Dispatchers.IO) { sessionRetries(context, origin) },
            job = currentCoroutineContext().job,
            onProgress = onProgress,
        )

        val messages = LegacyMigrationChannel(doneSignal)
        val page = LegacyMigrationPage(context, origin, messages)
        return try {
            withContext(Dispatchers.Main.immediate) { page.start() }
            val (ok, error) = messages.consume(bridge::receive) { accepted ->
                withContext(Dispatchers.Main.immediate) { page.acknowledge(accepted) }
            }
            OriginExtractResult(succeeded = ok, settingsImported = settingsImportedFlag.get(), error = error)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            logStore.record(AppLogLevel.ERROR, "legacyMigration.wv", ClientDiagnostics.failure(error))
            OriginExtractResult(succeeded = false, settingsImported = settingsImportedFlag.get(), error = "WebView extract failed")
        } finally {
            messages.release(page::stop, bridge::cleanupAbortedStreams)
        }
    }

    private data class VaultOutcome(
        val rescued: Int, val corruptSkipped: Int, val deferred: Int, val complete: Boolean,
    )

    private fun migrateFromSessionVault(
        context: Context,
        job: Job,
        db: ChatDatabase,
        migratedFileMap: ConcurrentHashMap<String, String>,
        existingByStem: ConcurrentHashMap<String, String>,
        logStore: AppLogStore,
        onProgress: (done: Int, total: Int) -> Unit,
    ): VaultOutcome {
        val dir = vaultSessionsDir(context)
        val retries = sessionRetries(context, "vault")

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
        var deferred = 0
        var examined = 0
        Files.newDirectoryStream(dir.toPath()).use { entries ->
            for (path in entries) {
                job.ensureActive()
                val name = path.fileName.toString()
                if (!name.endsWith(".json.gz") || !retries.accepts(name)) continue
                try {
                    if (!Files.readAttributes(path, BasicFileAttributes::class.java).isRegularFile) continue
                    val rawJson = readGzipUtf8(path.toFile(), job)
                    val candidate = if (rawJson.isNullOrBlank()) {
                        CandidateResult(null, retryable = false)
                    } else {
                        candidate(rawJson, lookup)
                    }
                    job.ensureActive()
                    if (candidate.session == null) {
                        corruptSkipped++
                        if (candidate.retryable) {
                            // Keep a structurally damaged but readable source
                            // retryable. Permanently unreadable gzip files and
                            // duplicate-ID records remain quarantined instead.
                            retries.defer(name)
                            deferred++
                        }
                        val reason = if (rawJson.isNullOrBlank()) "ZipException" else "JSONException"
                        logStore.record(AppLogLevel.WARN, "legacyMigration.vault", reason)
                    } else {
                        if (mergeLegacySession(db, candidate.session, retries, name)) rescued++
                        retries.resolved(name)
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    retries.defer(name)
                    deferred++
                    logStore.record(AppLogLevel.WARN, "legacyMigration.vault", ClientDiagnostics.failure(e))
                }
                // The total is unknown until the stream ends. Avoid a second directory walk.
                examined++
                if (examined % VAULT_PROGRESS_ROWS == 0) onProgress(examined, 0)
            }
        }
        if (examined > 0) onProgress(examined, examined)
        job.ensureActive()
        return VaultOutcome(rescued, corruptSkipped, deferred, retries.finish())
    }

    private fun readGzipUtf8(file: File, job: Job): String? = try {
        FileInputStream(file).use { fis ->
            GZIPInputStream(fis, 8192).use { gz ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(16_384)
                while (true) {
                    job.ensureActive()
                    val n = gz.read(buf)
                    if (n <= 0) break
                    check(n <= LegacyMigrationChannel.MAX_VAULT_BYTES - out.size())
                    out.write(buf, 0, n)
                }
                out.toString("UTF-8").also { check(it.length <= LegacyMigrationChannel.MAX_SESSION_CHARS) }
            }
        }
    } catch (_: ZipException) {
        null
    } catch (_: EOFException) {
        null
    }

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

}
