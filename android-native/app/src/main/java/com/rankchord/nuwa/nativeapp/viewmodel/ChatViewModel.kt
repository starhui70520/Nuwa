package com.rankchord.nuwa.nativeapp.viewmodel

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.Process
import android.provider.OpenableColumns
import androidx.compose.runtime.Immutable
import androidx.core.content.FileProvider
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.rankchord.nuwa.nativeapp.data.AppLogLevel
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.EnemyOfMankindPreset
import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.data.SearchHit
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.data.SessionPersistenceCoordinator
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.DraftAttachment
import com.rankchord.nuwa.nativeapp.model.DraftAttachmentStatus
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ImportProgress
import com.rankchord.nuwa.nativeapp.model.IncomingFileRequest
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.model.RecalledMemory
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.components.DrawerRowsSnapshot
import com.rankchord.nuwa.nativeapp.ui.components.buildDrawerRowsSnapshot
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocksCached
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.AppUpdateInfo
import com.rankchord.nuwa.nativeapp.network.AppUpdateService
import com.rankchord.nuwa.nativeapp.network.OpenAIFileStyle
import com.rankchord.nuwa.nativeapp.network.OpenAISearchMode
import com.rankchord.nuwa.nativeapp.network.RankAIBalanceService
import com.rankchord.nuwa.nativeapp.network.RankChordAccountService
import com.rankchord.nuwa.nativeapp.network.RankChordAuthResult
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import com.rankchord.nuwa.nativeapp.platform.StreamKeepAliveService
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.StudioPackageCodec
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.service.CompactionTarget
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ContextRound
import com.rankchord.nuwa.nativeapp.service.ContextStats
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.LegacyMigrationProgress
import com.rankchord.nuwa.nativeapp.service.LegacyWebViewMigrator
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem
import com.rankchord.nuwa.nativeapp.service.RecentPhotoItem
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import com.rankchord.nuwa.nativeapp.service.SpeechService
import com.rankchord.nuwa.nativeapp.service.SpeechUiState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

@Immutable
data class ActiveTimeline(
    val sessionId: String,
    val version: Long,
    val messages: List<ChatMessage>,
    val versions: Map<String, MessageVersionInfo>,
    val contextStats: ContextStats,
    val compactionAfterMessage: Map<String, CompactionSpan>,
    val prebuiltPresentations: Map<String, ReplyPresentation> = emptyMap(),
)

/** Isolated high-frequency composer draft flow so typing NEVER recomposes ChatScreen, Drawer, or Timeline! */
@Immutable
data class ComposerDraftState(
    val text: String = "",
    val attachments: List<DraftAttachment> = emptyList(),
) {
    fun canSend(isGenerating: Boolean, importingHistory: Boolean): Boolean =
        !isGenerating &&
            !importingHistory &&
            attachments.none { it.status == DraftAttachmentStatus.UPLOADING } &&
            (text.trim().isNotEmpty() || attachments.any { it.status == DraftAttachmentStatus.READY })
}

/** Isolated toast notification flow so transient pills never recompose the main chat tree. */
@Immutable
data class ToastState(
    val message: String,
    val tick: Long,
)

/** Isolated sidebar drawer flow backed by pre-grouped immutable rows (zero main-thread DateFormatter / 2,000-item copies). */
@Immutable
data class DrawerUiState(
    val snapshot: DrawerRowsSnapshot = DrawerRowsSnapshot.EMPTY,
    val activeSessionId: String? = null,
    val searchQuery: String = "",
    val isSearching: Boolean = false,
    val totalSessionCount: Int = 0,
    val searchHitsBySessionId: Map<String, SearchHit> = emptyMap(),
)

@Immutable
data class ChatUiState(
    val settings: AppSettings = AppSettings(),
    val historyLoaded: Boolean = false,
    val historyLoadFailed: Boolean = false,
    val sessionCount: Int = 0,
    val activeSessionId: String? = null,
    val activeSession: ChatSession? = null,
    val activeSessionLoading: Boolean = false,
    val activeSessionLoadFailed: Boolean = false,
    val activeTimeline: ActiveTimeline? = null,
    val pendingJumpMessageId: String? = null,
    val pendingJumpQuery: String? = null,
    val pendingJumpToken: Long = 0L,
    val isGenerating: Boolean = false,
    val streamingSessionId: String? = null,
    val compactingProgress: Map<String, CompactionProgress> = emptyMap(),
    val importingHistory: Boolean = false,
    val importProgress: ImportProgress? = null,
    val migratingLegacyData: Boolean = false,
    val legacyMigrationProgress: LegacyMigrationProgress? = null,
    val shareImportStage: String? = null,
    val pendingIncomingFile: IncomingFileRequest? = null,
    val showMigrationPrompt: Boolean = false,
    val showLegacyFreeUpgrade: Boolean = false,
    val pendingUpdate: AppUpdateInfo? = null,
    val checkingUpdate: Boolean = false,
    val downloadingUpdate: Boolean = false,
    val updateDownloadProgress: Float = 0f,
    val switchingUiStyleTarget: UiStyle? = null,
)

class ChatViewModel(application: Application) : AndroidViewModel(application) {
    private val appContext = application.applicationContext
    val db = ChatDatabase(appContext)
    val searchIndex = SearchIndexDatabase(appContext)
    val knowledgeDb = KnowledgeDatabase(appContext)
    val prefs = SettingsPrefs(appContext)
    val logStore = AppLogStore(appContext)
    val attachmentStore = AttachmentStore(appContext)
    val aiClient = AiStreamClient(attachmentStore)
    val accountService = RankChordAccountService()
    val balanceService = RankAIBalanceService()
    val updateService = AppUpdateService(appContext)
    val speechService = SpeechService(appContext)

    private val _uiState = MutableStateFlow(
        ChatUiState(
            settings = prefs.load(),
            migratingLegacyData = LegacyWebViewMigrator.needsMigration(appContext, prefs),
        )
    )
    val uiState: StateFlow<ChatUiState> = _uiState.asStateFlow()

    /** Isolated high-frequency flow for the actively streaming assistant reply so list rows don't recompute on every delta. */
    private val _liveReply = MutableStateFlow<ChatMessage?>(null)
    val liveReply: StateFlow<ChatMessage?> = _liveReply.asStateFlow()

    /** Isolated high-frequency composer draft flow (mirrors iOS `DraftStore`). */
    private val _composerDraft = MutableStateFlow(ComposerDraftState())
    val composerDraft: StateFlow<ComposerDraftState> = _composerDraft.asStateFlow()

    /** Isolated toast flow so transient toast ticks never recompose the main chat surface. */
    private val _toastState = MutableStateFlow<ToastState?>(null)
    val toastState: StateFlow<ToastState?> = _toastState.asStateFlow()

    /** Isolated sidebar drawer flow with pre-grouped flat rows (never mutated on session tap or keystrokes). */
    private val _drawerState = MutableStateFlow(DrawerUiState())
    val drawerState: StateFlow<DrawerUiState> = _drawerState.asStateFlow()

    /** Isolated Character Studio, Creation Group & Worldbook state flow (0% impact on normal chat sessions). */
    private val _creationStudioState = MutableStateFlow(CreationStudioUiState())
    val creationStudioState: StateFlow<CreationStudioUiState> = _creationStudioState.asStateFlow()
    private val lastAutoExtractMsgCount = HashMap<String, Int>()

    val speechState: StateFlow<SpeechUiState> = speechService.state

    @Volatile
    private var catalogSummaries: List<SessionSummary> = emptyList()
    private var catalogById: HashMap<String, SessionSummary> = HashMap()
    private var searchMatchedIdsCache: Set<String>? = null
    private var searchHitsCache: Map<String, SearchHit> = emptyMap()
    @Volatile
    private var activeSearchSignal: CancellationSignal? = null
    private var searchBackfillJob: Job? = null
    private var drawerSnapshotVersion = 0L
    private var drawerRebuildJob: Job? = null

    private val draftTextBySession = HashMap<String, String>()
    private val draftFilesBySession = HashMap<String, List<DraftAttachment>>()
    private val sessionsRequiring1M = HashSet<String>()
    private val manuallyRenamedSessions = HashSet<String>()
    private val rejectedHistoryImages = LinkedHashSet<String>()
    private val compactionJobs = HashMap<String, Job>()
    private var streamJob: Job? = null
    private var searchJob: Job? = null
    private var loadSessionJob: Job? = null
    private var toastJob: Job? = null
    private var timelineVersionCounter = 1L
    private var activeKeepAliveCount = 0
    private var lastBalanceFetchMs = 0L
    private var lastAutoUpdateCheckMs = 0L

    /** Holds the full ChatSession of an actively streaming session while the user browses another chat or welcome screen. */
    private val streamingSessions = ConcurrentHashMap<String, ChatSession>()

    private fun loadedSessionById(sessionId: String): ChatSession? =
        _uiState.value.activeSession?.takeIf { it.id == sessionId && it.hasLoadedMessages }
            ?: streamingSessions[sessionId]?.takeIf { it.hasLoadedMessages }

    private fun filterSummariesForDrawer(
        summaries: List<SessionSummary>,
        query: String,
        matchedIds: Set<String>?,
    ): List<SessionSummary> {
        if (query.isBlank()) return summaries
        if (matchedIds != null) {
            return summaries.filter { it.id in matchedIds }
        }
        val q = query.trim().lowercase()
        return summaries.filter { it.title.lowercase().contains(q) }
    }

    private fun rebuildCatalogIndex(summaries: List<SessionSummary>) {
        catalogSummaries = summaries
        val index = HashMap<String, SessionSummary>(summaries.size * 2)
        for (s in summaries) index[s.id] = s
        catalogById = index
    }

    private fun publishCatalogSummaries(
        sortedSummaries: List<SessionSummary>,
        prebuiltSnapshot: DrawerRowsSnapshot? = null,
        activeIdOverride: String? = null,
        updateActiveId: Boolean = false,
    ) {
        rebuildCatalogIndex(sortedSummaries)
        _uiState.update { cur ->
            if (cur.sessionCount == sortedSummaries.size) cur else cur.copy(sessionCount = sortedSummaries.size)
        }
        val curDrawer = _drawerState.value
        val nextActiveId = if (updateActiveId) activeIdOverride else curDrawer.activeSessionId
        if (prebuiltSnapshot != null && curDrawer.searchQuery.isBlank()) {
            drawerRebuildJob?.cancel()
            _drawerState.value = curDrawer.copy(
                snapshot = prebuiltSnapshot,
                activeSessionId = nextActiveId,
                totalSessionCount = sortedSummaries.size,
            )
            return
        }
        scheduleDrawerSnapshotRebuild(
            summaries = sortedSummaries,
            query = curDrawer.searchQuery,
            matchedIds = searchMatchedIdsCache,
            locale = _uiState.value.settings.locale,
            activeSessionId = nextActiveId,
            isSearching = curDrawer.isSearching,
        )
    }

    private fun scheduleDrawerSnapshotRebuild(
        summaries: List<SessionSummary>,
        query: String,
        matchedIds: Set<String>?,
        locale: AppLocale,
        activeSessionId: String? = _drawerState.value.activeSessionId,
        isSearching: Boolean = _drawerState.value.isSearching,
        searchHits: Map<String, SearchHit> = searchHitsCache,
    ) {
        drawerRebuildJob?.cancel()
        val version = ++drawerSnapshotVersion
        if (summaries.size <= 250) {
            val filtered = filterSummariesForDrawer(summaries, query, matchedIds)
            val snap = buildDrawerRowsSnapshot(filtered, locale, version = version)
            _drawerState.value = DrawerUiState(
                snapshot = snap,
                activeSessionId = activeSessionId,
                searchQuery = query,
                isSearching = isSearching,
                totalSessionCount = summaries.size,
                searchHitsBySessionId = if (query.isBlank()) emptyMap() else searchHits,
            )
            return
        }
        // Update immediate metadata (searchQuery / activeSessionId / totalSessionCount) synchronously,
        // and build the grouped rows snapshot off the Main Thread on Dispatchers.Default (<0.3ms).
        _drawerState.update { cur ->
            cur.copy(
                activeSessionId = activeSessionId,
                searchQuery = query,
                isSearching = isSearching,
                totalSessionCount = summaries.size,
                searchHitsBySessionId = if (query.isBlank()) emptyMap() else searchHits,
            )
        }
        drawerRebuildJob = viewModelScope.launch(Dispatchers.Default) {
            val filtered = filterSummariesForDrawer(summaries, query, matchedIds)
            val snap = buildDrawerRowsSnapshot(filtered, locale, version = version)
            withContext(Dispatchers.Main) {
                if (drawerSnapshotVersion != version) return@withContext
                _drawerState.update { cur ->
                    cur.copy(
                        snapshot = snap,
                        totalSessionCount = summaries.size,
                        searchHitsBySessionId = if (query.isBlank()) emptyMap() else searchHits,
                    )
                }
            }
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private val dbWriteDispatcher = Dispatchers.IO.limitedParallelism(1)
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private val searchWriteDispatcher = Dispatchers.IO.limitedParallelism(1)
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private val searchQueryDispatcher = Dispatchers.IO.limitedParallelism(2)
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private val streamWorkDispatcher = Dispatchers.Default.limitedParallelism(1)
    private val activeStreamGeneration = AtomicLong(0L)
    @Volatile
    private var streamingSessionId: String? = null
    @Volatile
    private var activeStreamAssistantId: String? = null
    @Volatile
    private var activeStreamBaseSeq: Long = 0L
    private val lastPersistErrorToastMs = AtomicLong(0L)

    private val persistence = SessionPersistenceCoordinator(
        writerDispatcher = dbWriteDispatcher,
        saveSession = { sess, _ ->
            // Primary chat DB skips the legacy linear `session_search` write; dedicated `nuwa_search_index.db`
            // performs O(delta) inverted FTS4 indexing asynchronously with zero WAL lock contention!
            db.saveSession(sess, updateSearchIndex = false)
        },
        checkpointWal = { truncate ->
            db.checkpointWal(truncate = truncate)
            knowledgeDb.checkpointWal(truncate = truncate)
            searchIndex.checkpointWal(truncate = truncate)
        },
        onPersistError = { sid, err, failCount ->
            logStore.record(
                AppLogLevel.ERROR,
                "chatDb.save",
                "session=$sid attempt=$failCount: ${err.javaClass.simpleName}: ${err.message}",
            )
            val now = System.currentTimeMillis()
            val prev = lastPersistErrorToastMs.get()
            if (failCount >= 2 && now - prev >= 12_000L && lastPersistErrorToastMs.compareAndSet(prev, now)) {
                viewModelScope.launch(Dispatchers.Main) {
                    val isEn = _uiState.value.settings.locale == AppLocale.EN_US
                    showToast(
                        if (isEn) {
                            "Local save failed — retrying automatically (please check device storage)"
                        } else {
                            "本地对话保存异常，正在自动重试（请检查手机存储空间）"
                        }
                    )
                }
            }
        },
    )

    private fun scheduleSessionPersist(session: ChatSession): Long =
        persistence.enqueueCommit(session)

    private fun buildLiveCheckpointSession(
        sessionId: String,
        liveMsg: ChatMessage,
        expectedAssistantId: String,
    ): ChatSession? {
        if (liveMsg.id != expectedAssistantId) return null
        val cur = loadedSessionById(sessionId) ?: return null
        var matched = false
        val nextMsgs = cur.messages.map { existing ->
            // CRITICAL SAFETY GUARD: only checkpoint an actively live message of the same ID,
            // never overwrite an already-finalized reply or append a foreign message, and always
            // preserve tree pointers (`parentId`, `selectedChildId`)!
            if (existing.id == expectedAssistantId && existing.status.isLive) {
                matched = true
                liveMsg.copy(
                    parentId = existing.parentId,
                    selectedChildId = existing.selectedChildId,
                    status = ReplyStatus.STOPPED,
                )
            } else {
                existing
            }
        }
        if (!matched) return null
        return cur.copy(messages = nextMsgs, updatedAt = System.currentTimeMillis())
    }

    /**
     * Crash-safe lifecycle flush invoked on Activity `onPause()`, `onStop()`, and ViewModel `onCleared()`:
     * snapshots any actively streaming reply (marked STOPPED on disk so users can resume cleanly after kill),
     * drains all queued/failed saves to SQLite WAL, and checkpoints dirty WAL frames into the main DB file.
     */
    fun flushPersistenceForBackground(blocking: Boolean = false) {
        val gen = activeStreamGeneration.get()
        val live = _liveReply.value
        val activeStreamSid = streamingSessionId
        val activeAssistantId = activeStreamAssistantId
        val baseSeq = activeStreamBaseSeq
        if (_uiState.value.isGenerating &&
            live != null &&
            activeStreamSid != null &&
            activeAssistantId != null &&
            live.id == activeAssistantId &&
            activeStreamGeneration.get() == gen
        ) {
            buildLiveCheckpointSession(activeStreamSid, live, activeAssistantId)?.let { snap ->
                persistence.enqueueCheckpoint(snap, expectedCommitSeq = baseSeq)
            }
        }
        persistence.flush(blocking = blocking, truncateWal = false)
    }

    init {
        rejectedHistoryImages.addAll(prefs.loadRejectedHistoryImageIds())
        loadCreationStudioStateAsync()
        val initial = _uiState.value.settings
        if (_uiState.value.migratingLegacyData) {
            bootstrapLegacyMigrationAsync()
        } else {
            if (initial.shouldShowLegacyFreeUpgrade) {
                _uiState.update { it.copy(showLegacyFreeUpgrade = true) }
            }
            loadCatalogAsync()
            viewModelScope.launch {
                syncOnForeground(silentUpdate = true)
            }
        }
    }

    private fun bootstrapLegacyMigrationAsync() {
        viewModelScope.launch {
            val migResult = runCatching {
                LegacyWebViewMigrator.migrateIfNeeded(
                    context = appContext,
                    db = db,
                    prefs = prefs,
                    attachmentStore = attachmentStore,
                    logStore = logStore,
                    onProgress = { prog ->
                        _uiState.update { it.copy(legacyMigrationProgress = prog) }
                    },
                )
            }.getOrNull()

            val reloadedSettings = prefs.load()
            val loadedPair = withContext(Dispatchers.IO) {
                runCatching {
                    val sorted = sortSummaries(db.loadCatalog().map { it.toSummary() })
                    val ver = ++drawerSnapshotVersion
                    val snap = buildDrawerRowsSnapshot(sorted, reloadedSettings.locale, version = ver)
                    sorted to snap
                }.getOrNull()
            }

            if (loadedPair != null) {
                publishCatalogSummaries(
                    sortedSummaries = loadedPair.first,
                    prebuiltSnapshot = loadedPair.second,
                )
            }
            _uiState.update { cur ->
                cur.copy(
                    settings = reloadedSettings,
                    sessionCount = loadedPair?.first?.size ?: cur.sessionCount,
                    historyLoaded = loadedPair != null,
                    historyLoadFailed = loadedPair == null,
                    migratingLegacyData = false,
                    legacyMigrationProgress = null,
                    showLegacyFreeUpgrade = reloadedSettings.shouldShowLegacyFreeUpgrade,
                )
            }

            if (migResult != null && migResult.ran) {
                val skippedTotal = migResult.filesFailed + migResult.sessionsFailed + migResult.vaultCorruptSkipped
                val suffix = when {
                    migResult.webViewIncomplete -> "（旧版数据尚未全部迁移，下次启动将自动续传）"
                    skippedTotal > 0 -> "（跳过 $skippedTotal 项损坏数据，旧数据已保留）"
                    else -> ""
                }
                val msg = when {
                    migResult.sessionsMigrated > 0 && migResult.filesMigrated > 0 ->
                        "已从旧版升级 ${migResult.sessionsMigrated} 个对话与 ${migResult.filesMigrated} 个附件$suffix"
                    migResult.sessionsMigrated > 0 ->
                        "已从旧版升级 ${migResult.sessionsMigrated} 个历史对话$suffix"
                    migResult.settingsImported ->
                        "已自动继承旧版账号与设置$suffix"
                    migResult.webViewIncomplete ->
                        "旧版数据迁移中断，下次打开将自动继续恢复"
                    else -> null
                }
                if (msg != null) showToast(msg)
            }
            triggerSearchIndexBackfill()
            syncOnForeground(silentUpdate = true)
        }
    }

    // MARK: - Lifecycle & Foreground Sync

    fun onForeground() {
        persistence.retryFailedNow()
        viewModelScope.launch {
            syncOnForeground(silentUpdate = true)
        }
    }

    private suspend fun syncOnForeground(silentUpdate: Boolean) {
        val s = _uiState.value.settings
        if (s.isRankChordSignedIn) {
            if (!s.hasPersonalRankAIKey) {
                exchangeRankAIManagedKey(force = false)
            }
            maybeRunDailyCheckin()
            runCatching {
                accountService.fetchMe(
                    settingsProvider = { _uiState.value.settings },
                    onRefreshed = { applyRefreshedAuth(it) },
                    onAuthInvalid = { clearRankChordAuthLocal() },
                    force = false,
                )?.let { user ->
                    updateSettings { it.copy(rcUser = user) }
                }
            }
        }
        if (_uiState.value.settings.hasActiveCredential) {
            refreshBalance(force = false)
        }
        val now = System.currentTimeMillis()
        if (silentUpdate && now - lastAutoUpdateCheckMs > 10 * 60_000L) {
            lastAutoUpdateCheckMs = now
            checkForUpdates(silent = true)
        }
    }

    private fun acquireKeepAlive() {
        activeKeepAliveCount += 1
        if (activeKeepAliveCount == 1) {
            StreamKeepAliveService.start(appContext)
        }
    }

    private fun releaseKeepAlive() {
        activeKeepAliveCount = maxOf(0, activeKeepAliveCount - 1)
        if (activeKeepAliveCount == 0) {
            StreamKeepAliveService.stop(appContext)
        }
    }

    // MARK: - Startup & Lazy Session Loading

    private fun loadCatalogAsync() {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val locale = _uiState.value.settings.locale
                val summaries = sortSummaries(db.loadCatalog().map { it.toSummary() })
                val ver = ++drawerSnapshotVersion
                val prebuiltSnap = buildDrawerRowsSnapshot(summaries, locale, version = ver)
                withContext(Dispatchers.Main) {
                    publishCatalogSummaries(
                        sortedSummaries = summaries,
                        prebuiltSnapshot = prebuiltSnap,
                    )
                    _uiState.update {
                        it.copy(
                            sessionCount = summaries.size,
                            historyLoaded = true,
                            historyLoadFailed = false,
                        )
                    }
                    triggerSearchIndexBackfill()
                }
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "chatStore.load", e.message ?: "load failed")
                withContext(Dispatchers.Main) {
                    _uiState.update { it.copy(historyLoadFailed = true) }
                }
            }
        }
    }

    fun selectSession(id: String, targetMessageId: String? = null, targetQuery: String? = null) {
        val effectiveQuery = (targetQuery ?: _drawerState.value.searchQuery)
            .trim()
            .takeIf { it.isNotEmpty() }
        val st = _uiState.value
        if (st.activeSessionId == id && !st.activeSessionLoadFailed) {
            if (targetMessageId != null) {
                _uiState.update {
                    it.copy(
                        pendingJumpMessageId = targetMessageId,
                        pendingJumpQuery = effectiveQuery,
                        pendingJumpToken = it.pendingJumpToken + 1L,
                    )
                }
            }
            return
        }
        saveCurrentDraftToMemory()
        // Keep any actively streaming session running in background (1:1 parity with legacy WebView & HarmonyOS!)
        // instead of aborting a novel chapter mid-token when the user checks another chat.
        st.activeSession?.takeIf { it.hasLoadedMessages && it.id == streamingSessionId }?.let { activeStreaming ->
            streamingSessions[activeStreaming.id] = activeStreaming
        }
        speechService.stopSpeaking()

        val alreadyLoaded = st.activeSession?.takeIf { it.id == id && it.hasLoadedMessages }
            ?: streamingSessions[id]?.takeIf { it.hasLoadedMessages }
            ?: persistence.peekLatestSession(id)
        val meta = catalogById[id]
        val initialSession = alreadyLoaded?.let { loaded -> meta?.let { loaded.applyMetadataFrom(it.toMetadataSession()) } ?: loaded }
            ?: meta?.toMetadataSession()
        val nextTimeline = if (initialSession != null && initialSession.hasLoadedMessages) buildTimeline(initialSession) else null

        _drawerState.update { if (it.activeSessionId == id) it else it.copy(activeSessionId = id) }
        _creationStudioState.update { cur ->
            if (cur.pendingNewSessionBinding == null) cur else cur.copy(pendingNewSessionBinding = null)
        }
        loadCharacterInvocationsForSessionAsync(id)
        _composerDraft.value = ComposerDraftState(
            text = draftTextBySession[id].orEmpty(),
            attachments = draftFilesBySession[id].orEmpty(),
        )
        _uiState.update {
            it.copy(
                activeSessionId = id,
                activeSession = initialSession,
                activeSessionLoading = initialSession != null && !initialSession.hasLoadedMessages,
                activeSessionLoadFailed = false,
                activeTimeline = nextTimeline,
                pendingJumpMessageId = targetMessageId,
                pendingJumpQuery = if (targetMessageId != null) effectiveQuery else null,
                pendingJumpToken = if (targetMessageId != null) it.pendingJumpToken + 1L else it.pendingJumpToken,
            )
        }

        if (initialSession != null && !initialSession.hasLoadedMessages) {
            loadSessionJob?.cancel()
            loadSessionJob = viewModelScope.launch(Dispatchers.IO) {
                try {
                    val loaded = persistence.peekLatestSession(id)
                        ?: persistence.runSerializedRead { db.loadSession(id) }
                        ?: throw IllegalStateException("Session missing")
                    val merged = catalogById[id]?.let { loaded.applyMetadataFrom(it.toMetadataSession()) } ?: loaded
                    val timeline = buildTimeline(merged, prewarmInitialWindow = true)
                    withContext(Dispatchers.Main) {
                        _uiState.update { cur ->
                            if (cur.activeSessionId != id) return@update cur
                            val latestMeta = catalogById[id]
                            val resolved = if (latestMeta != null) merged.applyMetadataFrom(latestMeta.toMetadataSession()) else merged
                            cur.copy(
                                activeSession = resolved,
                                activeSessionLoading = false,
                                activeSessionLoadFailed = false,
                                activeTimeline = timeline,
                            )
                        }
                    }
                } catch (e: Exception) {
                    logStore.record(AppLogLevel.ERROR, "chatStore.loadSession", e.message ?: "load session failed")
                    withContext(Dispatchers.Main) {
                        _uiState.update { cur ->
                            if (cur.activeSessionId != id) cur else cur.copy(activeSessionLoading = false, activeSessionLoadFailed = true)
                        }
                    }
                }
            }
        }
    }

    fun retryLoadActiveSession() {
        val id = _uiState.value.activeSessionId ?: return
        _uiState.update { it.copy(activeSessionLoadFailed = false) }
        selectSession(id)
    }

    fun consumePendingJump() {
        if (_uiState.value.pendingJumpMessageId != null || _uiState.value.pendingJumpQuery != null) {
            _uiState.update { it.copy(pendingJumpMessageId = null, pendingJumpQuery = null) }
        }
    }

    fun newChat(silentIfAlreadyNew: Boolean = false) {
        saveCurrentDraftToMemory()
        val cur = _uiState.value
        // Preserve any ongoing stream in background when starting or peeking at a new chat.
        cur.activeSession?.takeIf { it.hasLoadedMessages && it.id == streamingSessionId }?.let { activeStreaming ->
            streamingSessions[activeStreaming.id] = activeStreaming
        }
        speechService.stopSpeaking()
        val alreadyEmpty = cur.activeSessionId == null || (cur.activeSession?.hasLoadedMessages == true && cur.activeSession.messages.isEmpty())
        val hadPendingRoleBinding = _creationStudioState.value.pendingNewSessionBinding != null
        if (hadPendingRoleBinding) {
            _creationStudioState.update { it.copy(pendingNewSessionBinding = null) }
        }
        _drawerState.update { if (it.activeSessionId == null) it else it.copy(activeSessionId = null) }
        _composerDraft.value = ComposerDraftState(
            text = draftTextBySession[NEW_CHAT_DRAFT_KEY].orEmpty(),
            attachments = draftFilesBySession[NEW_CHAT_DRAFT_KEY].orEmpty(),
        )
        if (alreadyEmpty && !hadPendingRoleBinding) {
            if (!silentIfAlreadyNew) showToast("已在最新对话中")
            _uiState.update {
                it.copy(
                    activeSessionId = null,
                    activeSession = null,
                    activeTimeline = null,
                )
            }
            return
        }
        _uiState.update {
            it.copy(
                activeSessionId = null,
                activeSession = null,
                activeTimeline = null,
                activeSessionLoading = false,
                activeSessionLoadFailed = false,
            )
        }
    }

    // MARK: - Drafts & Attachments

    private fun currentDraftKey(): String = _uiState.value.activeSessionId ?: NEW_CHAT_DRAFT_KEY

    private fun saveCurrentDraftToMemory() {
        val key = currentDraftKey()
        val draft = _composerDraft.value
        if (draft.text.isEmpty()) draftTextBySession.remove(key) else draftTextBySession[key] = draft.text
        if (draft.attachments.isEmpty()) draftFilesBySession.remove(key) else draftFilesBySession[key] = draft.attachments
    }

    fun updateComposerText(text: String) {
        _composerDraft.update { if (it.text == text) it else it.copy(text = text) }
        val key = currentDraftKey()
        if (text.isEmpty()) draftTextBySession.remove(key) else draftTextBySession[key] = text
    }

    fun appendTranscriptToComposer(transcript: String) {
        val clean = transcript.trim()
        if (clean.isEmpty()) return
        val prev = _composerDraft.value.text
        val next = if (prev.isBlank()) clean else "$prev $clean"
        updateComposerText(next)
    }

    fun sendHoldVoiceTranscript(transcript: String) {
        val clean = transcript.trim()
        if (clean.isEmpty()) return
        val prev = _composerDraft.value.text
        val next = if (prev.isBlank()) clean else "$prev $clean"
        updateComposerText(next)
        val st = _uiState.value
        if (warnIfOtherSessionGenerating(st)) return
        if (_composerDraft.value.canSend(st.isGenerating, st.importingHistory)) {
            sendCurrentDraft()
        }
    }

    fun addAttachmentsFromUris(uris: List<Uri>) {
        if (uris.isEmpty()) return
        val draftKey = currentDraftKey()
        viewModelScope.launch {
            val currentCount = _composerDraft.value.attachments.size
            val slots = (AttachmentStore.MAX_COUNT - currentCount).coerceAtLeast(0)
            if (slots <= 0) {
                showToast("单次最多添加 ${AttachmentStore.MAX_COUNT} 个附件")
                return@launch
            }
            for (uri in uris.take(slots)) {
                try {
                    val fileAtt = attachmentStore.importFromUri(uri)
                    enqueueDraftAttachment(draftKey, fileAtt)
                } catch (e: Exception) {
                    showToast(e.message ?: "添加附件失败")
                }
            }
        }
    }

    fun addRecentPhoto(item: RecentPhotoItem) {
        toggleRecentPhoto(item)
    }

    fun toggleRecentPhoto(item: RecentPhotoItem) {
        val existing = _composerDraft.value.attachments.firstOrNull { it.sourcePhotoId == item.id }
        if (existing != null) {
            removeDraftAttachment(existing.id)
            return
        }
        val draftKey = currentDraftKey()
        viewModelScope.launch {
            val currentCount = _composerDraft.value.attachments.size
            if (currentCount >= AttachmentStore.MAX_COUNT) {
                showToast("单次最多添加 ${AttachmentStore.MAX_COUNT} 个附件")
                return@launch
            }
            try {
                val fileAtt = attachmentStore.importFromUri(item.contentUri)
                enqueueDraftAttachment(draftKey, fileAtt, sourcePhotoId = item.id)
            } catch (e: Exception) {
                showToast(e.message ?: "添加照片失败")
            }
        }
    }

    fun addCameraPhoto(file: File) {
        val draftKey = currentDraftKey()
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val bytes = file.readBytes()
                val att = attachmentStore.saveBytes(bytes, "camera_${System.currentTimeMillis()}.jpg", "image/jpeg")
                withContext(Dispatchers.Main) { enqueueDraftAttachment(draftKey, att) }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) { showToast(e.message ?: "照片处理失败") }
            } finally {
                runCatching { file.delete() }
            }
        }
    }

    fun addCameraPhotoBytes(bytes: ByteArray, fileName: String = "camera_${System.currentTimeMillis()}.jpg") {
        val draftKey = currentDraftKey()
        val currentCount = _composerDraft.value.attachments.size
        if (currentCount >= AttachmentStore.MAX_COUNT) {
            showToast("单次最多添加 ${AttachmentStore.MAX_COUNT} 个附件")
            return
        }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val att = attachmentStore.saveBytes(bytes, fileName, "image/jpeg")
                withContext(Dispatchers.Main) { enqueueDraftAttachment(draftKey, att) }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) { showToast(e.message ?: "照片处理失败") }
            }
        }
    }

    private fun enqueueDraftAttachment(draftKey: String, attachment: FileAttachment, sourcePhotoId: Long? = null) {
        val settings = _uiState.value.settings
        val needsServerUpload = settings.hasActiveCredential && settings.effectiveProtocol != ApiProtocol.GEMINI
        val draft = DraftAttachment(
            id = attachment.id,
            file = attachment,
            status = if (needsServerUpload) DraftAttachmentStatus.UPLOADING else DraftAttachmentStatus.READY,
            sourcePhotoId = sourcePhotoId,
        )
        mutateDraftAttachments(draftKey) { it + draft }
        if (needsServerUpload) {
            uploadDraftAttachment(draftKey, draft.id)
        }
    }

    fun retryDraftAttachment(id: String) {
        uploadDraftAttachment(currentDraftKey(), id)
    }

    private fun uploadDraftAttachment(draftKey: String, attachmentId: String) {
        val target = (draftFilesBySession[draftKey] ?: _composerDraft.value.attachments).firstOrNull { it.id == attachmentId } ?: return
        val localFile = attachmentStore.localFile(target.file) ?: return
        val settings = _uiState.value.settings
        mutateDraftAttachments(draftKey) { list ->
            list.map { if (it.id == attachmentId) it.copy(status = DraftAttachmentStatus.UPLOADING, errorMessage = null) else it }
        }
        viewModelScope.launch {
            try {
                val serverId = aiClient.uploadFile(localFile, target.file, settings)
                val scope = AiStreamClient.providerScope(
                    settings.effectiveProtocol,
                    settings.effectiveBaseUrl,
                    settings.effectiveSecret,
                    settings.isUsingDeepSeekAccount,
                )
                mutateDraftAttachments(draftKey) { list ->
                    list.map {
                        if (it.id == attachmentId) {
                            it.copy(
                                file = it.file.copy(serverId = serverId, serverIdScope = scope),
                                status = DraftAttachmentStatus.READY,
                                errorMessage = null,
                            )
                        } else it
                    }
                }
            } catch (e: Exception) {
                // On OpenAI relays without /files support, allow graceful local inline fallback!
                val isOpenAIInlineable = !settings.isUsingDeepSeekAccount &&
                    settings.effectiveProtocol == ApiProtocol.OPENAI &&
                    (target.file.isImage || attachmentStore.readInlineTextFile(target.file) != null)
                if (isOpenAIInlineable) {
                    mutateDraftAttachments(draftKey) { list ->
                        list.map { if (it.id == attachmentId) it.copy(status = DraftAttachmentStatus.READY, errorMessage = null) else it }
                    }
                } else {
                    logStore.record(AppLogLevel.WARN, "attachment.upload", e.message ?: "upload failed")
                    mutateDraftAttachments(draftKey) { list ->
                        list.map { if (it.id == attachmentId) it.copy(status = DraftAttachmentStatus.FAILED, errorMessage = e.message) else it }
                    }
                }
            }
        }
    }

    fun removeDraftAttachment(id: String) {
        val key = currentDraftKey()
        val removed = _composerDraft.value.attachments.firstOrNull { it.id == id }
        mutateDraftAttachments(key) { list -> list.filterNot { it.id == id } }
        removed?.file?.serverId?.let { sid ->
            val s = _uiState.value.settings
            viewModelScope.launch { aiClient.deleteFile(sid, s) }
        }
    }

    private fun mutateDraftAttachments(draftKey: String, transform: (List<DraftAttachment>) -> List<DraftAttachment>) {
        val prev = if (draftKey == currentDraftKey()) _composerDraft.value.attachments else draftFilesBySession[draftKey].orEmpty()
        val next = transform(prev)
        if (next.isEmpty()) draftFilesBySession.remove(draftKey) else draftFilesBySession[draftKey] = next
        if (draftKey == currentDraftKey()) {
            _composerDraft.update { it.copy(attachments = next) }
        }
    }

    // MARK: - Branching Chat Actions (Send / Edit / Regenerate / Continue / Select Version)

    private fun warnIfOtherSessionGenerating(st: ChatUiState): Boolean {
        if (!st.isGenerating) return false
        if (st.streamingSessionId != null && st.streamingSessionId != st.activeSessionId) {
            showToast(
                if (st.settings.locale == AppLocale.EN_US) {
                    "Another chat is still generating in the background. Please wait or switch back to stop it."
                } else {
                    "原对话正在后台生成，请稍候完成或切回停止"
                }
            )
        }
        return true
    }

    fun sendCurrentDraft() {
        val st = _uiState.value
        if (st.activeSession?.hasLoadedMessages == false) return
        if (warnIfOtherSessionGenerating(st)) return
        val draftNow = _composerDraft.value
        if (!draftNow.canSend(st.isGenerating, st.importingHistory)) return
        if (!st.settings.hasActiveCredential) {
            showToast("请先登录账号或配置 API Key")
            return
        }
        val text = draftNow.text.trim()
        val files = draftNow.attachments.filter { it.status == DraftAttachmentStatus.READY }.map { it.file }
        if (text.isEmpty() && files.isEmpty()) return

        speechService.stopSpeaking()
        val draftKey = currentDraftKey()
        draftTextBySession.remove(draftKey)
        draftFilesBySession.remove(draftKey)
        _composerDraft.value = ComposerDraftState()

        var session = st.activeSession
        val isBrandNew = session == null
        val pendingBinding = if (isBrandNew) _creationStudioState.value.pendingNewSessionBinding else null
        if (session == null) {
            val isCharChat = pendingBinding?.mode == SessionRoleMode.CHARACTER_CHAT
            val defaultRoleTitle = when (pendingBinding?.mode) {
                SessionRoleMode.CHARACTER_CHAT -> {
                    _creationStudioState.value.characterById(pendingBinding.characterId)?.name.orEmpty()
                }
                else -> ""
            }
            session = ChatSession(
                id = UUID.randomUUID().toString(),
                title = defaultRoleTitle,
                createdAt = System.currentTimeMillis(),
                updatedAt = System.currentTimeMillis(),
                // Character conversations always keep context compaction enabled (immutable)
                autoCompact = if (isCharChat) true else null,
                hasLoadedMessages = true,
            )
            if (pendingBinding != null) {
                val bound = pendingBinding.copy(sessionId = session.id, createdAt = System.currentTimeMillis())
                _creationStudioState.update { cur ->
                    cur.copy(
                        bindingsBySessionId = cur.bindingsBySessionId + (session.id to bound),
                        pendingNewSessionBinding = null,
                    )
                }
                viewModelScope.launch(Dispatchers.IO) {
                    runCatching { knowledgeDb.saveSessionBinding(bound) }
                }
            }
        }
        val visible = session.visibleMessages()
        val settings = st.settings
        val reminder = LocationCatalog.createLatestReminder(settings.locale, settings.location)
        val nowMs = System.currentTimeMillis()

        // If starting a brand-new character conversation with a configured opening greeting,
        // automatically seed that greeting as message #1 so the dialogue seamlessly continues from it.
        val openingGreetingMsg = if (visible.isEmpty()) {
            val activeBind = _creationStudioState.value.bindingsBySessionId[session.id]
            if (activeBind?.mode == SessionRoleMode.CHARACTER_CHAT) {
                val greeting = _creationStudioState.value.characterById(activeBind.characterId)
                    ?.openingGreeting?.trim().orEmpty()
                if (greeting.isNotEmpty()) {
                    ChatMessage(
                        role = "assistant",
                        content = greeting,
                        blocks = listOf(ReplyBlock.Text(text = greeting)),
                        status = ReplyStatus.DONE,
                        createdAt = nowMs - 2,
                    )
                } else null
            } else null
        } else null

        val userMsg = ChatMessage(
            role = "user",
            content = text,
            files = files,
            status = ReplyStatus.DONE,
            createdAt = nowMs,
        )
        val assistantMsg = ChatMessage(
            role = "assistant",
            content = "",
            status = ReplyStatus.PENDING,
            thinkingEnabled = settings.thinkingEnabled,
            searchEnabled = settings.searchEnabled,
            latestReminder = reminder,
            model = settings.effectiveModel(settings.thinkingEnabled),
            billingSource = ReplyBilling.resolveBillingSource(settings),
            createdAt = nowMs + 1,
        )
        val appendedBatch = buildList {
            if (openingGreetingMsg != null) add(openingGreetingMsg)
            add(userMsg)
            add(assistantMsg)
        }
        val effectiveHistory = if (openingGreetingMsg != null) visible + openingGreetingMsg else visible
        val updatedSession = session
            .appendBranch(parentId = visible.lastOrNull()?.id, newMessages = appendedBatch)
            .copy(updatedAt = nowMs + 1)

        commitSessionUpdate(updatedSession, insertIfNew = isBrandNew, makeActive = true)
        launchStreamReply(
            sessionId = updatedSession.id,
            assistantId = assistantMsg.id,
            history = effectiveHistory,
            question = userMsg,
            prefixReply = null,
            latestReminder = reminder,
            wantsTitle = updatedSession.title.isBlank() && visible.isEmpty(),
        )
    }

    fun editUserMessage(messageId: String, newContent: String) {
        val st = _uiState.value
        if (warnIfOtherSessionGenerating(st)) return
        val session = st.activeSession?.takeIf { it.hasLoadedMessages } ?: return
        // Character conversations are strictly linear single-thread: no branching via edit
        if (isCharacterSession(session.id)) return
        val path = session.visibleMessages()
        val idx = path.indexOfFirst { it.id == messageId && it.role == "user" }
        if (idx < 0) return
        val original = path[idx]
        val trimmed = newContent.trim()
        if (trimmed.isEmpty() && original.files.isEmpty()) return

        speechService.stopSpeaking()
        val settings = st.settings
        val reminder = LocationCatalog.createLatestReminder(settings.locale, settings.location)
        val editedUser = ChatMessage(
            role = "user",
            content = trimmed,
            files = original.files,
            status = ReplyStatus.DONE,
            createdAt = System.currentTimeMillis(),
        )
        val assistantMsg = ChatMessage(
            role = "assistant",
            content = "",
            status = ReplyStatus.PENDING,
            thinkingEnabled = settings.thinkingEnabled,
            searchEnabled = settings.searchEnabled,
            latestReminder = reminder,
            model = settings.effectiveModel(settings.thinkingEnabled),
            billingSource = ReplyBilling.resolveBillingSource(settings),
            createdAt = System.currentTimeMillis() + 1,
        )
        val targetParentId = if (idx == 0) null else path[idx - 1].id
        val history = path.subList(0, idx)
        val updatedSession = session
            .appendBranch(parentId = targetParentId, newMessages = listOf(editedUser, assistantMsg))
            .copy(updatedAt = System.currentTimeMillis())

        commitSessionUpdate(updatedSession)
        launchStreamReply(
            sessionId = updatedSession.id,
            assistantId = assistantMsg.id,
            history = history,
            question = editedUser,
            prefixReply = null,
            latestReminder = reminder,
            wantsTitle = false,
        )
    }

    fun regenerateReply(assistantMessageId: String? = null) {
        val st = _uiState.value
        if (warnIfOtherSessionGenerating(st)) return
        val session = st.activeSession?.takeIf { it.hasLoadedMessages } ?: return
        val isCharSession = isCharacterSession(session.id)
        val path = session.visibleMessages()
        val targetIdx = if (assistantMessageId != null) {
            path.indexOfFirst { it.id == assistantMessageId }
        } else {
            path.indexOfLast { it.role == "assistant" }
        }
        if (targetIdx <= 0) return
        // Character conversations have no branches: only allow in-place retry on the latest reply
        if (isCharSession && targetIdx != path.lastIndex) return
        val question = path[targetIdx - 1]
        if (question.role != "user") return
        val history = path.subList(0, targetIdx - 1)

        speechService.stopSpeaking()
        val settings = st.settings
        val reminder = LocationCatalog.createLatestReminder(settings.locale, settings.location)
        val assistantMsg = ChatMessage(
            role = "assistant",
            content = "",
            status = ReplyStatus.PENDING,
            thinkingEnabled = settings.thinkingEnabled,
            searchEnabled = settings.searchEnabled,
            latestReminder = reminder,
            model = settings.effectiveModel(settings.thinkingEnabled),
            billingSource = ReplyBilling.resolveBillingSource(settings),
            createdAt = System.currentTimeMillis(),
        )
        val updatedSession = if (isCharSession) {
            val oldTargetId = path[targetIdx].id
            val nextMsgs = session.messages
                .filterNot { it.id == oldTargetId }
                .map { m -> if (m.id == question.id) m.copy(selectedChildId = assistantMsg.id) else m } +
                assistantMsg.copy(parentId = question.id, selectedChildId = null)
            session.copy(messages = nextMsgs, updatedAt = System.currentTimeMillis())
        } else {
            session
                .appendBranch(parentId = question.id, newMessages = listOf(assistantMsg))
                .copy(updatedAt = System.currentTimeMillis())
        }

        commitSessionUpdate(updatedSession)
        launchStreamReply(
            sessionId = updatedSession.id,
            assistantId = assistantMsg.id,
            history = history,
            question = question,
            prefixReply = null,
            latestReminder = reminder,
            wantsTitle = false,
        )
    }

    fun continueReply(assistantMessageId: String) {
        val st = _uiState.value
        if (warnIfOtherSessionGenerating(st)) return
        val session = st.activeSession?.takeIf { it.hasLoadedMessages } ?: return
        val path = session.visibleMessages()
        val idx = path.indexOfFirst { it.id == assistantMessageId }
        if (idx <= 0 || idx != path.lastIndex) return
        val target = path[idx]
        if (!target.canContinueReply) return
        val question = path[idx - 1]
        val history = path.subList(0, idx - 1)

        val updatedMsgs = session.messages.map {
            if (it.id == assistantMessageId) {
                it.copy(status = ReplyStatus.STREAMING, stopReason = null, errorMessage = null)
            } else it
        }
        val updatedSession = session.copy(messages = updatedMsgs, updatedAt = System.currentTimeMillis())
        commitSessionUpdate(updatedSession)
        launchStreamReply(
            sessionId = updatedSession.id,
            assistantId = assistantMessageId,
            history = history,
            question = question,
            prefixReply = target,
            latestReminder = target.latestReminder,
            wantsTitle = false,
        )
    }

    fun selectVersion(messageId: String) {
        val st = _uiState.value
        if (st.isGenerating && st.streamingSessionId == st.activeSessionId) return
        val session = st.activeSession?.takeIf { it.hasLoadedMessages } ?: return
        if (isCharacterSession(session.id)) return
        val updated = session.selectVersion(messageId)
        commitSessionUpdate(updated)
    }

    fun stopGenerating() {
        // Invalidate current stream generation FIRST so any in-flight background worker / trailing flush
        // on `streamWorkDispatcher` is strictly prevented from resurrecting `_liveReply` or enqueueing checkpoints!
        activeStreamGeneration.incrementAndGet()
        streamJob?.cancel()
        streamJob = null
        val live = _liveReply.value
        val targetSid = streamingSessionId ?: _uiState.value.activeSessionId
        val targetAid = activeStreamAssistantId
        streamingSessionId = null
        activeStreamAssistantId = null
        _liveReply.value = null
        if (targetSid != null) {
            val session = loadedSessionById(targetSid)
            streamingSessions.remove(targetSid)
            if (session != null) {
                var changed = false
                val nextMsgs = session.messages.map { m ->
                    if (live != null && m.id == live.id && (targetAid == null || m.id == targetAid) && m.status.isLive) {
                        changed = true
                        live.copy(
                            parentId = m.parentId,
                            selectedChildId = m.selectedChildId,
                            status = ReplyStatus.STOPPED,
                        )
                    } else if (m.isStreaming) {
                        changed = true
                        m.copy(status = ReplyStatus.STOPPED)
                    } else m
                }
                if (changed) {
                    commitSessionUpdate(session.copy(messages = nextMsgs, updatedAt = System.currentTimeMillis()))
                }
            }
        }
        if (_uiState.value.isGenerating || _uiState.value.streamingSessionId != null) {
            val wasGenerating = _uiState.value.isGenerating
            _uiState.update { it.copy(isGenerating = false, streamingSessionId = null) }
            if (wasGenerating) releaseKeepAlive()
        }
    }

    // MARK: - Streaming Engine with 1M Context, Recall & Self-Healing Retries

    private fun launchStreamReply(
        sessionId: String,
        assistantId: String,
        history: List<ChatMessage>,
        question: ChatMessage,
        prefixReply: ChatMessage?,
        latestReminder: String?,
        wantsTitle: Boolean,
    ) {
        val generation = activeStreamGeneration.incrementAndGet()
        streamJob?.cancel()
        streamingSessionId = sessionId
        activeStreamAssistantId = assistantId
        activeStreamBaseSeq = persistence.currentCommitSeq(sessionId)
        loadedSessionById(sessionId)?.let { streamingSessions[sessionId] = it }
        _liveReply.value = null
        val wasGenerating = _uiState.value.isGenerating
        _uiState.update { it.copy(isGenerating = true, streamingSessionId = sessionId) }
        if (!wasGenerating) {
            acquireKeepAlive()
        }

        streamJob = viewModelScope.launch {
            var currentHistory = history
            var currentQuestion = question
            var draft = prefixReply?.copy(status = ReplyStatus.STREAMING, stopReason = null, errorMessage = null)
                ?: loadedSessionById(sessionId)?.messages?.firstOrNull { it.id == assistantId }
                ?: ChatMessage(id = assistantId, role = "assistant", status = ReplyStatus.STREAMING)
            var pendingTitle: String? = null

            try {
                // 1. Auto-compact check:
                //    - Character conversations ALWAYS have context compaction fixed ON (immutable).
                //    - Ordinary/Project conversations respect both global & per-session autoCompact settings.
                val curSession = loadedSessionById(sessionId)
                val settingsNow = _uiState.value.settings
                val isCharSess = isCharacterSession(sessionId)
                val autoCompactActive = isCharSess || (settingsNow.autoCompactEnabled && curSession?.autoCompact == true)
                if (prefixReply == null && curSession != null && autoCompactActive) {
                    val stats = ContextCompaction.inspectContextStats(currentHistory, curSession.compactions, curSession.compactionsUpdatedAt)
                    if (stats.shouldAutoCompact) {
                        runCompactionInternal(sessionId, isAuto = true, purgeDisabled = false)
                        if (isCharSess) {
                            maybeAutoExtractCharacterMemories(sessionId, force = true)
                        }
                    }
                }
                if (activeStreamGeneration.get() != generation) return@launch

                // 2. Pure-local 0ms historical detail recall over active compactions
                val latestSession = loadedSessionById(sessionId)
                if (prefixReply == null && latestSession != null && !latestSession.compactions.isNullOrEmpty()) {
                    val recalled = ContextCompaction.recallRelevantHistory(
                        query = currentQuestion.content,
                        visibleMessages = currentHistory,
                        compactions = latestSession.compactions,
                    )
                    if (recalled != null) {
                        draft = draft.copy(
                            recalledMemory = RecalledMemory(
                                roundNumbers = recalled.roundNumbers,
                                spanTitles = recalled.spanTitles,
                                blockText = recalled.blockText,
                            )
                        )
                        commitLiveReply(sessionId, draft, title = null)
                    }
                }

                // 3. Ensure any pending/cross-scope file uploads for current provider scope (1:1 iOS prepareFilesForRequest)
                val settings = _uiState.value.settings
                val protocol = settings.effectiveProtocol
                val baseUrl = settings.effectiveBaseUrl
                val secret = settings.effectiveSecret
                val useAccount = settings.isUsingDeepSeekAccount
                val model = settings.effectiveModel(settings.thinkingEnabled)
                val billingSource = ReplyBilling.resolveBillingSource(settings)
                if (draft.model == null || draft.billingSource == null) {
                    draft = draft.copy(
                        model = draft.model ?: model,
                        billingSource = draft.billingSource ?: billingSource,
                    )
                }
                val currentScope = AiStreamClient.providerScope(protocol, baseUrl, secret, useAccount)
                if (protocol != ApiProtocol.GEMINI) {
                    try {
                        val refreshedPair = ensureSessionFilesUploadedForScope(
                            sessionId = sessionId,
                            history = currentHistory,
                            compactions = latestSession?.compactions,
                            question = currentQuestion,
                            settings = settings,
                            currentScope = currentScope,
                        )
                        currentHistory = refreshedPair.first
                        currentQuestion = refreshedPair.second
                    } catch (authOrQuotaEx: AiStreamException) {
                        if (activeStreamGeneration.get() != generation) return@launch
                        logStore.record(AppLogLevel.ERROR, "attachment.prepare", authOrQuotaEx.message ?: "upload auth error")
                        _liveReply.value = null
                        commitLiveReply(
                            sessionId,
                            draft.copy(status = ReplyStatus.ERROR, errorMessage = authOrQuotaEx.message ?: "附件上传失败"),
                            title = null,
                        )
                        return@launch
                    }
                }

                // 3.5 Independent Character / Creation Studio Routing (0% impact on normal chats when roleBinding == null)
                val studioSnap = _creationStudioState.value
                val roleBinding = studioSnap.bindingsBySessionId[sessionId]
                var roleSystemPromptOverride: String? = null
                var roleQuestionPrefix: String = ""
                if (roleBinding != null) {
                    val boundGroup = studioSnap.groupById(roleBinding.groupId)
                    val groupLore = if (boundGroup != null) studioSnap.worldbookByGroupId[boundGroup.id].orEmpty() else emptyList()
                    val recentTailText = currentHistory.takeLast(4).joinToString("\n") { it.fullTextContent.ifBlank { it.content } }
                    when (roleBinding.mode) {
                        SessionRoleMode.CHARACTER_CHAT -> {
                            val charCard = studioSnap.characterById(roleBinding.characterId)
                            if (charCard != null) {
                                // Combine bound group lore OR any project knowledge bases this character belongs to
                                // (strictly filtered by Information Fog for `charCard` so secrets never leak)
                                val charKnowledgeEntries = if (boundGroup != null) {
                                    groupLore
                                } else {
                                    studioSnap.creationGroups
                                        .filter { charCard.id in it.characterIds }
                                        .flatMap { studioSnap.worldbookByGroupId[it.id].orEmpty() }
                                }
                                val retrieval = withContext(Dispatchers.IO) {
                                    knowledgeDb.retrieveKnowledge(
                                        queryText = currentQuestion.content,
                                        recentContextText = recentTailText,
                                        groupEntries = charKnowledgeEntries,
                                        forCharacter = charCard,
                                    )
                                }
                                roleSystemPromptOverride = CharacterCreationService.buildCharacterSystemPrompt(
                                    character = charCard,
                                    group = boundGroup,
                                    pinnedLore = retrieval.pinnedLore,
                                    pinnedMemories = retrieval.pinnedMemories,
                                    isSubAgentInvocation = false,
                                    activeStateMemories = retrieval.activeStateMemories,
                                    latestUserMessage = currentQuestion.content,
                                    searchEnabled = settings.searchEnabled,
                                )
                                roleQuestionPrefix = CharacterCreationService.buildDynamicCharacterKnowledgePrefix(retrieval)
                            }
                        }
                        SessionRoleMode.CREATION_SESSION -> {
                            if (boundGroup != null) {
                                // Project sessions can reference pinned project characters, or fall back to all character cards
                                val cast = boundGroup.characterIds
                                    .mapNotNull { studioSnap.characterById(it) }
                                    .ifEmpty { studioSnap.characters }
                                if (prefixReply == null && cast.isNotEmpty()) {
                                    executeCreationDirectorTurn(
                                        generation = generation,
                                        sessionId = sessionId,
                                        assistantId = assistantId,
                                        initialDraft = draft,
                                        currentHistory = currentHistory,
                                        currentQuestion = currentQuestion,
                                        latestReminder = latestReminder,
                                        wantsTitle = wantsTitle,
                                        settings = settings,
                                        group = boundGroup,
                                        cast = cast,
                                        groupLore = groupLore,
                                    )
                                    return@launch
                                } else {
                                    val retrieval = withContext(Dispatchers.IO) {
                                        knowledgeDb.retrieveKnowledge(
                                            queryText = currentQuestion.content,
                                            recentContextText = recentTailText,
                                            groupEntries = groupLore,
                                            forCharacter = null,
                                        )
                                    }
                                    roleSystemPromptOverride = CharacterCreationService.buildCreationDirectorSystemPrompt(
                                        baseSystemPrompt = settings.systemPrompt,
                                        group = boundGroup,
                                        cast = emptyList(),
                                        pinnedDirectorLore = retrieval.pinnedLore,
                                    )
                                    roleQuestionPrefix = CharacterCreationService.buildDirectorTurnKnowledgePrefix(retrieval)
                                }
                            }
                        }
                    }
                }

                // Proactive 1M context switch (ONLY near the true 32,768 limit when search is disabled & no URLs)
                // Also release sessionsRequiring1M once compaction shrinks effective context safely below 27K.
                val refreshedSession = loadedSessionById(sessionId)
                val statsFor1M = ContextCompaction.inspectContextStats(currentHistory, refreshedSession?.compactions, refreshedSession?.compactionsUpdatedAt)
                val questionTokensFor1M = ContextCompaction.estimateTextTokens(currentQuestion.content)
                if (sessionId in sessionsRequiring1M) {
                    val projectedFor1M = ContextCompaction.projectContextItems(currentHistory, refreshedSession?.compactions)
                    if (ContextCompaction.shouldRelease1MMode(statsFor1M.effectiveTokens, questionTokensFor1M, projectedFor1M)) {
                        sessionsRequiring1M.remove(sessionId)
                    }
                }
                var omitExtendedFor1M = !settings.searchEnabled && (sessionId in sessionsRequiring1M)
                if (!omitExtendedFor1M && !settings.searchEnabled && !Regex("https?://", RegexOption.IGNORE_CASE).containsMatchIn(currentQuestion.content)) {
                    val totalWithQuestion = statsFor1M.effectiveTokens + questionTokensFor1M
                    if (totalWithQuestion >= ContextCompaction.PROACTIVE_1M_TOKEN_THRESHOLD) {
                        omitExtendedFor1M = true
                        sessionsRequiring1M.add(sessionId)
                    }
                }

                var imageCap = AiStreamClient.MAX_REQUEST_IMAGES
                var openAISearchOverride: OpenAISearchMode? = null
                val triedOpenAISearchModes = HashSet<OpenAISearchMode>()
                var openAIThinkingOverride: Boolean? = null
                var openAIFileStyleOverride: OpenAIFileStyle? = null
                var openAIFormatRetried = false
                var openAIForceInline = false
                var fileRetryCount = 0
                var imageSkipCount = 0

                // Self-healing retry loop (ONLY while !receivedContent; NEVER retries post-POST network drops)
                for (attempt in 0 until 80) {
                    var receivedContent = false
                    val blockIndexMap = HashMap<Int, Int>()
                    var lastPublishMs = 0L
                    var localDraft = draft
                    val qWithRecallBase = if (!localDraft.recalledMemory?.blockText.isNullOrBlank()) {
                        val b = localDraft.recalledMemory!!.blockText!!
                        currentQuestion.copy(content = if (currentQuestion.content.isBlank()) b else "$b\n\n${currentQuestion.content}")
                    } else currentQuestion
                    val qWithRecall = if (roleQuestionPrefix.isNotBlank()) {
                        qWithRecallBase.copy(
                            content = if (qWithRecallBase.content.isBlank()) roleQuestionPrefix else "$roleQuestionPrefix\n\n${qWithRecallBase.content}"
                        )
                    } else qWithRecallBase

                    try {
                        val params = StreamChatParams(
                            protocol = protocol,
                            baseUrl = baseUrl,
                            secret = secret,
                            useAccount = useAccount,
                            model = model,
                            systemPrompt = roleSystemPromptOverride ?: settings.systemPrompt,
                            history = currentHistory,
                            compactions = loadedSessionById(sessionId)?.compactions,
                            question = qWithRecall,
                            prefixReply = prefixReply,
                            thinkingEnabled = settings.thinkingEnabled,
                            searchEnabled = settings.searchEnabled,
                            wantsTitle = wantsTitle,
                            latestReminder = latestReminder,
                            omitExtendedFor1M = omitExtendedFor1M,
                            imageCap = imageCap,
                            rejectedImageIds = rejectedHistoryImages.toSet(),
                            openAISearchModeOverride = openAISearchOverride,
                            openAIIncludeThinkingOverride = openAIThinkingOverride,
                            openAIFileStyleOverride = openAIFileStyleOverride,
                            openAIForceInlineFallback = openAIForceInline,
                        )

                        // Execute SSE collection, StringBuilder buffering & snapshot materialization off Main Thread
                        // (Dispatchers.Default) so long 10,000-char novel streams cause ZERO Main-Thread GC/copy stalls!
                        val streamCommitSeq = persistence.currentCommitSeq(sessionId)
                        if (activeStreamGeneration.get() == generation) {
                            activeStreamBaseSeq = streamCommitSeq
                        }
                        val isSmoothMode = settings.visualEffectMode == com.rankchord.nuwa.nativeapp.model.VisualEffectMode.SMOOTH
                        withContext(streamWorkDispatcher) {
                            val liveBlocks = localDraft.blocks.toMutableList()
                            val textBufByPos = HashMap<Int, StringBuilder>()
                            val thinkingBufByPos = HashMap<Int, StringBuilder>()
                            var streamedCharCount = localDraft.content.length + localDraft.reasoning.length
                            var lastCheckpointMs = System.currentTimeMillis()
                            var lastCheckpointChars = streamedCharCount
                            var trailingFlushJob: Job? = null

                            fun materializeDraft(statusOverride: ReplyStatus = ReplyStatus.STREAMING): ChatMessage {
                                var textBlockCount = 0
                                var singleText: String? = null
                                var thinkBlockCount = 0
                                var singleThink: String? = null
                                for ((pos, sb) in textBufByPos) {
                                    val cur = liveBlocks.getOrNull(pos)
                                    if (cur is ReplyBlock.Text) {
                                        val s = sb.toString()
                                        liveBlocks[pos] = cur.copy(text = s)
                                    }
                                }
                                for ((pos, sb) in thinkingBufByPos) {
                                    val cur = liveBlocks.getOrNull(pos)
                                    if (cur is ReplyBlock.Thinking) {
                                        val s = sb.toString()
                                        liveBlocks[pos] = cur.copy(text = s)
                                    }
                                }
                                for (b in liveBlocks) {
                                    when (b) {
                                        is ReplyBlock.Text -> {
                                            textBlockCount += 1
                                            if (textBlockCount == 1) singleText = b.text
                                        }
                                        is ReplyBlock.Thinking -> if (b.text.isNotEmpty()) {
                                            thinkBlockCount += 1
                                            if (thinkBlockCount == 1) singleThink = b.text
                                        }
                                        else -> Unit
                                    }
                                }
                                // Avoid duplicate multi-KB buildString copy in the 99% single-block novel chapter case!
                                val fullContent = when (textBlockCount) {
                                    0 -> ""
                                    1 -> singleText.orEmpty()
                                    else -> buildString {
                                        for (b in liveBlocks) if (b is ReplyBlock.Text) append(b.text)
                                    }
                                }
                                val fullReasoning = when (thinkBlockCount) {
                                    0 -> ""
                                    1 -> singleThink.orEmpty()
                                    else -> buildString {
                                        var first = true
                                        for (b in liveBlocks) if (b is ReplyBlock.Thinking && b.text.isNotEmpty()) {
                                            if (!first) append('\n')
                                            append(b.text)
                                            first = false
                                        }
                                    }
                                }
                                return localDraft.copy(
                                    content = fullContent,
                                    reasoning = fullReasoning,
                                    blocks = ArrayList(liveBlocks),
                                    status = statusOverride,
                                )
                            }

                            try {
                                aiClient.streamChat(params).collect { event ->
                                when (event) {
                                    is StreamEvent.BlockStart -> {
                                        receivedContent = true
                                        val pos = liveBlocks.size
                                        blockIndexMap[event.index] = pos
                                        liveBlocks.add(event.block)
                                        if (event.block is ReplyBlock.Text && event.block.text.isNotEmpty()) {
                                            textBufByPos[pos] = StringBuilder(event.block.text)
                                            streamedCharCount += event.block.text.length
                                        } else if (event.block is ReplyBlock.Thinking && event.block.text.isNotEmpty()) {
                                            thinkingBufByPos[pos] = StringBuilder(event.block.text)
                                            streamedCharCount += event.block.text.length
                                        }
                                    }
                                    is StreamEvent.PrependToolBlocks -> {
                                        if (event.blocks.isNotEmpty()) {
                                            receivedContent = true
                                            val insertAt = liveBlocks.indexOfFirst { it is ReplyBlock.Text }
                                                .let { if (it >= 0) it else liveBlocks.size }
                                            liveBlocks.addAll(insertAt, event.blocks)
                                            val delta = event.blocks.size
                                            if (insertAt < liveBlocks.size - delta) {
                                                for ((k, v) in blockIndexMap.entries.toList()) {
                                                    if (v >= insertAt) blockIndexMap[k] = v + delta
                                                }
                                                val shiftedText = HashMap<Int, StringBuilder>(textBufByPos.size)
                                                for ((k, v) in textBufByPos) {
                                                    shiftedText[if (k >= insertAt) k + delta else k] = v
                                                }
                                                textBufByPos.clear()
                                                textBufByPos.putAll(shiftedText)
                                                val shiftedThinking = HashMap<Int, StringBuilder>(thinkingBufByPos.size)
                                                for ((k, v) in thinkingBufByPos) {
                                                    shiftedThinking[if (k >= insertAt) k + delta else k] = v
                                                }
                                                thinkingBufByPos.clear()
                                                thinkingBufByPos.putAll(shiftedThinking)
                                            }
                                        }
                                    }
                                    is StreamEvent.TextDelta -> {
                                        receivedContent = true
                                        val pos = blockIndexMap[event.index]
                                        if (pos != null && pos < liveBlocks.size && liveBlocks[pos] is ReplyBlock.Text) {
                                            val buf = textBufByPos.getOrPut(pos) { StringBuilder((liveBlocks[pos] as ReplyBlock.Text).text) }
                                            buf.append(event.text)
                                        } else {
                                            val newPos = liveBlocks.size
                                            blockIndexMap[event.index] = newPos
                                            liveBlocks.add(ReplyBlock.Text(text = ""))
                                            textBufByPos[newPos] = StringBuilder(event.text)
                                        }
                                        streamedCharCount += event.text.length
                                    }
                                    is StreamEvent.ThinkingDelta -> {
                                        receivedContent = true
                                        val pos = blockIndexMap[event.index]
                                        if (pos != null && pos < liveBlocks.size && liveBlocks[pos] is ReplyBlock.Thinking) {
                                            val buf = thinkingBufByPos.getOrPut(pos) { StringBuilder((liveBlocks[pos] as ReplyBlock.Thinking).text) }
                                            buf.append(event.text)
                                        } else {
                                            val newPos = liveBlocks.size
                                            blockIndexMap[event.index] = newPos
                                            liveBlocks.add(ReplyBlock.Thinking(text = "", startedAtMs = System.currentTimeMillis()))
                                            thinkingBufByPos[newPos] = StringBuilder(event.text)
                                        }
                                        streamedCharCount += event.text.length
                                    }
                                    is StreamEvent.SignatureDelta -> {
                                        val pos = blockIndexMap[event.index]
                                        if (pos != null && pos < liveBlocks.size && liveBlocks[pos] is ReplyBlock.Thinking) {
                                            val prev = liveBlocks[pos] as ReplyBlock.Thinking
                                            liveBlocks[pos] = prev.copy(signature = (prev.signature ?: "") + event.signature)
                                        }
                                    }
                                    is StreamEvent.CitationDelta -> {
                                        val pos = blockIndexMap[event.index]
                                        if (pos != null && pos < liveBlocks.size && liveBlocks[pos] is ReplyBlock.Text) {
                                            val prev = liveBlocks[pos] as ReplyBlock.Text
                                            if (prev.citations.none { it.url == event.citation.url }) {
                                                liveBlocks[pos] = prev.copy(citations = prev.citations + event.citation)
                                            }
                                        }
                                    }
                                    is StreamEvent.BlockStop -> {
                                        val pos = blockIndexMap[event.index]
                                        if (pos != null && pos < liveBlocks.size && liveBlocks[pos] is ReplyBlock.Thinking) {
                                            val prev = liveBlocks[pos] as ReplyBlock.Thinking
                                            val endMs = System.currentTimeMillis()
                                            val secs = prev.startedAtMs?.let { ((endMs - it) / 1000.0).coerceAtLeast(0.1) }
                                            val curText = thinkingBufByPos[pos]?.toString() ?: prev.text
                                            liveBlocks[pos] = prev.copy(text = curText, endedAtMs = endMs, elapsedSeconds = secs ?: prev.elapsedSeconds)
                                            localDraft = localDraft.copy(
                                                thinkingSeconds = liveBlocks.filterIsInstance<ReplyBlock.Thinking>().mapNotNull { it.elapsedSeconds }.sum().takeIf { it > 0.0 },
                                            )
                                        }
                                    }
                                    is StreamEvent.Usage -> {
                                        val prev = localDraft.usage
                                        localDraft = localDraft.copy(
                                            usage = MessageTokenUsage(
                                                inputTokens = event.inputTokens ?: prev?.inputTokens,
                                                outputTokens = event.outputTokens ?: prev?.outputTokens,
                                                cachedInputTokens = event.cachedInputTokens ?: prev?.cachedInputTokens,
                                            )
                                        )
                                    }
                                    is StreamEvent.Meta -> {
                                        if (event.stopReason != null) localDraft = localDraft.copy(stopReason = event.stopReason)
                                        if (!event.title.isNullOrBlank()) pendingTitle = event.title.trim()
                                    }
                                    is StreamEvent.DisablePrefix -> {
                                        localDraft = localDraft.copy(prefixEnabled = false)
                                    }
                                }

                                val nowMs = System.currentTimeMillis()
                                // Adaptive snapshot cadence: UI VSync pacer interpolates smoothly at 120fps between snapshots,
                                // so slightly wider intervals on 10k-char chapters slash String GC churn by >60% with zero visual lag.
                                val throttleMs = when {
                                    streamedCharCount > 10_000 -> if (isSmoothMode) 75L else 60L
                                    streamedCharCount > 4_000 -> if (isSmoothMode) 55L else 42L
                                    else -> if (isSmoothMode) 36L else 24L
                                }
                                val elapsed = nowMs - lastPublishMs
                                if (_liveReply.value == null || elapsed >= throttleMs) {
                                    trailingFlushJob?.cancel()
                                    trailingFlushJob = null
                                    if (activeStreamGeneration.get() != generation) return@collect
                                    lastPublishMs = nowMs
                                    localDraft = materializeDraft()
                                    if (activeStreamGeneration.get() != generation) return@collect
                                    _liveReply.value = localDraft
                                    val sinceCkptMs = nowMs - lastCheckpointMs
                                    val deltaChars = streamedCharCount - lastCheckpointChars
                                    if (receivedContent && (sinceCkptMs >= 3000L || (deltaChars >= 600 && sinceCkptMs >= 1500L))) {
                                        lastCheckpointMs = nowMs
                                        lastCheckpointChars = streamedCharCount
                                        if (activeStreamGeneration.get() == generation) {
                                            val ckptSeq = activeStreamBaseSeq
                                            buildLiveCheckpointSession(sessionId, localDraft, assistantId)?.let { snap ->
                                                persistence.enqueueCheckpoint(snap, expectedCommitSeq = ckptSeq)
                                            }
                                        }
                                    }
                                } else if (trailingFlushJob == null) {
                                    val waitMs = (throttleMs - elapsed).coerceAtLeast(16L)
                                    trailingFlushJob = launch {
                                        delay(waitMs)
                                        if (activeStreamGeneration.get() != generation) return@launch
                                        lastPublishMs = System.currentTimeMillis()
                                        localDraft = materializeDraft()
                                        if (activeStreamGeneration.get() == generation) {
                                            _liveReply.value = localDraft
                                        }
                                        trailingFlushJob = null
                                    }
                                }
                            }
                            } finally {
                                trailingFlushJob?.cancel()
                                trailingFlushJob = null
                                localDraft = materializeDraft()
                            }
                        }

                        if (activeStreamGeneration.get() != generation) return@launch

                        // Stream succeeded! Normalize refusal if needed
                        if (localDraft.stopReason == "refusal") {
                            val kept = localDraft.blocks.filter { it is ReplyBlock.Text && it.isTemplate }
                            localDraft = localDraft.copy(
                                content = "你好，这个问题我暂时无法回答，让我们换个话题再聊聊吧。",
                                reasoning = "",
                                blocks = kept + ReplyBlock.Text(text = "你好，这个问题我暂时无法回答，让我们换个话题再聊聊吧。"),
                            )
                        }
                        val finalTitle = pendingTitle ?: if (wantsTitle) {
                            currentQuestion.content.replace(Regex("""\s+"""), " ").trim().take(24).ifEmpty { "新对话" }
                        } else null
                        draft = localDraft.copy(status = ReplyStatus.DONE, errorMessage = null)
                        _liveReply.value = null
                        commitLiveReply(sessionId, draft, title = finalTitle)

                        // Silent background memory settlement for character conversations (every ~5 rounds)
                        if (isCharacterSession(sessionId)) {
                            maybeAutoExtractCharacterMemories(sessionId, force = false)
                        }

                        // Auto read-aloud if unmuted and user is currently viewing this conversation
                        if (!_uiState.value.settings.ttsMuted &&
                            _uiState.value.activeSessionId == sessionId &&
                            draft.stopReason != "refusal" &&
                            draft.fullTextContent.isNotBlank()
                        ) {
                            speechService.toggleSpeak(draft.id, draft.fullTextContent, _uiState.value.settings) { showToast(it) }
                        }
                        // Post-reply balance refresh (2.5s and 12s)
                        viewModelScope.launch {
                            delay(2500)
                            refreshBalance(force = true)
                            delay(9500)
                            refreshBalance(force = true)
                        }
                        break
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: AiStreamException) {
                        if (!receivedContent) {
                            when (val kind = e.kind) {
                                is AiFailureKind.OpenAISearchRejected -> {
                                    val curMode = openAISearchOverride ?: aiClient.openAISearchModeFor(baseUrl, model)
                                    if (curMode != OpenAISearchMode.NONE) {
                                        triedOpenAISearchModes.add(curMode)
                                        val next = aiClient.nextOpenAISearchFallback(baseUrl, curMode, triedOpenAISearchModes)
                                        if (next != curMode) {
                                            if (next == OpenAISearchMode.NONE) {
                                                aiClient.cacheOpenAISearchMode(baseUrl, model, next)
                                            }
                                            openAISearchOverride = next
                                            continue
                                        }
                                    }
                                }
                                is AiFailureKind.OpenAIThinkingRejected -> {
                                    aiClient.markOpenAIThinkingUnsupported(baseUrl)
                                    if (openAIThinkingOverride != false) {
                                        openAIThinkingOverride = false
                                        continue
                                    }
                                }
                                is AiFailureKind.OpenAIFileBlockRejected -> {
                                    val curStyle = openAIFileStyleOverride ?: aiClient.openAIFileStyleFor(baseUrl)
                                    if (!openAIFormatRetried && curStyle == OpenAIFileStyle.DEEPSEEK_FLAT && !AiStreamClient.isDeepSeekHost(baseUrl)) {
                                        openAIFormatRetried = true
                                        openAIFileStyleOverride = OpenAIFileStyle.OPENAI_NESTED
                                        continue
                                    } else if (!openAIForceInline) {
                                        aiClient.cacheOpenAIFileStyle(baseUrl, OpenAIFileStyle.UNSUPPORTED)
                                        openAIForceInline = true
                                        continue
                                    }
                                }
                                is AiFailureKind.Input32kLimit -> {
                                    if (!omitExtendedFor1M) {
                                        omitExtendedFor1M = true
                                        sessionsRequiring1M.add(sessionId)
                                        if (settings.searchEnabled) {
                                            showToast(
                                                if (settings.locale == AppLocale.EN_US) {
                                                    "Context exceeds 32K; switched to 1M mode without web search"
                                                } else {
                                                    "当前对话超过 32K，已切至长上下文模式（本轮暂不联网搜索，整理记忆后可恢复）"
                                                }
                                            )
                                        }
                                        continue
                                    }
                                }
                                is AiFailureKind.TooManyImages -> {
                                    if (kind.reportedCap < imageCap) {
                                        imageCap = kind.reportedCap
                                        continue
                                    }
                                }
                                is AiFailureKind.UnsupportedImage -> {
                                    if (imageSkipCount < 60) {
                                        val activeImgsByUserTurn = currentHistory.filter { it.role == "user" }.map { m ->
                                            m.files.filter { it.isImage && it.id !in rejectedHistoryImages }
                                        }
                                        val exactMatch = if (kind.messageIndex >= 0) {
                                            // messageIndex in request messages alternates [user, assistant, ...]; user turn index ~ messageIndex / 2
                                            val userTurnIdx = (kind.messageIndex / 2).coerceIn(0, (activeImgsByUserTurn.size - 1).coerceAtLeast(0))
                                            val turnImgs = activeImgsByUserTurn.getOrNull(userTurnIdx).orEmpty()
                                            turnImgs.getOrNull(kind.blockIndex.coerceAtLeast(0)) ?: turnImgs.firstOrNull()
                                        } else null
                                        // Fallback to OLDEST historical image (never blindly drop newest valid image first!)
                                        val candidate = exactMatch ?: activeImgsByUserTurn.flatten().firstOrNull()
                                        if (candidate != null) {
                                            rejectedHistoryImages.add(candidate.id)
                                            prefs.saveRejectedHistoryImageIds(rejectedHistoryImages.toList())
                                            imageSkipCount += 1
                                            continue
                                        }
                                    }
                                }
                                is AiFailureKind.InvalidatedFiles -> {
                                    if (fileRetryCount < 2) {
                                        val reuploaded = reuploadInvalidatedFiles(sessionId, kind.fileIds, settings, currentScope)
                                        if (reuploaded) {
                                            fileRetryCount += 1
                                            delay(fileRetryCount * 1000L)
                                            val updatedSess = loadedSessionById(sessionId)
                                            if (updatedSess != null) {
                                                val vis = updatedSess.visibleMessages()
                                                val qIdx = vis.indexOfFirst { it.id == currentQuestion.id }
                                                if (qIdx >= 0) {
                                                    currentQuestion = vis[qIdx]
                                                    currentHistory = vis.subList(0, qIdx)
                                                }
                                            }
                                            continue
                                        }
                                    }
                                }
                                else -> Unit
                            }
                        }
                        if (activeStreamGeneration.get() != generation) return@launch
                        logStore.record(AppLogLevel.ERROR, "chatStore.stream", e.message ?: "stream error")
                        _liveReply.value = null
                        val errDraft = localDraft.copy(
                            status = ReplyStatus.ERROR,
                            errorMessage = e.message ?: "生成失败，请重试",
                        )
                        commitLiveReply(sessionId, errDraft, title = null)
                        break
                    } catch (e: Exception) {
                        if (activeStreamGeneration.get() != generation) return@launch
                        logStore.record(AppLogLevel.ERROR, "chatStore.stream", "${e.javaClass.simpleName}: ${e.message ?: "network error"}")
                        _liveReply.value = null
                        val errDraft = localDraft.copy(
                            status = ReplyStatus.ERROR,
                            errorMessage = AiStreamClient.friendlyNetworkErrorMessage(
                                e = e,
                                locale = settings.locale,
                                receivedAnyContent = receivedContent,
                            ),
                        )
                        commitLiveReply(sessionId, errDraft, title = null)
                        break
                    }
                }
            } catch (_: CancellationException) {
                // Handled by stopGenerating
            } finally {
                if (activeStreamGeneration.get() == generation) {
                    streamingSessions.remove(sessionId)
                    streamingSessionId = null
                    activeStreamAssistantId = null
                    _liveReply.value = null
                    val wasGen = _uiState.value.isGenerating
                    _uiState.update { it.copy(isGenerating = false, streamingSessionId = null) }
                    if (wasGen) releaseKeepAlive()
                }
            }
        }
    }

    private suspend fun ensureSessionFilesUploadedForScope(
        sessionId: String,
        history: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        question: ChatMessage,
        settings: AppSettings,
        currentScope: String,
    ): Pair<List<ChatMessage>, ChatMessage> {
        val isOpenAIRelay = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == ApiProtocol.OPENAI
        if (isOpenAIRelay && aiClient.openAIFileStyleFor(settings.effectiveBaseUrl) == OpenAIFileStyle.UNSUPPORTED) {
            return history to question
        }

        // Inspect uncompacted active context turns + carried rule attachments in compacted spans + current question
        val activeFileGroups = ArrayList<List<FileAttachment>>()
        val projected = ContextCompaction.projectContextItems(history, compactions)
        for (item in projected) {
            when (item) {
                is ProjectedContextItem.Compaction -> if (item.carriedFiles.isNotEmpty()) {
                    activeFileGroups.add(item.carriedFiles)
                }
                is ProjectedContextItem.Round -> if (item.round.question.files.isNotEmpty()) {
                    activeFileGroups.add(item.round.question.files)
                }
            }
        }
        if (question.role == "user" && question.files.isNotEmpty()) {
            activeFileGroups.add(question.files)
        }
        if (activeFileGroups.isEmpty()) return history to question

        // Collect pending files newest-first and cap images at MAX_REQUEST_IMAGES
        val pending = ArrayList<Pair<FileAttachment, File>>()
        val seenIds = HashSet<String>()
        var imageCount = 0
        for (idx in activeFileGroups.indices.reversed()) {
            val files = activeFileGroups[idx]
            for (f in files.asReversed()) {
                if (!seenIds.add(f.id)) continue
                if (f.isImage) {
                    if (imageCount >= AiStreamClient.MAX_REQUEST_IMAGES) continue
                    imageCount += 1
                }
                if (!f.serverId.isNullOrBlank() && f.serverIdScope == currentScope) continue
                val local = attachmentStore.localFile(f) ?: continue
                pending.add(f to local)
            }
        }
        if (pending.isEmpty()) return history to question

        val uploadedById = ConcurrentHashMap<String, FileAttachment>()
        var startIdx = 0

        // On unknown OpenAI relays, probe a single file first: if /files returns 400/404/405/501,
        // cache UNSUPPORTED and short-circuit immediately instead of looping 400+ failed uploads!
        if (isOpenAIRelay && aiClient.openAIFileStyleFor(settings.effectiveBaseUrl) == OpenAIFileStyle.UNKNOWN) {
            val (firstFile, firstLocal) = pending[0]
            startIdx = 1
            try {
                val sid = aiClient.uploadFile(firstLocal, firstFile, settings)
                uploadedById[firstFile.id] = firstFile.copy(serverId = sid, serverIdScope = currentScope)
            } catch (e: AiStreamException) {
                if (e.httpStatus == 401 || e.httpStatus == 402) throw e
                if (e.httpStatus in setOf(400, 404, 405, 501) || e.kind is AiFailureKind.OpenAIFileBlockRejected) {
                    aiClient.cacheOpenAIFileStyle(settings.effectiveBaseUrl, OpenAIFileStyle.UNSUPPORTED)
                    return history to question
                }
            } catch (_: Exception) {
                // Network failure on probe -> let inline fallback handle it without blocking 400 times
                return history to question
            }
        }

        if (startIdx < pending.size) {
            val sem = Semaphore(4)
            val abortUnsupported = AtomicBoolean(false)
            val fatalAuthErr = java.util.concurrent.atomic.AtomicReference<AiStreamException?>(null)
            withContext(Dispatchers.IO) {
                coroutineScope {
                    pending.subList(startIdx, pending.size).map { (f, local) ->
                        async {
                            if (abortUnsupported.get() || fatalAuthErr.get() != null) return@async
                            sem.withPermit {
                                if (abortUnsupported.get() || fatalAuthErr.get() != null) return@withPermit
                                try {
                                    val sid = aiClient.uploadFile(local, f, settings)
                                    uploadedById[f.id] = f.copy(serverId = sid, serverIdScope = currentScope)
                                } catch (e: AiStreamException) {
                                    if (e.httpStatus == 401 || e.httpStatus == 402) {
                                        fatalAuthErr.compareAndSet(null, e)
                                    } else if (isOpenAIRelay && e.httpStatus in setOf(400, 404, 405, 501)) {
                                        aiClient.cacheOpenAIFileStyle(settings.effectiveBaseUrl, OpenAIFileStyle.UNSUPPORTED)
                                        abortUnsupported.set(true)
                                    } else if (!isOpenAIRelay) {
                                        logStore.record(AppLogLevel.WARN, "attachment.scopeUpload", e.message ?: "reupload failed")
                                    }
                                } catch (e: Exception) {
                                    if (!isOpenAIRelay) {
                                        logStore.record(AppLogLevel.WARN, "attachment.scopeUpload", e.message ?: "reupload failed")
                                    }
                                }
                            }
                        }
                    }.awaitAll()
                }
            }
            fatalAuthErr.get()?.let { throw it }
        }
        if (uploadedById.isEmpty()) return history to question

        val session = loadedSessionById(sessionId)
        if (session != null) {
            val patchedSessionMsgs = session.messages.map { m ->
                if (m.role != "user" || m.files.isEmpty()) m
                else m.copy(files = m.files.map { uploadedById[it.id] ?: it })
            }
            commitSessionUpdate(session.copy(messages = patchedSessionMsgs))
        }
        val patchedHistory = history.map { m ->
            if (m.role != "user" || m.files.isEmpty()) m
            else m.copy(files = m.files.map { uploadedById[it.id] ?: it })
        }
        val patchedQuestion = if (question.files.isEmpty()) question else question.copy(
            files = question.files.map { uploadedById[it.id] ?: it }
        )
        return patchedHistory to patchedQuestion
    }

    private suspend fun reuploadInvalidatedFiles(
        sessionId: String,
        targetServerIds: Set<String>,
        settings: AppSettings,
        currentScope: String,
    ): Boolean {
        val session = loadedSessionById(sessionId) ?: return false
        var anyReuploaded = false
        val updatedMsgs = session.messages.map { m ->
            if (m.role != "user" || m.files.isEmpty()) return@map m
            val newFiles = m.files.map { f ->
                val matches = f.serverId != null && (targetServerIds.isEmpty() || f.serverId in targetServerIds)
                if (!matches) return@map f
                val local = attachmentStore.localFile(f) ?: return@map f
                val newSid = runCatching { aiClient.uploadFile(local, f, settings) }.getOrNull() ?: return@map f
                anyReuploaded = true
                f.copy(serverId = newSid, serverIdScope = currentScope)
            }
            m.copy(files = newFiles)
        }
        if (anyReuploaded) {
            commitSessionUpdate(session.copy(messages = updatedMsgs))
        }
        return anyReuploaded
    }

    private fun commitLiveReply(sessionId: String, reply: ChatMessage, title: String?) {
        val session = loadedSessionById(sessionId) ?: return
        val updatedMsgs = session.messages.map { existing ->
            if (existing.id == reply.id) {
                // Always preserve existing conversation tree pointers (`parentId`, `selectedChildId`)!
                reply.copy(
                    parentId = existing.parentId,
                    selectedChildId = existing.selectedChildId,
                )
            } else existing
        }
        val allowAutoTitle = sessionId !in manuallyRenamedSessions && session.title.isBlank()
        val nextTitle = if (!title.isNullOrBlank() && allowAutoTitle) title else session.title
        commitSessionUpdate(session.copy(title = nextTitle, messages = updatedMsgs, updatedAt = System.currentTimeMillis()))
    }

    // MARK: - Context Compaction Actions

    fun compactSession(sessionId: String, purgeDisabled: Boolean = false) {
        if (compactionJobs[sessionId]?.isActive == true) return
        compactionJobs[sessionId] = viewModelScope.launch {
            runCompactionInternal(sessionId, isAuto = false, purgeDisabled = purgeDisabled)
            compactionJobs.remove(sessionId)
        }
    }

    fun stopCompaction(sessionId: String) {
        compactionJobs.remove(sessionId)?.cancel()
        _uiState.update { it.copy(compactingProgress = it.compactingProgress - sessionId) }
        showToast(L10n.t("compactMemoryAborted", _uiState.value.settings.locale))
    }

    private suspend fun runCompactionInternal(sessionId: String, isAuto: Boolean, purgeDisabled: Boolean) {
        val session = loadedSessionById(sessionId) ?: return
        val visible = session.visibleMessages()
        val existingCompactions = if (purgeDisabled) session.compactions?.filterNot { it.disabled == true } else session.compactions
        val targets = ContextCompaction.selectBatchCompactionTargets(visible, existingCompactions, isAuto, session.compactionsUpdatedAt)
        val locale = _uiState.value.settings.locale
        if (targets.isEmpty()) {
            if (!isAuto) showToast(L10n.t("compactMemoryEmpty", locale))
            return
        }

        acquireKeepAlive()
        val totalCount = AtomicInteger(targets.size)
        val doneCount = AtomicInteger(0)
        val succeededCount = AtomicInteger(0)
        val circuitBroken = AtomicBoolean(false)
        val pendingPurge = AtomicBoolean(purgeDisabled)
        var lastError: String? = null

        _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(0, totalCount.get()))) }

        suspend fun processTargetChain(initialTarget: CompactionTarget) {
            if (circuitBroken.get()) return
            val queue = ArrayDeque(listOf(initialTarget))
            while (queue.isNotEmpty() && !circuitBroken.get()) {
                val cur = queue.removeFirst()
                val latestCompactions = withContext(Dispatchers.Main) {
                    val currentSpans = loadedSessionById(sessionId)?.compactions
                    if (pendingPurge.get()) currentSpans?.filterNot { it.disabled == true } else currentSpans
                }
                val livePrev = if (cur.strippedPreviousSummaries) {
                    emptyList()
                } else {
                    ContextCompaction.recentPreviousSummariesForMessages(visible, latestCompactions, cur.startRoundIndex)
                }
                val effectiveTarget = if (livePrev == cur.previousSummaries) cur else cur.copy(previousSummaries = livePrev)
                val sysPrompt = ContextCompaction.compactionSystemPrompt(effectiveTarget.scene)
                try {
                    val rawSummary = generateCompactionSummaryWithRetries(effectiveTarget.scene, sysPrompt, effectiveTarget, circuitBroken)
                    val (cleanSummary, keywords) = ContextCompaction.extractSummaryAndKeywords(rawSummary)
                    val span = CompactionSpan(
                        startMessageId = effectiveTarget.rounds.first().question.id,
                        endMessageId = effectiveTarget.rounds.last().reply.id,
                        title = effectiveTarget.title,
                        summary = cleanSummary,
                        keywords = keywords.ifEmpty { null },
                        source = if (isAuto) CompactionSource.AUTO else CompactionSource.MANUAL,
                        coveredRounds = effectiveTarget.rounds.size,
                        originalTokensEstimate = effectiveTarget.originalTokensEstimate,
                        summaryTokensEstimate = ContextCompaction.estimateTextTokens(cleanSummary),
                        model = NuwaDefaults.RANKAI_MODEL,
                    )
                    val done = doneCount.incrementAndGet()
                    val curTotal = totalCount.get()
                    withContext(Dispatchers.Main) {
                        val doPurge = pendingPurge.getAndSet(false)
                        val latest = loadedSessionById(sessionId)
                        if (latest != null) {
                            val updatedSpans = ContextCompaction.upsertSpan(span, latest.compactions, purgeDisabled = doPurge)
                            commitSessionUpdate(latest.copy(compactions = updatedSpans, compactionsUpdatedAt = System.currentTimeMillis()))
                        }
                        succeededCount.incrementAndGet()
                        _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(done, curTotal))) }
                    }
                } catch (e: AiStreamException) {
                    if (e.httpStatus == 400 || e.httpStatus == 413) {
                        val split = ContextCompaction.splitCompactionTarget(effectiveTarget)
                        if (split != null) {
                            val newTotal = totalCount.incrementAndGet()
                            withContext(Dispatchers.Main) {
                                _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(doneCount.get(), newTotal))) }
                            }
                            queue.addFirst(split.second)
                            queue.addFirst(split.first)
                            continue
                        }
                        if (!effectiveTarget.strippedPreviousSummaries && effectiveTarget.previousSummaries.isNotEmpty()) {
                            queue.addFirst(effectiveTarget.copy(previousSummaries = emptyList(), strippedPreviousSummaries = true))
                            continue
                        }
                    }
                    lastError = e.message
                    val done = doneCount.incrementAndGet()
                    val curTotal = totalCount.get()
                    withContext(Dispatchers.Main) {
                        _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(done, curTotal))) }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    lastError = e.message
                    val done = doneCount.incrementAndGet()
                    val curTotal = totalCount.get()
                    withContext(Dispatchers.Main) {
                        _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(done, curTotal))) }
                    }
                }
            }
        }

        try {
            if (targets.size <= 3) {
                // Normal sessions (<= 3 chunks): strictly sequential so every chunk receives the exact preceding summary chain
                withContext(Dispatchers.IO) {
                    for (t in targets) {
                        if (circuitBroken.get()) break
                        processTargetChain(t)
                    }
                }
            } else {
                // Large multi-chunk archives (> 3 chunks): summarize opening anchor first (if Round 1..N is uncovered)
                // so all parallel workers inherit the core persona/style/worldview anchor!
                val needsOpeningAnchorFirst = targets.first().startRoundIndex == 0
                val remainingTargets = if (needsOpeningAnchorFirst) {
                    withContext(Dispatchers.IO) { processTargetChain(targets.first()) }
                    targets.drop(1)
                } else targets
                if (!circuitBroken.get() && remainingTargets.isNotEmpty()) {
                    val semaphore = Semaphore(ContextCompaction.BATCH_COMPACT_CONCURRENCY)
                    coroutineScope {
                        remainingTargets.map { target ->
                            async(Dispatchers.IO) {
                                semaphore.withPermit {
                                    processTargetChain(target)
                                }
                            }
                        }.awaitAll()
                    }
                }
            }

            if (!isAuto) {
                val ok = succeededCount.get()
                val finalTotal = totalCount.get()
                when {
                    ok == finalTotal -> showToast(L10n.t("compactMemorySuccess", locale))
                    ok > 0 -> showToast(
                        L10n.t("compactMemoryPartial", locale)
                            .replace("{succeeded}", ok.toString())
                            .replace("{total}", finalTotal.toString())
                            .replace("{reason}", lastError ?: "未知错误")
                    )
                    else -> showToast(
                        L10n.t("compactMemoryFailedDetail", locale)
                            .replace("{reason}", lastError ?: "请稍后再试")
                    )
                }
            }
        } catch (_: CancellationException) {
            // Cancelled cleanly
        } finally {
            _uiState.update { it.copy(compactingProgress = it.compactingProgress - sessionId) }
            releaseKeepAlive()
        }
    }

    private suspend fun generateCompactionSummaryWithRetries(
        scene: com.rankchord.nuwa.nativeapp.service.CompactionScene,
        systemPrompt: String,
        target: CompactionTarget,
        circuitBroken: AtomicBoolean,
    ): String {
        val userPrompt = ContextCompaction.buildCompactionUserPrompt(scene, target) { f ->
            attachmentStore.readTextForCompaction(f, ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE)
        }
        val q = ChatMessage(role = "user", content = userPrompt)
        var lastEx: Exception? = null
        val compactionSecret = _uiState.value.settings.rcRankaiApiKey.trim().ifEmpty { NuwaDefaults.RANKAI_FALLBACK_KEY }
        for (attempt in 0 until 3) {
            try {
                val buf = StringBuilder()
                val params = StreamChatParams(
                    protocol = ApiProtocol.OPENAI,
                    baseUrl = NuwaDefaults.RANKAI_BASE_URL,
                    secret = compactionSecret,
                    useAccount = false,
                    model = NuwaDefaults.RANKAI_MODEL,
                    systemPrompt = systemPrompt,
                    history = emptyList(),
                    compactions = null,
                    question = q,
                    thinkingEnabled = false,
                    searchEnabled = false,
                    wantsTitle = false,
                    omitExtendedFor1M = true,
                    imageCap = 0,
                )
                aiClient.streamChat(params).collect { ev ->
                    if (ev is StreamEvent.BlockStart && ev.block is ReplyBlock.Text && ev.block.text.isNotEmpty()) {
                        buf.append(ev.block.text)
                    } else if (ev is StreamEvent.TextDelta) {
                        buf.append(ev.text)
                    }
                }
                val text = buf.toString().trim()
                if (text.isNotEmpty()) return text
                throw AiStreamException("整理返回内容为空")
            } catch (e: AiStreamException) {
                lastEx = e
                if (e.httpStatus == 401 || e.httpStatus == 402) {
                    circuitBroken.set(true)
                    throw e
                }
                if (e.httpStatus == 400 || e.httpStatus == 413) throw e
                if (attempt < 2) {
                    delay(if (e.httpStatus == 429) (if (attempt == 0) 2500L else 5000L) else (if (attempt == 0) 1500L else 3500L))
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                lastEx = e
                if (attempt < 2) delay(if (attempt == 0) 1500L else 3500L)
            }
        }
        throw lastEx ?: AiStreamException("整理失败")
    }

    fun updateCompactionSummary(sessionId: String, spanId: String, newSummary: String) {
        val session = loadedSessionById(sessionId) ?: return
        val clean = newSummary.trim()
        if (clean.isEmpty()) return
        val now = System.currentTimeMillis()
        val nextSpans = session.compactions.orEmpty().map { sp ->
            if (sp.id == spanId) {
                sp.copy(
                    summary = clean,
                    editedByUser = true,
                    summaryTokensEstimate = ContextCompaction.estimateTextTokens(clean),
                    updatedAt = now,
                )
            } else sp
        }
        commitSessionUpdate(session.copy(compactions = nextSpans, compactionsUpdatedAt = now))
        showToast(L10n.t("compactMemorySavedToast", _uiState.value.settings.locale))
    }

    fun disableCompactionSpan(sessionId: String, spanId: String) {
        if (isCharacterSession(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, changed) = ContextCompaction.disableSpan(spanId, session.compactions)
        if (!changed) return
        commitSessionUpdate(session.copy(compactions = next, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryRestoredToast", _uiState.value.settings.locale))
    }

    fun disableAllCompactions(sessionId: String) {
        if (isCharacterSession(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, count) = ContextCompaction.disableAllSpans(session.compactions)
        if (count <= 0) return
        commitSessionUpdate(session.copy(compactions = next, autoCompact = false, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryRestoreAllToastUndoHint", _uiState.value.settings.locale))
    }

    fun enableDisabledCompactions(sessionId: String) {
        val session = loadedSessionById(sessionId) ?: return
        val (next, count) = ContextCompaction.enableDisabledSpans(session.compactions)
        if (count <= 0) return
        stopCompaction(sessionId)
        commitSessionUpdate(session.copy(compactions = next, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryUndoRestoreToast", _uiState.value.settings.locale).replace("{count}", count.toString()))
    }

    fun setSessionAutoCompact(sessionId: String, enabled: Boolean) {
        if (isCharacterSession(sessionId) && !enabled) return
        val session = loadedSessionById(sessionId) ?: return
        if (enabled && !_uiState.value.settings.autoCompactEnabled) {
            updateSettings { it.copy(autoCompactEnabled = true) }
        }
        commitSessionUpdate(session.copy(autoCompact = enabled))
        val locale = _uiState.value.settings.locale
        showToast(L10n.t(if (enabled) "contextStatusAutoCompactOnToast" else "contextStatusAutoCompactOffToast", locale))
    }

    fun setGlobalAutoCompact(enabled: Boolean) {
        updateSettings { it.copy(autoCompactEnabled = enabled) }
        if (!enabled) {
            val charIds = characterSessionIds()
            compactionJobs.keys.toList().filter { it !in charIds }.forEach { compactionJobs.remove(it)?.cancel() }
            val nextSummaries = catalogSummaries.map {
                if (it.id !in charIds && it.autoCompact == true) it.copy(autoCompact = false) else it
            }
            publishCatalogSummaries(nextSummaries)
            _uiState.update { cur ->
                cur.copy(
                    compactingProgress = cur.compactingProgress.filterKeys { it in charIds },
                    activeSession = cur.activeSession?.let {
                        if (it.id !in charIds && it.autoCompact == true) it.copy(autoCompact = false) else it
                    },
                )
            }
            persistence.launchSerializedMutation { db.disableAllCompactions(disableSpans = false, excludeSessionIds = charIds) }
            showToast("已全局关闭普通对话的自动压缩")
        }
    }

    fun disableAllCompactionsGlobally() {
        updateSettings { it.copy(autoCompactEnabled = false) }
        val charIds = characterSessionIds()
        compactionJobs.keys.toList().filter { it !in charIds }.forEach { compactionJobs.remove(it)?.cancel() }
        val now = System.currentTimeMillis()
        val nextSummaries = catalogSummaries.map {
            if (it.id !in charIds && it.autoCompact == true) it.copy(autoCompact = false) else it
        }
        publishCatalogSummaries(nextSummaries)
        _uiState.update { cur ->
            val nextActive = cur.activeSession?.let { s ->
                if (s.id in charIds) s else {
                    val (spans, _) = ContextCompaction.disableAllSpans(s.compactions)
                    s.copy(
                        autoCompact = false,
                        compactions = if (s.hasLoadedMessages) spans else s.compactions,
                        compactionsUpdatedAt = if (s.hasLoadedMessages) now else s.compactionsUpdatedAt,
                    )
                }
            }
            cur.copy(
                compactingProgress = cur.compactingProgress.filterKeys { it in charIds },
                activeSession = nextActive,
                activeTimeline = nextActive?.takeIf { it.hasLoadedMessages }?.let { buildTimeline(it) } ?: cur.activeTimeline,
            )
        }
        viewModelScope.launch {
            val count = persistence.runSerializedMutation { db.disableAllCompactions(disableSpans = true, excludeSessionIds = charIds) }
            showToast(if (count > 0) "已停用 $count 个对话的压缩记忆并还原原文" else "当前没有需要还原的压缩记忆")
        }
    }

    fun buildHandoffText(sessionId: String): String? {
        val session = loadedSessionById(sessionId) ?: return null
        return ContextCompaction.buildHandoffPrompt(session.title, session.visibleMessages(), session.compactions)
    }

    fun handoffToNewChat(sessionId: String) {
        val prompt = buildHandoffText(sessionId) ?: return
        newChat(silentIfAlreadyNew = true)
        updateComposerText(prompt)
        showToast(L10n.t("handoffNewChatToast", _uiState.value.settings.locale))
    }

    // MARK: - Session Management & Drawer Search

    fun updateSearchQuery(query: String) {
        activeSearchSignal?.cancel()
        activeSearchSignal = null
        searchJob?.cancel()
        val trimmed = query.trim()
        val locale = _uiState.value.settings.locale
        if (trimmed.isEmpty()) {
            searchMatchedIdsCache = null
            searchHitsCache = emptyMap()
            scheduleDrawerSnapshotRebuild(
                summaries = catalogSummaries,
                query = query,
                matchedIds = null,
                locale = locale,
                isSearching = false,
                searchHits = emptyMap(),
            )
            return
        }
        searchMatchedIdsCache = null
        // Immediately filter by title off-main-thread while debouncing inverted FTS4 full-text search
        scheduleDrawerSnapshotRebuild(
            summaries = catalogSummaries,
            query = query,
            matchedIds = null,
            locale = locale,
            isSearching = true,
            searchHits = searchHitsCache,
        )
        val signal = CancellationSignal()
        activeSearchSignal = signal
        searchJob = viewModelScope.launch {
            delay(120)
            val hits = withContext(searchQueryDispatcher) {
                runInvertedSearch(trimmed, signal)
            }
            if (signal.isCanceled || _drawerState.value.searchQuery.trim() != trimmed) return@launch
            val hitsMap = LinkedHashMap<String, SearchHit>(hits.size * 2)
            for (h in hits) hitsMap[h.sessionId] = h
            searchMatchedIdsCache = hitsMap.keys
            searchHitsCache = hitsMap
            scheduleDrawerSnapshotRebuild(
                summaries = catalogSummaries,
                query = _drawerState.value.searchQuery,
                matchedIds = hitsMap.keys,
                locale = _uiState.value.settings.locale,
                isSearching = false,
                searchHits = hitsMap,
            )
        }
    }

    private fun runInvertedSearch(trimmedQuery: String, signal: CancellationSignal): List<SearchHit> {
        val parsed = SearchTokenizer.parseQuery(trimmedQuery) ?: return emptyList()
        val hits = ArrayList<SearchHit>(SearchIndexDatabase.DEFAULT_SEARCH_LIMIT)
        val seenSessions = HashSet<String>(SearchIndexDatabase.DEFAULT_SEARCH_LIMIT * 2)

        // 1. Check currently loaded active session in memory first (0ms freshness even before async index commits)
        _uiState.value.activeSession?.takeIf { it.hasLoadedMessages }?.let { active ->
            findInMemorySessionHit(active, parsed)?.let { hit ->
                seenSessions.add(hit.sessionId)
                hits.add(hit)
            }
        }

        // 2. Primary O(log N) FTS4 inverted index search in isolated `nuwa_search_index.db` (`order=desc` early stop)
        val indexedHits = searchIndex.search(
            rawQuery = trimmedQuery,
            loadRawSessionJson = { sid ->
                persistence.peekLatestSession(sid)?.let { ChatDatabase.encodeSession(it) }
                    ?: db.readRawSessionJson(sid)
            },
            loadSessionTitle = { sid -> catalogById[sid]?.title },
            limit = SearchIndexDatabase.DEFAULT_SEARCH_LIMIT,
            cancellationSignal = signal,
        )
        for (h in indexedHits) {
            if (signal.isCanceled) return emptyList()
            if (seenSessions.add(h.sessionId)) {
                hits.add(h)
                if (hits.size >= SearchIndexDatabase.DEFAULT_SEARCH_LIMIT) break
            }
        }

        // 3. Instant title-match supplement for any not-yet-backfilled sessions during initial post-upgrade indexing
        if (hits.size < SearchIndexDatabase.DEFAULT_SEARCH_LIMIT && !signal.isCanceled) {
            val snapshot = catalogSummaries
            for (summary in snapshot) {
                if (signal.isCanceled) return emptyList()
                if (summary.id in seenSessions) continue
                val title = summary.title
                if (title.isBlank()) continue
                val snippet = SearchTokenizer.extractSnippet(title, parsed.clauses, radiusBefore = 24, radiusAfter = 40)
                    ?: continue
                seenSessions.add(summary.id)
                hits.add(
                    SearchHit(
                        sessionId = summary.id,
                        messageId = null,
                        roundNumber = 0,
                        role = SearchIndexDatabase.ROLE_TITLE,
                        updatedAt = summary.updatedAt,
                        snippetText = snippet.text,
                        highlightStart = snippet.highlightStart,
                        highlightEnd = snippet.highlightEnd,
                        matchedTitle = true,
                    )
                )
                if (hits.size >= SearchIndexDatabase.DEFAULT_SEARCH_LIMIT) break
            }
        }
        return hits
    }

    private fun findInMemorySessionHit(session: ChatSession, parsed: com.rankchord.nuwa.nativeapp.data.ParsedSearchQuery): SearchHit? {
        val visible = session.visibleMessages()
        var round = 0
        val roundById = HashMap<String, Int>(visible.size * 2)
        for (m in visible) {
            if (m.role == "user") round += 1
            roundById[m.id] = round.coerceAtLeast(1)
        }
        for (i in visible.indices.reversed()) {
            val m = visible[i]
            val combined = if (m.reasoning.isBlank()) m.content else "${m.content}\n${m.reasoning}"
            val snippet = SearchTokenizer.extractSnippet(combined, parsed.clauses) ?: continue
            return SearchHit(
                sessionId = session.id,
                messageId = m.id,
                roundNumber = roundById[m.id] ?: 0,
                role = m.role,
                updatedAt = if (m.createdAt > 0L) m.createdAt else session.updatedAt,
                snippetText = snippet.text,
                highlightStart = snippet.highlightStart,
                highlightEnd = snippet.highlightEnd,
                matchedTitle = false,
            )
        }
        if (session.title.isNotBlank()) {
            val titleSnip = SearchTokenizer.extractSnippet(session.title, parsed.clauses, radiusBefore = 24, radiusAfter = 40)
            if (titleSnip != null) {
                return SearchHit(
                    sessionId = session.id,
                    messageId = null,
                    roundNumber = 0,
                    role = SearchIndexDatabase.ROLE_TITLE,
                    updatedAt = session.updatedAt,
                    snippetText = titleSnip.text,
                    highlightStart = titleSnip.highlightStart,
                    highlightEnd = titleSnip.highlightEnd,
                    matchedTitle = true,
                )
            }
        }
        return null
    }

    private fun enqueueSearchIndexUpdate(session: ChatSession) {
        viewModelScope.launch(searchWriteDispatcher) {
            runCatching {
                Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
                searchIndex.indexSessionIncremental(session)
            }
        }
    }

    private fun triggerSearchIndexBackfill() {
        if (searchBackfillJob?.isActive == true) return
        searchBackfillJob = viewModelScope.launch(searchWriteDispatcher) {
            runCatching {
                Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
                delay(600L)
                val indexedMap = searchIndex.getIndexedSessionTimestamps()
                var offset = 0
                val pageSize = 200
                while (true) {
                    val page = db.loadSessionTimestampsPage(limit = pageSize, offset = offset)
                    if (page.isEmpty()) break
                    offset += page.size
                    var processedInBurst = 0
                    for ((sid, updatedAt) in page) {
                        val prevTs = indexedMap[sid]
                        if (prevTs != null && prevTs >= updatedAt) continue
                        while (_uiState.value.isGenerating) {
                            delay(800L)
                        }
                        val full = persistence.peekLatestSession(sid) ?: db.loadSession(sid) ?: continue
                        searchIndex.indexSessionIncremental(full)
                        processedInBurst += 1
                        if (processedInBurst >= 15) {
                            processedInBurst = 0
                            delay(40L)
                        }
                    }
                    if (page.size < pageSize) break
                }
            }
        }
    }

    fun togglePin(id: String) {
        val target = loadedSessionById(id) ?: catalogById[id]?.toMetadataSession() ?: return
        val nextPinned = !target.isPinned
        val updated = target.copy(isPinned = nextPinned, pinnedAt = if (nextPinned) System.currentTimeMillis() else null)
        commitSessionUpdate(updated)
    }

    fun setSessionsPinned(ids: Set<String>, pinned: Boolean) {
        val now = System.currentTimeMillis()
        val changed = ArrayList<ChatSession>(ids.size)
        val curActive = _uiState.value.activeSession
        var updatedActive: ChatSession? = null
        val nextSummaries = catalogSummaries.map { s ->
            if (s.id in ids && s.isPinned != pinned) {
                val nextSummary = s.copy(isPinned = pinned, pinnedAt = if (pinned) now else null)
                val full = if (curActive != null && curActive.id == s.id && curActive.hasLoadedMessages) {
                    curActive.copy(isPinned = pinned, pinnedAt = nextSummary.pinnedAt).also { updatedActive = it }
                } else {
                    nextSummary.toMetadataSession()
                }
                changed.add(full)
                nextSummary
            } else s
        }
        if (changed.isEmpty()) return
        val sorted = sortSummaries(nextSummaries)
        publishCatalogSummaries(sorted)
        if (updatedActive != null) {
            _uiState.update { cur ->
                if (cur.activeSessionId == updatedActive!!.id) cur.copy(activeSession = updatedActive) else cur
            }
        }
        persistence.launchSerializedMutation { db.saveSessionsBatch(changed) }
    }

    fun renameSession(id: String, newTitle: String) {
        val clean = newTitle.trim()
        if (clean.isEmpty()) return
        val target = loadedSessionById(id) ?: catalogById[id]?.toMetadataSession() ?: return
        manuallyRenamedSessions.add(id)
        commitSessionUpdate(target.copy(title = clean, updatedAt = System.currentTimeMillis()))
    }

    fun branchSession(id: String) {
        if (isCharacterSession(id)) return
        viewModelScope.launch {
            val locale = _uiState.value.settings.locale
            val source = loadFullSession(id)
            if (source == null) {
                showToast(L10n.t("sessionBranchFailedToast", locale))
                return@launch
            }
            val live = _liveReply.value
            val prepared = if (_uiState.value.isGenerating && streamingSessionId == id && live != null) {
                source.copy(messages = source.messages.map { if (it.id == live.id) live else it })
            } else source
            val existingTitles = catalogSummaries.mapTo(HashSet(catalogSummaries.size)) { it.title }
            val branched = prepared.clonedAsBranch(
                existingTitles = existingTitles,
                untitledFallback = L10n.t("untitledChat", locale),
                branchSuffix = L10n.t("sessionBranchSuffix", locale),
            )
            commitSessionUpdate(branched, insertIfNew = true, makeActive = true)
            showToast(L10n.t("sessionBranchedToast", locale).replace("{title}", branched.title))
        }
    }

    fun deleteSession(id: String) {
        if (streamingSessionId == id) {
            stopGenerating()
        }
        if (_uiState.value.activeSessionId == id) {
            speechService.stopSpeaking()
        }
        compactionJobs.remove(id)?.cancel()
        draftTextBySession.remove(id)
        draftFilesBySession.remove(id)
        val clearedActive = _uiState.value.activeSessionId == id
        val nextSummaries = catalogSummaries.filterNot { it.id == id }
        if (clearedActive) {
            _composerDraft.value = ComposerDraftState()
        }
        publishCatalogSummaries(
            sortedSummaries = nextSummaries,
            activeIdOverride = if (clearedActive) null else _drawerState.value.activeSessionId,
            updateActiveId = clearedActive,
        )
        _uiState.update { cur ->
            val clearNow = cur.activeSessionId == id
            cur.copy(
                sessionCount = nextSummaries.size,
                activeSessionId = if (clearNow) null else cur.activeSessionId,
                activeSession = if (clearNow) null else cur.activeSession,
                activeTimeline = if (clearNow) null else cur.activeTimeline,
            )
        }
        persistence.markDeleted(listOf(id))
        persistence.launchSerializedMutation { db.deleteSession(id) }
        deleteCreationBindingsForSessions(listOf(id))
        viewModelScope.launch(searchWriteDispatcher) {
            runCatching { searchIndex.markSessionsDeleted(listOf(id)) }
        }
    }

    fun deleteSessions(ids: Set<String>) {
        if (ids.isEmpty()) return
        if (streamingSessionId != null && streamingSessionId in ids) {
            stopGenerating()
        }
        if (_uiState.value.activeSessionId in ids) {
            speechService.stopSpeaking()
        }
        ids.forEach {
            compactionJobs.remove(it)?.cancel()
            draftTextBySession.remove(it)
            draftFilesBySession.remove(it)
        }
        val clearedActive = _uiState.value.activeSessionId in ids
        val nextSummaries = catalogSummaries.filterNot { it.id in ids }
        if (clearedActive) {
            _composerDraft.value = ComposerDraftState()
        }
        publishCatalogSummaries(
            sortedSummaries = nextSummaries,
            activeIdOverride = if (clearedActive) null else _drawerState.value.activeSessionId,
            updateActiveId = clearedActive,
        )
        _uiState.update { cur ->
            val clearNow = cur.activeSessionId in ids
            cur.copy(
                sessionCount = nextSummaries.size,
                activeSessionId = if (clearNow) null else cur.activeSessionId,
                activeSession = if (clearNow) null else cur.activeSession,
                activeTimeline = if (clearNow) null else cur.activeTimeline,
            )
        }
        persistence.markDeleted(ids)
        persistence.launchSerializedMutation { db.deleteSessions(ids) }
        deleteCreationBindingsForSessions(ids)
        viewModelScope.launch(searchWriteDispatcher) {
            runCatching { searchIndex.markSessionsDeleted(ids) }
        }
    }

    fun clearAllSessions() {
        stopGenerating()
        speechService.stopSpeaking()
        compactionJobs.values.forEach { it.cancel() }
        compactionJobs.clear()
        draftTextBySession.clear()
        draftFilesBySession.clear()
        searchMatchedIdsCache = null
        searchHitsCache = emptyMap()
        _composerDraft.value = ComposerDraftState()
        publishCatalogSummaries(
            sortedSummaries = emptyList(),
            prebuiltSnapshot = DrawerRowsSnapshot.EMPTY,
            activeIdOverride = null,
            updateActiveId = true,
        )
        _uiState.update {
            it.copy(
                sessionCount = 0,
                activeSessionId = null,
                activeSession = null,
                activeTimeline = null,
                compactingProgress = emptyMap(),
            )
        }
        persistence.markAllDeleted()
        persistence.launchSerializedMutation {
            db.clearAll()
            attachmentStore.clearAllFiles()
        }
        viewModelScope.launch(searchWriteDispatcher) {
            runCatching { searchIndex.clearAll() }
        }
        showToast("已清空所有历史对话")
    }

    // MARK: - Import / Export / Migration / Share Links / Incoming Files

    fun importFromLocalFile(file: File, fromOneClickMigration: Boolean = false) {
        if (_uiState.value.importingHistory) return
        _uiState.update { it.copy(importingHistory = true, importProgress = ImportProgress("reading")) }
        viewModelScope.launch {
            try {
                // Fast check: if user picked a Nuwa Studio backup (.nuwa.json / full backup JSON) via Settings -> Data -> Import,
                // restore characters, memories, projects & worldbooks directly instead of rejecting as non-chat archive!
                val studioPayload = withContext(Dispatchers.IO) {
                    if (file.exists() && file.length() in 16L..(24L * 1024L * 1024L)) {
                        val probe = DeepSeekArchiveCodec.probeArchiveFile(file)
                        if (probe.format == com.rankchord.nuwa.nativeapp.service.DetectedArchiveFormat.JSON) {
                            val raw = runCatching { file.readText(Charsets.UTF_8) }.getOrNull().orEmpty()
                            if (raw.contains(StudioPackageCodec.FORMAT_NUWA_V1) ||
                                raw.contains(StudioPackageCodec.FORMAT_NUWA_FULL_BACKUP_V1)
                            ) {
                                StudioPackageCodec.importProjectOrWorldbookJson(raw)
                            } else null
                        } else null
                    } else null
                }
                if (studioPayload != null) {
                    val (chars, groups, loreMap) = withContext(Dispatchers.IO) {
                        knowledgeDb.importStudioPackage(studioPayload)
                        knowledgeDb.checkpointWal(truncate = false)
                        Triple(
                            knowledgeDb.loadAllCharacters(),
                            knowledgeDb.loadAllCreationGroups(),
                            knowledgeDb.loadAllWorldbookEntriesByGroup(),
                        )
                    }
                    _creationStudioState.update { cur ->
                        cur.copy(characters = chars, creationGroups = groups, worldbookByGroupId = loreMap)
                    }
                    val groupCount = studioPayload.groups.size.takeIf { it > 0 } ?: if (studioPayload.group != null) 1 else 0
                    val parts = buildList {
                        if (groupCount > 0) add("$groupCount 个项目")
                        if (studioPayload.characters.isNotEmpty()) add("${studioPayload.characters.size} 位角色")
                        if (studioPayload.worldbook.isNotEmpty()) add("${studioPayload.worldbook.size} 条世界书")
                    }.joinToString("、")
                    showToast("已恢复角色与世界书备份（${parts.ifEmpty { "完成" }}）")
                    return@launch
                }

                val report = withContext(Dispatchers.IO) {
                    DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(file, attachmentStore) { sessCount, attCount ->
                        _uiState.update { it.copy(importProgress = ImportProgress("reading", sessCount, attCount)) }
                    }
                }
                if (fromOneClickMigration) {
                    updateSettings { it.copy(oneClickMigrationUsed = true, migrationPromptHandled = true) }
                }
                val extraNotes = mutableListOf<String>()
                if (report.recoveredFromTruncatedZip) extraNotes.add("已从受损压缩包抢救")
                if (report.skippedSessions > 0) extraNotes.add("跳过 ${report.skippedSessions} 条损坏对话")
                if (report.skippedAttachments > 0) extraNotes.add("跳过 ${report.skippedAttachments} 个损坏附件")
                commitImportedSessions(report.sessions, extraNotes.joinToString("，").ifEmpty { null })
            } catch (e: com.rankchord.nuwa.nativeapp.service.ArchiveImportUserException) {
                val diag = e.technicalDetail ?: withContext(Dispatchers.IO) {
                    runCatching { DeepSeekArchiveCodec.formatArchiveDiagnostic(file) }.getOrNull()
                }
                logStore.record(
                    AppLogLevel.ERROR,
                    "import.file",
                    if (!diag.isNullOrBlank()) "$diag | ${e.userMessage}" else e.userMessage,
                )
                showToast(e.userMessage)
            } catch (e: Exception) {
                val diag = withContext(Dispatchers.IO) {
                    runCatching { DeepSeekArchiveCodec.formatArchiveDiagnostic(file) }.getOrNull()
                }
                val raw = e.message ?: "import failed"
                logStore.record(
                    AppLogLevel.ERROR,
                    "import.file",
                    if (!diag.isNullOrBlank()) "$diag | $raw" else raw,
                )
                val friendly = if (raw.contains("zip", ignoreCase = true) || raw.contains("END header", ignoreCase = true)) {
                    "该导出压缩包不完整或已损坏，无法解析。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。"
                } else {
                    raw.ifBlank { "导入失败，请确认文件为 DeepSeek / Nuwa 导出包" }
                }
                showToast(friendly)
            } finally {
                _uiState.update { it.copy(importingHistory = false, importProgress = null) }
            }
        }
    }

    fun importFromUri(uri: Uri) {
        viewModelScope.launch {
            try {
                val tmp = copyUriToTempFile(uri)
                importFromLocalFile(tmp)
            } catch (e: Exception) {
                showToast(e.message ?: "无法读取所选导入文件")
            }
        }
    }

    fun importFromShareLink(rawInput: String, onFinished: (Boolean, String?) -> Unit) {
        if (_uiState.value.importingHistory) return
        _uiState.update { it.copy(importingHistory = true, shareImportStage = "正在解析链接...") }
        viewModelScope.launch {
            try {
                val incoming = DeepSeekArchiveCodec.importFromShareInput(rawInput, attachmentStore) { stage ->
                    _uiState.update { it.copy(shareImportStage = stage) }
                }
                commitImportedSessions(incoming)
                onFinished(true, null)
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "import.link", e.message ?: "link import failed")
                onFinished(false, e.message ?: "通过链接导入失败")
            } finally {
                _uiState.update { it.copy(importingHistory = false, shareImportStage = null) }
            }
        }
    }

    fun handleIncomingExternalUri(uri: Uri) {
        viewModelScope.launch {
            try {
                val cr = appContext.contentResolver
                var name = "shared_file"
                var size = 0L
                cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        c.getString(0)?.takeIf { it.isNotBlank() }?.let { name = it }
                        size = c.getLong(1)
                    }
                }
                val mime = cr.getType(uri) ?: AttachmentStore.mimeFromExtension(name)
                val lower = name.lowercase()
                if (lower.endsWith(".zip") || lower.endsWith(".json") || lower.endsWith(".nuwa") || mime.contains("zip") || mime.contains("json")) {
                    val tmp = copyUriToTempFile(uri, name)
                    val (backupSessions, zipEntries) = withContext(Dispatchers.IO) { DeepSeekArchiveCodec.detectArchiveSessionsCount(tmp) }
                    _uiState.update {
                        it.copy(
                            pendingIncomingFile = IncomingFileRequest(
                                uriString = uri.toString(),
                                fileName = name,
                                fileSize = if (size > 0) size else tmp.length(),
                                mimeType = mime,
                                detectedBackupSessions = backupSessions,
                                detectedZipEntryCount = zipEntries,
                                localTempPath = tmp.absolutePath,
                            )
                        )
                    }
                } else {
                    addAttachmentsFromUris(listOf(uri))
                    showToast("已添加到当前对话输入框")
                }
            } catch (e: Exception) {
                showToast(e.message ?: "处理外部文件失败")
            }
        }
    }

    fun dismissPendingIncomingFile() {
        _uiState.value.pendingIncomingFile?.localTempPath?.let { runCatching { File(it).delete() } }
        _uiState.update { it.copy(pendingIncomingFile = null) }
    }

    fun acceptPendingIncomingAsImport() {
        val req = _uiState.value.pendingIncomingFile ?: return
        _uiState.update { it.copy(pendingIncomingFile = null) }
        val file = req.localTempPath?.let { File(it) } ?: return
        importFromLocalFile(file)
    }

    fun acceptPendingIncomingAsChatAttachment() {
        val req = _uiState.value.pendingIncomingFile ?: return
        _uiState.update { it.copy(pendingIncomingFile = null) }
        val file = req.localTempPath?.let { File(it) } ?: return
        val draftKey = currentDraftKey()
        viewModelScope.launch {
            try {
                if (file.name.lowercase().endsWith(".zip") || req.mimeType.contains("zip")) {
                    val unpacked = attachmentStore.unpackZipToAttachments(file)
                    if (unpacked.isEmpty()) {
                        showToast("压缩包中没有可添加到对话的文件")
                    } else {
                        unpacked.forEach { enqueueDraftAttachment(draftKey, it) }
                        showToast("已从压缩包解出 ${unpacked.size} 个文件到当前对话")
                    }
                } else {
                    val att = withContext(Dispatchers.IO) {
                        attachmentStore.saveBytes(file.readBytes(), req.fileName, req.mimeType)
                    }
                    enqueueDraftAttachment(draftKey, att)
                    showToast("已添加到当前对话")
                }
            } catch (e: Exception) {
                showToast(e.message ?: "添加文件失败")
            } finally {
                runCatching { file.delete() }
            }
        }
    }

    private suspend fun commitImportedSessions(incoming: List<ChatSession>, extraNote: String? = null) {
        if (incoming.isEmpty()) {
            showToast("未发现可导入的对话")
            return
        }
        _uiState.update { it.copy(importProgress = ImportProgress("saving", incoming.size, 0)) }
        val activeSnap = _uiState.value.activeSession
        val activeId = _uiState.value.activeSessionId
        val locale = _uiState.value.settings.locale
        val existingSnapshot = catalogSummaries.map { s ->
            if (activeSnap != null && activeSnap.id == s.id && activeSnap.hasLoadedMessages) activeSnap else s.toMetadataSession()
        }
        val (merge, sortedSummaries, prebuiltSnap, updatedActiveSession, updatedActiveTimeline) = persistence.runSerializedMutation {
            val res = DeepSeekArchiveCodec.mergeSessions(
                incoming = incoming,
                existing = existingSnapshot,
                loadExisting = { s -> persistence.peekLatestSession(s.id) ?: db.loadSession(s.id) ?: s },
            )
            val toSave = res.mergedSessions.filter { it.id in res.changedIds }
            // Save in bounded chunks so a 2,000-session import never risks giant transaction rollback / OOM
            toSave.chunked(100).forEach { chunk ->
                db.saveSessionsBatch(chunk, updateLegacySearchIndex = false)
            }
            val summaries = sortSummaries(res.mergedSessions.map { it.toSummary() })
            val ver = ++drawerSnapshotVersion
            val snap = buildDrawerRowsSnapshot(summaries, locale, version = ver)
            val nextAct = activeId?.let { id -> res.mergedSessions.firstOrNull { it.id == id && it.hasLoadedMessages } }
            val nextTl = nextAct?.let { buildTimeline(it, prewarmInitialWindow = true) }
            ImportCommitBundle(res, summaries, snap, nextAct, nextTl)
        }
        publishCatalogSummaries(
            sortedSummaries = sortedSummaries,
            prebuiltSnapshot = prebuiltSnap,
        )
        _uiState.update { cur ->
            cur.copy(
                sessionCount = sortedSummaries.size,
                activeSession = updatedActiveSession ?: cur.activeSession,
                activeTimeline = updatedActiveTimeline ?: cur.activeTimeline,
                showMigrationPrompt = false,
            )
        }
        val o = merge.outcome
        val parts = mutableListOf<String>()
        if (o.addedCount > 0) parts.add("新增 ${o.addedCount}")
        if (o.updatedCount > 0) parts.add("更新 ${o.updatedCount}")
        if (o.branchedCount > 0) parts.add("分叉保留 ${o.branchedCount}")
        if (o.skippedCount > 0) parts.add("跳过已有 ${o.skippedCount}")
        val baseMsg = "导入完成：" + parts.joinToString("，").ifEmpty { "已是最新" }
        showToast(if (!extraNote.isNullOrBlank()) "$baseMsg（$extraNote）" else baseMsg)
        if (o.focusSessionId != null && o.totalChanged > 0) {
            selectSession(o.focusSessionId)
        }
        triggerSearchIndexBackfill()
    }

    private fun writeFileAtomically(target: File, writeBlock: (FileOutputStream) -> Unit) {
        val parent = target.parentFile
        if (parent != null && !parent.exists()) parent.mkdirs()
        val tmp = File(parent ?: appContext.cacheDir, "${target.name}.${System.nanoTime()}.tmp")
        try {
            FileOutputStream(tmp).use { fos ->
                writeBlock(fos)
                fos.flush()
                runCatching { fos.fd.sync() }
            }
            if (target.exists() && !target.delete()) {
                // Fallback overwrite if OS locked old file name
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            } else if (!tmp.renameTo(target)) {
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            }
        } catch (t: Throwable) {
            runCatching { tmp.delete() }
            throw t
        }
    }

    suspend fun exportSessionsToTempZip(sessionIds: Set<String>? = null): Pair<String, File> = withContext(Dispatchers.IO) {
        // Guarantee all in-flight turns & checkpoints hit SQLite before building the backup archive
        runCatching { persistence.flush(blocking = true, truncateWal = false) }
        val active = _uiState.value.activeSession
        val all = catalogSummaries.map { s ->
            if (active != null && active.id == s.id && active.hasLoadedMessages) active else s.toMetadataSession()
        }
        val targets = if (sessionIds == null) all else all.filter { it.id in sessionIds }
        if (targets.isEmpty()) throw IllegalStateException("暂无可导出的对话")
        val fileName = if (targets.size == 1) {
            DeepSeekArchiveCodec.singleSessionFileName(targets.first().title)
        } else {
            DeepSeekArchiveCodec.defaultExportFileName()
        }
        val dir = File(appContext.cacheDir, "exports").apply { mkdirs() }
        val outFile = File(dir, fileName)
        var summary = com.rankchord.nuwa.nativeapp.service.ArchiveExportSummary()
        writeFileAtomically(outFile) { fos ->
            summary = DeepSeekArchiveCodec.exportSessionsToZipStream(
                output = fos,
                sessions = targets,
                attachmentStore = attachmentStore,
                loadSession = { s ->
                    if (s.hasLoadedMessages) s
                    else (persistence.peekLatestSession(s.id)?.applyMetadataFrom(s)
                        ?: db.loadSession(s.id)?.applyMetadataFrom(s)
                        ?: s)
                },
            )
        }
        if (summary.exportedSessions <= 0 || !DeepSeekArchiveCodec.verifyZipArchiveIntegrity(outFile)) {
            runCatching { outFile.delete() }
            throw IllegalStateException("导出文件校验失败，请检查设备剩余存储空间后重试")
        }
        if (summary.skippedSessions > 0) {
            withContext(Dispatchers.Main) {
                showToast("已导出 ${summary.exportedSessions} 条对话（自动跳过 ${summary.skippedSessions} 条异常记录）")
            }
        }
        fileName to outFile
    }

    suspend fun exportSelectedRoundsToTempFile(
        session: ChatSession,
        rounds: List<ContextRound>,
        asMarkdown: Boolean,
    ): Pair<String, File> = withContext(Dispatchers.IO) {
        val dir = File(appContext.cacheDir, "exports").apply { mkdirs() }
        val safeTitle = session.title.replace(Regex("""[\\/:*?"<>|\r\n\t]"""), "_").take(24).ifEmpty { "chat" }
        return@withContext if (asMarkdown) {
            val md = DeepSeekArchiveCodec.exportSelectedRoundsToMarkdown(session.title, rounds)
            val name = "nuwa-$safeTitle.md"
            val f = File(dir, name)
            writeFileAtomically(f) { fos -> fos.write(md.toByteArray(Charsets.UTF_8)) }
            name to f
        } else {
            val subset = DeepSeekArchiveCodec.exportSelectedRoundsToSession(session, rounds)
            val name = DeepSeekArchiveCodec.singleSessionFileName(subset.title)
            val f = File(dir, name)
            writeFileAtomically(f) { fos ->
                DeepSeekArchiveCodec.exportSessionsToZipStream(fos, listOf(subset), attachmentStore)
            }
            if (!DeepSeekArchiveCodec.verifyZipArchiveIntegrity(f)) {
                runCatching { f.delete() }
                throw IllegalStateException("导出备份包校验失败，请检查存储空间后重试")
            }
            name to f
        }
    }

    fun buildShareIntentForFile(file: File, mimeType: String): Intent {
        val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", file)
        return Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    fun copyFileToUri(source: File, targetUri: Uri, onDone: (Boolean) -> Unit) {
        viewModelScope.launch(Dispatchers.IO) {
            val ok = runCatching {
                // Use "wt" (write + truncate) on Android 10–16 SAF so overwriting a previously larger export
                // NEVER leaves >64KB of stale trailing bytes after the ZIP EOCD ("zip END header not found").
                val stream = runCatching { appContext.contentResolver.openOutputStream(targetUri, "wt") }.getOrNull()
                    ?: appContext.contentResolver.openOutputStream(targetUri)
                    ?: error("无法打开目标文件")
                stream.use { out ->
                    source.inputStream().buffered().use { it.copyTo(out) }
                    out.flush()
                }
                true
            }.getOrDefault(false)
            withContext(Dispatchers.Main) { onDone(ok) }
        }
    }

    private suspend fun copyUriToTempFile(uri: Uri, hintName: String? = null): File = withContext(Dispatchers.IO) {
        var name = hintName ?: "import_${System.currentTimeMillis()}.zip"
        if (hintName == null) {
            appContext.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0)?.takeIf { it.isNotBlank() }?.let { name = it }
            }
        }
        val dir = File(appContext.cacheDir, "imports").apply { mkdirs() }
        val safeName = name.replace(Regex("""[\\/:*?"<>|]"""), "_")
        val out = File(dir, "${System.currentTimeMillis()}_$safeName")
        appContext.contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(out).use { output -> input.copyTo(output) }
        } ?: throw IllegalStateException("无法读取所选文件")
        out
    }

    // MARK: - Auth, Account, Balance & Updates

    fun completeRankChordLogin(auth: RankChordAuthResult) {
        val wasConfigured = _uiState.value.settings.hasActiveCredential
        updateSettings {
            it.copy(
                authMode = AuthMode.RANKAI_FREE,
                rcAccessToken = auth.accessToken,
                rcRefreshToken = auth.refreshToken,
                rcAccessExpiresAtSec = auth.expiresAtSec,
                rcSessionId = auth.sessionId,
                rcUser = auth.user,
                legacyFreeNoticeDismissed = true,
            )
        }
        _uiState.update {
            it.copy(
                showLegacyFreeUpgrade = false,
                showMigrationPrompt = !wasConfigured && !it.settings.migrationPromptHandled && it.sessionCount == 0,
            )
        }
        val locale = _uiState.value.settings.locale
        showToast(L10n.t(if (auth.isNewUser) "rcAccountRegisterSuccess" else "rcAccountLoginSuccess", locale))
        viewModelScope.launch {
            exchangeRankAIManagedKey(force = true)
            maybeRunDailyCheckin()
            refreshBalance(force = true)
        }
    }

    fun applyRefreshedAuth(auth: RankChordAuthResult) {
        updateSettings {
            it.copy(
                rcAccessToken = auth.accessToken,
                rcRefreshToken = auth.refreshToken,
                rcAccessExpiresAtSec = auth.expiresAtSec,
                rcSessionId = auth.sessionId.ifBlank { it.rcSessionId },
                rcUser = auth.user,
            )
        }
    }

    fun clearRankChordAuthLocal() {
        updateSettings { cur ->
            val nextMode = when {
                cur.dshToken.isNotBlank() -> AuthMode.DEEPSEEK_ACCOUNT
                else -> AuthMode.API_KEY
            }
            cur.copy(
                authMode = nextMode,
                rcAccessToken = "",
                rcRefreshToken = "",
                rcAccessExpiresAtSec = 0L,
                rcSessionId = "",
                rcUser = null,
                rcRankaiApiKey = "",
                rcRankaiKeyId = "",
                rcDailyQuotaMode = "unlimited",
                cachedBalance = if (cur.authMode == AuthMode.RANKAI_FREE) null else cur.cachedBalance,
            )
        }
    }

    fun logoutRankChordAccount() {
        val s = _uiState.value.settings
        clearRankChordAuthLocal()
        showToast(L10n.t("rcAccountLogoutSuccess", s.locale))
        viewModelScope.launch {
            accountService.logout(s.rcAccessToken, s.rcRefreshToken, s.rcRankaiApiKey)
        }
    }

    suspend fun exchangeRankAIManagedKey(force: Boolean): String {
        val res = accountService.exchangeManagedRankAIKey(
            settingsProvider = { _uiState.value.settings },
            onRefreshed = { applyRefreshedAuth(it) },
            onAuthInvalid = { clearRankChordAuthLocal() },
            force = force,
        )
        if (res != null) {
            updateSettings {
                it.copy(
                    rcRankaiApiKey = res.apiKey,
                    rcRankaiKeyId = res.keyId,
                    rcDailyQuotaMode = res.dailyQuotaMode,
                )
            }
            return res.apiKey
        }
        return _uiState.value.settings.rcRankaiApiKey.ifBlank { NuwaDefaults.RANKAI_FALLBACK_KEY }
    }

    suspend fun maybeRunDailyCheckin(forceToast: Boolean = false): Boolean {
        val s = _uiState.value.settings
        val userId = s.rcUser?.id ?: return false
        if (!s.hasPersonalRankAIKey) return false
        val today = RankChordAccountService.beijingDateString()
        if (!forceToast && prefs.getLastCheckinDate(userId) == today) return false
        val res = accountService.performDailyCheckin(s.rcRankaiApiKey) ?: return false
        if (res.mode.isNotBlank()) {
            updateSettings { it.copy(rcDailyQuotaMode = res.mode) }
        }
        if (res.granted || res.alreadyClaimed) {
            prefs.setLastCheckinDate(userId, res.grantDate.ifBlank { today })
        }
        if (res.granted && res.mode in setOf("daily_grant", "daily_random")) {
            val amt = res.grantedCredits.ifBlank { "1" }
            showToast(L10n.t("rankaiCheckinGrantedToast", s.locale).replace("{amount}", amt))
            refreshBalance(force = true)
            return true
        }
        return res.granted
    }

    fun completeDeepSeekPlatformLogin(token: String, label: String) {
        val wasConfigured = _uiState.value.settings.hasActiveCredential
        updateSettings {
            it.copy(
                authMode = AuthMode.DEEPSEEK_ACCOUNT,
                dshToken = token,
                dshAccountLabel = label.ifBlank { "DeepSeek API 账号" },
            )
        }
        _uiState.update {
            it.copy(showMigrationPrompt = !wasConfigured && !it.settings.migrationPromptHandled && it.sessionCount == 0)
        }
        showToast("已登录 DeepSeek API 账号")
        viewModelScope.launch { refreshBalance(force = true) }
    }

    fun logoutDeepSeekAccount() {
        val oldToken = _uiState.value.settings.dshToken
        updateSettings { cur ->
            val nextMode = when {
                cur.isRankChordSignedIn -> AuthMode.RANKAI_FREE
                else -> AuthMode.API_KEY
            }
            cur.copy(
                authMode = nextMode,
                dshToken = "",
                dshAccountLabel = "",
                cachedBalance = if (cur.authMode == AuthMode.DEEPSEEK_ACCOUNT) null else cur.cachedBalance,
            )
        }
        showToast("已退出 DeepSeek API 账号")
        viewModelScope.launch { accountService.logoutDeepSeekPlatform(oldToken) }
    }

    suspend fun saveAndVerifyApiKey(protocol: ApiProtocol, baseUrl: String, model: String, apiKey: String) {
        aiClient.verifyApiKey(protocol, baseUrl, apiKey)
        val wasConfigured = _uiState.value.settings.hasActiveCredential
        updateSettings {
            it.copy(
                authMode = AuthMode.API_KEY,
                apiProtocol = protocol,
                apiBaseUrl = baseUrl.trim(),
                apiModel = model.trim(),
                apiKey = apiKey.trim(),
                cachedBalance = null,
            )
        }
        _uiState.update {
            it.copy(showMigrationPrompt = !wasConfigured && !it.settings.migrationPromptHandled && it.sessionCount == 0)
        }
        showToast("API 配置已验证并保存")
        refreshBalance(force = true)
    }

    fun switchAuthMode(mode: AuthMode) {
        updateSettings { it.copy(authMode = mode, cachedBalance = null) }
        viewModelScope.launch { refreshBalance(force = true) }
    }

    fun signOutAllAccounts() {
        val s = _uiState.value.settings
        stopGenerating()
        speechService.stopSpeaking()
        updateSettings {
            it.copy(
                authMode = AuthMode.API_KEY,
                apiKey = "",
                dshToken = "",
                dshAccountLabel = "",
                rcAccessToken = "",
                rcRefreshToken = "",
                rcAccessExpiresAtSec = 0L,
                rcSessionId = "",
                rcUser = null,
                rcRankaiApiKey = "",
                rcRankaiKeyId = "",
                rcDailyQuotaMode = "unlimited",
                cachedBalance = null,
            )
        }
        viewModelScope.launch {
            accountService.logout(s.rcAccessToken, s.rcRefreshToken, s.rcRankaiApiKey)
            accountService.logoutDeepSeekPlatform(s.dshToken)
        }
        showToast("已退出登录")
    }

    fun refreshBalance(force: Boolean = false) {
        val now = System.currentTimeMillis()
        if (!force && now - lastBalanceFetchMs < 15_000L) return
        lastBalanceFetchMs = now
        val s = _uiState.value.settings
        viewModelScope.launch {
            val bal = aiClient.fetchBalance(s)
            if (bal != null) {
                updateSettings { cur ->
                    cur.copy(
                        cachedBalance = bal,
                        rcDailyQuotaMode = bal.dailyQuotaMode?.takeIf { it.isNotBlank() } ?: cur.rcDailyQuotaMode,
                    )
                }
            }
        }
    }

    fun dismissMigrationPrompt() {
        updateSettings { it.copy(migrationPromptHandled = true) }
        _uiState.update { it.copy(showMigrationPrompt = false) }
    }

    fun dismissLegacyFreeUpgrade() {
        updateSettings { it.copy(legacyFreeNoticeDismissed = true) }
        _uiState.update { it.copy(showLegacyFreeUpgrade = false) }
    }

    fun checkForUpdates(silent: Boolean) {
        if (_uiState.value.checkingUpdate) return
        _uiState.update { it.copy(checkingUpdate = true) }
        viewModelScope.launch {
            try {
                val info = updateService.fetchLatestUpdate()
                if (info.hasUpdate) {
                    val dismissed = prefs.getDismissedUpdateVersion()
                    val snoozed = silent && dismissed != null &&
                        dismissed.first == info.latestVersion &&
                        System.currentTimeMillis() - dismissed.second < 6 * 3600_000L
                    if (!snoozed) {
                        _uiState.update { it.copy(pendingUpdate = info) }
                    }
                } else if (!silent) {
                    showToast("当前已是最新版本 v${info.currentVersion}")
                }
            } catch (e: Exception) {
                if (!silent) showToast(e.message ?: "检查更新失败")
            } finally {
                _uiState.update { it.copy(checkingUpdate = false) }
            }
        }
    }

    fun dismissUpdateDialog() {
        _uiState.value.pendingUpdate?.let { prefs.setDismissedUpdateVersion(it.latestVersion) }
        _uiState.update { it.copy(pendingUpdate = null) }
    }

    fun installPendingUpdate() {
        val info = _uiState.value.pendingUpdate ?: return
        val apkUrl = info.apkUrl
        if (apkUrl.isNullOrBlank()) {
            showToast("请前往官网 dl.rankchord.com 下载最新版")
            return
        }
        _uiState.update { it.copy(downloadingUpdate = true, updateDownloadProgress = 0f) }
        viewModelScope.launch {
            try {
                updateService.downloadAndInstallApk(apkUrl, info.latestVersion) { p ->
                    _uiState.update { it.copy(updateDownloadProgress = p) }
                }
                _uiState.update { it.copy(pendingUpdate = null) }
            } catch (e: Exception) {
                showToast(e.message ?: "下载安装包失败")
            } finally {
                _uiState.update { it.copy(downloadingUpdate = false) }
            }
        }
    }

    // MARK: - Settings Updates & Helpers

    private var uiStyleSwitchJob: Job? = null

    fun switchUiStyle(target: UiStyle) {
        val current = _uiState.value
        if (current.settings.uiStyle == target && current.switchingUiStyleTarget == null) return
        if (current.switchingUiStyleTarget == target) return
        uiStyleSwitchJob?.cancel()
        uiStyleSwitchJob = viewModelScope.launch {
            _uiState.update { it.copy(switchingUiStyleTarget = target) }
            // Yield briefly so the opaque HUD card finishes fading in and the dropdown finishes exiting.
            delay(90L)
            val timelineSnap = _uiState.value.activeTimeline
            withContext(Dispatchers.Default) {
                if (target == UiStyle.CLASSIC) {
                    ClassicWebViewIcons.prewarm()
                }
                // Pre-warm Markdown AST blocks (including reasoning steps that Classic expands by default)
                // so the upcoming ChatTimelinePane recomposition hits 100% cache with zero main-thread stall.
                val msgs = timelineSnap?.messages.orEmpty()
                if (msgs.isNotEmpty()) {
                    val startIdx = (msgs.size - 60).coerceAtLeast(0)
                    for (i in startIdx until msgs.size) {
                        val msg = msgs[i]
                        if (msg.role != "user") {
                            val pres = timelineSnap?.prebuiltPresentations?.get(msg.id) ?: ReplyPresentation.build(msg)
                            if (pres.answer.isNotEmpty()) {
                                parseMarkdownBlocksCached(pres.answer)
                            }
                            for (step in pres.steps) {
                                when (step) {
                                    is ReplyStep.Thought -> if (step.text.isNotEmpty()) parseMarkdownBlocksCached(step.text)
                                    is ReplyStep.Preamble -> if (step.text.isNotEmpty()) parseMarkdownBlocksCached(step.text)
                                    else -> Unit
                                }
                            }
                        }
                    }
                }
            }
            updateSettings { it.copy(uiStyle = target) }
            // Keep overlay up briefly while the cached tree settles so there is never an abrupt gray flash.
            delay(160L)
            _uiState.update { it.copy(switchingUiStyleTarget = null) }
            val locale = _uiState.value.settings.locale
            val toastText = if (locale == AppLocale.EN_US) {
                if (target == UiStyle.CLASSIC) "Switched to Classic (v0.1)" else "Switched to Latest"
            } else {
                if (target == UiStyle.CLASSIC) "已切换至经典旧版 (v0.1)" else "已切换至最新版"
            }
            showToast(toastText)
        }
    }

    fun updateSettings(transform: (AppSettings) -> AppSettings) {
        val prev = _uiState.value.settings
        val updated = transform(prev)
        prefs.save(updated)
        _uiState.update { it.copy(settings = updated) }
        if (prev.locale != updated.locale && catalogSummaries.isNotEmpty()) {
            scheduleDrawerSnapshotRebuild(
                summaries = catalogSummaries,
                query = _drawerState.value.searchQuery,
                matchedIds = searchMatchedIdsCache,
                locale = updated.locale,
            )
        }
    }

    fun toggleThinking() = updateSettings { it.copy(thinkingEnabled = !it.thinkingEnabled) }
    fun toggleSearch() = updateSettings { it.copy(searchEnabled = !it.searchEnabled) }

    fun toggleTtsMuted() {
        if (speechService.state.value.speakingMessageId != null) {
            speechService.stopSpeaking()
            updateSettings { it.copy(ttsMuted = true) }
            showToast("已静音朗读")
            return
        }
        val nextMuted = !_uiState.value.settings.ttsMuted
        updateSettings { it.copy(ttsMuted = nextMuted) }
        showToast(if (nextMuted) "已静音朗读" else "已取消朗读静音")
    }

    fun showToast(message: String) {
        toastJob?.cancel()
        val tick = System.currentTimeMillis()
        _toastState.value = ToastState(message, tick)
        toastJob = viewModelScope.launch {
            delay(2400)
            _toastState.update { if (it?.tick == tick) null else it }
        }
    }

    private suspend fun loadFullSession(id: String): ChatSession? {
        val inMem = loadedSessionById(id)
        if (inMem != null) return inMem
        val meta = catalogById[id]?.toMetadataSession()
        persistence.peekLatestSession(id)?.let { pending ->
            return meta?.let { pending.applyMetadataFrom(it) } ?: pending
        }
        return persistence.runSerializedRead {
            db.loadSession(id)?.let { loaded -> meta?.let { loaded.applyMetadataFrom(it) } ?: loaded }
        }
    }

    private fun commitSessionUpdate(
        updated: ChatSession,
        insertIfNew: Boolean = false,
        makeActive: Boolean = false,
    ) {
        if (updated.hasLoadedMessages && (updated.id == streamingSessionId || streamingSessions.containsKey(updated.id))) {
            streamingSessions[updated.id] = updated
        }
        val isTargetActive = makeActive || _uiState.value.activeSessionId == updated.id
        val timeline = if (updated.hasLoadedMessages && isTargetActive) {
            buildTimeline(updated)
        } else null

        val summary = updated.toSummary()
        val exists = updated.id in catalogById
        val nextSummaries = when {
            exists -> upsertSummarySorted(catalogSummaries, summary)
            insertIfNew -> upsertSummarySorted(catalogSummaries, summary)
            else -> catalogSummaries
        }

        if (nextSummaries !== catalogSummaries || makeActive) {
            publishCatalogSummaries(
                sortedSummaries = nextSummaries,
                activeIdOverride = if (makeActive) updated.id else _drawerState.value.activeSessionId,
                updateActiveId = makeActive,
            )
        }

        _uiState.update { cur ->
            val updateActiveNow = makeActive || cur.activeSessionId == updated.id
            cur.copy(
                sessionCount = nextSummaries.size,
                activeSessionId = if (makeActive) updated.id else cur.activeSessionId,
                activeSession = if (updateActiveNow) updated else cur.activeSession,
                activeTimeline = timeline ?: cur.activeTimeline,
            )
        }
        val nextSeq = scheduleSessionPersist(updated)
        if (updated.id == streamingSessionId) {
            val aid = activeStreamAssistantId
            if (aid != null && updated.messages.any { it.id == aid && it.status.isLive }) {
                activeStreamBaseSeq = nextSeq
            }
        }
        if (!updated.hasLoadedMessages || updated.messages.none { it.isStreaming }) {
            enqueueSearchIndexUpdate(updated)
        }
    }

    private fun buildTimeline(session: ChatSession, prewarmInitialWindow: Boolean = false): ActiveTimeline {
        val version = ++timelineVersionCounter
        val messages = session.visibleMessages()
        val versions = session.messageVersions()
        val stats = ContextCompaction.inspectContextStats(messages, session.compactions, session.compactionsUpdatedAt)
        val afterMap = LinkedHashMap<String, CompactionSpan>()
        for (a in stats.activeCompactions) {
            afterMap.putIfAbsent(a.span.endMessageId, a.span)
        }
        val prebuilt = if (prewarmInitialWindow && messages.isNotEmpty()) {
            val startIdx = (messages.size - PREWARM_HISTORY_WINDOW).coerceAtLeast(0)
            val map = HashMap<String, ReplyPresentation>((messages.size - startIdx) * 2)
            for (i in startIdx until messages.size) {
                val m = messages[i]
                if (m.role != "user") {
                    val pres = ReplyPresentation.build(m)
                    map[m.id] = pres
                    if (pres.answer.isNotEmpty()) {
                        parseMarkdownBlocksCached(pres.answer)
                    }
                }
            }
            map
        } else {
            emptyMap()
        }
        return ActiveTimeline(
            sessionId = session.id,
            version = version,
            messages = messages,
            versions = versions,
            contextStats = stats,
            compactionAfterMessage = afterMap,
            prebuiltPresentations = prebuilt,
        )
    }

    private data class ImportCommitBundle(
        val merge: com.rankchord.nuwa.nativeapp.service.MergeSessionsResult,
        val sortedSummaries: List<SessionSummary>,
        val prebuiltSnapshot: DrawerRowsSnapshot,
        val activeSession: ChatSession?,
        val activeTimeline: ActiveTimeline?,
    )

    private fun compareSummariesDesc(a: SessionSummary, b: SessionSummary): Int {
        if (a.isPinned != b.isPinned) return if (a.isPinned) -1 else 1
        if (a.isPinned) {
            val pa = a.pinnedAt ?: a.updatedAt
            val pb = b.pinnedAt ?: b.updatedAt
            if (pa != pb) return pb.compareTo(pa)
        }
        return b.updatedAt.compareTo(a.updatedAt)
    }

    private fun sortSummaries(list: List<SessionSummary>): List<SessionSummary> =
        list.sortedWith(::compareSummariesDesc)

    /**
     * O(N) insertion into an already-sorted catalog list without O(N log N) TimSort Comparator allocations.
     */
    private fun upsertSummarySorted(list: List<SessionSummary>, item: SessionSummary): List<SessionSummary> {
        val out = ArrayList<SessionSummary>(list.size + 1)
        var inserted = false
        for (cur in list) {
            if (cur.id == item.id) continue
            if (!inserted && compareSummariesDesc(item, cur) <= 0) {
                out.add(item)
                inserted = true
            }
            out.add(cur)
        }
        if (!inserted) out.add(item)
        return out
    }

    // MARK: - Character Studio, Creation Groups & Director Multi-Agent Orchestration

    private fun loadCreationStudioStateAsync() {
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val chars = knowledgeDb.loadAllCharacters()
                val groups = knowledgeDb.loadAllCreationGroups()
                val loreMap = knowledgeDb.loadAllWorldbookEntriesByGroup()
                val bindings = knowledgeDb.loadAllSessionBindings()
                withContext(Dispatchers.Main) {
                    _creationStudioState.update { cur ->
                        cur.copy(
                            characters = chars,
                            creationGroups = groups,
                            worldbookByGroupId = loreMap,
                            bindingsBySessionId = bindings,
                        )
                    }
                }
            }
        }
    }

    private fun loadCharacterInvocationsForSessionAsync(sessionId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val callsByMsg = knowledgeDb.loadCharacterCallsForSession(sessionId)
                withContext(Dispatchers.Main) {
                    _creationStudioState.update { cur ->
                        cur.copy(invocationsByMessageId = cur.invocationsByMessageId + callsByMsg)
                    }
                }
            }
        }
    }

    private fun deleteCreationBindingsForSessions(ids: Collection<String>) {
        if (ids.isEmpty()) return
        val idSet = ids.toHashSet()
        _creationStudioState.update { cur ->
            cur.copy(bindingsBySessionId = cur.bindingsBySessionId.filterKeys { it !in idSet })
        }
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { knowledgeDb.deleteSessionBindings(ids) }
        }
    }

    fun seedDemoCreationProject() {
        viewModelScope.launch(Dispatchers.IO) {
            val result = runCatching {
                val group = EnemyOfMankindPreset.seedIntoDatabase(appContext, knowledgeDb)
                val chars = knowledgeDb.loadAllCharacters()
                val groups = knowledgeDb.loadAllCreationGroups()
                val loreMap = knowledgeDb.loadAllWorldbookEntriesByGroup()
                Triple(group, chars, groups to loreMap)
            }
            withContext(Dispatchers.Main) {
                result.onSuccess { (group, chars, pair) ->
                    val (groups, loreMap) = pair
                    _creationStudioState.update { cur ->
                        cur.copy(
                            characters = chars,
                            creationGroups = groups,
                            worldbookByGroupId = loreMap,
                        )
                    }
                    val loreCount = loreMap[group.id]?.size ?: 0
                    showToast("已载入${group.name}（6 位原著角色卡 + $loreCount 条分级世界书）")
                }.onFailure { err ->
                    showToast("载入示范项目失败：${err.localizedMessage ?: "数据库初始化异常"}")
                }
            }
        }
    }

    fun exportCreationGroupPackage(groupId: String, onReady: (File) -> Unit) {
        viewModelScope.launch(Dispatchers.IO) {
            val result = runCatching {
                knowledgeDb.checkpointWal(truncate = false)
                val snap = _creationStudioState.value
                val group = snap.groupById(groupId) ?: throw IllegalStateException("未找到对应项目")
                val chars = group.characterIds.mapNotNull { snap.characterById(it) }
                val lore = snap.worldbookByGroupId[groupId].orEmpty()
                val json = StudioPackageCodec.exportProjectPackageJson(group, chars, lore)
                val exportDir = File(appContext.cacheDir, "exports").apply { mkdirs() }
                val safeName = group.name.replace(Regex("""[\\/:*?"<>|\s]+"""), "_").take(36).ifEmpty { "nuwa_project" }
                val outFile = File(exportDir, "${safeName}.nuwa.json")
                writeFileAtomically(outFile) { fos -> fos.write(json.toByteArray(Charsets.UTF_8)) }
                outFile
            }
            withContext(Dispatchers.Main) {
                result.onSuccess(onReady).onFailure { err ->
                    showToast("导出项目包失败：${err.localizedMessage ?: "请检查设备存储空间"}")
                }
            }
        }
    }

    suspend fun exportAllStudioDataToTempJson(): Pair<String, File> = withContext(Dispatchers.IO) {
        knowledgeDb.checkpointWal(truncate = false)
        val chars = knowledgeDb.loadAllCharacters()
        val groups = knowledgeDb.loadAllCreationGroups()
        val loreByGroup = knowledgeDb.loadAllWorldbookEntriesByGroup()
        if (chars.isEmpty() && groups.isEmpty() && loreByGroup.values.all { it.isEmpty() }) {
            throw IllegalStateException("暂无可导出的角色卡或世界书数据")
        }
        val json = StudioPackageCodec.exportAllStudioDataJson(groups, chars, loreByGroup)
        val day = java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.US).format(java.util.Date())
        val name = "nuwa-studio-backup-$day.nuwa.json"
        val dir = File(appContext.cacheDir, "exports").apply { mkdirs() }
        val outFile = File(dir, name)
        writeFileAtomically(outFile) { fos -> fos.write(json.toByteArray(Charsets.UTF_8)) }
        name to outFile
    }

    fun importStudioPackageFromUri(uri: Uri, targetGroupId: String? = null) {
        viewModelScope.launch(Dispatchers.IO) {
            val raw = runCatching {
                appContext.contentResolver.openInputStream(uri)?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }
            }.getOrNull()
            if (raw.isNullOrBlank()) {
                withContext(Dispatchers.Main) { showToast("无法读取所选文件，请确认是有效的 JSON 文件") }
                return@launch
            }
            val payload = StudioPackageCodec.importProjectOrWorldbookJson(raw, targetGroupId = targetGroupId)
            if (payload == null) {
                withContext(Dispatchers.Main) { showToast("文件格式不支持（支持 Nuwa 项目包或 SillyTavern 世界书 JSON）") }
                return@launch
            }
            val attachGroupId = if (payload.group == null) targetGroupId else null
            val importResult = runCatching {
                knowledgeDb.importStudioPackage(payload, overrideGroupId = attachGroupId)
                val chars = knowledgeDb.loadAllCharacters()
                val groups = knowledgeDb.loadAllCreationGroups()
                val loreMap = knowledgeDb.loadAllWorldbookEntriesByGroup()
                Triple(chars, groups, loreMap)
            }
            withContext(Dispatchers.Main) {
                importResult.onSuccess { (chars, groups, loreMap) ->
                    _creationStudioState.update { cur ->
                        cur.copy(
                            characters = chars,
                            creationGroups = groups,
                            worldbookByGroupId = loreMap,
                        )
                    }
                    val formatLabel = when (payload.sourceFormat) {
                        "sillytavern" -> "SillyTavern 世界书"
                        "nuwa_full_backup" -> "角色与世界书完整备份"
                        else -> "项目包"
                    }
                    val parts = buildList {
                        val groupCount = payload.groups.size.takeIf { it > 0 } ?: if (payload.group != null) 1 else 0
                        if (groupCount > 0) add("$groupCount 个项目")
                        if (payload.characters.isNotEmpty()) add("${payload.characters.size} 位角色")
                        if (payload.worldbook.isNotEmpty()) add("${payload.worldbook.size} 条世界书")
                    }.joinToString("、")
                    showToast("已导入$formatLabel（${parts.ifEmpty { "完成" }}）")
                }.onFailure { err ->
                    showToast("导入项目包失败：${err.localizedMessage ?: "数据库写入异常"}")
                }
            }
        }
    }

    private fun maybeAutoExtractCharacterMemories(sessionId: String, force: Boolean) {
        val studio = _creationStudioState.value
        val binding = studio.bindingsBySessionId[sessionId] ?: return
        if (binding.mode != SessionRoleMode.CHARACTER_CHAT) return
        val charId = binding.characterId ?: return
        val card = studio.characterById(charId) ?: return
        if (studio.extractingMemoryCharacterId != null) return

        val msgs = loadedSessionById(sessionId)?.visibleMessages().orEmpty()
            .filter { it.status == ReplyStatus.DONE && it.fullTextContent.isNotBlank() }
        val prevCount = lastAutoExtractMsgCount[sessionId] ?: 0
        val shouldRun = if (force) {
            msgs.size >= 4 && msgs.size > prevCount
        } else {
            msgs.size >= 8 && (msgs.size - prevCount) >= 10
        }
        if (!shouldRun) return
        lastAutoExtractMsgCount[sessionId] = msgs.size

        val transcript = msgs.takeLast(14).joinToString("\n\n") { m ->
            val speaker = if (m.role == "user") "【用户】" else "【${card.name}】"
            "$speaker\n${m.fullTextContent.trim()}"
        }

        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val mutations = CharacterCreationService.extractNewCharacterMemories(
                    aiClient = aiClient,
                    settings = _uiState.value.settings,
                    character = card,
                    dialogueTranscript = transcript,
                    sourceSessionId = sessionId,
                )
                if (mutations.isNotEmpty()) {
                    for (mem in mutations) {
                        knowledgeDb.upsertCharacterMemory(mem)
                    }
                    val chars = knowledgeDb.loadAllCharacters()
                    withContext(Dispatchers.Main) {
                        _creationStudioState.update { it.copy(characters = chars) }
                        showToast("已自动为「${card.name}」沉淀/更新 ${mutations.size} 条记忆")
                    }
                }
            }
        }
    }

    fun saveCharacterCard(
        card: CharacterCard,
        attachToGroupId: String? = null,
        embeddedWorldbook: List<WorldbookEntry> = emptyList(),
        embeddedWorldbookName: String = "",
    ) {
        val updated = card.copy(updatedAt = System.currentTimeMillis())
        viewModelScope.launch(Dispatchers.IO) {
            val saveOutcome = runCatching {
                // `upsertCharacter` persists the card and all of its memories inside a single atomic transaction
                knowledgeDb.upsertCharacter(updated)
                var groups = knowledgeDb.loadAllCreationGroups()
                var targetGroupIdForLore = attachToGroupId?.takeIf { it.isNotBlank() }
                if (!attachToGroupId.isNullOrBlank()) {
                    val targetGroup = groups.firstOrNull { it.id == attachToGroupId }
                    if (targetGroup != null && updated.id !in targetGroup.characterIds) {
                        knowledgeDb.upsertCreationGroup(
                            targetGroup.copy(
                                characterIds = targetGroup.characterIds + updated.id,
                                updatedAt = System.currentTimeMillis(),
                            )
                        )
                        groups = knowledgeDb.loadAllCreationGroups()
                    }
                } else if (embeddedWorldbook.isNotEmpty()) {
                    val now = System.currentTimeMillis()
                    val newGroupId = UUID.randomUUID().toString()
                    val newGroup = CreationGroup(
                        id = newGroupId,
                        name = embeddedWorldbookName.trim().ifEmpty { "${updated.name} · 角色世界书" },
                        description = "随角色卡「${updated.name}」自动导入的内嵌世界书（共 ${embeddedWorldbook.size} 条）",
                        characterIds = listOf(updated.id),
                        createdAt = now,
                        updatedAt = now,
                    )
                    knowledgeDb.upsertCreationGroup(newGroup)
                    targetGroupIdForLore = newGroupId
                    groups = knowledgeDb.loadAllCreationGroups()
                }

                if (embeddedWorldbook.isNotEmpty() && !targetGroupIdForLore.isNullOrBlank()) {
                    val now = System.currentTimeMillis()
                    embeddedWorldbook.forEachIndexed { idx, entry ->
                        knowledgeDb.upsertWorldbookEntry(
                            entry.copy(
                                id = UUID.randomUUID().toString(),
                                groupId = targetGroupIdForLore,
                                createdAt = now + idx,
                                updatedAt = now + idx,
                            )
                        )
                    }
                }

                val chars = knowledgeDb.loadAllCharacters()
                val loreMap = knowledgeDb.loadAllWorldbookEntriesByGroup()
                Triple(chars, groups, loreMap)
            }
            withContext(Dispatchers.Main) {
                saveOutcome.onSuccess { (chars, groups, loreMap) ->
                    _creationStudioState.update {
                        it.copy(
                            characters = chars,
                            creationGroups = groups,
                            worldbookByGroupId = loreMap,
                        )
                    }
                    val loreNote = if (embeddedWorldbook.isNotEmpty()) "（同时导入 ${embeddedWorldbook.size} 条内嵌世界书）" else ""
                    showToast("角色卡「${updated.name}」已保存$loreNote")
                }.onFailure { err ->
                    logStore.record(AppLogLevel.ERROR, "studio.saveCard", "${err.javaClass.simpleName}: ${err.message}")
                    showToast("保存角色卡失败：${err.localizedMessage ?: "本地数据库写入异常，请检查存储空间"}")
                }
            }
        }
    }

    fun deleteCharacterCard(characterId: String) {
        val orphanSessionIds = _creationStudioState.value.bindingsBySessionId.values
            .filter { it.mode == SessionRoleMode.CHARACTER_CHAT && it.characterId == characterId }
            .map { it.sessionId }
        val activePendingChar = _creationStudioState.value.pendingNewSessionBinding
            ?.takeIf { it.mode == SessionRoleMode.CHARACTER_CHAT && it.characterId == characterId }
        if (orphanSessionIds.isNotEmpty()) {
            deleteSessions(orphanSessionIds.toSet())
        } else if (activePendingChar != null) {
            newChat(silentIfAlreadyNew = true)
        }
        viewModelScope.launch(Dispatchers.IO) {
            knowledgeDb.deleteCharacter(characterId)
            val chars = knowledgeDb.loadAllCharacters()
            val bindings = knowledgeDb.loadAllSessionBindings()
            // Also prune characterId from any CreationGroups referencing it
            val groups = knowledgeDb.loadAllCreationGroups().map { g ->
                if (characterId in g.characterIds) {
                    val cleaned = g.copy(characterIds = g.characterIds - characterId, updatedAt = System.currentTimeMillis())
                    knowledgeDb.upsertCreationGroup(cleaned)
                    cleaned
                } else g
            }
            withContext(Dispatchers.Main) {
                _creationStudioState.update { cur ->
                    cur.copy(
                        characters = chars,
                        creationGroups = groups,
                        bindingsBySessionId = bindings,
                        pendingNewSessionBinding = cur.pendingNewSessionBinding?.takeIf { it.characterId != characterId },
                    )
                }
                showToast("已删除角色卡")
            }
        }
    }

    fun importCharacterAvatar(uri: Uri, onSavedPath: (String) -> Unit) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val bytes = appContext.contentResolver.openInputStream(uri)?.use { readStreamBounded(it, 24 * 1024 * 1024) }
                    ?: throw IllegalStateException("无法读取头像图片")
                val path = saveCharacterAvatarBytes(bytes)
                withContext(Dispatchers.Main) {
                    onSavedPath(path)
                }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    showToast(e.message ?: "导入角色头像失败")
                }
            }
        }
    }

    /**
     * Two-tier character card import from image/file:
     * - Tier 1 (<5ms, lossless, 0 tokens): SillyTavern/Chub PNG `ccv3`/`chara` metadata, `.charx` ZIP, or JSON card.
     * - Tier 2 (fallback): Multimodal AI vision extraction for plain screenshots / metadata-stripped JPEGs.
     */
    fun importCharacterCardFromUri(
        uri: Uri,
        onProgress: (String) -> Unit,
        onResult: (com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome) -> Unit,
    ) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                withContext(Dispatchers.Main) { onProgress("正在读取并解析角色卡数据…") }
                val cr = appContext.contentResolver
                var displayName = "character_card"
                cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        c.getString(0)?.takeIf { it.isNotBlank() }?.let { displayName = it }
                    }
                }
                val mime = cr.getType(uri)?.takeIf { it.isNotBlank() } ?: ""
                val rawBytes = cr.openInputStream(uri)?.use { readStreamBounded(it, 24 * 1024 * 1024) }
                    ?: throw IllegalStateException("无法读取所选文件")
                if (rawBytes.isEmpty()) {
                    throw IllegalStateException("所选文件为空（0 字节）")
                }

                // Tier 1A: Standard PNG Character Card (`ccv3` / `chara` metadata chunk)
                if (com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.isPngBytes(rawBytes)) {
                    val pngDraft = com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parsePngCardBytes(rawBytes)
                    if (pngDraft != null) {
                        val avatarPath = runCatching { saveCharacterAvatarBytes(rawBytes) }.getOrNull()
                        val outcome = com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Success(
                            draft = pngDraft.copy(avatarImageBytes = null),
                            savedAvatarPath = avatarPath,
                            candidateAvatarPath = avatarPath,
                        )
                        withContext(Dispatchers.Main) { onResult(outcome) }
                        return@launch
                    }
                }

                // Tier 1B: `.charx` (ZIP-packaged Character Card V3)
                if (com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.isZipBytes(rawBytes)) {
                    val charxDraft = com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parseCharxBytes(rawBytes)
                    if (charxDraft != null) {
                        val avatarPath = charxDraft.avatarImageBytes?.let { bytes ->
                            runCatching { saveCharacterAvatarBytes(bytes) }.getOrNull()
                        }
                        val outcome = com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Success(
                            draft = charxDraft.copy(avatarImageBytes = null),
                            savedAvatarPath = avatarPath,
                            candidateAvatarPath = avatarPath,
                        )
                        withContext(Dispatchers.Main) { onResult(outcome) }
                        return@launch
                    }
                }

                // Tier 1C: Raw SillyTavern / Nuwa JSON Character Card
                val looksLikeImage = isImageMagicOrMime(rawBytes, displayName, mime)
                if (!looksLikeImage && rawBytes.size <= com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.MAX_JSON_CARD_BYTES) {
                    val text = rawBytes.toString(Charsets.UTF_8)
                    val jsonDraft = com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parseCharacterCardJson(text)
                    if (jsonDraft != null) {
                        val outcome = com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Success(
                            draft = jsonDraft,
                            savedAvatarPath = null,
                            candidateAvatarPath = null,
                        )
                        withContext(Dispatchers.Main) { onResult(outcome) }
                        return@launch
                    }
                    withContext(Dispatchers.Main) {
                        onResult(
                            com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Failure(
                                "无法识别该文件格式，请选择标准 PNG/JSON/CHARX 角色卡或包含人设文字的图片截图。"
                            )
                        )
                    }
                    return@launch
                }

                // Tier 2: Plain image / screenshot without PNG metadata -> AI Vision extraction fallback
                val settings = _uiState.value.settings
                if (!settings.hasActiveCredential) {
                    withContext(Dispatchers.Main) {
                        onResult(
                            com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Failure(
                                "图片中未检测到标准 PNG 角色卡隐写数据；如需使用 AI 识图提取人设文字，请先在设置中登录账号或配置 API。"
                            )
                        )
                    }
                    return@launch
                }

                withContext(Dispatchers.Main) {
                    onProgress("未检测到 PNG 隐写数据，正在用 AI 识图提取角色设定…")
                }
                val candidateAvatarPath = runCatching { saveCharacterAvatarBytes(rawBytes) }.getOrNull()
                val safeName = if (displayName.contains('.')) displayName else "$displayName.jpg"
                val safeMime = mime.ifBlank { "image/jpeg" }
                val staged = attachmentStore.saveBytes(rawBytes, safeName, safeMime)
                val stagedFile = attachmentStore.localFile(staged)
                try {
                    val preparedAttachment = if (settings.effectiveProtocol != ApiProtocol.GEMINI && stagedFile != null) {
                        val uploadedId = runCatching { aiClient.uploadFile(stagedFile, staged, settings) }.getOrNull()
                        if (!uploadedId.isNullOrBlank()) {
                            val scope = AiStreamClient.providerScope(
                                settings.effectiveProtocol,
                                settings.effectiveBaseUrl,
                                settings.effectiveSecret,
                                settings.isUsingDeepSeekAccount,
                            )
                            staged.copy(serverId = uploadedId, serverIdScope = scope)
                        } else if (!settings.isUsingDeepSeekAccount && settings.effectiveProtocol == ApiProtocol.OPENAI) {
                            staged
                        } else {
                            throw IllegalStateException("上传图片到当前模型服务失败，请检查网络或模型是否支持图片输入")
                        }
                    } else {
                        staged
                    }

                    val visionDraft = com.rankchord.nuwa.nativeapp.service.CharacterCreationService.extractCharacterCardFromImage(
                        aiClient = aiClient,
                        settings = settings,
                        imageAttachment = preparedAttachment,
                    )
                    if (visionDraft == null) {
                        withContext(Dispatchers.Main) {
                            onResult(
                                com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Failure(
                                    "未能从该图片识别出角色设定文字。如果这是酒馆 PNG 角色卡，请确认选择的是未被微信/相册二次压缩过的原图。"
                                )
                            )
                        }
                    } else {
                        val outcome = com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Success(
                            draft = visionDraft,
                            savedAvatarPath = null,
                            candidateAvatarPath = candidateAvatarPath,
                        )
                        withContext(Dispatchers.Main) { onResult(outcome) }
                    }
                } finally {
                    runCatching { stagedFile?.delete() }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val hint = e.message?.take(120).orEmpty().ifBlank { "解析失败" }
                withContext(Dispatchers.Main) {
                    onResult(
                        com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome.Failure(
                            "角色卡导入失败：$hint"
                        )
                    )
                }
            }
        }
    }

    private fun readStreamBounded(input: java.io.InputStream, maxBytes: Int): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        val buf = ByteArray(16_384)
        var total = 0
        while (true) {
            val n = input.read(buf)
            if (n < 0) break
            total += n
            if (total > maxBytes) {
                throw IllegalStateException("文件体积超过 ${maxBytes / (1024 * 1024)}MB 上限")
            }
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    private fun isImageMagicOrMime(bytes: ByteArray, fileName: String, mime: String): Boolean {
        if (com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.isPngBytes(bytes)) return true
        if (bytes.size >= 3 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte()) return true
        if (bytes.size >= 12 &&
            bytes[0] == 'R'.code.toByte() && bytes[1] == 'I'.code.toByte() &&
            bytes[2] == 'F'.code.toByte() && bytes[3] == 'F'.code.toByte() &&
            bytes[8] == 'W'.code.toByte() && bytes[9] == 'E'.code.toByte() &&
            bytes[10] == 'B'.code.toByte() && bytes[11] == 'P'.code.toByte()
        ) return true
        if (bytes.size >= 6 &&
            bytes[0] == 'G'.code.toByte() && bytes[1] == 'I'.code.toByte() && bytes[2] == 'F'.code.toByte()
        ) return true
        if (mime.startsWith("image/", ignoreCase = true)) return true
        val ext = fileName.substringAfterLast('.', "").lowercase()
        return ext in setOf("png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "gif")
    }

    private fun saveCharacterAvatarBytes(bytes: ByteArray): String {
        val dir = File(appContext.filesDir, "character_avatars").apply { mkdirs() }
        val dest = File(dir, "char_${UUID.randomUUID()}.jpg")
        // Downsample large card images safely (<= 768px) to keep 4GB devices fast & low-RAM
        val opts = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
        android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
        val maxSide = maxOf(opts.outWidth, opts.outHeight)
        if (maxSide > 768) {
            var sample = 1
            while (maxSide / (sample * 2) >= 768) sample *= 2
            val decodeOpts = android.graphics.BitmapFactory.Options().apply { inSampleSize = sample }
            val bmp = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, decodeOpts)
            if (bmp != null) {
                try {
                    val scale = 768f / maxOf(bmp.width, bmp.height).coerceAtLeast(1)
                    val finalBmp = if (scale < 0.99f) {
                        android.graphics.Bitmap.createScaledBitmap(
                            bmp,
                            (bmp.width * scale).toInt().coerceAtLeast(1),
                            (bmp.height * scale).toInt().coerceAtLeast(1),
                            true,
                        )
                    } else bmp
                    try {
                        dest.outputStream().use { out ->
                            finalBmp.compress(android.graphics.Bitmap.CompressFormat.JPEG, 90, out)
                        }
                    } finally {
                        if (finalBmp !== bmp) finalBmp.recycle()
                    }
                    return dest.absolutePath
                } finally {
                    bmp.recycle()
                }
            }
        }
        dest.writeBytes(bytes)
        return dest.absolutePath
    }

    fun saveCharacterMemory(memory: CharacterMemoryEntry) {
        val updated = memory.copy(updatedAt = System.currentTimeMillis())
        viewModelScope.launch(Dispatchers.IO) {
            knowledgeDb.upsertCharacterMemory(updated)
            val chars = knowledgeDb.loadAllCharacters()
            withContext(Dispatchers.Main) {
                _creationStudioState.update { it.copy(characters = chars) }
            }
        }
    }

    fun deleteCharacterMemory(memoryId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            knowledgeDb.deleteCharacterMemory(memoryId)
            val chars = knowledgeDb.loadAllCharacters()
            withContext(Dispatchers.Main) {
                _creationStudioState.update { it.copy(characters = chars) }
            }
        }
    }

    fun extractCharacterMemoriesFromActiveSession(characterId: String, transcriptOverride: String? = null) {
        val studio = _creationStudioState.value
        val card = studio.characterById(characterId) ?: return
        if (studio.extractingMemoryCharacterId != null) return

        val activeSession = _uiState.value.activeSession
        val transcript = transcriptOverride?.takeIf { it.isNotBlank() } ?: run {
            val msgs = activeSession?.visibleMessages().orEmpty()
            if (msgs.isEmpty()) {
                showToast("当前对话暂无可提炼的互动内容")
                return
            }
            msgs.takeLast(16).joinToString("\n\n") { m ->
                val speaker = if (m.role == "user") "【用户/对手戏】" else "【回复/剧情】"
                "$speaker\n${m.fullTextContent.ifBlank { m.content }.trim()}"
            }
        }

        _creationStudioState.update { it.copy(extractingMemoryCharacterId = characterId) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val extracted = CharacterCreationService.extractNewCharacterMemories(
                    aiClient = aiClient,
                    settings = _uiState.value.settings,
                    character = card,
                    dialogueTranscript = transcript,
                    sourceSessionId = activeSession?.id,
                )
                val existingIds = card.memories.map { it.id }.toHashSet()
                if (extracted.isNotEmpty()) {
                    for (mem in extracted) {
                        knowledgeDb.upsertCharacterMemory(mem)
                    }
                    val updatedCount = extracted.count { it.id in existingIds }
                    val addedCount = extracted.size - updatedCount
                    val chars = knowledgeDb.loadAllCharacters()
                    withContext(Dispatchers.Main) {
                        activeSession?.id?.let { sid ->
                            lastAutoExtractMsgCount[sid] = activeSession.visibleMessages().size
                        }
                        _creationStudioState.update { it.copy(characters = chars, extractingMemoryCharacterId = null) }
                        val summary = buildList {
                            if (addedCount > 0) add("新增 $addedCount 条")
                            if (updatedCount > 0) add("覆盖更新 $updatedCount 条")
                        }.joinToString("、")
                        showToast("已为「${card.name}」整理记忆（$summary）")
                    }
                } else {
                    withContext(Dispatchers.Main) {
                        activeSession?.id?.let { sid ->
                            lastAutoExtractMsgCount[sid] = activeSession.visibleMessages().size
                        }
                        _creationStudioState.update { it.copy(extractingMemoryCharacterId = null) }
                        showToast("未发现需要新增或更新的关键记忆")
                    }
                }
            } catch (e: CancellationException) {
                withContext(Dispatchers.Main) {
                    _creationStudioState.update { it.copy(extractingMemoryCharacterId = null) }
                }
                throw e
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    _creationStudioState.update { it.copy(extractingMemoryCharacterId = null) }
                    showToast("记忆提炼失败：${e.message ?: "请检查网络或账号配置"}")
                }
            }
        }
    }

    fun saveCreationGroup(group: CreationGroup) {
        val updated = group.copy(updatedAt = System.currentTimeMillis())
        viewModelScope.launch(Dispatchers.IO) {
            knowledgeDb.upsertCreationGroup(updated)
            val groups = knowledgeDb.loadAllCreationGroups()
            withContext(Dispatchers.Main) {
                _creationStudioState.update { it.copy(creationGroups = groups) }
                showToast("创作分组「${updated.name}」已保存")
            }
        }
    }

    fun deleteCreationGroup(groupId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            knowledgeDb.deleteCreationGroup(groupId)
            val groups = knowledgeDb.loadAllCreationGroups()
            val loreMap = knowledgeDb.loadAllWorldbookEntriesByGroup()
            val bindings = knowledgeDb.loadAllSessionBindings()
            withContext(Dispatchers.Main) {
                _creationStudioState.update { cur ->
                    cur.copy(
                        creationGroups = groups,
                        worldbookByGroupId = loreMap,
                        bindingsBySessionId = bindings,
                        pendingNewSessionBinding = cur.pendingNewSessionBinding?.takeIf { it.groupId != groupId },
                    )
                }
                showToast("已删除创作分组")
            }
        }
    }

    fun saveWorldbookEntry(entry: WorldbookEntry) {
        val updated = entry.copy(updatedAt = System.currentTimeMillis())
        viewModelScope.launch(Dispatchers.IO) {
            knowledgeDb.upsertWorldbookEntry(updated)
            val loreMap = knowledgeDb.loadAllWorldbookEntriesByGroup()
            val groups = knowledgeDb.loadAllCreationGroups()
            withContext(Dispatchers.Main) {
                _creationStudioState.update { it.copy(worldbookByGroupId = loreMap, creationGroups = groups) }
                showToast("世界书词条「${updated.title}」已保存")
            }
        }
    }

    fun deleteWorldbookEntry(entryId: String) {
        viewModelScope.launch(Dispatchers.IO) {
            knowledgeDb.deleteWorldbookEntry(entryId)
            val loreMap = knowledgeDb.loadAllWorldbookEntriesByGroup()
            withContext(Dispatchers.Main) {
                _creationStudioState.update { it.copy(worldbookByGroupId = loreMap) }
            }
        }
    }

    suspend fun previewLocalKnowledge(
        groupId: String?,
        queryText: String,
        forCharacterId: String?,
    ): KnowledgeRetrievalResult = withContext(Dispatchers.IO) {
        val snap = _creationStudioState.value
        val entries = if (groupId != null) snap.worldbookByGroupId[groupId].orEmpty() else emptyList()
        val character = snap.characterById(forCharacterId)
        knowledgeDb.retrieveKnowledge(
            queryText = queryText,
            recentContextText = "",
            groupEntries = entries,
            forCharacter = character,
        )
    }

    fun isCharacterSession(sessionId: String?): Boolean {
        return _creationStudioState.value.activeBinding(sessionId)?.mode == SessionRoleMode.CHARACTER_CHAT
    }

    private fun characterSessionIds(): Set<String> {
        return _creationStudioState.value.bindingsBySessionId.values
            .filter { it.mode == SessionRoleMode.CHARACTER_CHAT }
            .mapTo(HashSet()) { it.sessionId }
    }

    /**
     * Opens the single persistent conversation dedicated to a CharacterCard.
     * Never creates duplicate chat sessions or branches: resumes existing session if present,
     * otherwise enters the character's dedicated empty thread (with fixed auto-compaction).
     */
    fun openCharacterSession(characterId: String) {
        val studio = _creationStudioState.value
        if (studio.characterById(characterId) == null) return
        val existingSessionId = studio.bindingsBySessionId.values
            .filter {
                it.mode == SessionRoleMode.CHARACTER_CHAT &&
                    it.characterId == characterId &&
                    it.groupId.isNullOrBlank() &&
                    catalogById.containsKey(it.sessionId)
            }
            .maxByOrNull { catalogById[it.sessionId]?.updatedAt ?: it.createdAt }
            ?.sessionId

        if (existingSessionId != null) {
            selectSession(existingSessionId)
            return
        }

        val pending = studio.pendingNewSessionBinding
        if (_uiState.value.activeSessionId == null &&
            pending?.mode == SessionRoleMode.CHARACTER_CHAT &&
            pending.characterId == characterId &&
            pending.groupId.isNullOrBlank()
        ) {
            return
        }

        newChat(silentIfAlreadyNew = true)
        _creationStudioState.update { cur ->
            cur.copy(
                pendingNewSessionBinding = SessionCreationBinding(
                    sessionId = NEW_CHAT_DRAFT_KEY,
                    mode = SessionRoleMode.CHARACTER_CHAT,
                    groupId = null,
                    characterId = characterId,
                )
            )
        }
    }

    fun startNewCharacterSession(characterId: String, groupId: String? = null) {
        openCharacterSession(characterId)
    }

    fun startNewCreationSession(groupId: String) {
        val group = _creationStudioState.value.groupById(groupId) ?: return
        newChat(silentIfAlreadyNew = true)
        _creationStudioState.update { cur ->
            cur.copy(
                pendingNewSessionBinding = SessionCreationBinding(
                    sessionId = NEW_CHAT_DRAFT_KEY,
                    mode = SessionRoleMode.CREATION_SESSION,
                    groupId = groupId,
                    characterId = null,
                )
            )
        }
        showToast("已新建「${group.name}」创作主会话（支持调用角色对话接口）")
    }

    fun insertCharacterMentionToDraft(characterName: String) {
        val cur = _composerDraft.value.text
        val mention = "@$characterName "
        if (cur.contains("@$characterName")) return
        val next = if (cur.isEmpty() || cur.endsWith(" ") || cur.endsWith("\n")) "$cur$mention" else "$cur $mention"
        updateComposerText(next)
    }

    /**
     * Two-stage Creation Director -> Isolated Character Dialogue API -> Narrative Synthesis execution engine.
     */
    private suspend fun executeCreationDirectorTurn(
        generation: Long,
        sessionId: String,
        assistantId: String,
        initialDraft: ChatMessage,
        currentHistory: List<ChatMessage>,
        currentQuestion: ChatMessage,
        latestReminder: String?,
        wantsTitle: Boolean,
        settings: AppSettings,
        group: CreationGroup,
        cast: List<CharacterCard>,
        groupLore: List<WorldbookEntry>,
    ) {
        val protocol = settings.effectiveProtocol
        val baseUrl = settings.effectiveBaseUrl
        val secret = settings.effectiveSecret
        val useAccount = settings.isUsingDeepSeekAccount
        val model = settings.effectiveModel(settings.thinkingEnabled)

        val recentTailText = currentHistory.takeLast(4).joinToString("\n") { it.fullTextContent.ifBlank { it.content } }
        val directorRetrieval = withContext(Dispatchers.IO) {
            knowledgeDb.retrieveKnowledge(
                queryText = currentQuestion.content,
                recentContextText = recentTailText,
                groupEntries = groupLore,
                forCharacter = null,
            )
        }
        val directorSysPrompt = CharacterCreationService.buildCreationDirectorSystemPrompt(
            baseSystemPrompt = settings.systemPrompt,
            group = group,
            cast = cast,
            pinnedDirectorLore = directorRetrieval.pinnedLore,
        )
        val directorKnowledgePrefix = CharacterCreationService.buildDirectorTurnKnowledgePrefix(directorRetrieval)

        val qBase = if (!initialDraft.recalledMemory?.blockText.isNullOrBlank()) {
            val b = initialDraft.recalledMemory!!.blockText!!
            currentQuestion.copy(content = if (currentQuestion.content.isBlank()) b else "$b\n\n${currentQuestion.content}")
        } else currentQuestion
        val qPass1 = if (directorKnowledgePrefix.isNotBlank()) {
            qBase.copy(content = if (qBase.content.isBlank()) directorKnowledgePrefix else "$directorKnowledgePrefix\n\n${qBase.content}")
        } else qBase

        val refreshedFor1M = loadedSessionById(sessionId)
        val statsDirector1M = ContextCompaction.inspectContextStats(currentHistory, refreshedFor1M?.compactions, refreshedFor1M?.compactionsUpdatedAt)
        val qPass1Tokens = ContextCompaction.estimateTextTokens(qPass1.content)
        if (sessionId in sessionsRequiring1M) {
            val projectedDirector = ContextCompaction.projectContextItems(currentHistory, refreshedFor1M?.compactions)
            if (ContextCompaction.shouldRelease1MMode(statsDirector1M.effectiveTokens, qPass1Tokens, projectedDirector)) {
                sessionsRequiring1M.remove(sessionId)
            }
        }
        var omitExtendedFor1M = !settings.searchEnabled && (sessionId in sessionsRequiring1M)
        if (!omitExtendedFor1M && !settings.searchEnabled && !Regex("https?://", RegexOption.IGNORE_CASE).containsMatchIn(qPass1.content)) {
            if (statsDirector1M.effectiveTokens + qPass1Tokens >= ContextCompaction.PROACTIVE_1M_TOKEN_THRESHOLD) {
                omitExtendedFor1M = true
                sessionsRequiring1M.add(sessionId)
            }
        }

        // --- Pass 1: Director Planning / Direct Response / `<call_character>` Emission ---
        val pass1RawText = StringBuilder()
        val pass1Thinking = StringBuilder()
        var thinkingStartMs: Long? = null
        var thinkingElapsedSec: Double? = null
        var pendingTitle: String? = null
        var lastUsage: MessageTokenUsage? = null
        var lastStopReason: String? = null
        var lastPublishMs = 0L

        fun buildLiveSnapshot(visibleText: String, status: ReplyStatus = ReplyStatus.STREAMING): ChatMessage {
            val blocks = ArrayList<ReplyBlock>(2)
            if (pass1Thinking.isNotEmpty()) {
                blocks.add(
                    ReplyBlock.Thinking(
                        text = pass1Thinking.toString(),
                        startedAtMs = thinkingStartMs,
                        endedAtMs = if (visibleText.isNotEmpty() || status != ReplyStatus.STREAMING) System.currentTimeMillis() else null,
                        elapsedSeconds = thinkingElapsedSec,
                    )
                )
            }
            if (visibleText.isNotEmpty()) {
                blocks.add(ReplyBlock.Text(text = visibleText))
            }
            return initialDraft.copy(
                content = visibleText,
                reasoning = pass1Thinking.toString(),
                thinkingSeconds = thinkingElapsedSec,
                blocks = blocks,
                usage = lastUsage ?: initialDraft.usage,
                stopReason = lastStopReason,
                status = status,
            )
        }

        val pass1Params = StreamChatParams(
            protocol = protocol,
            baseUrl = baseUrl,
            secret = secret,
            useAccount = useAccount,
            model = model,
            systemPrompt = directorSysPrompt,
            history = currentHistory,
            compactions = loadedSessionById(sessionId)?.compactions,
            question = qPass1,
            prefixReply = null,
            thinkingEnabled = settings.thinkingEnabled,
            searchEnabled = settings.searchEnabled,
            wantsTitle = wantsTitle,
            latestReminder = latestReminder,
            omitExtendedFor1M = omitExtendedFor1M,
            imageCap = AiStreamClient.MAX_REQUEST_IMAGES,
            rejectedImageIds = rejectedHistoryImages.toSet(),
        )

        class EarlyCharacterCutoverException : Exception()

        try {
            withContext(streamWorkDispatcher) {
                aiClient.streamChat(pass1Params).collect { ev ->
                    if (activeStreamGeneration.get() != generation) throw CancellationException()
                    when (ev) {
                        is StreamEvent.BlockStart -> {
                            if (ev.block is ReplyBlock.Thinking) {
                                if (thinkingStartMs == null) thinkingStartMs = System.currentTimeMillis()
                                if (ev.block.text.isNotEmpty()) pass1Thinking.append(ev.block.text)
                            } else if (ev.block is ReplyBlock.Text && ev.block.text.isNotEmpty()) {
                                pass1RawText.append(ev.block.text)
                            }
                        }
                        is StreamEvent.ThinkingDelta -> {
                            if (thinkingStartMs == null) thinkingStartMs = System.currentTimeMillis()
                            pass1Thinking.append(ev.text)
                        }
                        is StreamEvent.BlockStop -> {
                            if (thinkingStartMs != null && thinkingElapsedSec == null && pass1Thinking.isNotEmpty()) {
                                thinkingElapsedSec = ((System.currentTimeMillis() - thinkingStartMs!!) / 1000.0).coerceAtLeast(0.1)
                            }
                        }
                        is StreamEvent.TextDelta -> {
                            pass1RawText.append(ev.text)
                        }
                        is StreamEvent.Meta -> {
                            if (!ev.stopReason.isNullOrBlank()) lastStopReason = ev.stopReason
                            if (!ev.title.isNullOrBlank()) pendingTitle = ev.title
                        }
                        is StreamEvent.Usage -> {
                            lastUsage = MessageTokenUsage(
                                inputTokens = ev.inputTokens ?: lastUsage?.inputTokens,
                                outputTokens = ev.outputTokens ?: lastUsage?.outputTokens,
                                cachedInputTokens = ev.cachedInputTokens ?: lastUsage?.cachedInputTokens,
                            )
                        }
                        else -> Unit
                    }

                    val fullRaw = pass1RawText.toString()
                    if (CharacterCreationService.shouldCutoverToCharacterExecution(fullRaw)) {
                        throw EarlyCharacterCutoverException()
                    }
                    val nowMs = System.currentTimeMillis()
                    if (nowMs - lastPublishMs >= 32L) {
                        lastPublishMs = nowMs
                        val safeVisible = CharacterCreationService.visibleDirectorStreamPrefix(fullRaw)
                        _liveReply.value = buildLiveSnapshot(safeVisible)
                    }
                }
            }
        } catch (_: EarlyCharacterCutoverException) {
            // Cutover cleanly right after `</call_character>` finished!
        }

        if (activeStreamGeneration.get() != generation) return

        val (preNarrative, parsedCalls) = CharacterCreationService.extractCharacterCalls(pass1RawText.toString())

        // If the Director answered directly without invoking any character, finalize Pass 1 immediately (0 extra latency!)
        if (parsedCalls.isEmpty()) {
            val cleanDirect = CharacterCreationService.visibleDirectorStreamPrefix(pass1RawText.toString()).trim()
            val finalTitle = pendingTitle ?: if (wantsTitle) {
                currentQuestion.content.replace(Regex("""\s+"""), " ").trim().take(24).ifEmpty { group.name }
            } else null
            val doneDraft = buildLiveSnapshot(cleanDirect, status = ReplyStatus.DONE)
            _liveReply.value = null
            commitLiveReply(sessionId, doneDraft, title = finalTitle)
            if (!_uiState.value.settings.ttsMuted && _uiState.value.activeSessionId == sessionId && cleanDirect.isNotBlank()) {
                speechService.toggleSpeak(doneDraft.id, cleanDirect, _uiState.value.settings) { showToast(it) }
            }
            return
        }

        // Freeze pre-invocation visible text while characters respond
        _liveReply.value = buildLiveSnapshot(preNarrative)

        // --- Stage 2: Execute Isolated Character Dialogue API Calls Live ---
        val completedResponses = mutableListOf<Pair<CharacterCard, String>>()
        val liveRecords = ArrayList<CharacterInvocationRecord>(parsedCalls.size)

        fun publishInvocationRecords() {
            val copyList = liveRecords.toList()
            _creationStudioState.update { cur ->
                cur.copy(invocationsByMessageId = cur.invocationsByMessageId + (assistantId to copyList))
            }
        }

        for ((seqIdx, call) in parsedCalls.withIndex()) {
            if (activeStreamGeneration.get() != generation) return
            val latestCast = _creationStudioState.value.let { snap ->
                group.characterIds.mapNotNull { snap.characterById(it) }.ifEmpty { cast }
            }
            val matchedChar = CharacterCreationService.matchCharacterInCast(call.characterName, latestCast)
                ?: latestCast.first()

            val recordId = UUID.randomUUID().toString()
            var record = CharacterInvocationRecord(
                id = recordId,
                sessionId = sessionId,
                assistantMessageId = assistantId,
                characterId = matchedChar.id,
                characterName = matchedChar.name,
                avatarPreset = matchedChar.avatarPreset,
                avatarUri = matchedChar.avatarUri,
                injectedKnowledge = call.injectedKnowledge,
                promptToCharacter = call.promptToCharacter,
                characterReply = "",
                status = CharacterCallStatus.STREAMING,
                seqOrder = seqIdx,
            )
            liveRecords.add(record)
            val recPos = liveRecords.lastIndex
            publishInvocationRecords()

            var lastCharUiUpdateMs = 0L
            try {
                val outcome = withContext(Dispatchers.IO) {
                    CharacterCreationService.invokeCharacterDialogue(
                        aiClient = aiClient,
                        knowledgeDb = knowledgeDb,
                        settings = _uiState.value.settings,
                        character = matchedChar,
                        group = group,
                        groupWorldbook = groupLore,
                        injectedKnowledge = call.injectedKnowledge,
                        promptToCharacter = call.promptToCharacter,
                        onDelta = { partial ->
                            val now = System.currentTimeMillis()
                            if (now - lastCharUiUpdateMs >= 40L) {
                                lastCharUiUpdateMs = now
                                record = record.copy(characterReply = partial)
                                liveRecords[recPos] = record
                                publishInvocationRecords()
                            }
                        },
                    )
                }
                record = record.copy(
                    characterReply = outcome.replyText,
                    recalledMemoriesUsed = outcome.retrieval.pinnedMemories.size + outcome.retrieval.recalledMemories.size,
                    triggeredLoreTitles = outcome.retrieval.allMatchedLoreTitles,
                    status = CharacterCallStatus.DONE,
                    elapsedMs = outcome.elapsedMs,
                )
                liveRecords[recPos] = record
                publishInvocationRecords()
                withContext(Dispatchers.IO) { knowledgeDb.upsertCharacterCall(record) }
                completedResponses.add(matchedChar to outcome.replyText)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                record = record.copy(
                    characterReply = "（角色对话接口调用异常：${e.message ?: "网络波动"}）",
                    status = CharacterCallStatus.ERROR,
                )
                liveRecords[recPos] = record
                publishInvocationRecords()
                withContext(Dispatchers.IO) { knowledgeDb.upsertCharacterCall(record) }
            }
        }

        if (activeStreamGeneration.get() != generation) return

        // --- Pass 2: Director Final Narrative Synthesis Using Character Dialogue Responses ---
        val characterFeedbackBlock = completedResponses.joinToString("\n\n") { (charCard, replyText) ->
            "<character_response name=\"${charCard.name}\">\n$replyText\n</character_response>"
        }
        val synthesisPrompt = buildString {
            append(qPass1.content).append("\n\n")
            if (preNarrative.isNotBlank()) {
                append("【你已写出的开场铺垫（请自然续接其后，不要重复抄写这段开场）】\n")
                append(preNarrative).append("\n\n")
            }
            append("【角色对话接口真实返回结果】\n")
            append(characterFeedbackBlock).append("\n\n")
            append("请综合以上角色真实回应中的语气、口癖、神态动作与态度立场，直接输出完整连贯的最终正文内容（严禁再输出任何 `<call_character>` 或 `<character_response>` XML 标签）。")
        }

        val pass2Buf = StringBuilder()
        if (preNarrative.isNotBlank()) {
            pass2Buf.append(preNarrative).append("\n\n")
        }
        val pass2BaseLen = pass2Buf.length

        val pass2Params = StreamChatParams(
            protocol = protocol,
            baseUrl = baseUrl,
            secret = secret,
            useAccount = useAccount,
            model = model,
            systemPrompt = directorSysPrompt,
            history = currentHistory,
            compactions = loadedSessionById(sessionId)?.compactions,
            question = currentQuestion.copy(content = synthesisPrompt),
            prefixReply = null,
            thinkingEnabled = false, // Director already planned in Pass 1; stream crisp synthesis immediately!
            searchEnabled = false,
            wantsTitle = wantsTitle && pendingTitle.isNullOrBlank(),
            latestReminder = latestReminder,
            omitExtendedFor1M = omitExtendedFor1M,
            imageCap = AiStreamClient.MAX_REQUEST_IMAGES,
            rejectedImageIds = rejectedHistoryImages.toSet(),
        )

        withContext(streamWorkDispatcher) {
            aiClient.streamChat(pass2Params).collect { ev ->
                if (activeStreamGeneration.get() != generation) throw CancellationException()
                when (ev) {
                    is StreamEvent.BlockStart -> {
                        if (ev.block is ReplyBlock.Text && ev.block.text.isNotEmpty()) {
                            pass2Buf.append(ev.block.text)
                        }
                    }
                    is StreamEvent.TextDelta -> {
                        pass2Buf.append(ev.text)
                    }
                    is StreamEvent.Meta -> {
                        if (!ev.stopReason.isNullOrBlank()) lastStopReason = ev.stopReason
                        if (!ev.title.isNullOrBlank()) pendingTitle = ev.title
                    }
                    is StreamEvent.Usage -> {
                        lastUsage = MessageTokenUsage(
                            inputTokens = (lastUsage?.inputTokens ?: 0) + (ev.inputTokens ?: 0),
                            outputTokens = (lastUsage?.outputTokens ?: 0) + (ev.outputTokens ?: 0),
                            cachedInputTokens = (lastUsage?.cachedInputTokens ?: 0) + (ev.cachedInputTokens ?: 0),
                        )
                    }
                    else -> Unit
                }
                val nowMs = System.currentTimeMillis()
                if (nowMs - lastPublishMs >= 32L) {
                    lastPublishMs = nowMs
                    val clean = CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf.toString())
                    _liveReply.value = buildLiveSnapshot(clean)
                }
            }
        }

        if (activeStreamGeneration.get() != generation) return

        val finalAnswer = if (pass2Buf.length > pass2BaseLen) {
            CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf.toString()).trim()
        } else {
            completedResponses.joinToString("\n\n") { (c, r) -> "**${c.name}**：$r" }
        }
        val finalTitle = pendingTitle ?: if (wantsTitle) {
            currentQuestion.content.replace(Regex("""\s+"""), " ").trim().take(24).ifEmpty { group.name }
        } else null
        val doneDraft = buildLiveSnapshot(finalAnswer, status = ReplyStatus.DONE)
        _liveReply.value = null
        commitLiveReply(sessionId, doneDraft, title = finalTitle)

        if (!_uiState.value.settings.ttsMuted && _uiState.value.activeSessionId == sessionId && finalAnswer.isNotBlank()) {
            speechService.toggleSpeak(doneDraft.id, finalAnswer, _uiState.value.settings) { showToast(it) }
        }
        viewModelScope.launch {
            delay(2500)
            refreshBalance(force = true)
        }
    }

    override fun onCleared() {
        activeSearchSignal?.cancel()
        searchBackfillJob?.cancel()
        flushPersistenceForBackground(blocking = true)
        super.onCleared()
        streamJob?.cancel()
        speechService.release()
        StreamKeepAliveService.stop(appContext)
    }

    companion object {
        private const val NEW_CHAT_DRAFT_KEY = "__new__"
        private const val PREWARM_HISTORY_WINDOW = 60
    }
}
