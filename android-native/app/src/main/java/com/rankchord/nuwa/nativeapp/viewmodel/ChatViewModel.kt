package com.rankchord.nuwa.nativeapp.viewmodel

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.provider.OpenableColumns
import androidx.compose.runtime.Immutable
import androidx.core.content.FileProvider
import androidx.core.database.sqlite.transaction
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.rankchord.nuwa.nativeapp.data.AppLogLevel
import com.rankchord.nuwa.nativeapp.data.AppLogStore
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.CatalogDirection
import com.rankchord.nuwa.nativeapp.data.HistoryCatalog
import com.rankchord.nuwa.nativeapp.data.CatalogPage
import com.rankchord.nuwa.nativeapp.data.HistoryIndexer
import com.rankchord.nuwa.nativeapp.data.HistoryImportWriter
import com.rankchord.nuwa.nativeapp.data.ImportedHistory
import com.rankchord.nuwa.nativeapp.data.HistoryMatches
import com.rankchord.nuwa.nativeapp.data.HistorySearchNotice
import com.rankchord.nuwa.nativeapp.data.HistorySearch
import com.rankchord.nuwa.nativeapp.model.makeUniqueBranchTitle
import com.rankchord.nuwa.nativeapp.data.withCompactionOff
import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.data.SearchHit
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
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
import com.rankchord.nuwa.nativeapp.model.RecalledMemory
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.platform.PendingMigrationStore
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import com.rankchord.nuwa.nativeapp.service.HistoryInputCache
import com.rankchord.nuwa.nativeapp.service.HistoryJsonStream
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
import com.rankchord.nuwa.nativeapp.service.RequestUsage
import com.rankchord.nuwa.nativeapp.service.MemoryAttachments
import com.rankchord.nuwa.nativeapp.service.ContextDiagnostics
import com.rankchord.nuwa.nativeapp.service.GeneratedTurnGuard
import com.rankchord.nuwa.nativeapp.data.ClientDiagnostics
import com.rankchord.nuwa.nativeapp.service.DraftAttachmentCheck
import com.rankchord.nuwa.nativeapp.service.AttachmentPolicy
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import com.rankchord.nuwa.nativeapp.service.CompactionGuard
import com.rankchord.nuwa.nativeapp.service.CompactionResponse
import com.rankchord.nuwa.nativeapp.platform.StreamKeepAliveService
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.StudioPackageCodec
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.service.CompactionTarget
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ContextRound
import com.rankchord.nuwa.nativeapp.service.ContextStats
import com.rankchord.nuwa.nativeapp.service.ArchiveOutput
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
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.Job
import com.rankchord.nuwa.nativeapp.data.HistoryCleanup
import com.rankchord.nuwa.nativeapp.data.SessionBindingJournal
import com.rankchord.nuwa.nativeapp.data.StudioHistory
import com.rankchord.nuwa.nativeapp.data.readStudioDirectory
import com.rankchord.nuwa.nativeapp.data.deleteSavedGroup
import com.rankchord.nuwa.nativeapp.data.readStudioSnapshot
import com.rankchord.nuwa.nativeapp.data.saveCharacterWithLore
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.yield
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
    val pendingReads: Int = 0,
) {
    fun canSend(isGenerating: Boolean, importingHistory: Boolean): Boolean =
        !isGenerating &&
            !importingHistory && pendingReads == 0 &&
            attachments.all { it.status == DraftAttachmentStatus.READY } &&
            (text.trim().isNotEmpty() || attachments.any { it.status == DraftAttachmentStatus.READY })
}

/** Isolated toast notification flow so transient pills never recompose the main chat tree. */
@Immutable
data class ToastState(
    val message: String,
    val tick: Long,
)

@Immutable
data class HistoryPaging(
    val newer: Boolean = false,
    val older: Boolean = false,
    val loading: Boolean = false,
    val positionVersion: Long = 0L,
)

/** Isolated sidebar drawer flow backed by pre-grouped immutable rows (zero main-thread DateFormatter / 2,000-item copies). */
@Immutable
data class DrawerUiState(
    val snapshot: DrawerRowsSnapshot = DrawerRowsSnapshot.EMPTY,
    val paging: HistoryPaging = HistoryPaging(),
    val activeSessionId: String? = null,
    val searchQuery: String = "",
    val isSearching: Boolean = false,
    val totalSessionCount: Int = 0,
    val searchHitsBySessionId: Map<String, SearchHit> = emptyMap(),
    val searchNotice: HistorySearchNotice? = null,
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
) {
    internal fun withoutActiveSession() = copy(
        activeSessionId = null,
        activeSession = null,
        activeTimeline = null,
        activeSessionLoading = false,
        activeSessionLoadFailed = false,
        pendingJumpMessageId = null,
        pendingJumpQuery = null,
    )
}

class ChatViewModel(application: Application) : AndroidViewModel(application) {
    private val appContext = application.applicationContext
    val db = ChatDatabase(appContext)
    val searchIndex = SearchIndexDatabase(appContext)
    val knowledgeDb = KnowledgeDatabase(appContext)
    val prefs = SettingsPrefs(appContext)
    val logStore = AppLogStore(appContext)
    private val contextDiagnostics = ContextDiagnostics()
    val attachmentStore = AttachmentStore(appContext)
    val aiClient = AiStreamClient(attachmentStore)
    val accountService = RankChordAccountService()
    val balanceService = RankAIBalanceService()
    val updateService = AppUpdateService(appContext)
    val speechService = SpeechService(appContext)

    private val _uiState = MutableStateFlow(
        ChatUiState(
            settings = prefs.load(),
            migratingLegacyData = !prefs.isLegacyWebViewMigrated(),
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
    private var deletingHistory = false
    private var deleteJob: Job? = null
    private var bulkEditing = false
    private var initialCatalogLoad: Job? = null
    private var studioLoad: Job? = null
    private val newBindings = ConcurrentHashMap<String, SessionCreationBinding>()
    private var studioBindingsReady = false
    private var historyEpoch = 0L
    private val autoExtractionJobs = mutableMapOf<String, Job>()
    private val lastAutoExtractMsgCount = HashMap<String, Int>()

    val speechState: StateFlow<SpeechUiState> = speechService.state

    @Volatile
    private var catalogSummaries: List<SessionSummary> = emptyList()
    @Volatile
    private var catalogById: Map<String, SessionSummary> = emptyMap()
    private var currentPage = CatalogPage.EMPTY
    private var pageJob: Job? = null
    private var permanentCount = 0
    @Volatile
    private var catalogChange = 0L
    private val studioHistory = StudioHistory(db, knowledgeDb, newBindings)
    private var characterOpen: Job? = null
    private val projectHistory by lazy {
        ProjectHistoryController(
            scope = viewModelScope,
            studio = _creationStudioState,
            fetch = { id, anchor, dir ->
                persistence.runSerializedRead {
                    val result = studioHistory.project(id, anchor, dir)
                    if (result.page.rows.isEmpty() && anchor != null) studioHistory.project(id) else result
                }
            },
            latest = { catalogById[it] },
            onChanged = { rebuildCatalogIndex(catalogSummaries) },
            onFailure = {
                logStore.record(AppLogLevel.ERROR, "studio.page", ClientDiagnostics.failure(it))
                showToast("读取项目对话失败，可重试")
            },
        )
    }
    private var searchRows: List<SessionSummary> = emptyList()
    private var searchMatchedIdsCache: Set<String>? = null
    private var searchHitsCache: Map<String, SearchHit> = emptyMap()
    @Volatile
    private var activeSearchSignal: CancellationSignal? = null
    private var searchBackfillJob: Job? = null
    private var searchRefreshJob: Job? = null
    private var drawerSnapshotVersion = 0L
    private var drawerRebuildJob: Job? = null

    private val draftTextBySession = HashMap<String, String>()
    private val draftFilesBySession = HashMap<String, List<DraftAttachment>>()
    private val sessionsRequiring1M = HashSet<String>()
    private val manuallyRenamedSessions = HashSet<String>()
    private var draftCheck: Job? = null
    private val draftReads = DraftReads()
    private val compactionJobs = HashMap<String, Job>()
    private var streamJob: Job? = null
    private var searchJob: Job? = null
    private var loadSessionJob: Job? = null
    private var toastJob: Job? = null
    private var timelineVersionCounter = 1L
    private var activeKeepAliveCount = 0
    internal val accounts = AccountOperations({ _uiState.value.settings }, ::persistSettings)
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
            val index = catalogById
            return sortSummaries(matchedIds.mapNotNull(index::get))
        }
        val q = query.trim()
        return summaries.filter { it.title.contains(q, ignoreCase = true) }.take(SearchIndexDatabase.DEFAULT_SEARCH_LIMIT)
    }

    /** Page changes must keep ongoing chats, projects and off-page search hits addressable. */
    private fun rebuildCatalogIndex(summaries: List<SessionSummary>, incomingId: String? = null) {
        val previous = catalogById
        val projects = projectHistory.rows
        val index = HashMap<String, SessionSummary>(summaries.size + projects.size + searchRows.size + 8)
        fun retain(id: String?) {
            if (id != null) previous[id]?.let { index[id] = it }
        }
        retain(_uiState.value.activeSessionId)
        retain(incomingId)
        retain(streamingSessionId)
        newBindings.keys.forEach(::retain)
        compactionJobs.keys.forEach(::retain)
        autoExtractionJobs.keys.forEach(::retain)
        for (s in searchRows) index[s.id] = s
        for (s in projects) index[s.id] = s
        for (s in summaries) index[s.id] = s
        catalogSummaries = summaries
        catalogById = index
        _creationStudioState.update { studio ->
            val old = studio.bindingsBySessionId
            if (old.isEmpty()) studio else {
                val resident = old.filterKeys { it in index || newBindings.containsKey(it) }
                if (resident.size == old.size) studio else studio.copy(bindingsBySessionId = resident)
            }
        }
    }

    private fun acceptPage(
        page: CatalogPage,
        count: Int,
        moveToTop: Boolean = false,
        activeIdOverride: String? = null,
        updateActiveId: Boolean = false,
    ) {
        currentPage = page
        permanentCount = count
        val before = _drawerState.value.paging
        val paging = HistoryPaging(
            newer = page.hasNewer, older = page.hasOlder,
            positionVersion = before.positionVersion + if (moveToTop) 1 else 0,
        )
        val sorted = page.rows
        val snapshot = buildDrawerRowsSnapshot(sorted, _uiState.value.settings.locale, version = ++drawerSnapshotVersion)
        publishCatalogSummaries(sorted, snapshot, activeIdOverride, updateActiveId, paging)
    }

    fun showProjectWindows(ids: Set<String>) {
        projectHistory.expand(ids)
    }

    fun loadProjectPage(groupId: String, older: Boolean?) {
        if (!historyMutationBusy()) projectHistory.page(groupId, older)
    }

    /** Direction is null for a bounded refresh, true for older records, false for newer. */
    fun loadHistoryPage(older: Boolean?) {
        if (!_uiState.value.historyLoaded || historyMutationBusy() || _uiState.value.importingHistory) return
        if (older != null && (pageJob?.isActive == true || _drawerState.value.searchQuery.isNotBlank())) return
        val from = currentPage
        if (older == true && !from.hasOlder || older == false && !from.hasNewer) return
        val key = when (older) {
            true -> from.rows.lastOrNull()
            false -> from.rows.firstOrNull()
            null -> null
        }
        val direction = when {
            key == null -> CatalogDirection.FIRST
            older == true -> CatalogDirection.OLDER
            else -> CatalogDirection.NEWER
        }
        pageJob?.cancel()
        val revision = catalogChange
        val epoch = historyEpoch
        _drawerState.update { it.copy(paging = it.paging.copy(loading = true)) }
        pageJob = viewModelScope.launch {
            try {
                val page = persistence.runSerializedRead {
                    val data = studioHistory.ordinary(key, direction)
                    if (data.rows.isEmpty() && key != null) studioHistory.ordinary() else data
                }
                if (catalogChange != revision || epoch != historyEpoch || _uiState.value.importingHistory) return@launch
                if (older != null && _drawerState.value.searchQuery.isNotBlank()) return@launch
                acceptPage(page, permanentCount, moveToTop = older != null || from.hasNewer)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                logStore.record(AppLogLevel.ERROR, "history.page", ClientDiagnostics.failure(error))
                showToast("读取历史记录失败，可重试")
            } finally {
                if (pageJob == coroutineContext[Job]) {
                    _drawerState.update { it.copy(paging = it.paging.copy(loading = false)) }
                }
            }
        }
    }

    private fun publishCatalogSummaries(
        sortedSummaries: List<SessionSummary>,
        prebuiltSnapshot: DrawerRowsSnapshot? = null,
        activeIdOverride: String? = null,
        updateActiveId: Boolean = false,
        paging: HistoryPaging = _drawerState.value.paging,
    ) {
        catalogChange++
        rebuildCatalogIndex(sortedSummaries, activeIdOverride)
        _uiState.update { cur ->
            if (cur.sessionCount == permanentCount) cur else cur.copy(sessionCount = permanentCount)
        }
        val curDrawer = _drawerState.value
        val nextActiveId = if (updateActiveId) activeIdOverride else curDrawer.activeSessionId
        if (prebuiltSnapshot != null && curDrawer.searchQuery.isBlank()) {
            drawerRebuildJob?.cancel()
            _drawerState.value = curDrawer.copy(
                snapshot = prebuiltSnapshot,
                paging = paging,
                activeSessionId = nextActiveId,
                totalSessionCount = permanentCount,
            )
            return
        }
        scheduleDrawerSnapshotRebuild(
            summaries = sortedSummaries,
            query = curDrawer.searchQuery,
            matchedIds = searchMatchedIdsCache,
            locale = _uiState.value.settings.locale,
            activeSessionId = nextActiveId,
            paging = paging,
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
        searchNotice: HistorySearchNotice? = _drawerState.value.takeIf {
            query.isNotBlank() && it.searchQuery == query
        }?.searchNotice,
        paging: HistoryPaging = _drawerState.value.paging,
    ) {
        drawerRebuildJob?.cancel()
        val version = ++drawerSnapshotVersion
        if (summaries.size <= 512 || matchedIds != null) {
            val filtered = filterSummariesForDrawer(summaries, query, matchedIds)
            val snap = buildDrawerRowsSnapshot(filtered, locale, version = version)
            _drawerState.value = DrawerUiState(
                snapshot = snap,
                paging = paging,
                activeSessionId = activeSessionId,
                searchQuery = query,
                isSearching = isSearching,
                totalSessionCount = permanentCount,
                searchHitsBySessionId = if (query.isBlank()) emptyMap() else searchHits,
                searchNotice = searchNotice,
            )
            return
        }
        // Build large character/project groups away from the UI. Keep navigation
        // tied to the previous rows until the replacement snapshot is available.
        _drawerState.update { cur ->
            cur.copy(
                activeSessionId = activeSessionId,
                searchQuery = query,
                isSearching = isSearching,
                totalSessionCount = permanentCount,
                searchHitsBySessionId = if (query.isBlank()) emptyMap() else searchHits,
                searchNotice = searchNotice,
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
                        paging = paging,
                        totalSessionCount = permanentCount,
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
            val binding = newBindings[sess.id]
            val committed = db.commitSession(sess, binding)
            committed?.ticket?.let { enqueueSearchIndexUpdate(committed.session, it) }
            if (binding != null) {
                SessionBindingJournal.deliver(db, knowledgeDb, binding)
                newBindings.remove(sess.id, binding)
            }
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
                "attempt=$failCount error=${err.javaClass.simpleName}",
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

    private val historyIndexer = HistoryIndexer(db, searchIndex) { failure ->
        logStore.record(AppLogLevel.ERROR, "history.backfill", ClientDiagnostics.failure(failure))
    }

    private val historySearch = HistorySearch(db, searchIndex, persistence::peekLatestSession) { failure ->
        logStore.record(AppLogLevel.ERROR, "history.index", ClientDiagnostics.failure(failure))
    }

    private fun scheduleSessionPersist(session: ChatSession): Long =
        persistence.enqueueCommit(session.durableSnapshot())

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
        return cur.copy(messages = nextMsgs, updatedAt = System.currentTimeMillis()).durableSnapshot()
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
        // The writer keeps its own job. Do not park the main thread behind a long restore.
        val onUi = android.os.Looper.myLooper() == android.os.Looper.getMainLooper()
        persistence.flush(
            blocking = blocking && _uiState.value.importProgress?.stage != "saving",
            truncateWal = false,
            timeoutMs = if (onUi) 350L else 4_500L,
        )
    }

    init {
        viewModelScope.launch(Dispatchers.IO) { HistoryInputCache.removeInterrupted(appContext.cacheDir) }
        // Legacy rejection indexes were derived from raw history and can point at unrelated images.
        if (prefs.loadRejectedHistoryImageIds().isNotEmpty()) prefs.saveRejectedHistoryImageIds(emptyList())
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
        initialCatalogLoad = viewModelScope.launch {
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
            }.onFailure { failure ->
                if (failure is CancellationException) throw failure
                logStore.record(AppLogLevel.WARN, "legacyMigration", ClientDiagnostics.failure(failure))
                showToast("旧记录迁移未完成，原记录已保留，下次启动重试")
            }.getOrNull()

            val reloadedSettings = if (migResult?.settingsImported == true) {
                withContext(Dispatchers.IO) { prefs.load() }
            } else _uiState.value.settings
            val loadedPair = withContext(Dispatchers.IO) {
                runCatching {
                    val total = db.prepareCatalog()
                    persistence.runSerializedRead { studioHistory.ordinary() } to total
                }.getOrNull()
            }

            if (loadedPair != null) {
                acceptPage(loadedPair.first, loadedPair.second)
            }
            _uiState.update { cur ->
                cur.copy(
                    settings = reloadedSettings,
                    sessionCount = loadedPair?.second ?: cur.sessionCount,
                    historyLoaded = loadedPair != null,
                    historyLoadFailed = loadedPair == null,
                    migratingLegacyData = false,
                    legacyMigrationProgress = null,
                    showLegacyFreeUpgrade = reloadedSettings.shouldShowLegacyFreeUpgrade,
                )
            }

            if (migResult != null && migResult.ran) {
                val skippedTotal = migResult.filesFailed + migResult.sessionsFailed + migResult.vaultCorruptSkipped
                val incomplete = migResult.webViewIncomplete || migResult.vaultIncomplete
                val suffix = when {
                    incomplete -> "（部分数据暂未迁移，原记录已保留，下次启动重试）"
                    skippedTotal > 0 -> "（跳过 $skippedTotal 项无法读取的数据，原记录已保留）"
                    else -> ""
                }
                val msg = when {
                    migResult.sessionsMigrated > 0 && migResult.filesMigrated > 0 ->
                        "已从旧版升级 ${migResult.sessionsMigrated} 个对话与 ${migResult.filesMigrated} 个附件$suffix"
                    migResult.sessionsMigrated > 0 ->
                        "已从旧版升级 ${migResult.sessionsMigrated} 个历史对话$suffix"
                    migResult.settingsImported ->
                        "已自动继承旧版账号与设置$suffix"
                    incomplete -> "部分数据暂未迁移，原记录已保留，下次启动重试"
                    else -> null
                }
                if (msg != null) showToast(msg)
            }
            val query = _drawerState.value.searchQuery
            if (query.isNotBlank()) updateSearchQuery(query)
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
            val request = accounts.beginRankRequest()
            if (!s.hasPersonalRankAIKey) {
                exchangeRankAIManagedKey(force = false)
            }
            maybeRunDailyCheckin()
            runCatching {
                accountService.fetchMe(
                    settingsProvider = request::settings,
                    onRefreshed = request::refreshed,
                    onAuthInvalid = request::invalid,
                    force = false,
                )?.let { user ->
                    request.applyProfile(user, background = true)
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
        initialCatalogLoad = viewModelScope.launch(Dispatchers.IO) {
            try {
                val count = db.prepareCatalog()
                val page = persistence.runSerializedRead { studioHistory.ordinary() }
                withContext(Dispatchers.Main) {
                    acceptPage(page, count)
                    _uiState.update {
                        it.copy(sessionCount = count, historyLoaded = true, historyLoadFailed = false)
                    }
                    val query = _drawerState.value.searchQuery
                    if (query.isNotBlank()) updateSearchQuery(query)
                    triggerSearchIndexBackfill()
                }
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "chatStore.load", ClientDiagnostics.failure(e))
                withContext(Dispatchers.Main) {
                    _uiState.update { it.copy(historyLoadFailed = true) }
                }
            }
        }
    }

    fun selectSession(id: String, targetMessageId: String? = null, targetQuery: String? = null) {
        if (historyMutationBusy()) return
        cancelCharacterOpen()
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
        // A click can outlive its project page or search window. Until we recover the
        // binding, even a queued payload must not be exposed as an ordinary chat.
        val initialSession = meta?.toMetadataSession()?.let { summary ->
            alreadyLoaded?.applyMetadataFrom(summary) ?: summary
        }
        val nextTimeline = if (initialSession != null && initialSession.hasLoadedMessages) buildTimeline(initialSession) else null

        _drawerState.update { if (it.activeSessionId == id) it else it.copy(activeSessionId = id) }
        _creationStudioState.update { cur ->
            if (cur.pendingNewSessionBinding == null) cur else cur.copy(pendingNewSessionBinding = null)
        }
        loadCharacterInvocationsForSessionAsync(id)
        restoreDraft(id)
        _uiState.update {
            it.copy(
                activeSessionId = id,
                activeSession = initialSession,
                activeSessionLoading = initialSession?.hasLoadedMessages != true,
                activeSessionLoadFailed = false,
                activeTimeline = nextTimeline,
                pendingJumpMessageId = targetMessageId,
                pendingJumpQuery = if (targetMessageId != null) effectiveQuery else null,
                pendingJumpToken = if (targetMessageId != null) it.pendingJumpToken + 1L else it.pendingJumpToken,
            )
        }

        loadSessionJob?.cancel()
        if (initialSession == null || !initialSession.hasLoadedMessages) {
            loadSessionJob = viewModelScope.launch(Dispatchers.IO) {
                try {
                    val (loaded, links) = persistence.runSerializedRead {
                        val session = persistence.peekLatestSession(id) ?: db.loadSession(id)
                            ?: throw IllegalStateException("Session missing")
                        session to if (meta == null) studioHistory.links(listOf(id)) else emptyMap()
                    }
                    val merged = catalogById[id]?.let { loaded.applyMetadataFrom(it.toMetadataSession()) } ?: loaded
                    val timeline = buildTimeline(merged, prewarmInitialWindow = true)
                    withContext(Dispatchers.Main) {
                        if (_uiState.value.activeSessionId != id) return@withContext
                        if (meta == null) {
                            // Install metadata before pruning old windows. Keep only the active
                            // off-page selection, never append it to the ordinary chat page.
                            if (id !in catalogById) catalogById = catalogById + (id to merged.toSummary())
                            retainLinks(links)
                            rebuildCatalogIndex(catalogSummaries)
                        }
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
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (e: Exception) {
                    logStore.record(AppLogLevel.ERROR, "chatStore.loadSession", ClientDiagnostics.failure(e))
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
        // selectSession checks the failure flag before skipping a same-session selection.
        selectSession(id)
    }

    fun consumePendingJump() {
        if (_uiState.value.pendingJumpMessageId != null || _uiState.value.pendingJumpQuery != null) {
            _uiState.update { it.copy(pendingJumpMessageId = null, pendingJumpQuery = null) }
        }
    }

    fun newChat(silentIfAlreadyNew: Boolean = false) {
        cancelCharacterOpen()
        if (historyMutationBusy()) return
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
        restoreDraft(NEW_CHAT_DRAFT_KEY)
        loadSessionJob?.cancel()
        _uiState.update { it.withoutActiveSession() }
        if (alreadyEmpty && !hadPendingRoleBinding && !silentIfAlreadyNew) showToast("已在最新对话中")
    }

    // MARK: - Drafts & Attachments

    private fun currentDraftKey(): String = DraftReads.key(
        _uiState.value.activeSessionId, _creationStudioState.value.pendingNewSessionBinding,
    )

    private fun restoreDraft(key: String) {
        _composerDraft.value = ComposerDraftState(
            text = draftTextBySession[key].orEmpty(),
            attachments = draftFilesBySession[key].orEmpty(),
            pendingReads = draftReads.pending(key),
        )
    }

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

    private fun readDraftFiles(
        count: Int,
        photoId: Long? = null,
        onFinished: (() -> Unit)? = null,
        read: suspend (AppSettings) -> List<FileAttachment>,
    ): Boolean {
        if (historyMutationBusy()) return false
        val key = currentDraftKey()
        val settings = _uiState.value.settings
        val ticket = draftReads.reserve(key, _composerDraft.value.attachments.size, count)
        if (ticket == null) {
            showToast("单次最多添加 ${AttachmentStore.MAX_COUNT} 个附件，请分批选择")
            return false
        }
        _composerDraft.update { it.copy(pendingReads = draftReads.pending(key)) }
        viewModelScope.launch {
            try {
                val files = withContext(Dispatchers.IO) { read(settings) }
                // Deletion invalidates only the affected reservations after the primary commit.
                if (deletingHistory) deleteJob?.join()
                if (!draftReads.isCurrent(ticket)) {
                    // Only these freshly imported UUID-named originals belong to this reservation.
                    withContext(Dispatchers.IO) { attachmentStore.clearFiles(files.mapNotNull { it.localFileName }.toSet()) }
                    return@launch
                }
                if (files.isEmpty()) showToast("没有可添加的文件")
                for (item in files) enqueueDraftAttachment(key, item, photoId, settings)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showToast(e.message ?: "添加附件失败，请重新选择")
            } finally {
                draftReads.finish(ticket)
                if (key == currentDraftKey()) _composerDraft.update { it.copy(pendingReads = draftReads.pending(key)) }
            }
        }.invokeOnCompletion { onFinished?.invoke() }
        return true
    }

    fun addAttachmentsFromUris(uris: List<Uri>) {
        if (uris.isEmpty()) return
        readDraftFiles(uris.size) { settings ->
            val files = mutableListOf<FileAttachment>()
            try {
                for (uri in uris) files.add(attachmentStore.importFromUri(uri, settings))
                files
            } catch (e: Exception) {
                runCatching { attachmentStore.clearFiles(files.mapNotNull { it.localFileName }.toSet()) }
                throw e
            }
        }
    }

    fun addRecentPhoto(item: RecentPhotoItem) = toggleRecentPhoto(item)

    fun toggleRecentPhoto(item: RecentPhotoItem) {
        if (historyMutationBusy()) return
        val existing = _composerDraft.value.attachments.firstOrNull { it.sourcePhotoId == item.id }
        if (existing != null) {
            removeDraftAttachment(existing.id)
            return
        }
        readDraftFiles(1, item.id) { settings -> listOf(attachmentStore.importFromUri(item.contentUri, settings)) }
    }

    fun addCameraPhoto(file: File) {
        readDraftFiles(1) { settings ->
            try {
                file.inputStream().use {
                    listOf(attachmentStore.importStream(it, "camera_${System.currentTimeMillis()}.jpg",
                        "image/jpeg", file.length(), settings))
                }
            } finally {
                runCatching { file.delete() }
            }
        }
    }

    fun addCameraPhotoBytes(bytes: ByteArray, fileName: String = "camera_${System.currentTimeMillis()}.jpg") {
        readDraftFiles(1) { settings -> listOf(attachmentStore.saveBytes(bytes, fileName, "image/jpeg", settings)) }
    }

    private fun enqueueDraftAttachment(
        draftKey: String, attachment: FileAttachment, sourcePhotoId: Long?, selectedSettings: AppSettings,
    ) {
        val count = if (draftKey == currentDraftKey()) _composerDraft.value.attachments.size
            else draftFilesBySession[draftKey].orEmpty().size
        if (count >= AttachmentStore.MAX_COUNT) {
            showToast("附件数量已达上限，未添加")
            return
        }
        val settings = _uiState.value.settings
        val needsServerUpload = settings == selectedSettings && settings.hasActiveCredential && settings.effectiveProtocol != ApiProtocol.GEMINI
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
        val localFile = attachmentStore.localFile(target.file)
        if (localFile == null) {
            mutateDraftAttachments(draftKey) { list ->
                list.map { if (it.id == attachmentId) it.copy(status = DraftAttachmentStatus.FAILED, errorMessage = "附件原件不可用") else it }
            }
            return
        }
        val settings = _uiState.value.settings
        if (settings.effectiveProtocol == ApiProtocol.GEMINI) {
            mutateDraftAttachments(draftKey) { list ->
                list.map { if (it.id == attachmentId) it.copy(status = DraftAttachmentStatus.READY, errorMessage = null) else it }
            }
            return
        }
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
                if (e is CancellationException) throw e
                val isOpenAIInlineable = e !is AttachmentPolicy.LimitExceeded && !settings.isUsingDeepSeekAccount &&
                    settings.effectiveProtocol == ApiProtocol.OPENAI && (e as? AiStreamException)?.httpStatus !in listOf(401, 402, 403, 413) &&
                    (target.file.isImage || (localFile.length() <= AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES &&
                        withContext(Dispatchers.IO) { attachmentStore.readInlineTextFile(target.file) != null }))
                if (isOpenAIInlineable) {
                    mutateDraftAttachments(draftKey) { list ->
                        list.map { if (it.id == attachmentId) it.copy(status = DraftAttachmentStatus.READY, errorMessage = null) else it }
                    }
                } else {
                    logStore.record(AppLogLevel.WARN, "attachment.upload", ClientDiagnostics.failure(e))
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
        if (removed?.sharedWithHistory == true) return
        removed?.file?.serverId?.let { sid ->
            val s = _uiState.value.settings
            val scope = AiStreamClient.providerScope(s.effectiveProtocol, s.effectiveBaseUrl, s.effectiveSecret, s.isUsingDeepSeekAccount)
            if (removed.file.serverIdScope == scope) viewModelScope.launch { aiClient.deleteFile(sid, s) }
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
        if (historyMutationBusy() || draftCheck?.isActive == true) return
        val state = _uiState.value
        if (!state.historyLoaded) {
            showToast("正在读取本地历史，请稍后再发送")
            return
        }
        if (!canSubmitToSelection(state)) return
        val draft = _composerDraft.value
        if (draft.pendingReads > 0) {
            showToast("正在读取所选文件，请稍后发送")
            return
        }
        if (draft.attachments.isEmpty()) return submitCheckedDraft()
        if (draft.attachments.any { it.status == DraftAttachmentStatus.FAILED }) {
            showToast("有附件上传失败，请重试或移除后再发送")
            return
        }
        if (!draft.canSend(state.isGenerating, state.importingHistory)) return
        val key = currentDraftKey()
        draftCheck = viewModelScope.launch {
            try {
                withContext(Dispatchers.IO) {
                    DraftAttachmentCheck(attachmentStore, aiClient).checkFiles(draft.attachments.map { it.file }, state.settings)
                }
                if (key != currentDraftKey() || draft != _composerDraft.value || _uiState.value.settings != state.settings) {
                    showToast("草稿或渠道已变化，请确认后重新发送")
                    return@launch
                }
                if (!historyMutationBusy()) submitCheckedDraft()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showToast(e.message ?: "请检查附件后再发送")
            }
        }
    }

    private fun requireStudioBindings(): Boolean {
        if (studioBindingsReady) return true
        showToast("对话模式尚未就绪，正在重新读取")
        loadCreationStudioStateAsync()
        return false
    }

    private fun canSubmitToSelection(state: ChatUiState): Boolean {
        if (state.activeSessionId == null) return state.activeSession == null
        val session = state.activeSession
        if (!state.activeSessionLoadFailed && !state.activeSessionLoading &&
            session?.id == state.activeSessionId && session.hasLoadedMessages
        ) return true
        showToast(if (state.activeSessionLoadFailed) "对话加载失败，请重试后再发送" else "对话加载中，请稍后发送")
        return false
    }

    private fun submitCheckedDraft() {
        val st = _uiState.value
        if (!canSubmitToSelection(st)) return
        if ((st.activeSessionId != null || _creationStudioState.value.pendingNewSessionBinding != null) &&
            !requireStudioBindings()) return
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
                newBindings[session.id] = bound
                _creationStudioState.update { cur ->
                    cur.copy(
                        bindingsBySessionId = cur.bindingsBySessionId + (session.id to bound),
                        pendingNewSessionBinding = null,
                    )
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
            submittedDraft = draftNow,
        )
    }

    fun editUserMessage(messageId: String, newContent: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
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
        if (historyMutationBusy() || !requireStudioBindings()) return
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
            if (path[targetIdx].status.isLive || session.retryOriginal != null) return
            autoExtractionJobs.remove(session.id)?.cancel()
            session.beginCharacterRetry(path[targetIdx], assistantMsg)
        } else {
            session
                .appendBranch(parentId = question.id, newMessages = listOf(assistantMsg))
                .copy(updatedAt = System.currentTimeMillis())
        }

        commitSessionUpdate(updatedSession)
        launchStreamReply(
            sessionId = updatedSession.id,
            assistantId = updatedSession.retryOriginal?.id ?: assistantMsg.id,
            history = history,
            question = question,
            prefixReply = null,
            latestReminder = reminder,
            wantsTitle = false,
        )
    }

    fun continueReply(assistantMessageId: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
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
        if (historyMutationBusy() || !requireStudioBindings()) return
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
        if (targetAid != null) _creationStudioState.update { cur ->
            val records = cur.invocationsByMessageId[targetAid] ?: return@update cur
            cur.copy(invocationsByMessageId = cur.invocationsByMessageId + (targetAid to records.map {
                if (it.status == CharacterCallStatus.STREAMING) it.copy(status = CharacterCallStatus.ERROR) else it
            }))
        }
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
                    commitSessionUpdate(session.copy(messages = nextMsgs, updatedAt = System.currentTimeMillis()).resolveCharacterRetry())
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
        submittedDraft: ComposerDraftState? = null,
    ) {
        // A settings change while auto-compacting must not redirect a pending request or its files.
        val settings = _uiState.value.settings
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
            fun recoverRejectedDraft() {
                if (sessionId !in catalogById || activeStreamGeneration.get() != generation) return
                val active = currentDraftKey() == sessionId
                val current = if (active) _composerDraft.value else ComposerDraftState(
                    draftTextBySession[sessionId].orEmpty(), draftFilesBySession[sessionId].orEmpty(),
                    draftReads.pending(sessionId),
                )
                val restored = DraftRecovery.recover(submittedDraft, current, currentQuestion) ?: return
                draftTextBySession[sessionId] = restored.text
                draftFilesBySession[sessionId] = restored.attachments
                if (active) {
                    _composerDraft.value = restored
                    showToast(if (settings.locale == AppLocale.EN_US) "Message and files restored to draft"
                        else "本轮附件未发出，已将消息和附件放回草稿")
                }
            }
            var draft = prefixReply?.copy(status = ReplyStatus.STREAMING, stopReason = null, errorMessage = null)
                ?: loadedSessionById(sessionId)?.messages?.firstOrNull { it.id == assistantId }
                ?: ChatMessage(id = assistantId, role = "assistant", status = ReplyStatus.STREAMING)
            var pendingTitle: String? = null

            try {
                // 1. Auto-compact check:
                //    - Character conversations ALWAYS have context compaction fixed ON (immutable).
                //    - Ordinary/Project conversations respect both global & per-session autoCompact settings.
                val curSession = loadedSessionById(sessionId)
                val isCharSess = isCharacterSession(sessionId)
                val autoCompactActive = isCharSess || (settings.autoCompactEnabled && curSession?.autoCompact == true)
                if (prefixReply == null && curSession != null && autoCompactActive) {
                    val stats = ContextCompaction.inspectContextStats(currentHistory, curSession.compactions, curSession.compactionsUpdatedAt)
                    if (stats.shouldAutoCompact && sessionId !in _uiState.value.compactingProgress) {
                        val completed = coroutineScope {
                            // Stop the summary without aborting the user's pending reply.
                            val job = launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
                                runCompactionInternal(sessionId, isAuto = true, purgeDisabled = false, settings = settings)
                            }
                            compactionJobs[sessionId] = job
                            try {
                                job.start()
                                job.join()
                                !job.isCancelled
                            } finally {
                                if (compactionJobs[sessionId] === job) compactionJobs.remove(sessionId)
                            }
                        }
                        if (isCharSess && completed) {
                            maybeAutoExtractCharacterMemories(sessionId, force = true, settings = settings)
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
                            generation = generation,
                        )
                        if (activeStreamGeneration.get() != generation) return@launch
                        currentHistory = refreshedPair.first
                        currentQuestion = refreshedPair.second
                    } catch (authOrQuotaEx: AiStreamException) {
                        if (activeStreamGeneration.get() != generation) return@launch
                        recoverRejectedDraft()
                        logStore.record(AppLogLevel.ERROR, "attachment.prepare", ClientDiagnostics.failure(authOrQuotaEx))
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
                if (roleBinding != null) {
                    when (roleBinding.mode) {
                        SessionRoleMode.CHARACTER_CHAT -> checkNotNull(studioSnap.characterById(roleBinding.characterId)) {
                            "角色数据尚未加载，已暂停发送"
                        }
                        SessionRoleMode.CREATION_SESSION -> checkNotNull(studioSnap.groupById(roleBinding.groupId)) {
                            "项目数据尚未加载，已暂停发送"
                        }
                    }
                }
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
                                val cast = studioSnap.castFor(boundGroup)
                                check(boundGroup.characterIds.isEmpty() || cast.isNotEmpty()) {
                                    "项目已指定的角色无法读取，未向其他角色发送内容"
                                }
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
                val rejectedForTurn = LinkedHashSet<String>()

                // Self-healing retry loop (ONLY while !receivedContent; NEVER retries post-POST network drops)
                for (attempt in 0 until 80) {
                    var receivedContent = false
                    var requestFiles: RequestAttachments? = null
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
                        val requestSession = loadedSessionById(sessionId)
                        val usage = RequestUsage(requestSession, prefixReply?.usage)
                        val params = StreamChatParams(
                            protocol = protocol,
                            baseUrl = baseUrl,
                            secret = secret,
                            useAccount = useAccount,
                            model = model,
                            systemPrompt = roleSystemPromptOverride ?: settings.systemPrompt,
                            history = currentHistory,
                            compactions = requestSession?.compactions,
                            question = qWithRecall,
                            prefixReply = prefixReply,
                            thinkingEnabled = settings.thinkingEnabled,
                            searchEnabled = settings.searchEnabled,
                            wantsTitle = wantsTitle,
                            latestReminder = latestReminder,
                            omitExtendedFor1M = omitExtendedFor1M,
                            imageCap = imageCap,
                            rejectedImageIds = rejectedForTurn.toSet(),
                            onAttachmentsBuilt = { requestFiles = it },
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
                                            localDraft = localDraft.copy(usage = usage.accept(event))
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
                        if (localDraft.fullTextContent.isBlank() && localDraft.stopReason != "max_tokens") {
                            throw AiStreamException("未收到可用的回复正文")
                        }
                        draft = localDraft.copy(status = ReplyStatus.DONE, errorMessage = null)
                        _liveReply.value = null
                        if (!commitLiveReply(sessionId, draft, title = finalTitle)) break
                        recordContext(requestSession, statsFor1M.estimatedProjectedTokens,
                            draft.usage, requestFiles, protocol, "reply")

                        // Silent background memory settlement for character conversations (every ~5 rounds)
                        if (isCharacterSession(sessionId)) {
                            maybeAutoExtractCharacterMemories(sessionId, force = false, settings = settings)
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
                                    val exactId = requestFiles?.historicalImage(kind.messageIndex, kind.blockIndex)
                                    if (exactId != null && rejectedForTurn.size < 60 && rejectedForTurn.add(exactId)) {
                                        logStore.record(AppLogLevel.WARN, "request.attachments", "skip=1 cause=invalid-history-image")
                                        continue
                                    }
                                }
                                is AiFailureKind.InvalidatedFiles -> {
                                    if (fileRetryCount < 2) {
                                        val sent = requestFiles?.expiredFiles(kind.fileIds, currentScope).orEmpty()
                                        val reuploaded = reuploadInvalidatedFiles(sessionId, sent, settings, currentScope, generation)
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
                            if (DraftRecovery.shouldRestore(e.kind, requestFiles)) recoverRejectedDraft()
                        }
                        if (activeStreamGeneration.get() != generation) return@launch
                        logStore.record(AppLogLevel.ERROR, "chatStore.stream", ClientDiagnostics.failure(e))
                        _liveReply.value = null
                        val errDraft = localDraft.copy(
                            status = ReplyStatus.ERROR,
                            errorMessage = e.message ?: "生成失败，请重试",
                        )
                        commitLiveReply(sessionId, errDraft, title = null)
                        break
                    } catch (e: Exception) {
                        if (activeStreamGeneration.get() != generation) return@launch
                        logStore.record(AppLogLevel.ERROR, "chatStore.stream", ClientDiagnostics.failure(e))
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
            } catch (e: Exception) {
                // Preparation, director planning and synthesis can fail outside the regular stream loop.
                if (activeStreamGeneration.get() == generation) {
                    val current = loadedSessionById(sessionId)?.messages?.firstOrNull { it.id == assistantId }
                    if (current?.status?.isLive == true) {
                        val partial = _liveReply.value?.takeIf { it.id == assistantId } ?: draft
                        if ((e as? AiStreamException)?.kind == AiFailureKind.MissingCurrentAttachments &&
                            partial.fullTextContent.isBlank()) recoverRejectedDraft()
                        logStore.record(AppLogLevel.ERROR, "chatStore.turn", ClientDiagnostics.failure(e))
                        commitLiveReply(sessionId, partial.copy(
                            status = ReplyStatus.ERROR,
                            errorMessage = AiStreamClient.friendlyNetworkErrorMessage(
                                e, _uiState.value.settings.locale, partial.fullTextContent.isNotBlank(),
                            ),
                        ), title = null)
                    }
                }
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
        generation: Long,
    ): Pair<List<ChatMessage>, ChatMessage> {
        val isOpenAIRelay = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == ApiProtocol.OPENAI
        if (isOpenAIRelay && aiClient.openAIFileStyleFor(settings.effectiveBaseUrl) == OpenAIFileStyle.UNSUPPORTED) {
            return history to question
        }

        // Inspect uncompacted active context turns + carried rule attachments in compacted spans + current question
        val activeFileGroups = ArrayList<List<FileAttachment>>()
        val projected = withContext(Dispatchers.IO) {
            ContextCompaction.projectContextItems(history, compactions) { file ->
                attachmentStore.localFile(file)?.length()
            }
        }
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
        val seen = HashSet<FileAttachment>()
        var imageCount = 0
        for (idx in activeFileGroups.indices.reversed()) {
            val files = activeFileGroups[idx]
            for (f in files.asReversed()) {
                if (!seen.add(f)) continue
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

        val uploaded = ConcurrentHashMap<FileAttachment, FileAttachment>()
        var startIdx = 0

        // On unknown OpenAI relays, probe a single file first: if /files returns 400/404/405/501,
        // cache UNSUPPORTED and short-circuit immediately instead of looping 400+ failed uploads!
        if (isOpenAIRelay && aiClient.openAIFileStyleFor(settings.effectiveBaseUrl) == OpenAIFileStyle.UNKNOWN) {
            val (firstFile, firstLocal) = pending[0]
            startIdx = 1
            try {
                val sid = aiClient.uploadFile(firstLocal, firstFile, settings)
                uploaded[firstFile] = firstFile.copy(serverId = sid, serverIdScope = currentScope)
            } catch (e: AiStreamException) {
                if (e.httpStatus == 401 || e.httpStatus == 402) throw e
                if (e.httpStatus in setOf(400, 404, 405, 501) || e.kind is AiFailureKind.OpenAIFileBlockRejected) {
                    aiClient.cacheOpenAIFileStyle(settings.effectiveBaseUrl, OpenAIFileStyle.UNSUPPORTED)
                    return history to question
                }
            } catch (e: CancellationException) {
                throw e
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
                                    uploaded[f] = f.copy(serverId = sid, serverIdScope = currentScope)
                                } catch (e: AiStreamException) {
                                    if (e.httpStatus == 401 || e.httpStatus == 402) {
                                        fatalAuthErr.compareAndSet(null, e)
                                    } else if (isOpenAIRelay && e.httpStatus in setOf(400, 404, 405, 501)) {
                                        aiClient.cacheOpenAIFileStyle(settings.effectiveBaseUrl, OpenAIFileStyle.UNSUPPORTED)
                                        abortUnsupported.set(true)
                                    } else if (!isOpenAIRelay) {
                                        logStore.record(AppLogLevel.WARN, "attachment.scopeUpload", ClientDiagnostics.failure(e))
                                    }
                                } catch (e: CancellationException) {
                                    throw e
                                } catch (e: Exception) {
                                    if (!isOpenAIRelay) {
                                        logStore.record(AppLogLevel.WARN, "attachment.scopeUpload", ClientDiagnostics.failure(e))
                                    }
                                }
                            }
                        }
                    }.awaitAll()
                }
            }
            fatalAuthErr.get()?.let { throw it }
        }
        if (activeStreamGeneration.get() != generation) throw CancellationException()
        if (uploaded.isEmpty()) return history to question

        val requestIds = history.mapTo(HashSet()) { it.id }.apply { add(question.id) }
        val session = loadedSessionById(sessionId)
        if (session != null) {
            val visibleIds = session.visibleMessages().mapTo(HashSet()) { it.id }
            val updated = session.messages.map { message ->
                if (message.id in requestIds && message.id in visibleIds) message.withUploadedFiles(uploaded) else message
            }
            if (updated != session.messages) commitSessionUpdate(session.copy(messages = updated))
        }
        return history.map { it.withUploadedFiles(uploaded) } to question.withUploadedFiles(uploaded)
    }

    private fun ChatMessage.withUploadedFiles(uploaded: Map<FileAttachment, FileAttachment>): ChatMessage {
        if (role != "user" || files.none { it in uploaded }) return this
        return copy(files = files.map { uploaded[it] ?: it })
    }

    private suspend fun reuploadInvalidatedFiles(
        sessionId: String,
        sentFiles: Set<FileAttachment>,
        settings: AppSettings,
        currentScope: String,
        generation: Long,
    ): Boolean {
        if (sentFiles.isEmpty()) return false
        val visible = loadedSessionById(sessionId)?.visibleMessages() ?: return false
        val visibleFiles = visible.flatMap { it.files }.toSet()
        val updated = mutableMapOf<FileAttachment, FileAttachment>()
        for (file in sentFiles) {
            if (activeStreamGeneration.get() != generation) return false
            if (file !in visibleFiles || file.serverIdScope != currentScope) continue
            val local = attachmentStore.localFile(file) ?: continue
            try {
                val id = aiClient.uploadFile(local, file, settings)
                updated[file] = file.copy(serverId = id, serverIdScope = currentScope)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                logStore.record(AppLogLevel.WARN, "attachment.expired", ClientDiagnostics.failure(e))
            }
        }
        if (updated.isEmpty() || activeStreamGeneration.get() != generation) return false
        val latest = loadedSessionById(sessionId) ?: return false
        val visibleIds = latest.visibleMessages().mapTo(HashSet()) { it.id }
        val updatedMsgs = latest.messages.map { m ->
            if (m.id !in visibleIds || m.role != "user" || m.files.isEmpty()) m
            else m.copy(files = m.files.map { updated[it] ?: it })
        }
        if (updatedMsgs == latest.messages) return false
        commitSessionUpdate(latest.copy(messages = updatedMsgs))
        return true
    }

    private fun recordContext(
        session: ChatSession?, estimate: Int, usage: MessageTokenUsage?, wire: RequestAttachments?,
        protocol: ApiProtocol, stage: String,
    ) {
        if (wire == null) return
        val description = contextDiagnostics.describe(session, estimate, usage, wire, protocol, stage) ?: return
        val missing = wire.omittedHistoryCount
        logStore.record(if (missing > 0) AppLogLevel.WARN else AppLogLevel.INFO, "request.context", description)
        if (missing > 0 && _uiState.value.activeSessionId == session?.id && stage != "synthesis") {
            showToast(if (_uiState.value.settings.locale == AppLocale.EN_US)
                "$missing historical attachments were omitted from this request"
                else "本次请求有 $missing 个历史附件未能带入")
        }
    }

    private fun commitLiveReply(sessionId: String, reply: ChatMessage, title: String?): Boolean {
        val session = loadedSessionById(sessionId) ?: return false
        if (session.messages.none { it.id == reply.id && it.status.isLive }) return false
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
        val final = session.copy(title = nextTitle, messages = updatedMsgs, updatedAt = System.currentTimeMillis())
            .resolveCharacterRetry()
        commitSessionUpdate(final)
        if (session.retryOriginal != null && final.messages.any { it === session.retryOriginal }) {
            showToast("重新生成未完成，已保留原回复")
            return false
        }
        return true
    }

    // MARK: - Context Compaction Actions

    fun compactSession(sessionId: String, purgeDisabled: Boolean = false) {
        if (historyMutationBusy()) return
        if (sessionId in _uiState.value.compactingProgress || compactionJobs[sessionId]?.isActive == true) return
        val job = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                runCompactionInternal(sessionId, isAuto = false, purgeDisabled = purgeDisabled)
            } finally {
                if (compactionJobs[sessionId] == coroutineContext[Job]) compactionJobs.remove(sessionId)
            }
        }
        compactionJobs[sessionId] = job
        job.start()
    }

    fun stopCompaction(sessionId: String) {
        compactionJobs.remove(sessionId)?.cancel()
        _uiState.update { it.copy(compactingProgress = it.compactingProgress - sessionId) }
        showToast(L10n.t("compactMemoryAborted", _uiState.value.settings.locale))
    }

    private suspend fun runCompactionInternal(
        sessionId: String, isAuto: Boolean, purgeDisabled: Boolean, settings: AppSettings = _uiState.value.settings,
    ) {
        val session = loadedSessionById(sessionId) ?: return
        val visible = session.visibleMessages()
        val existingCompactions = if (purgeDisabled) session.compactions?.filterNot { it.disabled == true } else session.compactions
        val targets = ContextCompaction.selectBatchCompactionTargets(visible, existingCompactions, isAuto, session.compactionsUpdatedAt)
        val locale = settings.locale
        val compactionSecret = settings.rcRankaiApiKey.trim().ifEmpty { NuwaDefaults.RANKAI_FALLBACK_KEY }
        if (targets.isEmpty()) {
            if (!isAuto) showToast(L10n.t("compactMemoryEmpty", locale))
            return
        }

        acquireKeepAlive()
        val totalCount = AtomicInteger(targets.size)
        val doneCount = AtomicInteger(0)
        val succeededCount = AtomicInteger(0)
        val circuitBroken = AtomicBoolean(false)
        val guard = CompactionGuard(session, purgeDisabled)
        val before = ContextCompaction.inspectContextStats(visible, session.compactions, session.compactionsUpdatedAt)
        val lastError = java.util.concurrent.atomic.AtomicReference<String?>(null)
        val inputCount = AtomicInteger(0)
        val outputCount = AtomicInteger(0)
        val reportedInput = java.util.concurrent.atomic.AtomicLong(0)
        val reportedOutput = java.util.concurrent.atomic.AtomicLong(0)
        val failedRanges = java.util.concurrent.ConcurrentLinkedQueue<String>()
        val runId = UUID.randomUUID().toString().take(8)
        logStore.record(AppLogLevel.INFO, "compaction.start",
            "run=$runId auto=$isAuto total=${targets.size} rounds=${before.totalRounds} " +
                "beforeText=${before.estimatedProjectedTokens} previousInput=${before.lastMeasuredInputTokens} " +
                "docs=${before.carriedDocs} images=${before.carriedImages}")
        fun fail(target: CompactionTarget, reason: String, status: Int? = null) {
            val range = "${target.startRoundIndex + 1}-${target.endRoundIndex + 1}"
            lastError.set(reason)
            failedRanges.add(range)
            logStore.record(AppLogLevel.WARN, "compaction.segment",
                "run=$runId range=$range result=failed original=${target.originalTokensEstimate}" +
                    (status?.takeIf { it in 100..599 }?.let { " status=$it" } ?: ""))
        }

        _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(0, totalCount.get()))) }

        suspend fun processTargetChain(initialTarget: CompactionTarget) {
            if (circuitBroken.get()) return
            val queue = ArrayDeque(listOf(initialTarget))
            while (queue.isNotEmpty() && !circuitBroken.get()) {
                val cur = queue.removeFirst()
                val latestCompactions = withContext(Dispatchers.Main) {
                    loadedSessionById(sessionId)?.compactions
                }
                val livePrev = if (cur.strippedPreviousSummaries) {
                    emptyList()
                } else {
                    ContextCompaction.recentPreviousSummariesForMessages(visible, latestCompactions, cur.startRoundIndex)
                }
                val effectiveTarget = if (livePrev == cur.previousSummaries) cur else cur.copy(previousSummaries = livePrev)
                val sysPrompt = ContextCompaction.compactionSystemPrompt(effectiveTarget.scene)
                try {
                    val response = generateCompactionSummaryWithRetries(effectiveTarget.scene, sysPrompt, effectiveTarget, circuitBroken, compactionSecret)
                    response.inputTokens?.let { inputCount.incrementAndGet(); reportedInput.addAndGet(it.toLong()) }
                    response.outputTokens?.let { outputCount.incrementAndGet(); reportedOutput.addAndGet(it.toLong()) }
                    val span = response.asSpan(effectiveTarget,
                        if (isAuto) CompactionSource.AUTO else CompactionSource.MANUAL,
                        NuwaDefaults.RANKAI_MODEL,
                    )
                    withContext(Dispatchers.Main) {
                        val latest = loadedSessionById(sessionId)
                        val next = guard.merge(latest, effectiveTarget, span)
                        commitSessionUpdate(next)
                        contextDiagnostics.noteBatch(next, runId)
                        val done = doneCount.incrementAndGet()
                        val curTotal = totalCount.get()
                        succeededCount.incrementAndGet()
                        _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(done, curTotal))) }
                    }
                    logStore.record(AppLogLevel.INFO, "compaction.segment",
                        "run=$runId range=${effectiveTarget.startRoundIndex + 1}-${effectiveTarget.endRoundIndex + 1} " +
                            "result=accepted original=${span.originalTokensEstimate} summary=${span.summaryTokensEstimate} " +
                            "input=${response.inputTokens} output=${response.outputTokens}")
                } catch (e: AiStreamException) {
                    if (CompactionResponse.isSizeError(e)) {
                        val split = ContextCompaction.splitCompactionTarget(effectiveTarget)
                        if (split != null) {
                            logStore.record(AppLogLevel.INFO, "compaction.segment",
                                "run=$runId range=${effectiveTarget.startRoundIndex + 1}-${effectiveTarget.endRoundIndex + 1} " +
                                    "result=split status=${e.httpStatus}")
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
                    fail(effectiveTarget, e.httpStatus.takeIf { it > 0 }?.let { "HTTP $it" } ?: "接口未完成", e.httpStatus)
                    val done = doneCount.incrementAndGet()
                    val curTotal = totalCount.get()
                    withContext(Dispatchers.Main) {
                        _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to CompactionProgress(done, curTotal))) }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    fail(effectiveTarget, if (e is IllegalStateException) e.message ?: "摘要校验失败" else "未完成整理")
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

            val ok = succeededCount.get()
            val finalTotal = totalCount.get()
            val stored = ok == 0 || persistence.confirmStored(sessionId)
            val after = loadedSessionById(sessionId)?.let {
                ContextCompaction.inspectContextStats(it.visibleMessages(), it.compactions, it.compactionsUpdatedAt)
            }
            logStore.record(if (stored && ok == finalTotal) AppLogLevel.INFO else AppLogLevel.WARN, "compaction.batch",
                "run=$runId auto=$isAuto accepted=$ok stored=$stored total=$finalTotal failed=${failedRanges.size} " +
                    "skipped=${finalTotal - doneCount.get()} beforeText=${before.estimatedProjectedTokens} " +
                    "afterText=${after?.estimatedProjectedTokens} raw=${after?.uncompactedRounds} " +
                    "docs=${after?.carriedDocs} images=${after?.carriedImages} " +
                    "tail=${after?.recentOriginalRounds} gaps=${after?.uncoveredRoundRanges?.size} " +
                    "usageCount=${inputCount.get()} outputCount=${outputCount.get()} " +
                    "summaryInput=${reportedInput.get().takeIf { inputCount.get() > 0 }} " +
                    "summaryOutput=${reportedOutput.get().takeIf { outputCount.get() > 0 }}")
            if (!stored) {
                showToast(if (locale == AppLocale.EN_US) "Summary not saved yet. Retrying local storage."
                    else "摘要尚未保存，正在重试写入。请检查设备存储空间")
            } else if (!isAuto) {
                when {
                    ok == finalTotal -> showToast(L10n.t("compactMemorySuccess", locale))
                    ok > 0 -> showToast(
                        L10n.t("compactMemoryPartial", locale)
                            .replace("{succeeded}", ok.toString())
                            .replace("{total}", finalTotal.toString())
                            .replace("{reason}", lastError.get() ?: "未完成")
                            .replace("{remaining}", (finalTotal - ok).toString())
                    )
                    else -> showToast(
                        L10n.t("compactMemoryFailedDetail", locale)
                            .replace("{reason}", lastError.get() ?: "请稍后再试")
                    )
                }
            }
        } catch (e: CancellationException) {
            logStore.record(AppLogLevel.INFO, "compaction.cancel", "run=$runId accepted=${succeededCount.get()} total=${totalCount.get()}")
            throw e
        } finally {
            val currentJob = compactionJobs[sessionId]
            if (currentJob == null || currentJob === kotlin.coroutines.coroutineContext[Job]) {
                _uiState.update { it.copy(compactingProgress = it.compactingProgress - sessionId) }
            }
            releaseKeepAlive()
        }
    }

    private suspend fun generateCompactionSummaryWithRetries(
        scene: com.rankchord.nuwa.nativeapp.service.CompactionScene,
        systemPrompt: String,
        target: CompactionTarget,
        circuitBroken: AtomicBoolean,
        compactionSecret: String,
    ): CompactionResponse {
        val userPrompt = ContextCompaction.buildCompactionUserPrompt(scene, target) { f ->
            attachmentStore.readTextForCompaction(f, ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE)
        }
        val q = ChatMessage(role = "user", content = userPrompt)
        for (attempt in 0 until 3) {
            if (circuitBroken.get()) throw AiStreamException("已停止本批整理")
            val response = CompactionResponse()
            try {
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
                aiClient.streamChat(params).collect { response.accept(it) }
                return response
            } catch (e: AiStreamException) {
                if (e.httpStatus == 401 || e.httpStatus == 402) circuitBroken.set(true)
                // A gateway timeout or partial stream may have already consumed a paid request.
                if (!response.shouldRetry(e, attempt)) throw e
                delay(if (attempt == 0) 2500L else 5000L)
            }
        }
        error("整理重试次数已用尽")
    }

    internal suspend fun memoryAttachmentOptions(session: ChatSession): List<MemoryAttachments.Option> =
        withContext(Dispatchers.IO) {
            MemoryAttachments.list(session) { attachmentStore.localFile(it)?.length() }
        }

    internal fun setMemoryAttachmentExcluded(sessionId: String, key: String, excluded: Boolean) {
        if (historyMutationBusy()) return
        if (streamingSessionId == sessionId || compactionJobs[sessionId]?.isActive == true) {
            showToast("请等待当前回复或整理结束后再修改")
            return
        }
        val session = _uiState.value.activeSession?.takeIf { it.id == sessionId && it.hasLoadedMessages } ?: return
        val next = MemoryAttachments.setExcluded(session, key, excluded, System.currentTimeMillis())
        if (next !== session) commitSessionUpdate(next)
    }

    fun updateCompactionSummary(sessionId: String, spanId: String, newSummary: String) {
        if (historyMutationBusy()) return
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
        if (historyMutationBusy()) return
        if (isCharacterSession(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, changed) = ContextCompaction.disableSpan(spanId, session.compactions)
        if (!changed) return
        commitSessionUpdate(session.copy(compactions = next, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryRestoredToast", _uiState.value.settings.locale))
    }

    fun disableAllCompactions(sessionId: String) {
        if (historyMutationBusy()) return
        if (isCharacterSession(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, count) = ContextCompaction.disableAllSpans(session.compactions)
        if (count <= 0) return
        commitSessionUpdate(session.copy(compactions = next, autoCompact = false, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryRestoreAllToastUndoHint", _uiState.value.settings.locale))
    }

    fun enableDisabledCompactions(sessionId: String) {
        if (historyMutationBusy()) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, count) = ContextCompaction.enableDisabledSpans(session.compactions)
        if (count <= 0) return
        stopCompaction(sessionId)
        commitSessionUpdate(session.copy(compactions = next, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryUndoRestoreToast", _uiState.value.settings.locale).replace("{count}", count.toString()))
    }

    fun setSessionAutoCompact(sessionId: String, enabled: Boolean) {
        if (historyMutationBusy()) return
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
        if (historyMutationBusy()) return
        if (enabled) updateSettings { it.copy(autoCompactEnabled = true) }
        else turnOffOrdinaryCompaction(restoreSpans = false)
    }

    fun disableAllCompactionsGlobally() = turnOffOrdinaryCompaction(restoreSpans = true)

    private fun turnOffOrdinaryCompaction(restoreSpans: Boolean) {
        if (historyMutationBusy() || !requireStudioBindings()) return
        val excluded = residentCharacterSessionIds()
        val now = System.currentTimeMillis()
        editCatalog(
            touches = { it !in excluded },
            change = {
                db.disableAllCompactions(restoreSpans, excluded, now) { ids ->
                    studioHistory.links(ids).values.asSequence()
                        .filter { it.mode == SessionRoleMode.CHARACTER_CHAT }
                        .mapTo(hashSetOf()) { it.sessionId }
                }
            },
        ) { count ->
            updateSettings { it.copy(autoCompactEnabled = false) }
            fun disabled(row: SessionSummary): SessionSummary =
                if (row.id !in excluded && row.autoCompact == true) row.copy(autoCompact = false) else row
            currentPage = currentPage.copy(rows = currentPage.rows.map(::disabled))
            projectHistory.rewrite(::disabled)
            searchRows = searchRows.map(::disabled)
            catalogById = catalogById.mapValues { disabled(it.value) }
            publishCatalogSummaries(currentPage.rows)
            _uiState.update { cur ->
                val active = cur.activeSession?.let {
                    if (it.id in excluded) it else it.withCompactionOff(restoreSpans, now)
                }
                cur.copy(
                    activeSession = active,
                    activeTimeline = active?.takeIf { it.hasLoadedMessages && it !== cur.activeSession }
                        ?.let { buildTimeline(it) } ?: cur.activeTimeline,
                )
            }
            showToast(when {
                !restoreSpans -> "已全局关闭普通对话的自动压缩"
                count == 0 -> "当前没有需要还原的压缩记忆"
                else -> "已关闭自动压缩并还原原文，共更新 $count 个对话"
            })
        }
    }

    /** Publish only after SQLite commits. Avoid racing a newer write to the same rows. */
    private fun <T> editCatalog(touches: (String) -> Boolean, change: () -> T, publish: (T) -> Unit) {
        if (historyMutationBusy()) return
        val state = _uiState.value
        if (!state.historyLoaded || state.historyLoadFailed || state.importingHistory ||
            loadSessionJob?.isActive == true || streamingSessionId?.let(touches) == true ||
            compactionJobs.any { (id, job) -> touches(id) && job.isActive }
        ) {
            showToast("请等待相关对话加载、生成、导入或压缩完成后重试")
            return
        }
        bulkEditing = true
        viewModelScope.launch {
            try {
                val result = persistence.runSerializedMutation {
                    check(!persistence.hasPendingOrFailedWrites()) { "仍有对话尚未保存" }
                    change()
                }
                publish(result)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "history.batch", ClientDiagnostics.failure(e))
                showToast("批量操作未完成，请检查对话和存储后重试")
            } finally {
                bulkEditing = false
            }
        }
    }

    fun buildHandoffText(sessionId: String): String? {
        val session = loadedSessionById(sessionId) ?: return null
        return ContextCompaction.buildHandoffPrompt(session.title, session.visibleMessages(), session.compactions)
    }

    fun handoffToNewChat(sessionId: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
        val prompt = buildHandoffText(sessionId) ?: return
        val binding = _creationStudioState.value.bindingsBySessionId[sessionId]
        val groupId = binding?.takeIf { it.mode == SessionRoleMode.CREATION_SESSION }?.groupId
        val draftKey = DraftReads.key(null, binding?.takeIf { groupId != null })
        if (!draftTextBySession[draftKey].isNullOrEmpty() || !draftFilesBySession[draftKey].isNullOrEmpty() ||
            draftReads.pending(draftKey) > 0
        ) {
            showToast("新对话已有未发送的草稿，请先保存或发送后再接力")
            return
        }
        if (groupId != null) {
            if (_creationStudioState.value.groupById(groupId) == null) {
                showToast("原项目不存在，未创建接力对话")
                return
            }
            startNewCreationSession(groupId)
        } else newChat(silentIfAlreadyNew = true)
        updateComposerText(prompt)
        showToast(L10n.t("handoffNewChatToast", _uiState.value.settings.locale))
    }

    // MARK: - Session Management & Drawer Search

    fun updateSearchQuery(query: String) {
        searchRefreshJob?.cancel()
        runHistorySearch(query, refresh = false)
    }

    /** Do not cancel a user's in-flight query when a background write finishes.
     * Coalesce rapid saves, then swap verified snippets without flashing an empty list. */
    private fun refreshVisibleSearch() {
        val query = _drawerState.value.searchQuery
        if (query.isBlank() || deletingHistory) return
        searchRefreshJob?.cancel()
        val current = searchJob
        searchRefreshJob = viewModelScope.launch {
            delay(120)
            current?.join()
            if (!deletingHistory && _drawerState.value.searchQuery == query) {
                runHistorySearch(query, refresh = true)
            }
        }
    }

    private fun runHistorySearch(query: String, refresh: Boolean) {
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
        if (!refresh) {
            searchMatchedIdsCache = null
            searchHitsCache = emptyMap()
        }
        // Show matching resident titles until the cross-page full-text search completes.
        scheduleDrawerSnapshotRebuild(
            summaries = catalogSummaries,
            query = query,
            matchedIds = searchMatchedIdsCache,
            locale = locale,
            isSearching = true,
            searchHits = searchHitsCache,
        )
        val signal = CancellationSignal()
        activeSearchSignal = signal
        searchJob = viewModelScope.launch {
            if (!refresh) delay(120)
            val results = try {
                withContext(searchQueryDispatcher) {
                    fun linked(matches: HistoryMatches): HistoryMatches {
                        signal.throwIfCanceled()
                        val links = studioHistory.links(matches.rows.map { it.id })
                        return if (links.isEmpty()) matches else matches.copy(bindings = links)
                    }
                    linked(historySearch.find(trimmed, signal, _uiState.value.activeSession, catalogById) { first ->
                        // This callback runs before a legacy title scan. A delayed callback
                        // cannot replace the final result, a new query or a deletion.
                        val visible = linked(first)
                        viewModelScope.launch {
                            if (activeSearchSignal === signal && !signal.isCanceled && _drawerState.value.isSearching) {
                                publishSearch(visible, searching = true)
                            }
                        }
                    })
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                if (!signal.isCanceled) {
                    logStore.record(AppLogLevel.ERROR, "history.search", ClientDiagnostics.failure(error))
                    showToast("搜索暂时不可用，请稍后重试")
                }
                HistoryMatches(notice = HistorySearchNotice.INDEX_UNAVAILABLE)
            }
            if (signal.isCanceled || _drawerState.value.searchQuery.trim() != trimmed) return@launch
            activeSearchSignal = null
            publishSearch(results, searching = false)
        }
    }

    private fun retainLinks(bindings: Map<String, SessionCreationBinding>) {
        if (bindings.isNotEmpty()) _creationStudioState.update { cur ->
            cur.copy(bindingsBySessionId = cur.bindingsBySessionId + bindings + newBindings)
        }
    }

    private fun publishSearch(results: HistoryMatches, searching: Boolean) {
        searchRows = results.rows
        retainLinks(results.bindings)
        rebuildCatalogIndex(catalogSummaries)
        searchMatchedIdsCache = results.hits.keys
        searchHitsCache = results.hits
        scheduleDrawerSnapshotRebuild(
            summaries = catalogSummaries,
            query = _drawerState.value.searchQuery,
            matchedIds = results.hits.keys,
            locale = _uiState.value.settings.locale,
            isSearching = searching,
            searchHits = results.hits,
            searchNotice = results.notice,
        )
    }

    private fun enqueueSearchIndexUpdate(session: ChatSession, ticket: Long) {
        val generation = searchIndex.writeGeneration
        viewModelScope.launch(searchWriteDispatcher) {
            try {
                historyIndexer.indexCommitted(listOf(session), mapOf(session.id to ticket), generation)
                if (_drawerState.value.searchQuery.isNotBlank()) {
                    viewModelScope.launch { if (generation == searchIndex.writeGeneration) refreshVisibleSearch() }
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                logStore.record(AppLogLevel.ERROR, "history.index", ClientDiagnostics.failure(error))
            }
        }
    }

    private fun triggerSearchIndexBackfill(afterImport: Boolean = false) {
        searchBackfillJob?.cancel()
        searchBackfillJob = viewModelScope.launch(searchWriteDispatcher) {
            try {
                if (afterImport) searchIndex.fenceImportWriters()
                // Invalidating an import also invalidates previously scheduled writers.
                val generation = searchIndex.writeGeneration
                delay(600L)
                val covered = searchIndex.covers(db.searchJournal.identity)
                if (!covered) checkCatalogIntegrity(generation)
                historyIndexer.backfill(
                    generation, busy = { _uiState.value.isGenerating },
                    onProgress = { complete ->
                        viewModelScope.launch {
                            val drawer = _drawerState.value
                            if (generation == searchIndex.writeGeneration && drawer.searchQuery.isNotBlank() &&
                                (complete || !drawer.isSearching && drawer.searchHitsBySessionId.isEmpty())
                            ) refreshVisibleSearch()
                        }
                    },
                )
                // Count mismatches are fixed by prepareCatalog. Defer the more expensive
                // equal-count audit until after a user's first search and page navigation.
                if (covered) {
                    delay(30_000)
                    while (_drawerState.value.isSearching || _uiState.value.isGenerating) delay(1_000)
                    checkCatalogIntegrity(generation)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "history.backfill", ClientDiagnostics.failure(e))
            }
        }
    }

    private suspend fun checkCatalogIntegrity(generation: Long) {
        if (!db.reconcileCatalog()) return
        val count = db.catalog.count()
        val page = studioHistory.ordinary()
        withContext(Dispatchers.Main) {
            if (generation == searchIndex.writeGeneration && !persistence.hasPendingOrFailedWrites()) {
                acceptPage(page, count)
                _uiState.update { it.copy(sessionCount = count) }
            }
        }
    }

    fun togglePin(id: String) {
        if (historyMutationBusy()) return
        val target = loadedSessionById(id) ?: catalogById[id]?.toMetadataSession() ?: return
        val nextPinned = !target.isPinned
        val updated = target.copy(isPinned = nextPinned, pinnedAt = if (nextPinned) System.currentTimeMillis() else null)
        commitSessionUpdate(updated, metadataOnly = true)
    }

    fun setSessionsPinned(ids: Set<String>, pinned: Boolean) {
        if (historyMutationBusy()) return
        val now = System.currentTimeMillis()
        if (ids.isEmpty()) return
        editCatalog(
            touches = ids::contains,
            change = {
                val changed = db.catalog.find(ids).filter { it.isPinned != pinned }
                    .map { it.copy(isPinned = pinned, pinnedAt = if (pinned) now else null) }
                    .associateBy { it.id }
                db.saveSessionsBatch(changed.values.map { it.toMetadataSession() }, updateLegacySearchIndex = false)
                changed
            },
        ) { changed ->
            if (changed.isEmpty()) return@editCatalog
            catalogById = catalogById.mapValues { (id, row) -> changed[id] ?: row }
            projectHistory.rewrite { changed[it.id] ?: it }
            searchRows = searchRows.map { changed[it.id] ?: it }
            currentPage = currentPage.copy(rows = sortSummaries(currentPage.rows.map { changed[it.id] ?: it }))
            publishCatalogSummaries(currentPage.rows)
            // Re-seek the first page after the order key changes, including cross-page selections.
            viewModelScope.launch { yield(); loadHistoryPage(null) }
            _uiState.update { cur ->
                val active = cur.activeSession ?: return@update cur
                val metadata = changed[active.id] ?: return@update cur
                cur.copy(activeSession = active.applyMetadataFrom(metadata.toMetadataSession()))
            }
        }
    }

    fun renameSession(id: String, newTitle: String) {
        if (historyMutationBusy()) return
        val clean = newTitle.trim()
        if (clean.isEmpty()) return
        val target = loadedSessionById(id) ?: catalogById[id]?.toMetadataSession() ?: return
        manuallyRenamedSessions.add(id)
        commitSessionUpdate(target.copy(title = clean, updatedAt = System.currentTimeMillis()), metadataOnly = true)
    }

    fun branchSession(id: String) {
        if (historyMutationBusy()) return
        cancelCharacterOpen()
        if (!studioBindingsReady) {
            showToast("正在读取项目设置，请稍后创建分支")
            loadCreationStudioStateAsync()
            return
        }
        if (isCharacterSession(id)) return
        viewModelScope.launch {
            val locale = _uiState.value.settings.locale
            val source = loadFullSession(id)
            if (historyMutationBusy() || id !in catalogById) return@launch
            if (source == null) {
                showToast(L10n.t("sessionBranchFailedToast", locale))
                return@launch
            }
            val live = _liveReply.value
            val prepared = if (_uiState.value.isGenerating && streamingSessionId == id && live != null) {
                source.copy(messages = source.messages.map { if (it.id == live.id) live else it })
            } else source
            val prefix = makeUniqueBranchTitle(
                prepared.title, emptySet(), L10n.t("untitledChat", locale), L10n.t("sessionBranchSuffix", locale),
            )
            val candidates = withContext(Dispatchers.IO) { db.catalog.branchTitles(prefix) }
            if (historyMutationBusy() || id !in catalogById) return@launch
            val existingTitles = catalogById.values.mapTo(candidates.toMutableSet()) { it.title }
            val branched = prepared.clonedAsBranch(
                existingTitles = existingTitles,
                untitledFallback = L10n.t("untitledChat", locale),
                branchSuffix = L10n.t("sessionBranchSuffix", locale),
            )
            saveCurrentDraftToMemory()
            val inherited = _creationStudioState.value.bindingsBySessionId[id]
                ?.copy(sessionId = branched.id, createdAt = branched.createdAt)
            if (inherited != null) newBindings[branched.id] = inherited
            _creationStudioState.update { current ->
                current.copy(
                    pendingNewSessionBinding = null,
                    bindingsBySessionId = if (inherited == null) current.bindingsBySessionId
                        else current.bindingsBySessionId + (branched.id to inherited),
                )
            }
            restoreDraft(branched.id)
            commitSessionUpdate(branched, insertIfNew = true, makeActive = true)
            if (persistence.confirmStored(branched.id)) {
                showToast(L10n.t("sessionBranchedToast", locale).replace("{title}", branched.title))
            } else if (branched.id in catalogById) showToast("分支尚未保存，正在重试写入")
        }
    }

    fun deleteSession(id: String) = deleteSessions(setOf(id))

    fun deleteSessions(ids: Set<String>) {
        if (ids.isNotEmpty()) deleteHistory(ids.toSet(), clearAll = false)
    }

    fun clearAllSessions() = deleteHistory(emptySet(), clearAll = true)

    private fun recoverHistoryCleanup() {
        HistoryCleanup.recover(db, knowledgeDb, attachmentStore, searchIndex)
        SessionBindingJournal.recover(db, knowledgeDb)
    }

    private fun watchedHistoryIds(): Set<String> = buildSet {
        addAll(catalogById.keys)
        addAll(draftTextBySession.keys)
        addAll(draftFilesBySession.keys)
        addAll(draftReads.activeKeys())
        addAll(lastAutoExtractMsgCount.keys)
        addAll(sessionsRequiring1M)
        addAll(manuallyRenamedSessions)
        addAll(contextDiagnostics.sessionIds())
        addAll(streamingSessions.keys)
        addAll(compactionJobs.keys)
        addAll(autoExtractionJobs.keys)
        for (records in _creationStudioState.value.invocationsByMessageId.values) {
            records.forEach { add(it.sessionId) }
        }
    }

    private fun deleteHistory(residentIds: Set<String>, clearAll: Boolean, characterId: String? = null) {
        if (historyMutationBusy()) return
        if (_uiState.value.importingHistory) {
            showToast("导入完成后才能删除对话")
            return
        }
        if (clearAll || streamingSessionId in residentIds) stopGenerating()
        if (clearAll || _uiState.value.activeSessionId in residentIds) speechService.stopSpeaking()
        deletingHistory = true
        cancelCharacterOpen()
        projectHistory.invalidate()
        historyEpoch++
        val watched = if (characterId != null) watchedHistoryIds() + residentIds else emptySet()
        val targets = if (clearAll) compactionJobs.keys + autoExtractionJobs.keys else residentIds
        targets.forEach { id ->
            compactionJobs.remove(id)?.cancel()
            autoExtractionJobs.remove(id)?.cancel()
        }
        searchBackfillJob?.cancel()
        searchRefreshJob?.cancel()
        pageJob?.cancel()
        activeSearchSignal?.cancel()
        searchJob?.cancel()
        deleteJob = viewModelScope.launch {
            try {
                val (cleanup, removed, ids) = persistence.runSerializedMutation {
                    val result = when {
                        clearAll -> {
                            db.clearAll(knowledgeDb, attachmentStore.storedFileNames())
                            persistence.markAllDeleted()
                            newBindings.clear()
                            ChatDatabase.HistoryDeletion(0, emptySet())
                        }
                        characterId != null -> {
                            recoverHistoryCleanup()
                            val staged = newBindings.values.asSequence().filter {
                                it.mode == SessionRoleMode.CHARACTER_CHAT && it.characterId == characterId
                            }.mapTo(hashSetOf()) { it.sessionId }
                            db.deleteCharacterHistory(knowledgeDb, characterId, staged, watched + persistence.pendingSessionIds())
                        }
                        else -> ChatDatabase.HistoryDeletion(db.deleteSessions(residentIds), residentIds)
                    }
                    if (!clearAll) {
                        persistence.markDeleted(result.affectedIds)
                        result.affectedIds.forEach { newBindings.remove(it) }
                    }
                    Triple(runCatching { recoverHistoryCleanup() }, result.deletedCount, result.affectedIds)
                }
                contextDiagnostics.forget(if (clearAll) null else ids)
                // The catalog reflects the committed primary transaction, even when a
                // secondary store still needs recovery. Never acknowledge a failed DELETE.
                if (clearAll) {
                    draftTextBySession.clear()
                    draftFilesBySession.clear()
                    draftReads.clear()
                    lastAutoExtractMsgCount.clear()
                    sessionsRequiring1M.clear()
                    streamingSessions.clear()
                    manuallyRenamedSessions.clear()
                    prefs.saveRejectedHistoryImageIds(emptyList())
                } else for (id in ids) {
                    draftTextBySession.remove(id)
                    draftFilesBySession.remove(id)
                    draftReads.clear(id)
                    lastAutoExtractMsgCount.remove(id)
                    sessionsRequiring1M.remove(id)
                    streamingSessions.remove(id)
                    manuallyRenamedSessions.remove(id)
                }
                searchMatchedIdsCache = null
                searchHitsCache = emptyMap()
                // Keep a pending load alive until deletion commits. A rolled back delete
                // must still finish loading its original conversation.
                val clearedActive = clearAll || _uiState.value.activeSessionId in ids
                if (clearedActive) loadSessionJob?.cancel()
                searchRows = emptyList()
                projectHistory.remove(ids, clearAll)
                catalogById = if (clearAll) emptyMap() else catalogById - ids
                currentPage = if (clearAll) CatalogPage.EMPTY else currentPage.copy(
                    rows = currentPage.rows.filterNot { it.id in ids },
                )
                permanentCount = if (clearAll) 0 else (permanentCount - removed).coerceAtLeast(0)
                val droppedPending = characterId != null &&
                    _creationStudioState.value.pendingNewSessionBinding?.characterId == characterId
                if (characterId != null) {
                    val key = DraftReads.key(null, SessionCreationBinding(NEW_CHAT_DRAFT_KEY,
                        SessionRoleMode.CHARACTER_CHAT, characterId = characterId))
                    draftReads.clear(key)
                    draftTextBySession.remove(key)
                    draftFilesBySession.remove(key)
                }
                if (clearedActive || droppedPending) restoreDraft(NEW_CHAT_DRAFT_KEY)
                acceptPage(
                    currentPage, permanentCount,
                    activeIdOverride = if (clearedActive) null else _drawerState.value.activeSessionId,
                    updateActiveId = clearedActive,
                )
                _uiState.update { cur ->
                    val next = if (clearedActive) cur.withoutActiveSession() else cur
                    next.copy(
                        sessionCount = permanentCount,
                        compactingProgress = if (clearAll) emptyMap() else cur.compactingProgress - ids,
                    )
                }
                _creationStudioState.update { cur ->
                    cur.copy(
                        pendingNewSessionBinding = if (clearAll || droppedPending) null else cur.pendingNewSessionBinding,
                        bindingsBySessionId = if (clearAll) emptyMap() else cur.bindingsBySessionId - ids,
                        characters = if (characterId == null) cur.characters else cur.characters.filterNot { it.id == characterId },
                        creationGroups = if (characterId == null) cur.creationGroups else cur.creationGroups.map {
                            it.afterCardRemoval(setOf(characterId))
                        },
                        invocationsByMessageId = if (clearAll) emptyMap() else cur.invocationsByMessageId
                            .filterValues { records -> records.none { it.sessionId in ids } },
                    )
                }
                if (cleanup.isFailure) {
                    logStore.record(AppLogLevel.ERROR, "history.cleanup", "deferred")
                    showToast("对话已删除，关联数据尚未清理完，重启时将重试")
                } else if (clearAll) showToast("已清空所有历史对话")
                else if (characterId != null) showToast("已删除角色卡、记忆和专属单聊")
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "history.delete", ClientDiagnostics.failure(e))
                showToast("未完成删除，请检查存储后重试")
            } finally {
                deletingHistory = false
                if (!studioBindingsReady) loadCreationStudioStateAsync()
                if (!clearAll || permanentCount > 0) {
                    loadHistoryPage(null)
                    projectHistory.refresh()
                }
                if (permanentCount > 0) triggerSearchIndexBackfill()
                updateSearchQuery(_drawerState.value.searchQuery)
            }
        }
    }

    // MARK: - Import / Export / Migration / Share Links / Incoming Files

    /** Reserve the import before any provider IO. A rejected read keeps its pending input. */
    private fun startHistoryImport(
        pending: HistoryInputCache.Copy? = null,
        perform: suspend () -> Unit,
    ): Boolean {
        if (historyMutationBusy()) return false
        if (_uiState.value.importingHistory) {
            showToast("已有导入任务，请稍后再试")
            return false
        }
        _uiState.update { it.copy(importingHistory = true, importProgress = ImportProgress("reading")) }
        viewModelScope.launch {
            try {
                prepareHistoryImport()
                perform()
            } catch (e: CancellationException) {
                throw e
            } catch (e: com.rankchord.nuwa.nativeapp.service.ArchiveImportUserException) {
                logStore.record(AppLogLevel.ERROR, "import.file", ClientDiagnostics.failure(e))
                showToast(e.userMessage)
            } catch (e: Exception) {
                val raw = e.message ?: "import failed"
                logStore.record(AppLogLevel.ERROR, "import.file", ClientDiagnostics.failure(e))
                val friendly = if (raw.contains("zip", ignoreCase = true) || raw.contains("END header", ignoreCase = true)) {
                    "该导出压缩包不完整或已损坏，无法解析。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。"
                } else {
                    raw.ifBlank { "导入失败，请确认文件为 DeepSeek / Nuwa 导出包" }
                }
                showToast(friendly)
            } finally {
                _uiState.update { it.copy(importingHistory = false, importProgress = null) }
            }
        }.invokeOnCompletion { pending?.close() }
        return true
    }

    private suspend fun copyHistoryInput(uri: Uri): HistoryInputCache.Copy =
        HistoryInputCache.copy(appContext.cacheDir) { appContext.contentResolver.openInputStream(uri) }

    fun importFromUri(uri: Uri) {
        startHistoryImport {
            copyHistoryInput(uri).use { importHistoryFile(it.file) }
        }
    }

    fun importPendingMigration(returnedPath: String?) {
        startHistoryImport {
            val file = withContext(Dispatchers.IO) {
                PendingMigrationStore.current(appContext, returnedPath)
            }
            checkNotNull(file) { "迁移包已更新或无法读取，请重新打开一键迁移" }
            importHistoryFile(file)
            updateSettings { it.copy(oneClickMigrationUsed = true, migrationPromptHandled = true) }
            withContext(Dispatchers.IO) {
                PendingMigrationStore.acknowledge(appContext, file)
            }
        }
    }

    private suspend fun importHistoryFile(file: File) {
        val studioPayload = withContext(Dispatchers.IO) {
            if (HistoryJsonStream.isStudioPackage(file)) {
                StudioPackageCodec.importProjectOrWorldbookJson(file.readText(Charsets.UTF_8))
            } else null
        }
        if (studioPayload != null) {
            val (chars, groups, loreMap) = writeStudio {
                importStudioPackage(studioPayload)
                readStudioSnapshot()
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
            return
        }

        withContext(Dispatchers.IO) {
            HistoryImportSource.withFile(file, appContext.cacheDir, attachmentStore, { sessions, files ->
                _uiState.update { it.copy(importProgress = ImportProgress("reading", sessions, files)) }
            }) { source ->
                withContext(Dispatchers.Main.immediate) { commitImportedSessions(source) }
            }
        }
    }

    fun importFromShareLink(rawInput: String, onFinished: (Boolean, String?) -> Unit) {
        if (historyMutationBusy()) return
        if (_uiState.value.importingHistory) return
        _uiState.update { it.copy(importingHistory = true, shareImportStage = "正在解析链接...") }
        viewModelScope.launch {
            try {
                prepareHistoryImport()
                DeepSeekArchiveCodec.withShareInput(rawInput, appContext.cacheDir, attachmentStore, { stage ->
                    _uiState.update { it.copy(shareImportStage = stage) }
                }) { source ->
                    withContext(Dispatchers.Main.immediate) { commitImportedSessions(source) }
                }
                onFinished(true, null)
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "import.link", ClientDiagnostics.failure(e))
                onFinished(false, e.message ?: "通过链接导入失败")
            } finally {
                _uiState.update { it.copy(importingHistory = false, shareImportStage = null, importProgress = null) }
            }
        }
    }

    private var pendingInput: HistoryInputCache.Copy? = null
    private var incomingRead: Job? = null
    private var receivedInitialIntent = false

    /** Activity recreation shares this ViewModel. A new process can still accept the original URI. */
    fun handleIncomingExternalUri(uri: Uri, initial: Boolean = false) {
        if (initial && receivedInitialIntent) return
        receivedInitialIntent = true
        incomingRead?.cancel()
        incomingRead = viewModelScope.launch {
            var input: HistoryInputCache.Copy? = null
            try {
                val (name, mime) = withContext(Dispatchers.IO) {
                    val cr = appContext.contentResolver
                    val display = cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                        if (c.moveToFirst()) c.getString(0)?.takeIf { it.isNotBlank() } else null
                    } ?: uri.lastPathSegment?.substringAfterLast('/') ?: "shared_file"
                    display to (cr.getType(uri) ?: AttachmentStore.mimeFromExtension(display))
                }
                val lower = name.lowercase()
                if (lower.endsWith(".zip") || lower.endsWith(".json") || lower.endsWith(".nuwa") ||
                    mime.contains("zip") || mime.contains("json")
                ) {
                    val copy = copyHistoryInput(uri)
                    input = copy
                    val request = withContext(Dispatchers.IO) {
                        val (sessions, entries) = DeepSeekArchiveCodec.detectArchiveSessionsCount(copy.file)
                        IncomingFileRequest(
                            fileName = name, fileSize = copy.file.length(), mimeType = mime,
                            detectedBackupSessions = sessions, detectedZipEntryCount = entries,
                        )
                    }
                    val previous = pendingInput
                    pendingInput = copy
                    input = null
                    _uiState.update { it.copy(pendingIncomingFile = request) }
                    previous?.close()
                } else {
                    addAttachmentsFromUris(listOf(uri))
                    showToast("已添加到当前对话输入框")
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showToast(e.message ?: "处理外部文件失败")
            } finally {
                input?.close()
            }
        }
    }

    private fun detachPendingInput() {
        pendingInput = null
        _uiState.update { it.copy(pendingIncomingFile = null) }
    }

    fun dismissPendingIncomingFile() {
        pendingInput?.close()
        detachPendingInput()
    }

    fun acceptPendingIncomingAsImport() {
        val input = pendingInput ?: return
        if (startHistoryImport(input) { importHistoryFile(input.file) }) detachPendingInput()
    }

    fun acceptPendingIncomingAsChatAttachment() {
        if (historyMutationBusy()) return
        val req = _uiState.value.pendingIncomingFile ?: return
        val input = pendingInput ?: return
        val file = input.file
        val zip = req.fileName.endsWith(".zip", ignoreCase = true) || req.mimeType.contains("zip")
        val draft = _composerDraft.value
        val capacity = if (zip) minOf(15, AttachmentStore.MAX_COUNT - draft.attachments.size - draft.pendingReads) else 1
        val accepted = readDraftFiles(capacity, onFinished = input::close) { settings ->
            if (zip) attachmentStore.unpackZipToAttachments(file, maxCount = capacity, settings = settings)
            else file.inputStream().use {
                listOf(attachmentStore.importStream(it, req.fileName, req.mimeType, file.length(), settings))
            }
        }
        if (accepted) detachPendingInput()
    }

    private fun historyMutationBusy(): Boolean {
        val state = _uiState.value
        if (state.historyLoadFailed) {
            showToast("暂时无法读取对话记录，请保留应用数据并重新打开 Nuwa")
            return true
        }
        if (!deletingHistory && !bulkEditing && state.importProgress?.stage != "saving") return false
        showToast("正在保存历史记录，请稍后再试")
        return true
    }

    private suspend fun prepareHistoryImport() {
        // Imported images can reuse content-addressed file names. Complete a pending clear
        // before opening the archive or creating a new reference to any such original.
        if (!_uiState.value.historyLoaded) initialCatalogLoad?.join()
        val state = _uiState.value
        check(state.historyLoaded && !state.historyLoadFailed) { "历史目录读取失败，原记录已保留，请重试" }
        persistence.runSerializedMutation { recoverHistoryCleanup() }
    }

    private suspend fun commitImportedSessions(source: HistoryImportSource) {
        require(source.count > 0) { "未发现可导入的对话" }
        check(!_uiState.value.isGenerating && compactionJobs.values.none { it.isActive } &&
            loadSessionJob?.isActive != true) { "请等待对话加载、生成或压缩结束后再导入" }
        _uiState.update { it.copy(importProgress = ImportProgress("saving", source.count, 0)) }
        val activeSnap = _uiState.value.activeSession
        val activeId = _uiState.value.activeSessionId
        pageJob?.cancel()
        val revision = catalogChange
        val residentIds = projectHistory.rows.mapTo(hashSetOf()) { it.id } +
            searchRows.map { it.id } + listOfNotNull(activeId)
        val jobContext = kotlin.coroutines.coroutineContext
        projectHistory.invalidate()
        cancelCharacterOpen()
        val (merge, loadedPage, total, updatedActiveTimeline, focusLinks) = persistence.runSerializedMutation {
            recoverHistoryCleanup()
            check(!persistence.hasPendingOrFailedWrites()) { "仍有未保存的对话，请先完成保存再导入" }
            val committed = HistoryImportWriter(db, knowledgeDb).write(source, activeSnap, residentIds, checkCurrent = {
                jobContext.ensureActive()
                check(catalogChange == revision && !persistence.hasPendingOrFailedWrites()) {
                    "导入期间对话发生变化，已取消合并，请重试"
                }
            }) { result ->
                val nextTl = result.active?.let { buildTimeline(it, prewarmInitialWindow = true) }
                val first = studioHistory.importPreview { jobContext.ensureActive() }
                val links = studioHistory.links(listOfNotNull(result.outcome.focusSessionId))
                ImportCommitBundle(result, first, db.catalog.count(), nextTl, links)
            }
            // A failed second WAL leaves the exact IDs durably hidden. The primary
            // import already succeeded and must not be reported as rolled back.
            runCatching { recoverHistoryCleanup() }.onFailure {
                logStore.record(AppLogLevel.ERROR, "import.detach", ClientDiagnostics.failure(it))
            }
            committed
        }
        val updatedActiveSession = merge.active
        val changed = merge.summaries
        projectHistory.rewrite { changed[it.id] ?: it }
        searchRows = searchRows.map { changed[it.id] ?: it }
        val focusId = merge.outcome.focusSessionId
        catalogById = catalogById + listOfNotNull(focusId, activeId).mapNotNull { id ->
            changed[id]?.let { id to it }
        }
        // Keep the incoming focus even if the project is folded and outside every loaded page.
        acceptPage(loadedPage, total, activeIdOverride = focusId)
        _uiState.update { cur ->
            cur.copy(
                sessionCount = total,
                activeSession = updatedActiveSession?.takeIf { it.id == cur.activeSessionId } ?: cur.activeSession,
                activeTimeline = updatedActiveTimeline?.takeIf { activeId == cur.activeSessionId } ?: cur.activeTimeline,
                importProgress = null,
                showMigrationPrompt = false,
            )
        }
        retainLinks(focusLinks.filterKeys { it == focusId })
        if (merge.outcome.totalChanged > 0) contextDiagnostics.forget()
        val o = merge.outcome
        val parts = mutableListOf<String>()
        if (o.addedCount > 0) parts.add("新增 ${o.addedCount}")
        if (o.updatedCount > 0) parts.add("更新 ${o.updatedCount}")
        if (o.branchedCount > 0) parts.add("分叉保留 ${o.branchedCount}")
        if (o.skippedCount > 0) parts.add("跳过已有 ${o.skippedCount}")
        val baseMsg = "导入完成：" + parts.joinToString("，").ifEmpty { "已是最新" }
        showToast(source.note?.let { "$baseMsg（$it）" } ?: baseMsg)
        if (o.focusSessionId != null && o.totalChanged > 0 && _uiState.value.activeSessionId == activeId) {
            selectSession(o.focusSessionId)
        }
        projectHistory.refresh()
        triggerSearchIndexBackfill(afterImport = o.totalChanged > 0)
        if (_drawerState.value.searchQuery.isNotBlank()) updateSearchQuery(_drawerState.value.searchQuery)
    }

    private fun writeFileAtomically(target: File, writeBlock: (java.io.OutputStream) -> Unit) {
        val parent = target.parentFile
        if (parent != null && !parent.exists()) parent.mkdirs()
        val tmp = File(parent ?: appContext.cacheDir, "${target.name}.${System.nanoTime()}.tmp")
        try {
            FileOutputStream(tmp).use { fos ->
                writeBlock(object : java.io.FilterOutputStream(fos) {
                    override fun write(bytes: ByteArray, offset: Int, length: Int) = out.write(bytes, offset, length)
                    override fun close() = flush()
                })
                fos.flush()
                fos.fd.sync()
            }
            android.system.Os.rename(tmp.absolutePath, target.absolutePath)
        } catch (t: Throwable) {
            runCatching { tmp.delete() }
            throw t
        }
    }

    suspend fun exportSessionsToTempZip(sessionIds: Set<String>? = null): Pair<String, File> = withContext(Dispatchers.IO) {
        val exportContext = kotlin.coroutines.coroutineContext
        val revision = persistence.runSerializedRead {
            check(!persistence.hasPendingOrFailedWrites()) { "仍有未保存的对话，请先完成保存再导出" }
            catalogChange
        }
        fun checkSource() {
            exportContext.ensureActive()
            check(catalogChange == revision && !persistence.hasPendingOrFailedWrites() &&
                _uiState.value.importProgress?.stage != "saving") { "导出期间历史记录发生变化，请重试" }
        }
        val active = _uiState.value.activeSession
        val selected = sessionIds?.let { sortSummaries(db.catalog.find(it)) }
        val count = selected?.size ?: db.catalog.count()
        if (count == 0) throw IllegalStateException("暂无可导出的对话")
        val targets = (selected?.asSequence() ?: db.catalog.allById()).map { s ->
            if (active != null && active.id == s.id && active.hasLoadedMessages) active else s.toMetadataSession()
        }
        val fileName = if (count == 1) {
            DeepSeekArchiveCodec.singleSessionFileName(targets.first().title)
        } else {
            DeepSeekArchiveCodec.defaultExportFileName()
        }
        val dir = File(appContext.cacheDir, "exports").apply { mkdirs() }
        val outFile = File(dir, fileName)
        val summary = ArchiveOutput.publish(outFile, ::checkSource) { fos ->
            val source = db.exportSessions(targets, persistence::peekLatestSession).onEachIndexed { index, _ ->
                if (index % 128 == 0) checkSource()
            }
            DeepSeekArchiveCodec.exportSessionsToZipStream(
                output = fos,
                sessions = source.asIterable(),
                attachmentStore = attachmentStore,
                cacheDirectory = appContext.cacheDir,
            ).also { result ->
                check(result.exportedSessions + result.skippedSessions == count) { "导出期间对话数量变化，请重试" }
            }
        }
        if (summary.skippedSessions > 0 || summary.skippedAttachments > 0) {
            withContext(Dispatchers.Main) {
                showToast("已导出 ${summary.exportedSessions} 条对话，跳过 ${summary.skippedSessions} 条异常记录、${summary.skippedAttachments} 个附件")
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
            val exportContext = kotlin.coroutines.coroutineContext
            ArchiveOutput.publish(f, { exportContext.ensureActive() }) { fos ->
                DeepSeekArchiveCodec.exportSessionsToZipStream(
                    fos, listOf(subset), attachmentStore, cacheDirectory = appContext.cacheDir,
                )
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

    // MARK: - Auth, Account, Balance & Updates

    fun completeRankChordLogin(auth: RankChordAuthResult) {
        val wasConfigured = _uiState.value.settings.hasActiveCredential
        val ok = accounts.update(setOf(AuthMode.RANKAI_FREE)) {
            val sameUser = it.rcUser?.id == auth.user.id
            it.copy(
                authMode = AuthMode.RANKAI_FREE,
                rcAccessToken = auth.accessToken,
                rcRefreshToken = auth.refreshToken,
                rcAccessExpiresAtSec = auth.expiresAtSec,
                rcSessionId = auth.sessionId,
                rcUser = auth.user,
                rcRankaiApiKey = if (sameUser) it.rcRankaiApiKey else "",
                rcRankaiKeyId = if (sameUser) it.rcRankaiKeyId else "",
                rcDailyQuotaMode = if (sameUser) it.rcDailyQuotaMode else "unlimited",
                cachedBalance = null,
                legacyFreeNoticeDismissed = true,
            )
        }
        if (!ok) return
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

    fun logoutRankChordAccount() {
        val s = _uiState.value.settings
        if (!accounts.signOutRankChord()) return
        showToast(L10n.t("rcAccountLogoutSuccess", s.locale))
        viewModelScope.launch {
            accountService.logout(s.rcAccessToken, s.rcRefreshToken, s.rcRankaiApiKey)
        }
    }

    suspend fun exchangeRankAIManagedKey(force: Boolean): String {
        val request = accounts.beginRankRequest()
        val res = accountService.exchangeManagedRankAIKey(
            settingsProvider = request::settings,
            onRefreshed = request::refreshed,
            onAuthInvalid = request::invalid,
            force = force,
        )
        if (res != null) {
            val accepted = request.updateIfActive {
                it.copy(
                    rcRankaiApiKey = res.apiKey,
                    rcRankaiKeyId = res.keyId,
                    rcDailyQuotaMode = res.dailyQuotaMode,
                )
            }
            if (accepted) return res.apiKey
        }
        return request.settings().rcRankaiApiKey.ifBlank { NuwaDefaults.RANKAI_FALLBACK_KEY }
    }

    suspend fun maybeRunDailyCheckin(forceToast: Boolean = false): Boolean {
        val request = accounts.beginRankRequest()
        val s = request.settings()
        val userId = s.rcUser?.id ?: return false
        if (!s.hasPersonalRankAIKey) return false
        val today = RankChordAccountService.beijingDateString()
        if (!forceToast && prefs.getLastCheckinDate(userId) == today) return false
        val res = accountService.performDailyCheckin(s.rcRankaiApiKey) ?: return false
        if (s.rcRankaiApiKey != request.settings().rcRankaiApiKey) return false
        if (res.mode.isNotBlank()) {
            if (!request.updateIfActive { it.copy(rcDailyQuotaMode = res.mode) }) return false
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

    fun completeDeepSeekPlatformLogin(token: String, label: String): Boolean {
        val wasConfigured = _uiState.value.settings.hasActiveCredential
        val saved = accounts.update(setOf(AuthMode.DEEPSEEK_ACCOUNT)) {
            it.copy(
                authMode = AuthMode.DEEPSEEK_ACCOUNT,
                dshToken = token,
                cachedBalance = null,
                dshAccountLabel = label.ifBlank { "DeepSeek API 账号" },
            )
        }
        if (!saved) return false
        _uiState.update {
            it.copy(showMigrationPrompt = !wasConfigured && !it.settings.migrationPromptHandled && it.sessionCount == 0)
        }
        showToast("已登录 DeepSeek API 账号")
        viewModelScope.launch { refreshBalance(force = true) }
        return true
    }

    fun logoutDeepSeekAccount() {
        val oldToken = _uiState.value.settings.dshToken
        val saved = accounts.update(setOf(AuthMode.DEEPSEEK_ACCOUNT)) { cur ->
            val nextMode = when {
                cur.authMode != AuthMode.DEEPSEEK_ACCOUNT -> cur.authMode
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
        if (!saved) return
        showToast("已退出 DeepSeek API 账号")
        viewModelScope.launch { accountService.logoutDeepSeekPlatform(oldToken) }
    }

    suspend fun saveAndVerifyApiKey(protocol: ApiProtocol, baseUrl: String, model: String, apiKey: String) {
        val verification = accounts.beginApiVerification()
        aiClient.verifyApiKey(protocol, baseUrl, apiKey)
        val wasConfigured = _uiState.value.settings.hasActiveCredential
        val saved = verification.apply {
            it.copy(
                authMode = AuthMode.API_KEY,
                apiProtocol = protocol,
                apiBaseUrl = baseUrl.trim(),
                apiModel = model.trim(),
                apiKey = apiKey.trim(),
                cachedBalance = null,
            )
        }
        check(saved) { "API 配置保存失败，请检查设备存储后重试" }
        _uiState.update {
            it.copy(showMigrationPrompt = !wasConfigured && !it.settings.migrationPromptHandled && it.sessionCount == 0)
        }
        showToast("API 配置已验证并保存")
        refreshBalance(force = true)
    }

    fun switchAuthMode(mode: AuthMode) {
        if (!accounts.update { it.copy(authMode = mode, cachedBalance = null) }) return
        viewModelScope.launch { refreshBalance(force = true) }
    }

    fun signOutAllAccounts() {
        val s = _uiState.value.settings
        stopGenerating()
        speechService.stopSpeaking()
        val saved = accounts.update(AuthMode.entries.toSet()) {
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
        if (!saved) return
        viewModelScope.launch {
            accountService.logout(s.rcAccessToken, s.rcRefreshToken, s.rcRankaiApiKey)
            accountService.logoutDeepSeekPlatform(s.dshToken)
        }
        showToast("已退出登录")
    }

    fun refreshBalance(force: Boolean = false) {
        val request = accounts.beginBalance(android.os.SystemClock.elapsedRealtime(), force) ?: return
        viewModelScope.launch {
            val bal = aiClient.fetchBalance(request.settings)
            if (bal != null) {
                request.updateIfLatest { cur ->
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
        accounts.update(transform = transform)
    }

    private fun persistSettings(prev: AppSettings, updated: AppSettings, clear: Set<AuthMode>): Boolean {
        if (!prefs.save(updated, clear = clear)) {
            showToast("未能安全保存账号设置，请检查设备存储后重试")
            return false
        }
        _uiState.update { it.copy(settings = updated) }
        if (prev.locale != updated.locale && catalogSummaries.isNotEmpty()) {
            scheduleDrawerSnapshotRebuild(
                summaries = catalogSummaries,
                query = _drawerState.value.searchQuery,
                matchedIds = searchMatchedIdsCache,
                locale = updated.locale,
            )
        }
        return true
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
        metadataOnly: Boolean = false,
    ) {
        if (updated.hasLoadedMessages && (updated.id == streamingSessionId || streamingSessions.containsKey(updated.id))) {
            streamingSessions[updated.id] = updated
        }
        val isTargetActive = makeActive || _uiState.value.activeSessionId == updated.id
        val timeline = if (updated.hasLoadedMessages && isTargetActive) {
            buildTimeline(updated)
        } else null

        val summary = updated.toSummary()
        val previous = catalogById[updated.id]
        val exists = previous != null
        val inserted = insertIfNew && !exists
        val page = currentPage
        val moved = previous != null && compareSummariesDesc(summary, previous) != 0
        val binding = _creationStudioState.value.bindingsBySessionId[updated.id] ?: newBindings[updated.id]
        val refresh = binding == null && (page.hasOlder || page.hasNewer) && (
            inserted && page.hasNewer || moved && (
                page.hasNewer || previous?.isPinned != summary.isPinned ||
                    (previous?.updatedAt ?: 0L) > summary.updatedAt
            )
        )
        if (inserted) permanentCount++
        if (previous?.title != summary.title && searchHitsCache[updated.id]?.matchedTitle == true) {
            searchHitsCache = searchHitsCache - updated.id
            searchMatchedIdsCache = searchMatchedIdsCache?.minus(updated.id)
        }
        if (exists || insertIfNew || isTargetActive) {
            binding?.groupId?.let { projectHistory.updateRow(it, summary) }
            if (searchRows.isNotEmpty()) searchRows = searchRows.map { if (it.id == updated.id) summary else it }
            val current = currentPage
            val rows = if (binding == null) upsertSummarySorted(current.rows, summary)
                else current.rows.filterNot { it.id == updated.id }
            val pageSize = HistoryCatalog.PAGE_SIZE
            currentPage = current.copy(
                rows = if (rows.size > pageSize) rows.take(pageSize) else rows,
                hasOlder = current.hasOlder || rows.size > pageSize,
            )
            catalogById = catalogById + (summary.id to summary)
            publishCatalogSummaries(
                sortedSummaries = currentPage.rows,
                paging = _drawerState.value.paging.copy(older = currentPage.hasOlder),
                activeIdOverride = if (makeActive) updated.id else _drawerState.value.activeSessionId,
                updateActiveId = makeActive,
            )
        }

        _uiState.update { cur ->
            val updateActiveNow = makeActive || cur.activeSessionId == updated.id
            cur.copy(
                sessionCount = permanentCount,
                activeSessionId = if (makeActive) updated.id else cur.activeSessionId,
                activeSession = if (updateActiveNow) updated else cur.activeSession,
                activeTimeline = timeline ?: cur.activeTimeline,
            )
        }
        val nextSeq = scheduleSessionPersist(if (metadataOnly) summary.toMetadataSession() else updated)
        val group = binding?.groupId
        if (group != null && (inserted || moved)) {
            val window = _creationStudioState.value.projectWindows[group]
            if (window != null && (window.newer || window.loading)) {
                viewModelScope.launch {
                    if (persistence.confirmStored(updated.id) && group in _creationStudioState.value.projectWindows) {
                        projectHistory.page(group, null)
                    }
                }
            }
        }
        if (refresh) {
            val change = catalogChange
            viewModelScope.launch {
                if (persistence.confirmStored(updated.id) && catalogChange == change) loadHistoryPage(null)
            }
        }
        if (updated.id == streamingSessionId) {
            val aid = activeStreamAssistantId
            if (aid != null && updated.messages.any { it.id == aid && it.status.isLive }) {
                activeStreamBaseSeq = nextSeq
            }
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
        val merge: ImportedHistory,
        val page: CatalogPage,
        val count: Int,
        val activeTimeline: ActiveTimeline?,
        val focusLinks: Map<String, SessionCreationBinding>,
    )

    private fun compareSummariesDesc(a: SessionSummary, b: SessionSummary): Int =
        HistoryCatalog.ORDER.compare(a, b)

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
        if (studioLoad?.isActive == true) return
        val epoch = historyEpoch
        studioLoad = viewModelScope.launch(Dispatchers.IO) {
            val clean = runCatching { persistence.runSerializedMutation { recoverHistoryCleanup() } }.isSuccess
            if (!clean) withContext(Dispatchers.Main) { showToast("历史关联数据仍待清理，请检查存储并重启") }
            runCatching {
                val (chars, groups, loreMap) = persistence.runSerializedRead {
                    knowledgeDb.readStudioDirectory(db)
                }
                withContext(Dispatchers.Main) {
                    if (epoch != historyEpoch) return@withContext
                    studioBindingsReady = true
                    _creationStudioState.update { cur ->
                        cur.copy(
                            characters = chars,
                            creationGroups = groups,
                            worldbookByGroupId = loreMap,
                            bindingsBySessionId = cur.bindingsBySessionId + newBindings,
                        )
                    }
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                logStore.record(AppLogLevel.ERROR, "studio.load", err.javaClass.simpleName)
                withContext(Dispatchers.Main) { showToast("角色与项目数据读取失败，请检查存储后重试") }
            }
        }
    }

    private fun loadCharacterInvocationsForSessionAsync(sessionId: String) {
        val epoch = historyEpoch
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val callsByMsg = persistence.runSerializedRead {
                    if (HistoryCleanup.hidesSession(db, sessionId)) emptyMap()
                    else knowledgeDb.loadCharacterCallsForSession(sessionId)
                }
                withContext(Dispatchers.Main) {
                    if (epoch != historyEpoch || sessionId !in catalogById) return@withContext
                    _creationStudioState.update { cur ->
                        cur.copy(invocationsByMessageId = cur.invocationsByMessageId + callsByMsg)
                    }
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
        val (chars, groups, loreByGroup) = persistence.runSerializedRead {
            recoverHistoryCleanup()
            knowledgeDb.readStudioSnapshot()
        }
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
                writeStudio {
                    importStudioPackage(payload, overrideGroupId = attachGroupId)
                    readStudioSnapshot()
                }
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

    private fun maybeAutoExtractCharacterMemories(sessionId: String, force: Boolean, settings: AppSettings) {
        val studio = _creationStudioState.value
        val binding = studio.bindingsBySessionId[sessionId] ?: return
        if (binding.mode != SessionRoleMode.CHARACTER_CHAT) return
        val charId = binding.characterId ?: return
        val card = studio.characterById(charId) ?: return
        if (studio.extractingMemoryCharacterId != null) return

        val msgs = GeneratedTurnGuard.dialogue(loadedSessionById(sessionId)?.visibleMessages().orEmpty())
        val prevCount = lastAutoExtractMsgCount[sessionId] ?: 0
        val shouldRun = if (force) {
            msgs.size >= 4 && msgs.size > prevCount
        } else {
            msgs.size >= 8 && (msgs.size - prevCount) >= 10
        }
        if (!shouldRun || autoExtractionJobs[sessionId]?.isActive == true) return

        val transcript = msgs.takeLast(14).joinToString("\n\n") { m ->
            val speaker = if (m.role == "user") "【用户】" else "【${card.name}】"
            "$speaker\n${m.fullTextContent.trim()}"
        }

        val epoch = historyEpoch
        val job = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                val mutations = withContext(Dispatchers.IO) {
                    CharacterCreationService.extractNewCharacterMemories(
                        aiClient = aiClient,
                        settings = settings,
                        character = card,
                        dialogueTranscript = transcript,
                        sourceSessionId = sessionId,
                    )
                }
                val current = loadedSessionById(sessionId)?.visibleMessages()?.associateBy { it.id } ?: return@launch
                if (epoch != historyEpoch || _creationStudioState.value.bindingsBySessionId[sessionId]?.characterId != charId ||
                    !msgs.takeLast(14).all { old ->
                        val candidate = current[old.id]
                        candidate?.status == ReplyStatus.DONE && candidate.fullTextContent == old.fullTextContent
                    }) return@launch
                if (mutations.isNotEmpty()) {
                    val chars = writeStudio {
                        applyExtractedMemories(card, mutations)
                        loadAllCharacters()
                    }
                    _creationStudioState.update { it.copy(characters = chars) }
                    showToast("已自动为「${card.name}」沉淀/更新 ${mutations.size} 条记忆")
                }
                lastAutoExtractMsgCount[sessionId] = msgs.size
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                logStore.record(AppLogLevel.WARN, "memory.extract", ClientDiagnostics.failure(e))
            } finally {
                if (autoExtractionJobs[sessionId] == coroutineContext[Job]) autoExtractionJobs.remove(sessionId)
            }
        }
        autoExtractionJobs[sessionId] = job
        job.start()
    }

    private suspend fun <T> writeStudio(block: KnowledgeDatabase.() -> T): T =
        persistence.runSerializedMutation {
            // Finish pending deletes and bindings before reusing any character, group or session ID.
            recoverHistoryCleanup()
            knowledgeDb.writeTransaction(block)
        }

    private fun <T> editStudio(
        operation: String, change: KnowledgeDatabase.() -> T, publish: (T) -> Unit,
    ) {
        if (historyMutationBusy()) return
        viewModelScope.launch {
            try {
                val result = writeStudio(change)
                publish(result)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "studio.$operation", ClientDiagnostics.failure(e))
                showToast("角色或项目修改未保存，请检查存储后重试")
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
        editStudio("saveCard", {
            saveCharacterWithLore(updated, attachToGroupId, embeddedWorldbook, embeddedWorldbookName)
        }) { (chars, groups, loreMap) ->
            _creationStudioState.update {
                it.copy(characters = chars, creationGroups = groups, worldbookByGroupId = loreMap)
            }
            val loreNote = if (embeddedWorldbook.isNotEmpty()) "（同时导入 ${embeddedWorldbook.size} 条内嵌世界书）" else ""
            showToast("角色卡「${updated.name}」已保存$loreNote")
        }
    }

    fun deleteCharacterCard(characterId: String) {
        if (!studioBindingsReady) {
            showToast("角色关联尚未读取，请稍后再试")
            loadCreationStudioStateAsync()
            return
        }
        val linked = _creationStudioState.value.bindingsBySessionId.values
            .filter { it.mode == SessionRoleMode.CHARACTER_CHAT && it.characterId == characterId }
            .mapTo(HashSet()) { it.sessionId }
        deleteHistory(linked, clearAll = false, characterId = characterId)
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
        editStudio("saveMemory", { upsertCharacterMemory(updated); loadAllCharacters() }) { chars ->
            _creationStudioState.update { it.copy(characters = chars) }
        }
    }

    fun deleteCharacterMemory(memoryId: String) {
        editStudio("deleteMemory", { this.deleteCharacterMemory(memoryId); loadAllCharacters() }) { chars ->
            _creationStudioState.update { it.copy(characters = chars) }
        }
    }

    fun extractCharacterMemoriesFromActiveSession(characterId: String, transcriptOverride: String? = null) {
        val studio = _creationStudioState.value
        val card = studio.characterById(characterId) ?: return
        if (studio.extractingMemoryCharacterId != null) return

        val activeSession = _uiState.value.activeSession
        val settings = _uiState.value.settings
        val sourceDialogue = GeneratedTurnGuard.dialogue(activeSession?.visibleMessages().orEmpty())
        val transcript = transcriptOverride?.takeIf { it.isNotBlank() } ?: run {
            val msgs = sourceDialogue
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
                    settings = settings,
                    character = card,
                    dialogueTranscript = transcript,
                    sourceSessionId = activeSession?.id,
                )
                val existingIds = card.memories.map { it.id }.toHashSet()
                if (extracted.isNotEmpty()) {
                    if (transcriptOverride.isNullOrBlank() && activeSession != null) {
                        val stillCurrent = withContext(Dispatchers.Main) {
                            GeneratedTurnGuard.dialogue(loadedSessionById(activeSession.id)?.visibleMessages().orEmpty())
                                .takeLast(16) == sourceDialogue.takeLast(16)
                        }
                        check(stillCurrent) { "会话内容已变化，请重新提炼" }
                    }
                    val chars = writeStudio {
                        applyExtractedMemories(card, extracted)
                        loadAllCharacters()
                    }
                    val updatedCount = extracted.count { it.id in existingIds }
                    val addedCount = extracted.size - updatedCount
                    withContext(Dispatchers.Main) {
                        activeSession?.id?.let { sid ->
                            lastAutoExtractMsgCount[sid] = sourceDialogue.size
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
                            lastAutoExtractMsgCount[sid] = sourceDialogue.size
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
        editStudio("saveGroup", { upsertCreationGroup(updated); loadAllCreationGroups() }) { groups ->
            _creationStudioState.update { it.copy(creationGroups = groups) }
            showToast("创作分组「${updated.name}」已保存")
        }
    }

    fun deleteCreationGroup(groupId: String) {
        if (!requireStudioBindings()) return
        val affected = _creationStudioState.value.bindingsBySessionId.filterValues { it.groupId == groupId }.keys
        editCatalog(affected::contains, {
            recoverHistoryCleanup()
            knowledgeDb.deleteSavedGroup(groupId, db, newBindings)
        }) { (groups, loreMap) ->
            val old = _creationStudioState.value
            projectHistory.expand(old.projectWindows.keys - groupId)
            val dropped = old.pendingNewSessionBinding?.groupId == groupId
            val key = DraftReads.key(null, SessionCreationBinding(NEW_CHAT_DRAFT_KEY,
                SessionRoleMode.CREATION_SESSION, groupId = groupId))
            draftReads.clear(key)
            draftTextBySession.remove(key)
            draftFilesBySession.remove(key)
            _creationStudioState.update { cur ->
                val visible = cur.bindingsBySessionId.filterValues { it.groupId != groupId }
                cur.copy(
                    creationGroups = groups, worldbookByGroupId = loreMap, bindingsBySessionId = visible,
                    pendingNewSessionBinding = cur.pendingNewSessionBinding?.takeIf { it.groupId != groupId },
                )
            }
            if (dropped) restoreDraft(NEW_CHAT_DRAFT_KEY)
            publishCatalogSummaries(currentPage.rows)
            activeSearchSignal?.cancel()
            viewModelScope.launch {
                yield()
                loadHistoryPage(null)
                updateSearchQuery(_drawerState.value.searchQuery)
            }
            showToast("已删除创作分组")
        }
    }

    fun saveWorldbookEntry(entry: WorldbookEntry) {
        val updated = entry.copy(updatedAt = System.currentTimeMillis())
        editStudio("saveLore", {
            upsertWorldbookEntry(updated)
            loadAllWorldbookEntriesByGroup() to loadAllCreationGroups()
        }) { (loreMap, groups) ->
            _creationStudioState.update { it.copy(worldbookByGroupId = loreMap, creationGroups = groups) }
            showToast("世界书词条「${updated.title}」已保存")
        }
    }

    fun deleteWorldbookEntry(entryId: String) {
        editStudio("deleteLore", { this.deleteWorldbookEntry(entryId); loadAllWorldbookEntriesByGroup() }) { loreMap ->
            _creationStudioState.update { it.copy(worldbookByGroupId = loreMap) }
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

    private fun residentCharacterSessionIds(): Set<String> {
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
        if (historyMutationBusy() || !requireStudioBindings()) return
        if (_creationStudioState.value.characterById(characterId) == null) return
        cancelCharacterOpen()
        val epoch = historyEpoch
        characterOpen = viewModelScope.launch {
            try {
                val stored = persistence.runSerializedRead { studioHistory.dedicated(characterId) }
                if (epoch != historyEpoch || historyMutationBusy() ||
                    _creationStudioState.value.characterById(characterId) == null
                ) return@launch
                val saved = stored.page.rows.singleOrNull()
                val current = _creationStudioState.value.bindingsBySessionId.values.asSequence()
                    .filter { it.mode == SessionRoleMode.CHARACTER_CHAT && it.characterId == characterId && it.groupId.isNullOrBlank() }
                    .mapNotNull { catalogById[it.sessionId] }
                val best = (current + listOfNotNull(saved?.let { catalogById[it.id] ?: it }))
                    .maxWithOrNull(compareBy<SessionSummary> { it.updatedAt }.thenBy { it.id })
                characterOpen = null
                if (best == null) enterEmptyCharacterSession(characterId)
                else {
                    if (best.id == saved?.id) retainLinks(stored.bindings)
                    catalogById = catalogById + (best.id to best)
                    selectSession(best.id)
                    rebuildCatalogIndex(catalogSummaries)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                logStore.record(AppLogLevel.ERROR, "studio.character", ClientDiagnostics.failure(error))
                showToast("无法读取角色对话，已保留原记录，请重试")
            }
        }
    }

    private fun cancelCharacterOpen() {
        characterOpen?.cancel()
        characterOpen = null
    }

    private fun enterEmptyCharacterSession(characterId: String) {
        val studio = _creationStudioState.value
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
        restoreDraft(currentDraftKey())
    }

    fun startNewCharacterSession(characterId: String, groupId: String? = null) {
        if (historyMutationBusy()) return
        openCharacterSession(characterId)
    }

    fun startNewCreationSession(groupId: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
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
        restoreDraft(currentDraftKey())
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

        val pass1Guard = GeneratedTurnGuard()
        var pass1Files: RequestAttachments? = null
        val pass1Usage = RequestUsage(refreshedFor1M)
        val pass1Params = StreamChatParams(
            protocol = protocol,
            baseUrl = baseUrl,
            secret = secret,
            useAccount = useAccount,
            model = model,
            systemPrompt = directorSysPrompt,
            history = currentHistory,
            compactions = refreshedFor1M?.compactions,
            question = qPass1,
            prefixReply = null,
            thinkingEnabled = settings.thinkingEnabled,
            searchEnabled = settings.searchEnabled,
            wantsTitle = wantsTitle,
            latestReminder = latestReminder,
            omitExtendedFor1M = omitExtendedFor1M,
            imageCap = AiStreamClient.MAX_REQUEST_IMAGES,
            onAttachmentsBuilt = { pass1Files = it },
        )

        // A closing call tag cannot confirm that the model response succeeded.
        withContext(streamWorkDispatcher) {
            aiClient.streamChat(pass1Params).collect { ev ->
                pass1Guard.accept(ev)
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
                        lastUsage = pass1Usage.accept(ev)
                    }
                    else -> Unit
                }

                val fullRaw = pass1RawText.toString()
                val nowMs = System.currentTimeMillis()
                if (nowMs - lastPublishMs >= 32L) {
                    lastPublishMs = nowMs
                    val safeVisible = CharacterCreationService.visibleDirectorStreamPrefix(fullRaw)
                    _liveReply.value = buildLiveSnapshot(safeVisible)
                }
            }
        }

        if (activeStreamGeneration.get() != generation) return
        pass1Guard.requireComplete(pass1RawText)
        recordContext(refreshedFor1M, statsDirector1M.estimatedProjectedTokens, lastUsage, pass1Files, protocol, "director")
        val (preNarrative, parsedCalls) = CharacterCreationService.validatedDirectorCalls(pass1RawText.toString())

        // If the Director answered directly without invoking any character, finalize Pass 1 immediately (0 extra latency!)
        if (parsedCalls.isEmpty()) {
            val cleanDirect = CharacterCreationService.visibleDirectorStreamPrefix(pass1RawText.toString()).trim()
            check(cleanDirect.isNotBlank()) { "导演未返回可用内容" }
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
            if (activeStreamGeneration.get() != generation) return
            val copyList = liveRecords.toList()
            _creationStudioState.update { cur ->
                cur.copy(invocationsByMessageId = cur.invocationsByMessageId + (assistantId to copyList))
            }
        }

        for ((seqIdx, call) in parsedCalls.withIndex()) {
            if (activeStreamGeneration.get() != generation) return
            val latestCast = _creationStudioState.value.let { snap ->
                val currentGroup = checkNotNull(snap.groupById(group.id)) { "原项目已删除" }
                // Neither deleting nor adding a character while the director runs may broaden this turn.
                val currentIds = snap.castFor(currentGroup).mapTo(HashSet()) { it.id }
                cast.filter { it.id in currentIds }.mapNotNull { snap.characterById(it.id) }
            }
            val matchedChar = CharacterCreationService.matchCharacterInCast(call.characterName, latestCast)
                ?: throw AiStreamException("未能匹配导演指定的角色，请检查项目角色后重试")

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
                        settings = settings,
                        character = matchedChar,
                        group = group,
                        groupWorldbook = groupLore,
                        injectedKnowledge = call.injectedKnowledge,
                        promptToCharacter = call.promptToCharacter,
                        onDelta = { partial ->
                            val now = System.currentTimeMillis()
                            if (activeStreamGeneration.get() == generation && now - lastCharUiUpdateMs >= 40L) {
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
                persistence.runSerializedMutation {
                    if (activeStreamGeneration.get() == generation) knowledgeDb.upsertCharacterCall(record)
                }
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
                persistence.runSerializedMutation {
                    if (activeStreamGeneration.get() == generation) knowledgeDb.upsertCharacterCall(record)
                }
            }
        }

        if (activeStreamGeneration.get() != generation) return

        if (completedResponses.size != parsedCalls.size) throw AiStreamException("部分角色未正常完成，本轮未合成，请重试")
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

        val pass2Session = loadedSessionById(sessionId)
        val pass2Guard = GeneratedTurnGuard()
        var pass2Files: RequestAttachments? = null
        val pass2Usage = RequestUsage(pass2Session, lastUsage)
        lastUsage = pass2Usage.snapshot()
        lastStopReason = null
        val pass2Params = StreamChatParams(
            protocol = protocol,
            baseUrl = baseUrl,
            secret = secret,
            useAccount = useAccount,
            model = model,
            systemPrompt = directorSysPrompt,
            history = currentHistory,
            compactions = pass2Session?.compactions,
            question = currentQuestion.copy(content = synthesisPrompt),
            prefixReply = null,
            thinkingEnabled = false, // Director already planned in Pass 1; stream crisp synthesis immediately!
            searchEnabled = false,
            wantsTitle = wantsTitle && pendingTitle.isNullOrBlank(),
            latestReminder = latestReminder,
            omitExtendedFor1M = omitExtendedFor1M,
            imageCap = AiStreamClient.MAX_REQUEST_IMAGES,
            onAttachmentsBuilt = { pass2Files = it },
        )

        withContext(streamWorkDispatcher) {
            aiClient.streamChat(pass2Params).collect { ev ->
                pass2Guard.accept(ev)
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
                        lastUsage = pass2Usage.accept(ev)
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

        pass2Guard.requireComplete(pass2Buf.substring(pass2BaseLen))
        recordContext(pass2Session, statsDirector1M.estimatedProjectedTokens, lastUsage, pass2Files, protocol, "synthesis")
        val finalAnswer = CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf.toString()).trim()
        check(finalAnswer.isNotEmpty()) { "导演合成未返回可用内容" }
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
        incomingRead?.cancel()
        pendingInput?.close()
        pendingInput = null
        pageJob?.cancel()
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
