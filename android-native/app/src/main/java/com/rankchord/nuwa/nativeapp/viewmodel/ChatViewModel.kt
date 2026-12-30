package com.rankchord.nuwa.nativeapp.viewmodel

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import com.rankchord.nuwa.nativeapp.service.CharacterCardImportOutcome
import com.rankchord.nuwa.nativeapp.service.CharacterImportTask
import com.rankchord.nuwa.nativeapp.service.ChatTitleGenerator
import com.rankchord.nuwa.nativeapp.service.deliverPortrait
import androidx.compose.runtime.Immutable
import androidx.core.content.FileProvider
import androidx.core.database.sqlite.transaction
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.rankchord.nuwa.nativeapp.data.AppLogLevel
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.CatalogDirection
import com.rankchord.nuwa.nativeapp.data.HistoryCatalog
import com.rankchord.nuwa.nativeapp.data.CatalogPage
import com.rankchord.nuwa.nativeapp.data.HistoryStorage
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
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.data.WebSearchStore
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.VisualEffectMode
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
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.RecalledMemory
import com.rankchord.nuwa.nativeapp.model.ImageMemoryRow
import com.rankchord.nuwa.nativeapp.model.ImageVisibility
import com.rankchord.nuwa.nativeapp.service.ImageMemoryPlan
import com.rankchord.nuwa.nativeapp.service.ImageNotice
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.platform.PendingMigrationStore
import com.rankchord.nuwa.nativeapp.platform.DeepSeekWebSession
import com.rankchord.nuwa.nativeapp.service.AvatarImageLoader
import com.rankchord.nuwa.nativeapp.service.HistoryFileReader
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import com.rankchord.nuwa.nativeapp.service.SharedHistoryReader
import com.rankchord.nuwa.nativeapp.service.HistoryInputCache
import com.rankchord.nuwa.nativeapp.service.IncomingDocuments
import com.rankchord.nuwa.nativeapp.service.HistoryJsonStream
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.WebSearchClient
import com.rankchord.nuwa.nativeapp.network.canReferenceFrom
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.AppUpdateInfo
import com.rankchord.nuwa.nativeapp.network.AppUpdateService
import com.rankchord.nuwa.nativeapp.network.OpenAIFileStyle
import com.rankchord.nuwa.nativeapp.network.TurnTransport
import com.rankchord.nuwa.nativeapp.service.CastTurnException
import com.rankchord.nuwa.nativeapp.service.CastTurnRunner
import com.rankchord.nuwa.nativeapp.service.DirectorReply
import com.rankchord.nuwa.nativeapp.network.RankAIBalanceService
import com.rankchord.nuwa.nativeapp.network.RankChordAccountService
import com.rankchord.nuwa.nativeapp.network.RankChordAuthResult
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.service.LiveReply
import com.rankchord.nuwa.nativeapp.service.LiveReplyDelivery
import com.rankchord.nuwa.nativeapp.service.MemoryAttachments
import com.rankchord.nuwa.nativeapp.service.ContextDiagnostics
import com.rankchord.nuwa.nativeapp.service.GeneratedTurnGuard
import com.rankchord.nuwa.nativeapp.service.FixedMemories
import com.rankchord.nuwa.nativeapp.service.FixedRuleFocus
import com.rankchord.nuwa.nativeapp.service.RequestUsage
import com.rankchord.nuwa.nativeapp.data.ClientDiagnostics
import com.rankchord.nuwa.nativeapp.service.CharacterAvatarStore
import com.rankchord.nuwa.nativeapp.service.DraftAttachmentCheck
import com.rankchord.nuwa.nativeapp.service.AttachmentPolicy
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import com.rankchord.nuwa.nativeapp.service.CompactionBatch
import com.rankchord.nuwa.nativeapp.service.CompactionRuleTextCache
import com.rankchord.nuwa.nativeapp.service.SponsoredSummarizer
import com.rankchord.nuwa.nativeapp.platform.StreamKeepAliveService
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.CharacterTurnPolicy
import com.rankchord.nuwa.nativeapp.service.StudioInput
import com.rankchord.nuwa.nativeapp.service.StudioPackageCodec
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ContextTransmission
import com.rankchord.nuwa.nativeapp.service.ContextRound
import com.rankchord.nuwa.nativeapp.service.ContextStats
import com.rankchord.nuwa.nativeapp.service.ContextRouting
import com.rankchord.nuwa.nativeapp.service.ArchiveOutput
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.MarkdownExportOptions
import com.rankchord.nuwa.nativeapp.service.LegacyMigrationProgress
import com.rankchord.nuwa.nativeapp.service.LegacyWebViewMigrator
import com.rankchord.nuwa.nativeapp.service.MemoryExtractionPolicy
import com.rankchord.nuwa.nativeapp.service.MemorySlotPolicy
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem
import com.rankchord.nuwa.nativeapp.service.RecentPhotoItem
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import com.rankchord.nuwa.nativeapp.service.ReplyEdits
import com.rankchord.nuwa.nativeapp.service.IndependentSearch
import com.rankchord.nuwa.nativeapp.service.SearchToolClient
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.service.WebSearchException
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
import com.rankchord.nuwa.nativeapp.data.StudioEditConflict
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
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 模块职责：Nuwa Android 原生客户端核心中枢 ViewModel（Chat, History, Account, Compaction & Character Studio Orchestrator）。
 *
 * 状态流与事件调用链：
 * - 多轨隔离 StateFlow 架构（严控 Compose 重组爆炸半径）：
 *   1. [uiState]：全局设置、当前会话元数据、预投影时间线（[ActiveTimeline]）、迁移/导入/更新弹窗及生成标志。
 *   2. [liveReply]：独立高频流式助手消息流，仅驱动底部正在流式输出的那一行气泡（`LiveReplyRows`），使历史消息列表在 Token 吐字期间零重组。
 *   3. [composerDraft]：独立高频输入框文本与草稿附件流，打字仅局部刷新 `ChatComposer`。
 *   4. [drawerState]：独立侧边栏扁平分组快照与全文搜索结果流，切换会话或打字不重建分组树。
 *   5. [creationStudioState]：独立角色卡、创作项目分组、世界书及导演调用链记录流，对普通聊天保持零侵入。
 *   6. [toastState]：独立瞬态轻提示流，弹出/消失绝不触发聊天主视图树重组。
 * - 下游依赖：协同 `HistoryStorage`（SQLite 主库 + 搜索索引库 + 知识库 + 串行化持久化队列）、`AiStreamClient`、`RankChordAccountService`、
 *   `ContextCompaction`、`CharacterCreationService`、`SpeechService` 及前台保活服务 `StreamKeepAliveService`。
 *
 * UI线程、并发与持久化核心约束：
 * - 所有 `MutableStateFlow` 写入与会话内存缓存（`draftTextBySession`、`draftFilesBySession`、`catalogById`）演进均锚定主线程；
 *   SQLite 读写严格经由 `persistence.runSerializedRead` / `runSerializedMutation` 串行化，防止导入、批量删除与后台流式检查点产生写冲突。
 * - 流式生成世代由 [TurnGeneration] 强栅栏保护，`stopGenerating()` 必须首先 `advance()` 世代号以阻断 `streamWorkDispatcher` 上的尾随帧复活 `_liveReply`。
 * - 支持后台跨会话生成：当某会话流式输出时，用户切换至新会话或其他历史会话不会中断原流，原完整会话驻留于 `streamingSessions` 直至流结束或显式停止。
 */

/** 独立瞬态 Toast 状态，通过递增时间戳 `tick` 区分连续相同文案的提示，避免触发聊天主树重组。 */
@Immutable
data class ToastState(
    val message: String,
    val tick: Long,
)

/** 聊天主界面全局不可变 UI 状态快照（排除高频打字草稿与高频流式增量 Token）。 */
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
    val pendingUiStyle: UiStyle? = null,
    val savingUiStyle: Boolean = false,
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

/**
 * A title or pin can change while the finished reply is being projected. Those copies
 * don't schedule a rebuild, so compare the immutable inputs consumed by TimelineProjection
 * instead of the session wrapper. Keep the main-thread check constant-time even for a
 * large history. A new branch, message list or compaction must invalidate the old result.
 */
internal fun canApplyTimelineProjection(state: ChatUiState, session: ChatSession): Boolean {
    val active = state.activeSession ?: return false
    return state.activeSessionId == session.id && active.id == session.id &&
        session.hasLoadedMessages && active.hasLoadedMessages &&
        active.rootMessageId == session.rootMessageId &&
        active.messages === session.messages &&
        active.compactions === session.compactions &&
        active.compactionsUpdatedAt == session.compactionsUpdatedAt &&
        active.fixedMemoriesUpdatedAt == session.fixedMemoriesUpdatedAt
}

/**
 * 应用全局聊天、历史存储、账号鉴权、1M 长上下文压缩与角色创作工坊编排 ViewModel。
 */
class ChatViewModel @JvmOverloads internal constructor(
    application: Application,
    private val timelineProjection: TimelineProjection = TimelineProjection(),
    chatClient: AiStreamClient? = null,
    private val searchClient: SearchToolClient<WebSearchProvider>? = null,
) : AndroidViewModel(application) {
    private val appContext = application.applicationContext
    private val storage = HistoryStorage.get(application)
    val db = storage.db
    val searchIndex = storage.searchIndex
    val knowledgeDb = storage.knowledgeDb
    val prefs = SettingsPrefs(appContext)
    val webSearchStore = WebSearchStore(appContext)
    // Authorization for an independent destination or a private conversation lives only
    // in this open chat. A new grant is a different object even for the same provider.
    internal class SearchGrant(val draft: String, val destination: WebSearchStore.Selection)
    private val _searchGrant = MutableStateFlow<SearchGrant?>(null)
    internal val searchGrant = _searchGrant.asStateFlow()
    private data class SearchPlan(
        val target: WebSearchStore.Selection,
        val grant: SearchGrant?,
        val enabled: Boolean,
    )
    val logStore = storage.logStore
    private val contextDiagnostics = ContextDiagnostics()
    val attachmentStore = storage.attachments
    private val characterAvatars = storage.portraits
    val aiClient = chatClient ?: AiStreamClient(attachmentStore)
    val accountService = RankChordAccountService()
    val balanceService = RankAIBalanceService()
    val updateService = AppUpdateService(appContext)
    val speechService = SpeechService(appContext)

    private val _uiState = MutableStateFlow(
        ChatUiState(
            settings = prefs.loadForLaunch(),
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
    private val newBindings = storage.newBindings
    private var studioBindingsReady = false
    private var historyEpoch = 0L
    internal val memoryApproval = MemoryApproval()
    private val backgroundSessions = BackgroundSessions()
    private val summaryGate = AutomaticSummaryGate()
    private val autoExtractionJobs = mutableMapOf<String, Job>()
    private var manualExtractionJob: Job? = null
    private var manualExtractionSource: String? = null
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
    private val titleJobs = HashMap<String, Job>()
    private var draftCheck: Job? = null
    private val draftReads = DraftReads()
    private val compactionJobs = HashMap<String, Job>()
    private var streamJob: Job? = null
    private val draftUploads = DraftUploads(viewModelScope)
    private var searchJob: Job? = null
    private var loadSessionJob: Job? = null
    private var loadedTimelineJob: Job? = null
    private var toastJob: Job? = null
    private var activeKeepAliveCount = 0
    internal val accounts = AccountOperations({ _uiState.value.settings }, ::persistSettings)
    internal val managedAccess = ManagedRankAccess { request, force ->
        accountService.exchangeManagedRankAIKey(
            settingsProvider = request::settings,
            onRefreshed = request::refreshed,
            onAuthInvalid = request::invalid,
            force = force,
        )
    }
    private var lastAutoUpdateCheckMs = 0L

    /** Holds the full ChatSession of an actively streaming session while the user browses another chat or welcome screen. */
    private val streamingSessions = ConcurrentHashMap<String, ChatSession>()

    private fun loadedSessionById(sessionId: String): ChatSession? =
        _uiState.value.activeSession?.takeIf { it.id == sessionId && it.hasLoadedMessages }
            ?: streamingSessions[sessionId]?.takeIf { it.hasLoadedMessages }
            ?: backgroundSessions.getIfFresh(sessionId, catalogById[sessionId])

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
        retain(manualExtractionSource)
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
        mergeDirection: CatalogDirection? = null,
        activeIdOverride: String? = null,
        updateActiveId: Boolean = false,
    ) {
        val accepted = if (mergeDirection == null || currentPage.rows.isEmpty()) {
            page
        } else {
            val merged = sortSummaries(
                (currentPage.rows + page.rows)
                    .associateBy { it.id }
                    .values
                    .toList(),
            )
            // Keep a generous resident window so scrolling remains continuous while
            // preventing an old catalog from growing without bound on very large histories.
            val bounded = when {
                mergeDirection == CatalogDirection.OLDER && merged.size > MAX_RESIDENT_CATALOG_ROWS ->
                    merged.takeLast(MAX_RESIDENT_CATALOG_ROWS)
                mergeDirection == CatalogDirection.NEWER && merged.size > MAX_RESIDENT_CATALOG_ROWS ->
                    merged.take(MAX_RESIDENT_CATALOG_ROWS)
                else -> merged
            }
            CatalogPage(
                rows = bounded,
                hasNewer = if (mergeDirection == CatalogDirection.OLDER) {
                    currentPage.hasNewer || merged.size > bounded.size
                } else page.hasNewer,
                hasOlder = if (mergeDirection == CatalogDirection.NEWER) {
                    currentPage.hasOlder || merged.size > bounded.size
                } else page.hasOlder,
            )
        }
        currentPage = accepted
        permanentCount = count
        val before = _drawerState.value.paging
        val paging = HistoryPaging(
            newer = accepted.hasNewer, older = accepted.hasOlder,
            positionVersion = before.positionVersion + if (moveToTop) 1 else 0,
        )
        val sorted = accepted.rows
        val snapshot = mergeDirection?.let { null } ?: buildDrawerRowsSnapshot(
            sorted,
            _uiState.value.settings.locale,
            version = ++drawerSnapshotVersion,
        )
        publishCatalogSummaries(
            sorted,
            snapshot,
            activeIdOverride,
            updateActiveId,
            paging,
            deferSnapshot = mergeDirection != null,
        )
    }

    /** 展开侧边栏指定的创作项目集合（受限于最大并发窗口数）并触发各自首屏历史分页读取。 */
    fun showProjectWindows(ids: Set<String>) {
        projectHistory.expand(ids)
    }

    /** 加载指定创作项目的对话历史分页：`older == true` 加载更早记录，`false` 加载更新记录，`null` 刷新首屏。 */
    fun loadProjectPage(groupId: String, older: Boolean?) {
        if (!historyMutationBusy()) projectHistory.page(groupId, older)
    }

    /** 加载普通聊天目录分页：`older == null` 执行有界首屏刷新，`true` 向旧记录翻页，`false` 向新记录翻页。 */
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
                acceptPage(
                    page,
                    permanentCount,
                    moveToTop = older != null || from.hasNewer,
                    mergeDirection = direction.takeUnless { it == CatalogDirection.FIRST },
                )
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
        deferSnapshot: Boolean = false,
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
            deferSnapshot = deferSnapshot,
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
        deferSnapshot: Boolean = false,
    ) {
        drawerRebuildJob?.cancel()
        val version = ++drawerSnapshotVersion
        if (!deferSnapshot && (summaries.size <= SYNC_DRAWER_SNAPSHOT_LIMIT || matchedIds != null)) {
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
    private val searchQueryDispatcher = Dispatchers.IO.limitedParallelism(2)
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private val streamWorkDispatcher = Dispatchers.Default.limitedParallelism(1)
    private val activeStreamGeneration = TurnGeneration()
    @Volatile
    private var streamingSessionId: String? = null
    @Volatile
    private var activeStreamAssistantId: String? = null
    @Volatile
    private var activeStreamBaseSeq: Long = 0L
    private val persistence = storage.persistence
    private val pictureMemory by lazy {
        ImageMemoryController(
            this,
            authorize = { request -> managedAccess.chatSettings(request.settings, request.rank) },
            upload = { file, settings -> uploadDraftFile(checkNotNull(attachmentStore.localFile(file)),file,settings) },
            awaitWrites = { persistence.confirmStored(it) },
        )
    }
    val imageMemoryVersion get() = pictureMemory.revision
    val automaticImageDescriptions get() = pictureMemory.automatic
    suspend fun imageMemoryRows(sessionId: String) = pictureMemory.rows(sessionId)
    fun setAutomaticImageDescriptions(enabled: Boolean) = pictureMemory.setEnabled(enabled)
    fun saveImageMemory(row: ImageMemoryRow, alias: String, visibility: ImageVisibility) {
        if (visibility == ImageVisibility.OFF) fixedNotes.forget(setOf(row.sessionId))
        pictureMemory.save(row,alias,visibility)
    }
    fun describeImageMemory(row: ImageMemoryRow) = pictureMemory.describe(row)

    private val fixedNotes by lazy {
        FixedMemoryController(
            this, load = ::loadedSessionById, pin = backgroundSessions::pin,
            commit = {
                if (historyMutationBusy()) false else {
                    commitSessionUpdate(it)
                    true
                }
            },
            authorize = { request -> managedAccess.chatSettings(request.settings, request.rank) },
            upload = { file, settings -> uploadDraftFile(checkNotNull(attachmentStore.localFile(file)), file, settings) },
            release = { ids, settings -> pictureMemory.release(ids, settings) },
        )
    }
    val automaticFixedRules get() = fixedNotes.automatic
    val fixedRuleProgress get() = fixedNotes.progress
    fun setAutomaticFixedRules(enabled: Boolean) = fixedNotes.setEnabled(enabled)
    suspend fun fixedRuleSources(sessionId: String) = fixedNotes.options(sessionId)
    fun clearFixedRuleSources(sessionId: String) = fixedNotes.clearOptions(sessionId)
    fun extractFixedRules(sessionId: String, messageId: String? = null) {
        if (!historyMutationBusy()) fixedNotes.manual(sessionId, messageId)
    }
    fun saveFixedMemory(sessionId: String, text: String, memoryId: String? = null,
                        messageId: String? = null, spanId: String? = null): Boolean =
        !historyMutationBusy() && fixedNotes.save(sessionId, text, memoryId, messageId, spanId)
    fun setFixedMemoryEnabled(sessionId: String, memoryId: String, enabled: Boolean): Boolean =
        !historyMutationBusy() && fixedNotes.toggle(sessionId, memoryId, enabled)
    fun removeFixedMemory(sessionId: String, memoryId: String) {
        if (!historyMutationBusy()) fixedNotes.remove(sessionId, memoryId)
    }

    private val mediaCleanup by lazy {
        MediaCleanupQueue(
            scope = viewModelScope,
            ready = ::canCleanMedia,
            runBatch = { batch ->
                storage.media.recover(batch.cold, batch.files, batch.portraits, ::draftMediaPins, ::livePortraits)
            },
            onFailure = { logStore.record(AppLogLevel.WARN, "history.media", ClientDiagnostics.failure(it)) },
        )
    }

    private fun observeStorage() {
        viewModelScope.launch {
            storage.indexedGenerations.collect { generation ->
                if (generation == searchIndex.writeGeneration && _drawerState.value.searchQuery.isNotBlank()) {
                    refreshVisibleSearch()
                }
            }
        }
        viewModelScope.launch {
            var lastWarning: Long? = null
            var hadFailure = false
            storage.saveFailures.collect { count ->
                val last = lastWarning
                val now = android.os.SystemClock.elapsedRealtime()
                if (count >= 2 && (last == null || now - last >= 12_000L)) {
                    lastWarning = now
                    showToast(
                        if (_uiState.value.settings.locale == AppLocale.EN_US) {
                            "Local save failed — retrying automatically (please check device storage)"
                        } else {
                            "本地对话保存异常，正在自动重试（请检查手机存储空间）"
                        }
                    )
                }
                // A retry owned by a previous screen may have finished after our first read.
                if (count == 0 && hadFailure) {
                    initialCatalogLoad?.join()
                    if (_uiState.value.historyLoaded) refreshStoredPage()
                    mediaCleanup.resume()
                }
                hadFailure = count > 0
            }
        }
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
     * Activity `onPause` / `onStop` 及 ViewModel `onCleared` 生命周期崩溃安全刷盘入口：
     * 将当前正在流式生成的回复按 `STOPPED` 状态打入 SQLite 检查点（确保进程被系统回收后重启可无损续写），
     * 并触发持久化写队列排空。生命周期回调在主线程上只入队后台检查点，不等待 SQLite 或 fsync，避免低端机退后台时掉帧或 ANR。
     */
    fun flushPersistenceForBackground(blocking: Boolean = false) {
        // 退后台（onPause/onStop）立即取消在途录音/转写，避免回到前台后松手/迟到回调错发到其他会话（FL-22）。
        speechService.cancelRecording()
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
            // Activity.onStop and ViewModel.onCleared run on the main thread. The coordinator
            // still owns the bounded background checkpoint, but the UI thread must never wait
            // on SQLite or fsync here.
            waitOnCaller = !onUi,
        )
    }

    init {
        observeStorage()
        viewModelScope.launch(Dispatchers.IO) { HistoryInputCache.removeInterrupted(appContext.cacheDir) }
        // Legacy rejection indexes were derived from raw history and can point at unrelated images.
        if (prefs.loadRejectedHistoryImageIds().isNotEmpty()) prefs.saveRejectedHistoryImageIds(emptyList())
        loadCreationStudioStateAsync()
        val initial = _uiState.value.settings
        if (initial.isClassicUi) {
            viewModelScope.launch(Dispatchers.Default) { timelineProjection.prepareStyle(UiStyle.CLASSIC, null) }
        }
        if (_uiState.value.migratingLegacyData) {
            bootstrapLegacyMigrationAsync()
        } else {
            if (initial.shouldShowLegacyFreeUpgrade) {
                _uiState.update { it.copy(showLegacyFreeUpgrade = true) }
            }
            loadCatalogAsync()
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
                    readInitialPage()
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

            mediaCleanup.resume()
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
        }
    }

    // MARK: - Lifecycle & Foreground Sync

    fun retryPendingSaves() = persistence.retryFailedNow()

    private val foregroundSync = ForegroundSync(viewModelScope, ::syncOnForeground)
    private val dailyCheckinLock = Mutex()

    internal suspend fun syncAfterStartup() = foregroundSync.afterStartup(initialCatalogLoad)

    private suspend fun syncOnForeground() {
        val s = _uiState.value.settings
        if (s.isRankChordSignedIn) {
            val request = accounts.beginRankRequest()
            if (!s.hasPersonalRankAIKey) {
                warmManagedKey(force = false)
            }
            maybeRunDailyCheckin()
            try {
                accountService.fetchMe(
                    settingsProvider = request::settings,
                    onRefreshed = request::refreshed,
                    onAuthInvalid = request::invalid,
                    force = false,
                )?.let { user ->
                    request.applyProfile(user, background = true)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // A transient profile error must not prevent independent balance and update checks.
            }
        }
        if (_uiState.value.settings.hasActiveCredential) {
            refreshBalance(force = false)
        }
        val now = System.currentTimeMillis()
        if (now - lastAutoUpdateCheckMs > 10 * 60_000L) {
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

    private suspend fun readInitialPage() = persistence.runSerializedRead {
        val count = db.prepareCatalog()
        studioHistory.ordinary() to count
    }

    private fun loadCatalogAsync() {
        initialCatalogLoad = viewModelScope.launch(Dispatchers.IO) {
            try {
                val (page, count) = readInitialPage()
                withContext(Dispatchers.Main) {
                    acceptPage(page, count)
                    _uiState.update {
                        it.copy(sessionCount = count, historyLoaded = true, historyLoadFailed = false)
                    }
                    mediaCleanup.resume()
                    val query = _drawerState.value.searchQuery
                    if (query.isNotBlank()) updateSearchQuery(query)
                    triggerSearchIndexBackfill()
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "chatStore.load", ClientDiagnostics.failure(e))
                withContext(Dispatchers.Main) {
                    _uiState.update { it.copy(historyLoadFailed = true) }
                }
            }
        }
    }

    /**
     * 选中并切换到指定历史会话，可选携带全文检索命中的目标跳转消息 `targetMessageId` 与高亮词 `targetQuery`。
     *
     * 核心约束：
     * - 切换前自动保存当前输入框草稿，并将正在流式生成的旧会话移交至 `streamingSessions` 后台继续生成而不中断。
     * - 若目标会话尚未加载完整消息树，先用目录摘要元数据占位并置 `activeSessionLoading = true`，再启动单飞 I/O 任务读取完整分支与预热最近 60 条 Markdown。
     */
    fun selectSession(id: String, targetMessageId: String? = null, targetQuery: String? = null) {
        if (historyMutationBusy()) return
        cancelCharacterOpen()
        // 切会话立即放弃在途录音/转写，避免松手后迟到转写落到新会话（FL-22）。
        speechService.cancelRecording()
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
        _searchGrant.value = null
        saveCurrentDraftToMemory()
        // Keep any actively streaming session running in background (1:1 parity with legacy WebView & HarmonyOS!)
        // instead of aborting a novel chapter mid-token when the user checks another chat.
        st.activeSession?.takeIf { it.hasLoadedMessages && it.id == streamingSessionId }?.let { activeStreaming ->
            streamingSessions[activeStreaming.id] = activeStreaming
        }
        speechService.stopSpeaking()

        val meta = catalogById[id]
        val alreadyLoaded = st.activeSession?.takeIf { it.id == id && it.hasLoadedMessages }
            ?: streamingSessions[id]?.takeIf { it.hasLoadedMessages }
            ?: backgroundSessions.getIfFresh(id, meta)
            ?: persistence.peekLatestSession(id)
        // A click can outlive its project page or search window. Until we recover the
        // binding, even a queued payload must not be exposed as an ordinary chat.
        val initialSession = meta?.toMetadataSession()?.let { summary ->
            alreadyLoaded?.applyMetadataFrom(summary) ?: summary
        }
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
                activeTimeline = if (initialSession != null && initialSession.hasLoadedMessages) {
                    // Keep a current snapshot when re-selecting the same object. A new
                    // session is projected off the main thread below.
                    it.activeTimeline?.takeIf { timeline ->
                        timeline.sessionId == id && it.activeSession === initialSession
                    }
                } else null,
                pendingJumpMessageId = targetMessageId,
                pendingJumpQuery = if (targetMessageId != null) effectiveQuery else null,
                pendingJumpToken = if (targetMessageId != null) it.pendingJumpToken + 1L else it.pendingJumpToken,
            )
        }

        loadedTimelineJob?.cancel()
        if (initialSession != null && initialSession.hasLoadedMessages) {
            val sessionForProjection = initialSession
            loadedTimelineJob = viewModelScope.launch(Dispatchers.Default) {
                val timeline = timelineProjection.build(sessionForProjection)
                withContext(Dispatchers.Main) {
                    if (canApplyTimelineProjection(_uiState.value, sessionForProjection)) {
                        _uiState.update { current ->
                            if (canApplyTimelineProjection(current, sessionForProjection)) {
                                current.copy(activeTimeline = timeline)
                            } else current
                        }
                    }
                }
            }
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
                    val timeline = timelineProjection.build(merged, prewarmInitialWindow = true)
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

    /** 在活跃会话首次磁盘加载失败后，保留原始搜索跳转锚点重新发起加载。 */
    fun retryLoadActiveSession() {
        val failed = _uiState.value
        if (!failed.activeSessionLoadFailed) return
        val id = failed.activeSessionId ?: return
        // Retry the original hit even if the drawer has since cleared or changed its query.
        selectSession(id, failed.pendingJumpMessageId, failed.pendingJumpQuery.orEmpty())
    }

    /** UI 列表完成目标消息滚动定位与高亮动画后消费并清空跳转令牌。 */
    fun consumePendingJump() {
        if (_uiState.value.pendingJumpMessageId != null || _uiState.value.pendingJumpQuery != null) {
            _uiState.update { it.copy(pendingJumpMessageId = null, pendingJumpQuery = null) }
        }
    }

    /** 切换至空白新对话视图：保存旧草稿、后台保留任何在途流式会话、清理未落盘角色/项目绑定并恢复新会话专属草稿。 */
    fun newChat(silentIfAlreadyNew: Boolean = false) {
        cancelCharacterOpen()
        if (historyMutationBusy()) return
        _searchGrant.value = null
        // 新建对话立即取消在途录音/转写，避免迟到语音写入新对话或自动发送（FL-22）。
        speechService.cancelRecording()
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

    /** 实时更新当前会话输入框草稿文本并同步至内存会话草稿表。 */
    fun updateComposerText(text: String) {
        _composerDraft.update { if (it.text == text) it else it.copy(text = text) }
        val key = currentDraftKey()
        if (text.isEmpty()) draftTextBySession.remove(key) else draftTextBySession[key] = text
    }

    /**
     * 启动按住说话录音：捕获发起时的草稿键作为来源会话；延迟返回的转写只允许自动发送回该来源会话（FL-22）。
     * 返回是否真正开始录音（权限/已有录音/转写中时返回 `false`）。
     */
    fun startHoldVoiceRecording(settings: AppSettings): Boolean {
        val originDraftKey = currentDraftKey()
        return speechService.startRecording(
            settings = settings,
            onTranscript = { transcript -> sendHoldVoiceTranscript(transcript, originDraftKey) },
            onError = { showToast(it) },
            holdToTalk = true,
        )
    }

    /**
     * 按住说话松手发送：将语音转写文本并入来源会话草稿；仅当来源会话仍是当前会话且满足发送门控时才自动提交。
     * 若用户已切会话/新建对话，迟到转写只追加回原会话草稿并提示，绝不写入当前输入框或错发给其他角色（FL-22）。
     */
    fun sendHoldVoiceTranscript(transcript: String, originDraftKey: String? = null) {
        val clean = transcript.trim()
        if (clean.isEmpty()) return
        val currentKey = currentDraftKey()
        val origin = originDraftKey ?: currentKey
        val route = HoldVoiceRouting.route(origin, currentKey)
        if (!route.autoSend) {
            val next = HoldVoiceRouting.append(draftTextBySession[origin].orEmpty(), clean)
            if (next.isNotEmpty()) draftTextBySession[origin] = next
            showToast("已切换会话，语音已存入原会话草稿，未自动发送")
            return
        }
        updateComposerText(HoldVoiceRouting.append(_composerDraft.value.text, clean))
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
                mediaCleanup.resume()
                if (key == currentDraftKey()) _composerDraft.update { it.copy(pendingReads = draftReads.pending(key)) }
            }
        }.invokeOnCompletion { onFinished?.invoke() }
        return true
    }

    /** 从系统文件/相册选择器返回的一组 URI 批量导入草稿附件（中途异常时自动回滚清理本批已落盘临时原件）。 */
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

    /** 切换最近相册照片的选中状态：已存在于当前草稿则移除，否则导入为草稿附件。 */
    fun toggleRecentPhoto(item: RecentPhotoItem) {
        if (historyMutationBusy()) return
        val existing = _composerDraft.value.attachments.firstOrNull { it.sourcePhotoId == item.id }
        if (existing != null) {
            removeDraftAttachment(existing.id)
            return
        }
        readDraftFiles(1, item.id) { settings -> listOf(attachmentStore.importFromUri(item.contentUri, settings)) }
    }

    /** 导入系统相机拍摄生成的临时图片文件，并在导入结束或被拒后确保删除外部临时文件。 */
    fun addCameraPhoto(file: File) {
        val accepted = readDraftFiles(1, onFinished = { file.delete() }) { settings ->
            file.inputStream().use {
                listOf(attachmentStore.importStream(it, "camera_${System.currentTimeMillis()}.jpg",
                    "image/jpeg", file.length(), settings))
            }
        }
        if (!accepted) file.delete()
    }

    /**
     * 将内嵌取景器（`InlineCameraTray`）捕获的 JPEG 字节数组直接落盘并加入草稿附件。
     * 返回是否成功占下草稿名额；输入框据此决定要不要在拍完后自动发送。
     */
    fun addCameraPhotoBytes(bytes: ByteArray, fileName: String = "camera_${System.currentTimeMillis()}.jpg"): Boolean {
        return readDraftFiles(1) { settings -> listOf(attachmentStore.saveBytes(bytes, fileName, "image/jpeg", settings)) }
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
        // When fallback is available, prepare files on Send against the same route as the message.
        val needsServerUpload = settings == selectedSettings && settings.hasActiveCredential &&
            settings.effectiveProtocol != ApiProtocol.GEMINI && settings.chatQuotaOrder().size <= 1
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

    /** 手动重试当前会话草稿中上传失败的指定附件。 */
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
        val request = accounts.beginChatRequest()
        val settings = request.settings
        fun finish(file: FileAttachment?, error: String? = null) {
            mutateDraftAttachments(draftKey) { list ->
                list.map { item ->
                    if (item.id != attachmentId) item else item.copy(
                        file = file ?: item.file,
                        status = if (error == null) DraftAttachmentStatus.READY else DraftAttachmentStatus.FAILED,
                        errorMessage = error,
                    )
                }
            }
        }
        if (!settings.hasActiveCredential || settings.effectiveProtocol == ApiProtocol.GEMINI ||
            settings.chatQuotaOrder().size > 1
        ) {
            finish(null)
            return
        }
        mutateDraftAttachments(draftKey) { list ->
            list.map { if (it.id == attachmentId) it.copy(status = DraftAttachmentStatus.UPLOADING, errorMessage = null) else it }
        }
        draftUploads.start(draftKey, attachmentId, request,
            // Keep the original for an explicit send. Never move an upload to a different provider.
            onRevoked = { finish(null) },
            upload = {
                val authorized = managedAccess.chatSettings(settings, request.rank)
                uploadDraftFile(localFile, target.file, authorized)
            },
            onComplete = { result ->
                result.fold(
                    onSuccess = { finish(it) },
                    onFailure = {
                        logStore.record(AppLogLevel.WARN, "attachment.upload", ClientDiagnostics.failure(it))
                        val userError = when {
                            it is AttachmentPolicy.LimitExceeded -> it.message ?: "附件超过限制"
                            it is AiStreamException && (
                                it.kind is AiFailureKind.UnsupportedFileType ||
                                    it.httpStatus in setOf(401, 402, 403, 413, 415)
                                ) -> it.message ?: "附件上传失败，请检查文件格式或账号状态后重试"
                            else -> "附件上传失败，请检查账号或网络后重试"
                        }
                        finish(null, userError)
                    },
                )
            },
        )
    }

    private suspend fun uploadDraftFile(local: File, file: FileAttachment, settings: AppSettings): FileAttachment {
        val id = try {
            aiClient.uploadFile(local, file, settings)
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (e: Exception) {
            // OpenAI relays without /files support may accept inline content.
            val streamErr = e as? AiStreamException
            val isRankAiUnsupportedImage = file.isImage &&
                streamErr?.kind is AiFailureKind.UnsupportedFileType &&
                AttachmentPolicy.isRankAI(settings)
            val inline = e !is AttachmentPolicy.LimitExceeded && !isRankAiUnsupportedImage &&
                !settings.isUsingDeepSeekAccount &&
                settings.effectiveProtocol == ApiProtocol.OPENAI &&
                streamErr?.httpStatus !in listOf(401, 402, 403, 413, 415) &&
                (file.isImage || (AttachmentPolicy.inlineTextSourceAllowed(file, local.length()) &&
                    withContext(Dispatchers.IO) { attachmentStore.readInlineTextFile(file) != null }))
            if (inline) return file
            throw e
        }
        val scope = AiStreamClient.providerScope(
            settings.effectiveProtocol, settings.effectiveBaseUrl, settings.effectiveSecret, settings.isUsingDeepSeekAccount,
        )
        return file.copy(serverId = id, serverIdScope = scope)
    }

    /**
     * 从当前草稿移除指定附件：取消在途上传、通知本地媒体回收器，并在该附件未被历史消息共享（`!sharedWithHistory`）且作用域一致时异步删除远端文件。
     */
    fun removeDraftAttachment(id: String) {
        val key = currentDraftKey()
        draftUploads.remove(key, id)
        val removed = _composerDraft.value.attachments.firstOrNull { it.id == id }
        mutateDraftAttachments(key) { list -> list.filterNot { it.id == id } }
        removed?.file?.localFileName?.let { mediaCleanup.request(listOf(it)) }
        if (removed?.sharedWithHistory == true) return
        removed?.file?.serverId?.let { sid ->
            val request = accounts.beginChatRequest()
            val s = request.settings
            val scope = AiStreamClient.providerScope(s.effectiveProtocol, s.effectiveBaseUrl, s.effectiveSecret, s.isUsingDeepSeekAccount)
            if (removed.file.serverIdScope == scope) viewModelScope.launch {
                request.bind()
                aiClient.deleteFile(sid, s)
            }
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
        if (st.activeSessionId?.let { compactionJobs[it]?.isActive } == true) {
            showToast(if (st.settings.locale == AppLocale.EN_US) "Finish or stop the current summary first"
                else "请等待当前会话压缩完成，或先停止压缩")
            return true
        }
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

    /**
     * 提交当前输入框草稿：无附件时同步进入 [submitCheckedDraft]；含附件时先在 IO 线程执行渠道文件策略校验，
     * 校验期间若草稿或渠道设置发生并发变更则中止发送并提示用户重新确认。
     */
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
        val plan = searchPlan(state)
        if (draft.attachments.isEmpty()) return submitCheckedDraft(plan)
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
                if (key != currentDraftKey() || draft != _composerDraft.value ||
                    _uiState.value.settings != state.settings || plan != searchPlan(_uiState.value)) {
                    showToast("草稿或渠道已变化，请确认后重新发送")
                    return@launch
                }
                if (!historyMutationBusy()) submitCheckedDraft(plan)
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

    private fun submitCheckedDraft(plan: SearchPlan) {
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
        if (!validateSearch(st, plan, text)) return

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
        val settings = settingsForTurn(st.settings, session.id, plan)
        val reminder = if (settings.includeTimeContext) {
            LocationCatalog.createLatestReminder(settings.locale, settings.location)
        } else null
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
        if (isBrandNew && plan.grant != null && _searchGrant.value === plan.grant) {
            _searchGrant.value = SearchGrant(updatedSession.id, plan.target)
        }
        launchStreamReply(
            plan = plan,
            sessionId = updatedSession.id,
            assistantId = assistantMsg.id,
            history = effectiveHistory,
            question = userMsg,
            prefixReply = null,
            latestReminder = reminder,
            wantsTitle = shouldAutoTitleSession(updatedSession, visible, userMsg),
            submittedDraft = draftNow,
        )
    }

    internal fun supportsReplyEdit(sessionId: String, messageId: String): Boolean {
        val studio = _creationStudioState.value
        return studioBindingsReady && studio.activeBinding(sessionId)?.mode != SessionRoleMode.CREATION_SESSION &&
            studio.invocationsByMessageId[messageId].isNullOrEmpty()
    }

    private inline fun <T> withEditableReply(sessionId: String, messageId: String, action: (ChatSession) -> T): T? {
        if (historyMutationBusy() || memoryWriteBusy(sessionId) || !requireStudioBindings()) return null
        val state = _uiState.value
        val english = state.settings.locale == AppLocale.EN_US
        return try {
            if (!supportsReplyEdit(sessionId, messageId)) throw ReplyEdits.Blocked(ReplyEdits.Problem.UNAVAILABLE)
            val session = state.activeSession?.takeIf { it.id == sessionId && state.activeSessionId == sessionId }
                ?: throw ReplyEdits.Blocked(ReplyEdits.Problem.CHANGED)
            action(session)
        } catch (blocked: ReplyEdits.Blocked) {
            showToast(when (blocked.problem) {
                ReplyEdits.Problem.SUMMARIZED -> if (english) "Restore the summary covering this reply before editing."
                    else "这条回复已整理进摘要，请先还原对应摘要再编辑。"
                ReplyEdits.Problem.TOO_LONG -> if (english) "This reply is too long to edit." else "这条回复过长，暂时无法编辑。"
                ReplyEdits.Problem.CHANGED -> if (english) "The conversation changed. Reopen this reply to edit it."
                    else "对话有变动，请重新打开这条回复。"
                ReplyEdits.Problem.UNAVAILABLE -> if (english) "This reply can't be edited." else "这条回复暂时无法编辑。"
            })
            null
        }
    }

    internal fun beginReplyEdit(sessionId: String, message: ChatMessage) =
        withEditableReply(sessionId, message.id) { ReplyEdits.begin(it, message) }

    internal fun saveReplyEdit(draft: ReplyEdits.Draft, value: String?): Boolean =
        withEditableReply(draft.sessionId, draft.message.id) { session ->
            val changed = ReplyEdits.apply(session, draft, value)
            if (changed !== session) {
                speechService.stopSpeaking()
                commitSessionUpdate(changed)
            }
            true
        } ?: false

    /**
     * 编辑历史用户消息并从其父节点分叉创建新对话分支（角色单聊模式严格单线叙事，禁止编辑分叉）。
     */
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
        val plan = searchPlan(st)
        if (!validateSearch(st, plan, trimmed)) return

        speechService.stopSpeaking()
        val settings = settingsForTurn(st.settings, session.id, plan)
        val reminder = if (settings.includeTimeContext) {
            LocationCatalog.createLatestReminder(settings.locale, settings.location)
        } else null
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
            plan = plan,
            sessionId = updatedSession.id,
            assistantId = assistantMsg.id,
            history = history,
            question = editedUser,
            prefixReply = null,
            latestReminder = reminder,
            wantsTitle = shouldAutoTitleSession(updatedSession, history, editedUser),
        )
    }

    /**
     * 重新生成指定（或最新一条）助手回复：普通会话追加新兄弟分支；角色单聊仅允许在末尾原地重试并暂存 `retryOriginal` 以便中断时无损回退原回复。
     */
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
        val plan = searchPlan(st)
        if (!validateSearch(st, plan, question.content)) return
        val history = path.subList(0, targetIdx - 1)

        speechService.stopSpeaking()
        val settings = settingsForTurn(st.settings, session.id, plan)
        val reminder = if (settings.includeTimeContext) {
            LocationCatalog.createLatestReminder(settings.locale, settings.location)
        } else null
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
            plan = plan,
            sessionId = updatedSession.id,
            assistantId = updatedSession.retryOriginal?.id ?: assistantMsg.id,
            history = history,
            question = question,
            prefixReply = null,
            latestReminder = reminder,
            wantsTitle = shouldAutoTitleSession(updatedSession, history, question),
        )
    }

    /** 对因长度限制或用户中断而停止的末尾助手回复发起断点续写（携带 `prefixReply` 前缀上下文）。 */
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
        val plan = searchPlan(st)
        // 续写将改写末尾回复正文，先停止正在朗读的旧正文，避免隐藏/过期音频继续播放（FL-50）。
        speechService.stopSpeaking()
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
            plan = plan,
            sessionId = updatedSession.id,
            assistantId = assistantMessageId,
            history = history,
            question = question,
            prefixReply = target,
            latestReminder = if (st.settings.includeTimeContext) target.latestReminder else null,
            wantsTitle = shouldAutoTitleSession(updatedSession, history, question),
        )
    }

    /** 在多分支对话树中切换某条消息的展示兄弟版本（角色单聊及上下文压缩/流式输出期间禁止切换）。 */
    fun selectVersion(messageId: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
        val st = _uiState.value
        if (st.activeSessionId?.let(::memoryWriteBusy) == true) return
        val session = st.activeSession?.takeIf { it.hasLoadedMessages } ?: return
        if (isCharacterSession(session.id)) return
        // 切换兄弟分支后可见正文已变化，先停止当前朗读，避免旧分支音频在后台继续播放（FL-50）。
        speechService.stopSpeaking()
        val updated = session.selectVersion(messageId)
        commitSessionUpdate(updated)
    }

    /** 删除当前选中的冗余兄弟分支及其全部子孙消息，自动切换至相邻保留分支并清理孤立本地附件。 */
    fun deleteBranch(messageId: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
        val st = _uiState.value
        if (st.isGenerating || st.activeSessionId?.let(::memoryWriteBusy) == true) return
        val session = st.activeSession?.takeIf { it.hasLoadedMessages } ?: return
        if (isCharacterSession(session.id) || session.id == streamingSessionId || streamingSessions.containsKey(session.id)) return
        val (updated, orphanedFiles) = session.deleteBranch(messageId)
        if (updated.messages.size == session.messages.size) return
        speechService.stopSpeaking()
        if (orphanedFiles.isNotEmpty()) mediaCleanup.request(orphanedFiles)
        commitSessionUpdate(updated.copy(updatedAt = System.currentTimeMillis()))
        showToast(if (st.settings.locale == AppLocale.EN_US) "Branch deleted" else "已删除当前分支")
    }

    /** 仅保留指定兄弟分支（及其后代），批量裁剪同一父节点下所有其余冗余兄弟分支并清理孤立本地附件。 */
    fun pruneOtherBranches(keepMessageId: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
        val st = _uiState.value
        if (st.isGenerating || st.activeSessionId?.let(::memoryWriteBusy) == true) return
        val session = st.activeSession?.takeIf { it.hasLoadedMessages } ?: return
        if (isCharacterSession(session.id) || session.id == streamingSessionId || streamingSessions.containsKey(session.id)) return
        val (updated, orphanedFiles) = session.pruneOtherBranches(keepMessageId)
        if (updated.messages.size == session.messages.size) return
        speechService.stopSpeaking()
        if (orphanedFiles.isNotEmpty()) mediaCleanup.request(orphanedFiles)
        commitSessionUpdate(updated.copy(updatedAt = System.currentTimeMillis()))
        showToast(if (st.settings.locale == AppLocale.EN_US) "Other branches removed" else "已清理多余分支")
    }

    private fun interruptInvocations(targetAid: String) {
        _creationStudioState.update { cur ->
            val records = cur.invocationsByMessageId[targetAid] ?: return@update cur
            cur.copy(invocationsByMessageId = cur.invocationsByMessageId + (targetAid to records.map {
                if (it.status == CharacterCallStatus.STREAMING) it.copy(status = CharacterCallStatus.ERROR) else it
            }))
        }
    }

    /**
     * 立即中止当前正在进行的流式回复（及可能关联的导演子角色调用）：
     * 首要推进 [activeStreamGeneration] 世代栅栏以封锁后台线程残余帧，随后将已接收的部分内容按 `ReplyStatus.STOPPED` 固化落盘并释放前台保活服务。
     */
    fun stopGenerating() {
        // Invalidate current stream generation FIRST so any in-flight background worker / trailing flush
        // on `streamWorkDispatcher` is strictly prevented from resurrecting `_liveReply` or enqueueing checkpoints!
        activeStreamGeneration.advance()
        streamJob?.cancel()
        streamJob = null
        val live = _liveReply.value
        val targetSid = streamingSessionId ?: _uiState.value.activeSessionId
        val targetAid = activeStreamAssistantId
        if (targetAid != null) interruptInvocations(targetAid)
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
            mediaCleanup.resume()
            if (wasGenerating) releaseKeepAlive()
        }
    }

    // MARK: - Streaming Engine with 1M Context, Recall & Self-Healing Retries

    /**
     * 启动单轮流式对话生成核心管线：
     * 1. 绑定路由凭证并解析个人托管 Key；
     * 2. 按需在发问前执行自动上下文压缩（含角色单聊压缩后自动沉淀记忆）；
     * 3. 0ms 本地召回相关已压缩历史片段（`recallRelevantHistory`）；
     * 4. 补传跨渠道作用域的历史与当前附件（含未知 OpenAI 中转站单文件探针降级）；
     * 5. 分流角色单聊知识检索、导演多智能体编排（`executeCreationDirectorTurn`）或标准单流推理（含 32K -> 1M 长上下文动态路由）。
     */
    private fun launchStreamReply(
        plan: SearchPlan,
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
        val request = accounts.beginChatRequest()
        val searchProvider = plan.target.provider
        val searchEnabled = plan.enabled
        val generation = activeStreamGeneration.advance()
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
                    showToast(if (request.settings.locale == AppLocale.EN_US) "Message and files restored to draft"
                        else "本轮附件未发出，已将消息和附件放回草稿")
                }
            }
            val initialDraft = prefixReply?.copy(status = ReplyStatus.STREAMING, stopReason = null, errorMessage = null)
                ?: loadedSessionById(sessionId)?.messages?.firstOrNull { it.id == assistantId }
                ?: ChatMessage(id = assistantId, role = "assistant", status = ReplyStatus.STREAMING)
            var draft = initialDraft
            var evidence: IndependentSearch? = null

            suspend fun sendAttempt(quota: ChatQuotaAttempt, settings: AppSettings, temporaryImages: MutableSet<String>) {
                if (activeStreamGeneration.get() != generation) return
                draft = evidence?.attach(initialDraft) ?: initialDraft
                if (!settings.hasActiveCredential) throw AiStreamException("请先登录账号或配置 API Key")
                val isCharSess = isCharacterSession(sessionId)
                val firstUserForTitle = currentHistory.firstOrNull { it.role == "user" } ?: currentQuestion
                val questionForTitle = ChatTitleGenerator.questionSummary(firstUserForTitle)
                val provisionalTitle = ChatTitleGenerator.provisionalTitle(questionForTitle, fallback = "新对话")
                val requestAiTitle = wantsTitle && !quota.backup && settings.effectiveAutoGenerateTitle && !isCharSess
                var parallelTitleLaunched = false
                if (requestAiTitle && !quota.hasNext && !settings.isUsingDeepSeekAccount && questionForTitle.isNotBlank()) {
                    parallelTitleLaunched = true
                    scheduleParallelTitleGeneration(
                        sessionId = sessionId,
                        provisionalTitle = provisionalTitle,
                        settings = settings,
                        question = questionForTitle,
                    )
                }
                // Character chats are eligible automatically. Sending excerpts off-channel still requires consent.
                val curSession = loadedSessionById(sessionId)
                val autoCompactActive = !quota.backup && MemoryAccess.allowsSummary(settings) &&
                    (isCharSess || settings.autoCompactEnabled && curSession?.autoCompact == true)
                if (prefixReply == null && curSession != null && autoCompactActive) {
                    val stats = withContext(Dispatchers.IO) {
                        ContextCompaction.inspectContextStats(
                            currentHistory, curSession.compactions, RequestUsage.contextVersion(curSession),
                            fixedMemories = curSession.fixedMemories,
                            readRuleText = { file -> attachmentStore.readTextForCompaction(file, 16_000) },
                        )
                    }
                    if (stats.shouldAutoCompact && sessionId !in _uiState.value.compactingProgress) {
                        val completed = coroutineScope {
                            // Stop the summary without aborting the user's pending reply.
                            var committed = false
                            val job = launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
                                committed = runCompactionInternal(sessionId, isAuto = true, purgeDisabled = false, settings = settings)
                            }
                            compactionJobs[sessionId] = job
                            try {
                                job.start()
                                job.join()
                                committed && !job.isCancelled
                            } finally {
                                if (compactionJobs[sessionId] === job) compactionJobs.remove(sessionId)
                            }
                        }
                        if (isCharSess && completed) {
                            maybeAutoExtractCharacterMemories(sessionId, force = true, settings = settings)
                        }
                    }
                }
                if (activeStreamGeneration.get() != generation) return

                // Resolve only this turn's visible branch. Never store a synthetic replay in the session.
                val latestSession = loadedSessionById(sessionId)
                val characterId = _creationStudioState.value.bindingsBySessionId[sessionId]
                    ?.takeIf { it.mode == SessionRoleMode.CHARACTER_CHAT }?.characterId
                val remembered = withContext(Dispatchers.IO) {
                    pictureMemory.images.lookup(sessionId, currentHistory, latestSession?.compactions,
                        currentQuestion, settings, characterId, continuing = prefixReply != null,
                        // A backup must not import a different account's shared library into this turn.
                        includeShared = !quota.backup)
                }
                if (activeStreamGeneration.get() != generation) return
                val imagePlan = pictureMemory.prepareShared(remembered.plan, settings, temporaryImages)
                if (activeStreamGeneration.get() != generation) return
                val recalled = remembered.text
                if (prefixReply == null && (recalled != null || remembered.rounds.isNotEmpty())) {
                    draft = draft.copy(recalledMemory = RecalledMemory(
                        roundNumbers = (recalled?.roundNumbers.orEmpty() + remembered.rounds).distinct().sorted(),
                        spanTitles = recalled?.spanTitles.orEmpty(),
                        blockText = recalled?.blockText,
                    ))
                    commitLiveReply(sessionId, draft, title = null)
                }
                val english = settings.locale == AppLocale.EN_US
                when (remembered.notice) {
                    ImageNotice.AMBIGUOUS -> showToast(if (english) "Several pictures match. Specify the name or turn."
                        else "找到了多张相似图片，请指定图片名称或轮次")
                    ImageNotice.MISSING -> showToast(if (english) "The original image is unavailable. Please attach it again."
                        else "找到了历史记录，但缺少原图，请重新发送")
                    ImageNotice.SHARED -> showToast(if (english) "Using an image you shared from another chat"
                        else "已引用你在其他对话共享的图片")
                    null -> Unit
                }

                // 3. Ensure any pending/cross-scope file uploads for current provider scope (1:1 iOS prepareFilesForRequest)
                val protocol = settings.effectiveProtocol
                val baseUrl = settings.effectiveBaseUrl
                val secret = settings.effectiveSecret
                val useAccount = settings.isUsingDeepSeekAccount
                val model = settings.effectiveModel(settings.thinkingEnabled)
                val attemptDraft = ReplyBilling.forAttempt(draft, settings, continuing = prefixReply != null)
                // A rejected continuation has no new usage and keeps the original reply's estimate.
                if (prefixReply == null) draft = attemptDraft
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
                            hasBackup = quota.hasNext,
                            generation = generation,
                            imagePlan = imagePlan,
                        )
                        if (activeStreamGeneration.get() != generation) return
                        currentHistory = refreshedPair.first
                        currentQuestion = refreshedPair.second
                    } catch (authOrQuotaEx: AiStreamException) {
                        if (quota.canAdvance(authOrQuotaEx)) throw authOrQuotaEx
                        if (activeStreamGeneration.get() != generation) return
                        recoverRejectedDraft()
                        logStore.record(AppLogLevel.ERROR, "attachment.prepare", ClientDiagnostics.failure(authOrQuotaEx))
                        _liveReply.value = null
                        commitLiveReply(
                            sessionId,
                            draft.copy(status = ReplyStatus.ERROR, errorMessage = authOrQuotaEx.message ?: "附件上传失败"),
                            title = null,
                        )
                        return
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
                    val recentTailText = currentHistory.takeLast(RETRIEVAL_CONTEXT_MESSAGES).joinToString("\n") { it.fullTextContent.ifBlank { it.content } }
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
                                roleQuestionPrefix = CharacterTurnPolicy.withOpening(
                                    currentHistory, CharacterCreationService.buildDynamicCharacterKnowledgePrefix(retrieval),
                                )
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
                                        quota = quota,
                                        generation = generation,
                                        sessionId = sessionId,
                                        assistantId = assistantId,
                                        initialDraft = draft,
                                        independentSearchText = evidence?.references.orEmpty(),
                                        allowNativeLinkReading = !searchProvider.isIndependent && evidence == null,
                                        imagePlan = imagePlan,
                                        currentHistory = currentHistory,
                                        currentQuestion = currentQuestion,
                                        latestReminder = latestReminder,
                                        wantsTitle = wantsTitle,
                                        settings = settings,
                                        group = boundGroup,
                                        cast = cast,
                                        groupLore = groupLore,
                                        submittedSettings = if (submittedDraft != null) request.settings else null,
                                        recoverDraft = ::recoverRejectedDraft,
                                    )
                                    return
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
                                        rosterForNames = cast,
                                    )
                                    roleQuestionPrefix = CharacterCreationService.buildDirectorTurnKnowledgePrefix(
                                        retrieval,
                                        rosterForNames = cast,
                                    )
                                }
                            }
                        }
                    }
                }

                // Proactive 1M context switch (ONLY near the true 32,768 limit when search is disabled & no URLs)
                // Also release sessionsRequiring1M once compaction shrinks effective context safely below 27K.
                val route = contextRoute(sessionId, currentHistory, currentQuestion, settings.searchEnabled)
                val statsFor1M = route.stats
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

                val requestSession = loadedSessionById(sessionId)
                val reply = LiveReply(attemptDraft, requestSession, prefixReply?.usage)
                val fixed = withContext(Dispatchers.Default) {
                    FixedMemories.project(requestSession?.fixedMemories.orEmpty(), currentHistory,
                        currentQuestion.content, imagePlan?.blocked.orEmpty(),
                        allowFocus = currentQuestion.files.isEmpty() && imagePlan?.hits.isNullOrEmpty())
                }
                val params = StreamChatParams(
                    protocol = protocol,
                    baseUrl = baseUrl,
                    secret = secret,
                    useAccount = useAccount,
                    model = model,
                    systemPrompt = roleSystemPromptOverride ?: settings.systemPrompt,
                    history = currentHistory,
                    compactions = requestSession?.compactions,
                    imageMemory = imagePlan,
                    question = qWithRecall,
                    documentQuery = currentQuestion.content,
                    fixedMemoryText = fixed.text,
                    independentSearchText = evidence?.references.orEmpty(),
                    allowNativeLinkReading = !isCharSess && !searchProvider.isIndependent && evidence == null,
                    focusedRuleSources = fixed.coveredSources,
                    prefixReply = prefixReply,
                    thinkingEnabled = settings.thinkingEnabled,
                    searchEnabled = settings.searchEnabled,
                    wantsTitle = requestAiTitle,
                    latestReminder = latestReminder,
                    omitExtendedFor1M = route.omitExtended,
                    maxOutputTokens = settings.maxOutputTokens,
                )
                val transport = turnTransport(params, generation, sessionId, settings)
                val streamCommitSeq = persistence.currentCommitSeq(sessionId)
                if (activeStreamGeneration.get() != generation) return
                activeStreamBaseSeq = streamCommitSeq
                try {
                    val requestFiles = withContext(streamWorkDispatcher) {
                        val delivery = LiveReplyDelivery(
                            reply, settings.visualEffectMode == VisualEffectMode.SMOOTH,
                            isCurrent = { activeStreamGeneration.get() == generation },
                            publish = { live -> activeStreamGeneration.publish(generation) { _liveReply.value = live } },
                            checkpoint = { live ->
                                val checkpointSeq = activeStreamBaseSeq
                                buildLiveCheckpointSession(sessionId, live, assistantId)?.let { session ->
                                    if (activeStreamGeneration.get() == generation) {
                                        persistence.enqueueCheckpoint(session, expectedCommitSeq = checkpointSeq)
                                    }
                                }
                            },
                        )
                        try {
                            quota.firstStream(transport) {
                                delivery.collect { accept -> transport.collect(params, accept) }
                            }
                        } finally {
                            if (reply.received || prefixReply == null) localDraft = reply.snapshot()
                        }
                    }

                    if (activeStreamGeneration.get() != generation) return
                    val finalTitle = reply.title ?: if (wantsTitle) provisionalTitle else null
                    draft = reply.complete(localDraft, continuing = prefixReply != null)
                    _liveReply.value = null
                    if (!commitLiveReply(sessionId, draft, title = finalTitle)) return
                    if (!quota.backup && submittedDraft != null) {
                        pictureMemory.afterReply(sessionId, currentQuestion, draft)
                        fixedNotes.afterReply(sessionId, currentQuestion, draft, request.settings)
                    }
                    if (requestAiTitle && !parallelTitleLaunched && reply.title.isNullOrBlank() &&
                        draft.stopReason != "refusal" && questionForTitle.isNotBlank()
                    ) {
                        scheduleParallelTitleGeneration(
                            sessionId = sessionId,
                            provisionalTitle = provisionalTitle,
                            settings = settings,
                            question = questionForTitle,
                        )
                    }
                    recordContext(requestSession, statsFor1M.estimatedProjectedTokens,
                        draft.usage, requestFiles, protocol, "reply", imagePlan)

                    // Silent background memory settlement for character conversations (every ~5 rounds)
                    if (!quota.backup && isCharacterSession(sessionId)) {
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
                        delay(POST_REPLY_BALANCE_DELAY_MS)
                        refreshBalance(force = true)
                        delay(BALANCE_FOLLOW_UP_DELAY_MS)
                        refreshBalance(force = true)
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: AiStreamException) {
                    if (quota.canAdvance(e)) throw e
                    if (!reply.received && DraftRecovery.shouldRestore(e.kind, transport.lastAttachments)) {
                        recoverRejectedDraft()
                    }
                    if (activeStreamGeneration.get() != generation) return
                    logStore.record(AppLogLevel.ERROR, "chatStore.stream", ClientDiagnostics.failure(e))
                    _liveReply.value = null
                    val errDraft = localDraft.copy(
                        status = ReplyStatus.ERROR,
                        errorMessage = e.message ?: "生成失败，请重试",
                    )
                    commitLiveReply(sessionId, errDraft, title = null)
                } catch (e: Exception) {
                    if (quota.canAdvance(e)) throw e
                    if (activeStreamGeneration.get() != generation) return
                    logStore.record(AppLogLevel.ERROR, "chatStore.stream", ClientDiagnostics.failure(e))
                    _liveReply.value = null
                    val errDraft = localDraft.copy(
                        status = ReplyStatus.ERROR,
                        errorMessage = AiStreamClient.friendlyNetworkErrorMessage(
                            e = e,
                            locale = settings.locale,
                            receivedAnyContent = reply.received,
                        ),
                    )
                    commitLiveReply(sessionId, errDraft, title = null)
                }
            }

            try {
                request.bind(protectBackup = true)
                if (!request.settings.hasActiveCredential) throw AiStreamException("请先登录账号或配置 API Key")
                val lookup = searchClient ?: WebSearchClient(webSearchStore, plan.target)
                evidence = IndependentSearch.run(lookup, searchProvider, searchEnabled, question.content, prefixReply) { tool ->
                    _liveReply.value = initialDraft.copy(blocks = listOf(tool), status = ReplyStatus.STREAMING)
                }
                if (activeStreamGeneration.get() != generation) return@launch
                evidence?.let { _liveReply.value = it.attach(initialDraft).copy(status = ReplyStatus.STREAMING) }
                withChatQuotas(request.settings, ::showToast) { quota ->
                    request.bind()
                    val selected = CharacterTurnPolicy.settings(quota.settings, isCharacterSession(sessionId))
                    val nativeSearch = searchEnabled && !searchProvider.isIndependent && evidence == null &&
                        (prefixReply == null || prefixReply.searchEnabled)
                    val settings = managedAccess.chatSettings(selected.copy(searchEnabled = nativeSearch), request.rank)
                    request.bind()
                    val temporaryImages = mutableSetOf<String>()
                    try {
                        sendAttempt(quota, settings, temporaryImages)
                    } finally {
                        if (temporaryImages.isNotEmpty()) pictureMemory.release(temporaryImages, settings)
                    }
                }
            } catch (problem: WebSearchException) {
                if (activeStreamGeneration.get() == generation) {
                    val detail = problem.userMessage(request.settings.locale)
                    val retry = loadedSessionById(sessionId)?.retryOriginal != null
                    _liveReply.value = null
                    commitLiveReply(sessionId, initialDraft.copy(status = ReplyStatus.ERROR, errorMessage = detail), title = null)
                    // An unsuccessful character retry restores the last good response, including its edit mark.
                    if (retry || isCharacterSession(sessionId)) showToast(detail)
                }
            } catch (_: CancellationException) {
                // Account revocation also cancels this job. Settle the same draft as a user stop.
                if (activeStreamGeneration.get() == generation) stopGenerating()
            } catch (e: Exception) {
                // Preparation, director planning and synthesis can fail outside the regular stream loop.
                if (activeStreamGeneration.get() == generation) {
                    interruptInvocations(assistantId)
                    val current = loadedSessionById(sessionId)?.messages?.firstOrNull { it.id == assistantId }
                    if (current?.status?.isLive == true) {
                        val partial = _liveReply.value?.takeIf { it.id == assistantId } ?: draft
                        logStore.record(AppLogLevel.ERROR, "chatStore.turn", ClientDiagnostics.failure(e))
                        commitLiveReply(sessionId, partial.copy(
                            status = ReplyStatus.ERROR,
                            errorMessage = if (e is CastTurnException) {
                                if (_uiState.value.settings.locale == AppLocale.EN_US) e.reason.en else e.reason.zh
                            } else if (e is AiStreamException && e.message != null) {
                                e.message
                            } else AiStreamClient.friendlyNetworkErrorMessage(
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
                    mediaCleanup.resume()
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
        hasBackup: Boolean,
        generation: Long,
        imagePlan: ImageMemoryPlan?,
    ): Pair<List<ChatMessage>, ChatMessage> {
        val isOpenAIRelay = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == ApiProtocol.OPENAI
        if (isOpenAIRelay && aiClient.openAIFileStyleFor(settings.effectiveBaseUrl) == OpenAIFileStyle.UNSUPPORTED) {
            return history to question
        }

        // Inspect uncompacted active context turns + carried rule attachments in compacted spans + current question
        val activeFileGroups = ArrayList<List<FileAttachment>>()
        val fixedItems = loadedSessionById(sessionId)?.fixedMemories.orEmpty()
        val projected = withContext(Dispatchers.IO) {
            val sources = FixedMemories.project(fixedItems, history, question.content, imagePlan?.blocked.orEmpty(),
                allowFocus = question.files.isEmpty() && imagePlan?.hits.isNullOrEmpty()).coveredSources
            val forWire = FixedRuleFocus.history(history, compactions, sources)
            val base = ContextCompaction.projectContextItems(
                forWire,
                compactions,
                documentQuery = question.content,
                currentFiles = question.files,
                canSendImage = { file -> file.canReferenceFrom(currentScope) || attachmentStore.localFile(file) != null },
                readRuleText = { file -> attachmentStore.readTextForCompaction(file, 16_000) },
            ) { file ->
                attachmentStore.localFile(file)?.length()
            }
            val available: (FileAttachment) -> Boolean = { file ->
                file.canReferenceFrom(currentScope) || attachmentStore.localFile(file) != null
            }
            val selected = imagePlan?.project(base, forWire, question.files, question.content, available) ?: base
            ContextTransmission.distinctUploads(selected, question.files, available)
        }
        for (item in projected) {
            when (item) {
                is ProjectedContextItem.Compaction -> if (item.carriedFiles.isNotEmpty()) {
                    activeFileGroups.add(item.carriedFiles)
                }
                is ProjectedContextItem.Round -> if (item.round.question.files.isNotEmpty() &&
                    imagePlan?.hits?.none { it.external && it.id == item.round.question.id } != false) {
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

        // On unknown OpenAI relays, probe a single file first: ONLY endpoint-level rejections
        // (404/405/501, OpenAIFilesEndpointUnsupported, OpenAIFileBlockRejected) cache UNSUPPORTED.
        // Single-file HTTP 400 (e.g. unsupported_file_type) MUST NEVER poison the endpoint capability cache.
        if (isOpenAIRelay && aiClient.openAIFileStyleFor(settings.effectiveBaseUrl) == OpenAIFileStyle.UNKNOWN) {
            val (firstFile, firstLocal) = pending[0]
            startIdx = 1
            try {
                val sid = aiClient.uploadFile(firstLocal, firstFile, settings)
                uploaded[firstFile] = firstFile.copy(serverId = sid, serverIdScope = currentScope)
            } catch (e: AiStreamException) {
                if (e.httpStatus == 401 || e.httpStatus == 402) throw e
                if (e.httpStatus in setOf(404, 405, 501) ||
                    e.kind is AiFailureKind.OpenAIFilesEndpointUnsupported ||
                    e.kind is AiFailureKind.OpenAIFileBlockRejected
                ) {
                    aiClient.cacheOpenAIFileStyle(settings.effectiveBaseUrl, OpenAIFileStyle.UNSUPPORTED)
                    return history to question
                }
                if (hasBackup && isQuotaUnavailable(e)) throw e
                logStore.record(AppLogLevel.WARN, "attachment.scopeUpload", ClientDiagnostics.failure(e))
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
                                    } else if (isOpenAIRelay && (
                                            e.httpStatus in setOf(404, 405, 501) ||
                                                e.kind is AiFailureKind.OpenAIFilesEndpointUnsupported ||
                                                e.kind is AiFailureKind.OpenAIFileBlockRejected
                                            )
                                    ) {
                                        aiClient.cacheOpenAIFileStyle(settings.effectiveBaseUrl, OpenAIFileStyle.UNSUPPORTED)
                                    abortUnsupported.set(true)
                                } else if (hasBackup && isQuotaUnavailable(e)) {
                                    fatalAuthErr.compareAndSet(null, e)
                                } else {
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

    private fun turnTransport(
        params: StreamChatParams, generation: Long, sessionId: String, settings: AppSettings,
    ) = TurnTransport(
        aiClient, params,
        refresh = { scope, sent, count ->
            withContext(Dispatchers.Main.immediate) {
                if (activeStreamGeneration.get() != generation) throw CancellationException()
                refreshRequestFiles(generation, sessionId, settings, scope, sent, count, params.question.id)
            }
        },
        onLongContext = {
            withContext(Dispatchers.Main.immediate) {
                if (activeStreamGeneration.get() != generation) throw CancellationException()
                rememberLongContext(sessionId, settings)
            }
        },
        onOmittedImage = ::recordOmittedHistoryImage,
        stream = { aiClient.streamChat(it, null, markUnsent = settings.autoUseOtherQuotas) },
    )

    private fun rememberLongContext(sessionId: String, settings: AppSettings) {
        sessionsRequiring1M.add(sessionId)
        if (settings.searchEnabled) {
            showToast(if (settings.locale == AppLocale.EN_US) "Context exceeds 32K. Web search is off for this turn."
                else "当前对话超过 32K，已切至长上下文模式，本轮暂不联网搜索")
        }
    }

    private fun recordOmittedHistoryImage() {
        logStore.record(AppLogLevel.WARN, "request.attachments", "skip=1 cause=invalid-history-image")
    }

    private suspend fun refreshRequestFiles(
        generation: Long, sessionId: String, settings: AppSettings, scope: String,
        sent: Set<FileAttachment>, count: Int, questionId: String,
    ): Pair<List<ChatMessage>, ChatMessage>? {
        if (!reuploadInvalidatedFiles(sessionId, sent, settings, scope, generation)) return null
        delay(count * 1000L)
        if (activeStreamGeneration.get() != generation) throw CancellationException()
        val path = loadedSessionById(sessionId)?.visibleMessages() ?: return null
        val index = path.indexOfFirst { it.id == questionId }
        return if (index < 0) null else path.subList(0, index) to path[index]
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
            if (file !in visibleFiles || !file.canReferenceFrom(currentScope)) continue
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
        protocol: ApiProtocol, stage: String, imagePlan: ImageMemoryPlan?,
    ) {
        if (wire == null) return
        val requested = imagePlan?.hits.orEmpty()
        val omittedRecall = requested.isNotEmpty() && wire.includedHistory().let { sent ->
            requested.any { hit -> sent.none { !it.carried && it.ownerId == hit.id && it.fileId == hit.file.id } }
        }
        if (omittedRecall && _uiState.value.activeSessionId == session?.id && stage != "synthesis") {
            showToast(if (_uiState.value.settings.locale == AppLocale.EN_US)
                "A matching photo could not be included. Attach it again to check details."
                else "找到了相关图片，但这次未能全部带入。核对细节时请重新附图。")
        }
        val description = contextDiagnostics.describe(session, estimate, usage, wire, protocol, stage) ?: return
        val missing = wire.omittedHistoryCount
        logStore.record(if (missing > 0) AppLogLevel.WARN else AppLogLevel.INFO, "request.context", description)
        if (!omittedRecall && missing > 0 && _uiState.value.activeSessionId == session?.id && stage != "synthesis") {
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
        val firstUser = updatedMsgs.firstOrNull { it.role == "user" }
        val allowAutoTitle = sessionId !in manuallyRenamedSessions &&
            ChatTitleGenerator.isProvisionalTitle(session.title, firstUser)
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

    private fun memoryWriteBusy(sessionId: String): Boolean {
        if (streamingSessionId != sessionId && compactionJobs[sessionId]?.isActive != true &&
            sessionId !in _uiState.value.compactingProgress
        ) return false
        showToast(if (_uiState.value.settings.locale == AppLocale.EN_US) "Wait for the reply or summary to finish"
            else "请等待当前回复或压缩完成")
        return true
    }

    /** 手动触发当前会话的上下文记忆压缩；若当前第三方渠道尚未获得摘要外发授权，则弹出单次/长期授权确认框。 */
    fun compactSession(sessionId: String, purgeDisabled: Boolean = false) {
        if (historyMutationBusy() || memoryWriteBusy(sessionId)) return
        val state = _uiState.value
        if (state.activeSessionId != sessionId) return
        if (MemoryAccess.allowsSummary(state.settings)) startManualCompaction(sessionId, purgeDisabled)
        else memoryApproval.request(MemoryApproval.Operation.SUMMARY, sessionId, state.settings) {
            startManualCompaction(sessionId, purgeDisabled)
        }
    }

    private fun startManualCompaction(sessionId: String, purgeDisabled: Boolean) {
        if (historyMutationBusy() || memoryWriteBusy(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val request = accounts.beginChatRequest()
        val job = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            val release = backgroundSessions.pin(session)
            try {
                request.bind()
                runCompactionInternal(sessionId, isAuto = false, purgeDisabled = purgeDisabled, settings = request.settings)
            } finally {
                release()
                if (compactionJobs[sessionId] == coroutineContext[Job]) compactionJobs.remove(sessionId)
            }
        }
        compactionJobs[sessionId] = job
        job.start()
    }

    /** 取消指定会话正在执行的自动或手动上下文压缩任务（不影响排在其后的待发送聊天回复）。 */
    fun stopCompaction(sessionId: String) {
        compactionJobs.remove(sessionId)?.cancel()
        _uiState.update { it.copy(compactingProgress = it.compactingProgress - sessionId) }
        showToast(L10n.t("compactMemoryAborted", _uiState.value.settings.locale))
    }

    private suspend fun runCompactionInternal(
        sessionId: String, isAuto: Boolean, purgeDisabled: Boolean, settings: AppSettings = _uiState.value.settings,
    ): Boolean {
        val session = loadedSessionById(sessionId) ?: return false
        val visible = session.visibleMessages()
        val existingCompactions = if (purgeDisabled) session.compactions?.filterNot { it.disabled == true } else session.compactions
        val ruleTextCache = CompactionRuleTextCache.forAttachmentStore(attachmentStore)
        val targets = withContext(Dispatchers.IO) {
            ContextCompaction.selectBatchCompactionTargets(visible, existingCompactions, isAuto,
                RequestUsage.contextVersion(session), session.fixedMemories) { file ->
                ruleTextCache.readOrLoad(file, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
            }
        }
        val locale = settings.locale
        if (targets.isEmpty()) {
            if (!isAuto) showToast(L10n.t("compactMemoryEmpty", locale))
            return false
        }

        val before = resolvedContextStats(session, ruleTextCache)
        val runId = UUID.randomUUID().toString().take(8)
        val approvedScope = MemoryAccess.scope(settings)
        if (isAuto && summaryGate.blocked(sessionId, approvedScope, targets)) return false
        val summarizer = SponsoredSummarizer(aiClient, attachmentStore, ruleTextCache)
        val batch = CompactionBatch(
            initial = session,
            visible = visible,
            targets = targets,
            source = if (isAuto) CompactionSource.AUTO else CompactionSource.MANUAL,
            purgeDisabled = purgeDisabled,
            current = {
                val live = _uiState.value.settings
                if (MemoryAccess.scope(live) != approvedScope || isAuto && !MemoryAccess.allowsSummary(live)) {
                    throw CancellationException("压缩权限或渠道已变更")
                }
                loadedSessionById(sessionId)
            },
            publish = { next ->
                commitSessionUpdate(next)
                contextDiagnostics.noteBatch(next, runId)
            },
            progress = { value ->
                _uiState.update { it.copy(compactingProgress = it.compactingProgress + (sessionId to value)) }
            },
            record = { warning, message ->
                logStore.record(if (warning) AppLogLevel.WARN else AppLogLevel.INFO,
                    "compaction.segment", "run=$runId $message")
            },
            generate = summarizer::generate,
        )
        batch.ruleTextCache = ruleTextCache
        logStore.record(AppLogLevel.INFO, "compaction.start",
            "run=$runId auto=$isAuto total=${targets.size} rounds=${before.totalRounds} " +
                "beforeText=${before.estimatedProjectedTokens} previousInput=${before.lastMeasuredInputTokens} " +
                "docs=${before.carriedDocs} images=${before.carriedImages}")
        acquireKeepAlive()
        try {
            batch.run()
            val ok = batch.accepted
            val finalTotal = batch.total
            val stored = ok == 0 || persistence.confirmStored(sessionId)
            val complete = batch.completeAndStored(stored)
            if (complete) summaryGate.committed(sessionId, approvedScope, targets)
            else batch.firstRejectedReply?.let { summaryGate.pause(sessionId, approvedScope, it) }
            val after = loadedSessionById(sessionId)?.let {
                resolvedContextStats(it, ruleTextCache)
            }
            logStore.record(if (complete) AppLogLevel.INFO else AppLogLevel.WARN, "compaction.batch",
                "run=$runId auto=$isAuto accepted=$ok stored=$stored total=$finalTotal failed=${batch.failed} " +
                    "skipped=${batch.skipped} paused=${batch.paused} beforeText=${before.estimatedProjectedTokens} " +
                    "afterText=${after?.estimatedProjectedTokens} raw=${after?.uncompactedRounds} " +
                    "docs=${after?.carriedDocs} images=${after?.carriedImages} " +
                    "tail=${after?.recentOriginalRounds} gaps=${after?.uncoveredRoundRanges?.size} " +
                    "usageCount=${batch.inputCount} outputCount=${batch.outputCount} " +
                    "summaryInput=${batch.input.takeIf { batch.inputCount > 0 }} " +
                    "summaryOutput=${batch.output.takeIf { batch.outputCount > 0 }}")
            if (!stored) {
                showToast(if (locale == AppLocale.EN_US) "Summary not saved yet. Retrying local storage."
                    else "摘要尚未保存，正在重试写入。请检查设备存储空间")
            } else if (!batch.paused && ok == 0 && batch.onlyNoSavings) {
                // A short block may already be cheaper than the summary and its envelope.
                // Keep the original, don't claim a successful merge or report a service failure.
                if (!isAuto) showToast(L10n.t("compactMemoryNoSavings", locale))
            } else if (batch.paused || isAuto && !complete) {
                val reason = batch.lastError?.takeIf { it.startsWith("HTTP ") }
                val cause = reason?.let { " ($it)" }.orEmpty()
                showToast(if (locale == AppLocale.EN_US) {
                    "Summary paused$cause. $ok/$finalTotal saved. ${batch.failed} failed, ${batch.skipped} pending. Retry in Memory."
                } else {
                    "整理已暂停$cause。已保存 $ok/$finalTotal 段，失败 ${batch.failed} 段，待处理 ${batch.skipped} 段。原文已保留，可在记忆管理中重试。"
                })
            } else if (!isAuto) {
                when {
                    ok == finalTotal -> showToast(L10n.t("compactMemorySuccess", locale))
                    ok > 0 -> showToast(
                        L10n.t("compactMemoryPartial", locale)
                            .replace("{succeeded}", ok.toString())
                            .replace("{total}", finalTotal.toString())
                            .replace("{reason}", batch.lastError ?: "未完成")
                            .replace("{remaining}", (finalTotal - ok).toString())
                    )
                    else -> showToast(
                        L10n.t("compactMemoryFailedDetail", locale)
                            .replace("{reason}", batch.lastError ?: "请稍后再试")
                    )
                }
            }
            return complete
        } catch (e: CancellationException) {
            if (compactionJobs[sessionId] == null && loadedSessionById(sessionId) != null) {
                batch.firstRejectedReply?.let { summaryGate.pause(sessionId, approvedScope, it) }
            }
            logStore.record(AppLogLevel.INFO, "compaction.cancel", "run=$runId accepted=${batch.accepted} total=${batch.total}")
            throw e
        } finally {
            val currentJob = compactionJobs[sessionId]
            if (currentJob == null || currentJob === kotlin.coroutines.coroutineContext[Job]) {
                _uiState.update { it.copy(compactingProgress = it.compactingProgress - sessionId) }
            }
            releaseKeepAlive()
        }
    }

    private fun attachmentBytes(file: FileAttachment): Long? =
        runCatching { attachmentStore.localFile(file)?.length() }.getOrNull()

    private suspend fun contextRoute(
        sessionId: String,
        history: List<ChatMessage>,
        question: ChatMessage,
        search: Boolean,
        documentQuery: String = question.content,
    ): ContextRouting.Selection {
        val session = loadedSessionById(sessionId)
        val previouslyLong = sessionId in sessionsRequiring1M
        val selection = withContext(Dispatchers.IO) {
            ContextRouting.selectWithRuleText(history, session, question, previouslyLong, search, ::attachmentBytes,
                documentQuery = documentQuery, readRuleText = { file -> attachmentStore.readTextForCompaction(file, 16_000) })
        }
        if (selection.keepLongContext) sessionsRequiring1M.add(sessionId)
        else sessionsRequiring1M.remove(sessionId)
        return selection
    }

    internal suspend fun resolvedContextStats(
        session: ChatSession,
        ruleTextCache: CompactionRuleTextCache? = null,
    ): ContextStats = withContext(Dispatchers.IO) {
        ContextCompaction.inspectContextStats(
            session.visibleMessages(), session.compactions, RequestUsage.contextVersion(session), ::attachmentBytes,
            fixedMemories = session.fixedMemories,
            readRuleText = { file ->
                ruleTextCache?.readOrLoad(file, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
                    ?: attachmentStore.readTextForCompaction(file, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
            },
        )
    }

    internal suspend fun memoryAttachmentOptions(session: ChatSession): List<MemoryAttachments.Option> =
        withContext(Dispatchers.IO) {
            MemoryAttachments.list(session, ::attachmentBytes)
        }

    internal fun setMemoryAttachmentExcluded(sessionId: String, key: String, excluded: Boolean) {
        if (historyMutationBusy()) return
        if (streamingSessionId == sessionId || compactionJobs[sessionId]?.isActive == true) {
            showToast("请等待当前回复或整理结束后再修改")
            return
        }
        val session = _uiState.value.activeSession?.takeIf { it.id == sessionId && it.hasLoadedMessages } ?: return
        val next = MemoryAttachments.setExcluded(session, key, excluded, System.currentTimeMillis())
        if (next !== session && excluded) fixedNotes.forget(setOf(sessionId))
        if (next !== session) commitSessionUpdate(next)
    }

    /** 保存用户手工校订后的某段上下文压缩摘要文本，并重新估算其投影 Token 消耗。 */
    fun updateCompactionSummary(sessionId: String, spanId: String, newSummary: String) {
        if (historyMutationBusy() || memoryWriteBusy(sessionId)) return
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

    /** 停用单个压缩摘要片段以在上下文中恢复原始对话轮次（角色单聊锁定开启压缩，禁止停用）。 */
    fun disableCompactionSpan(sessionId: String, spanId: String) {
        if (historyMutationBusy() || memoryWriteBusy(sessionId)) return
        if (isCharacterSession(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, changed) = ContextCompaction.disableSpan(spanId, session.compactions)
        if (!changed) return
        commitSessionUpdate(session.copy(compactions = next, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryRestoredToast", _uiState.value.settings.locale))
    }

    /** 一键停用当前普通会话的全部压缩片段并关闭该会话自动压缩（支持随后撤销恢复）。 */
    fun disableAllCompactions(sessionId: String) {
        if (historyMutationBusy() || memoryWriteBusy(sessionId)) return
        if (isCharacterSession(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, count) = ContextCompaction.disableAllSpans(session.compactions)
        if (count <= 0) return
        commitSessionUpdate(session.copy(compactions = next, autoCompact = false, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryRestoreAllToastUndoHint", _uiState.value.settings.locale))
    }

    /** 撤销“全部还原原文”操作，重新启用已停用的历史压缩片段。 */
    fun enableDisabledCompactions(sessionId: String) {
        if (historyMutationBusy() || memoryWriteBusy(sessionId)) return
        val session = loadedSessionById(sessionId) ?: return
        val (next, count) = ContextCompaction.enableDisabledSpans(session.compactions)
        if (count <= 0) return
        commitSessionUpdate(session.copy(compactions = next, compactionsUpdatedAt = System.currentTimeMillis()))
        showToast(L10n.t("compactMemoryUndoRestoreToast", _uiState.value.settings.locale).replace("{count}", count.toString()))
    }

    /** 切换单个会话的自动上下文压缩开关；重新开启时自动清除该会话此前的压缩失败熔断记录。 */
    fun setSessionAutoCompact(sessionId: String, enabled: Boolean) {
        if (historyMutationBusy() || memoryWriteBusy(sessionId)) return
        if (isCharacterSession(sessionId) && !enabled) return
        val session = loadedSessionById(sessionId) ?: return
        if (enabled && !_uiState.value.settings.autoCompactEnabled) {
            updateSettings { it.copy(autoCompactEnabled = true) }
        }
        if (enabled) summaryGate.forget(sessionId)
        commitSessionUpdate(session.copy(autoCompact = enabled))
        val settings = _uiState.value.settings
        val locale = settings.locale
        val message = when {
            !enabled -> L10n.t("contextStatusAutoCompactOffToast", locale)
            MemoryAccess.allowsSummary(settings) -> L10n.t("contextStatusAutoCompactOnToast", locale)
            locale == AppLocale.EN_US -> "Saved. Allow RankAI summaries in Settings to start."
            else -> "已保存，授权 RankAI 后自动整理才会生效"
        }
        showToast(message)
    }

    /** 切换全局普通会话自动压缩总开关（不影响固定开启压缩的角色单聊会话）。 */
    fun setGlobalAutoCompact(enabled: Boolean) {
        if (historyMutationBusy()) return
        if (enabled) updateSettings { it.copy(autoCompactEnabled = true) }
        else turnOffOrdinaryCompaction(restoreSpans = false)
    }

    /** 全局关闭普通对话自动压缩，并批量将所有普通会话中的已压缩段落还原为原文。 */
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
                        ?.let { timelineProjection.build(it) } ?: cur.activeTimeline,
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
                mediaCleanup.resume()
            }
        }
    }

    private fun buildHandoffTextFromSnapshot(
        title: String,
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
    ): String = ContextCompaction.buildHandoffPrompt(
        title = title,
        visibleMessages = visibleMessages,
        compactions = compactions,
        readRuleText = { file -> attachmentStore.readTextForCompaction(file, 16_000) },
    )

    /** 异步在 IO 线程读取规则附件并构造接力文本，完成后在主线程回调（不阻塞 UI 帧）。 */
    fun buildHandoffTextAsync(sessionId: String, onReady: (String?) -> Unit) {
        val session = loadedSessionById(sessionId) ?: run {
            onReady(null)
            return
        }
        val title = session.title
        val visible = session.visibleMessages()
        val compactions = session.compactions
        viewModelScope.launch {
            val prompt = withContext(Dispatchers.IO) {
                buildHandoffTextFromSnapshot(title, visible, compactions)
            }
            onReady(prompt.takeIf { it.isNotBlank() })
        }
    }

    /** 将指定会话的记忆摘要接力至新对话（IO 线程读规则原件后在主线程重校验状态并创建新对话，绝不阻塞 UI 也不覆盖已有草稿）。 */
    fun handoffToNewChat(sessionId: String) {
        if (historyMutationBusy() || !requireStudioBindings()) return
        val session = loadedSessionById(sessionId) ?: return
        val binding = _creationStudioState.value.bindingsBySessionId[sessionId]
        val groupId = binding?.takeIf { it.mode == SessionRoleMode.CREATION_SESSION }?.groupId
        val draftKey = DraftReads.key(null, binding?.takeIf { groupId != null })
        if (!draftTextBySession[draftKey].isNullOrEmpty() || !draftFilesBySession[draftKey].isNullOrEmpty() ||
            draftReads.pending(draftKey) > 0
        ) {
            showToast("新对话已有未发送的草稿，请先保存或发送后再接力")
            return
        }
        if (groupId != null && _creationStudioState.value.groupById(groupId) == null) {
            showToast("原项目不存在，未创建接力对话")
            return
        }
        val title = session.title
        val visible = session.visibleMessages()
        val compactions = session.compactions
        viewModelScope.launch {
            val prompt = withContext(Dispatchers.IO) {
                buildHandoffTextFromSnapshot(title, visible, compactions)
            }
            if (prompt.isBlank()) return@launch
            if (historyMutationBusy() || !requireStudioBindings()) return@launch
            val currentBinding = _creationStudioState.value.bindingsBySessionId[sessionId]
            val currentGroupId = currentBinding?.takeIf { it.mode == SessionRoleMode.CREATION_SESSION }?.groupId
            val currentDraftKey = DraftReads.key(null, currentBinding?.takeIf { currentGroupId != null })
            if (!draftTextBySession[currentDraftKey].isNullOrEmpty() ||
                !draftFilesBySession[currentDraftKey].isNullOrEmpty() ||
                draftReads.pending(currentDraftKey) > 0
            ) {
                showToast("新对话已有未发送的草稿，请先保存或发送后再接力")
                return@launch
            }
            if (currentGroupId != null) {
                if (_creationStudioState.value.groupById(currentGroupId) == null) {
                    showToast("原项目不存在，未创建接力对话")
                    return@launch
                }
                startNewCreationSession(currentGroupId)
            } else newChat(silentIfAlreadyNew = true)
            updateComposerText(prompt)
            showToast(L10n.t("handoffNewChatToast", _uiState.value.settings.locale))
        }
    }

    // MARK: - Session Management & Drawer Search

    /** 更新侧边栏搜索关键词：先行过滤本地驻留标题实现零延迟反馈，再经 120ms 防抖发起跨分页 SQLite FTS 全文检索。 */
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
            delay(SEARCH_DEBOUNCE_MS)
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
            if (!refresh) delay(SEARCH_DEBOUNCE_MS)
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

    private fun triggerSearchIndexBackfill(afterImport: Boolean = false) {
        searchBackfillJob?.cancel()
        searchBackfillJob = viewModelScope.launch(storage.searchWriter) {
            try {
                if (afterImport) searchIndex.fenceImportWriters()
                // Invalidating an import also invalidates previously scheduled writers.
                val generation = searchIndex.writeGeneration
                delay(SEARCH_BACKFILL_DELAY_MS)
                val covered = searchIndex.covers(db.searchJournal.identity)
                if (!covered) checkCatalogIntegrity(generation)
                storage.indexer.backfill(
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
                    delay(DEFERRED_CATALOG_AUDIT_DELAY_MS)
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
        if (db.reconcileCatalog()) {
            withContext(Dispatchers.Main) { refreshStoredPage(generation) }
        }
    }

    private suspend fun refreshStoredPage(generation: Long = searchIndex.writeGeneration) {
        val version = catalogChange
        val epoch = historyEpoch
        if (historyMutationBusy() || _uiState.value.importingHistory) return
        try {
            val (page, count) = persistence.runSerializedRead {
                studioHistory.ordinary() to db.catalog.count()
            }
            if (generation == searchIndex.writeGeneration && version == catalogChange && epoch == historyEpoch &&
                !persistence.hasPendingOrFailedWrites() && !historyMutationBusy() && !_uiState.value.importingHistory
            ) {
                acceptPage(page, count)
                _uiState.update { it.copy(sessionCount = count) }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (failure: Exception) {
            logStore.record(AppLogLevel.ERROR, "history.refresh", ClientDiagnostics.failure(failure))
        }
    }

    /** 切换单条历史会话的置顶状态并仅持久化元数据。 */
    fun togglePin(id: String) {
        if (historyMutationBusy()) return
        val target = loadedSessionById(id) ?: catalogById[id]?.toMetadataSession() ?: return
        val nextPinned = !target.isPinned
        val updated = target.copy(isPinned = nextPinned, pinnedAt = if (nextPinned) System.currentTimeMillis() else null)
        commitSessionUpdate(updated, metadataOnly = true)
    }

    /** 批量置顶或取消置顶选中的多条会话（通过串行化目录事务落盘后重排分页）。 */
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

    /** 手动重命名会话标题，并登记至 `manuallyRenamedSessions` 防止后续首轮流式回复自动标题覆盖用户命名。 */
    fun renameSession(id: String, newTitle: String) {
        if (historyMutationBusy()) return
        val clean = newTitle.trim()
        if (clean.isEmpty()) return
        val target = loadedSessionById(id) ?: catalogById[id]?.toMetadataSession() ?: return
        titleJobs.remove(id)?.cancel()
        manuallyRenamedSessions.add(id)
        commitSessionUpdate(target.copy(title = clean, updatedAt = System.currentTimeMillis()), metadataOnly = true)
    }

    /** 判断当前回合完成后是否需要自动总结会话标题（首轮、首轮重试/编辑/续写或仍停留在原始截断临时标题时自动补齐；角色单聊及手动重命名会话严格跳过）。 */
    private fun shouldAutoTitleSession(
        session: ChatSession,
        history: List<ChatMessage>,
        question: ChatMessage,
    ): Boolean {
        if (session.id in manuallyRenamedSessions || isCharacterSession(session.id)) return false
        if (session.title.isBlank()) return true
        val firstUser = history.firstOrNull { it.role == "user" } ?: question
        return ChatTitleGenerator.isProvisionalTitle(session.title, firstUser)
    }

    /** 在发送首条消息时立刻并行依据用户输入需求生成会话标题（不等主回复完成）；仅在会话仍存在且未被用户手动重命名时以元数据方式写回。 */
    private fun scheduleParallelTitleGeneration(
        sessionId: String,
        provisionalTitle: String,
        settings: AppSettings,
        question: String,
    ) {
        if (sessionId in manuallyRenamedSessions || !settings.hasActiveCredential || question.isBlank()) return
        titleJobs.remove(sessionId)?.cancel()
        lateinit var job: Job
        job = viewModelScope.launch {
            try {
                val generated = withContext(Dispatchers.IO) {
                    ChatTitleGenerator.generate(aiClient, settings, question) { reason ->
                        logStore.record(AppLogLevel.WARN, "chatStore.autoTitle", "parallel:$reason")
                    }
                } ?: return@launch
                if (sessionId in manuallyRenamedSessions || sessionId !in catalogById) return@launch
                val target = loadedSessionById(sessionId) ?: catalogById[sessionId]?.toMetadataSession() ?: return@launch
                val firstUser = if (target.hasLoadedMessages) {
                    target.visibleMessages().firstOrNull { it.role == "user" }
                } else null
                val stillProvisional = target.title.isBlank() ||
                    target.title == provisionalTitle ||
                    ChatTitleGenerator.isProvisionalTitle(target.title, firstUser)
                if (!stillProvisional) return@launch
                if (generated != target.title) {
                    commitSessionUpdate(target.copy(title = generated), metadataOnly = true)
                }
            } finally {
                if (titleJobs[sessionId] === job) titleJobs.remove(sessionId)
            }
        }
        titleJobs[sessionId] = job
    }

    /** 用户手动触发「AI 生成标题」：依据该会话首条用户输入需求调用当前有效渠道重新提炼概括标题并原子落盘。 */
    fun regenerateSessionTitle(sessionId: String) {
        if (historyMutationBusy()) return
        val locale = _uiState.value.settings.locale
        if (isCharacterSession(sessionId)) return
        if (!_uiState.value.settings.hasActiveCredential) {
            showToast(L10n.t("aiTitleFailed", locale))
            return
        }
        titleJobs.remove(sessionId)?.cancel()
        val request = accounts.beginChatRequest()
        lateinit var job: Job
        job = viewModelScope.launch {
            try {
                request.bind()
                val authorized = managedAccess.chatSettings(request.settings, request.rank)
                val source = loadFullSession(sessionId)
                if (source == null || sessionId !in catalogById) return@launch
                val firstUser = source.visibleMessages().firstOrNull { it.role == "user" }
                val qText = firstUser?.let(ChatTitleGenerator::questionSummary).orEmpty()
                if (qText.isBlank()) {
                    showToast(L10n.t("aiTitleNoContent", locale))
                    return@launch
                }
                showToast(L10n.t("aiGeneratingTitle", locale))
                val generated = withContext(Dispatchers.IO) {
                    ChatTitleGenerator.generate(aiClient, authorized, qText) { reason ->
                        logStore.record(AppLogLevel.WARN, "chatStore.autoTitle", "manual:$reason")
                    }
                }
                if (generated.isNullOrBlank()) {
                    showToast(L10n.t("aiTitleFailed", locale))
                    return@launch
                }
                if (sessionId !in catalogById) return@launch
                val latest = loadedSessionById(sessionId) ?: catalogById[sessionId]?.toMetadataSession() ?: return@launch
                commitSessionUpdate(latest.copy(title = generated, updatedAt = System.currentTimeMillis()), metadataOnly = true)
                showToast(L10n.t("aiTitleUpdated", locale).replace("{title}", generated))
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                showToast(L10n.t("aiTitleFailed", locale))
            } finally {
                if (titleJobs[sessionId] === job) titleJobs.remove(sessionId)
            }
        }
        titleJobs[sessionId] = job
    }

    /** 将指定会话完整克隆为一个独立新分支会话（自动继承原创作项目绑定并生成不重名的分支标题；角色单聊不支持克隆分支）。 */
    fun branchSession(id: String) {
        if (historyMutationBusy()) return
        cancelCharacterOpen()
        // 克隆分支会切换到新会话，先停止原会话朗读（FL-50）。
        speechService.stopSpeaking()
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

    /** 删除单条历史会话及其独占草稿与关联索引。 */
    fun deleteSession(id: String) = deleteSessions(setOf(id))

    /** 批量删除指定 ID 集合的历史会话。 */
    fun deleteSessions(ids: Set<String>) {
        if (ids.isNotEmpty()) deleteHistory(ids.toSet(), clearAll = false)
    }

    /** 清空本地全部历史对话记录、孤儿附件及搜索索引。 */
    fun clearAllSessions() = deleteHistory(emptySet(), clearAll = true)

    private fun canCleanMedia(): Boolean {
        val state = _uiState.value
        return state.historyLoaded && studioBindingsReady && !state.historyLoadFailed &&
            !state.isGenerating && !state.importingHistory && !state.migratingLegacyData &&
            !deletingHistory && !bulkEditing && draftReads.activeKeys().isEmpty() && prefs.isLegacyWebViewMigrated()
    }

    private fun draftMediaPins(): Set<String>? {
        if (!canCleanMedia()) return null
        return buildSet {
            for (items in draftFilesBySession.values) items.mapNotNullTo(this) { it.file.localFileName }
            _composerDraft.value.attachments.mapNotNullTo(this) { it.file.localFileName }
        }
    }

    // The writer rechecks immutable published state. Never read Main's mutable draft maps on IO.
    private fun livePortraits(): Set<String>? {
        if (_uiState.value.isGenerating) return null
        val snapshot = _creationStudioState.value
        return buildSet {
            for (card in snapshot.characters) card.avatarUri?.let { add(File(it).name) }
            for (calls in snapshot.invocationsByMessageId.values) {
                for (call in calls) call.avatarUri?.let { add(File(it).name) }
            }
        }
    }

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
        memoryApproval.reset()
        if (clearAll || manualExtractionSource in residentIds) manualExtractionJob?.cancel()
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
                val discarded = mutableSetOf<String>()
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
                        persistence.markDeleted(result.affectedIds, discarded)
                        result.affectedIds.forEach { newBindings.remove(it) }
                    }
                    Triple(runCatching { recoverHistoryCleanup() }, result.deletedCount, result.affectedIds)
                }
                val retiredAvatars = _creationStudioState.value.characters
                    .firstOrNull { it.id == characterId }?.avatarUri?.let { setOf(File(it).name) }.orEmpty()
                contextDiagnostics.forget(if (clearAll) null else ids)
                fixedNotes.forget(if (clearAll) null else ids)
                // The catalog reflects the committed primary transaction, even when a
                // secondary store still needs recovery. Never acknowledge a failed DELETE.
                if (clearAll) {
                    titleJobs.values.toList().forEach { it.cancel() }
                    titleJobs.clear()
                    draftTextBySession.clear()
                    draftUploads.clear()
                draftFilesBySession.clear()
                    draftReads.clear()
                    lastAutoExtractMsgCount.clear()
                    sessionsRequiring1M.clear()
                    streamingSessions.clear()
                backgroundSessions.clear()
                summaryGate.clear()
                    manuallyRenamedSessions.clear()
                    prefs.saveRejectedHistoryImageIds(emptyList())
                } else for (id in ids) {
                    titleJobs.remove(id)?.cancel()
                    draftTextBySession.remove(id)
                    draftFilesBySession.remove(id)?.mapNotNullTo(discarded) { it.file.localFileName }
                    draftUploads.clear(id)
                draftReads.clear(id)
                    lastAutoExtractMsgCount.remove(id)
                    sessionsRequiring1M.remove(id)
                    streamingSessions.remove(id)
                backgroundSessions.forget(id)
                summaryGate.forget(id)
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
                    draftUploads.clear(key)
                    draftReads.clear(key)
                    draftTextBySession.remove(key)
                    draftFilesBySession.remove(key)?.mapNotNullTo(discarded) { it.file.localFileName }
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
                mediaCleanup.request(discarded, retiredAvatars)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                logStore.record(AppLogLevel.ERROR, "history.delete", ClientDiagnostics.failure(e))
                showToast("未完成删除，请检查存储后重试")
            } finally {
                deletingHistory = false
                mediaCleanup.resume()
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
                mediaCleanup.resume()
            }
        }
        return true
    }

    private suspend fun copyHistoryInput(uri: Uri): HistoryInputCache.Copy =
        HistoryInputCache.copy(appContext.cacheDir) { appContext.contentResolver.openInputStream(uri) }

    /** 从用户选择的本地 ZIP / JSON 导出包 URI 导入历史对话或角色工坊备份。 */
    fun importFromUri(uri: Uri) {
        startHistoryImport {
            copyHistoryInput(uri).use { importHistoryFile(it.file) }
        }
    }

    /** 导入“一键迁移”WebView 流程落盘在私有暂存区的待处理迁移归档包，成功后标记迁移已用并清理暂存文件。 */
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
                StudioPackageCodec.importProjectOrWorldbookJson(file.inputStream().use { StudioInput.readJson(it) })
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
            HistoryFileReader.withFile(file, appContext.cacheDir, attachmentStore, { sessions, files ->
                _uiState.update { it.copy(importProgress = ImportProgress("reading", sessions, files)) }
            }) { source ->
                withContext(Dispatchers.Main.immediate) { commitImportedSessions(source) }
            }
        }
    }

    /** 解析公开分享链接并导入其中的对话历史至本地存储。 */
    fun importFromShareLink(rawInput: String, onFinished: (Boolean, String?) -> Unit) {
        if (historyMutationBusy()) return
        if (_uiState.value.importingHistory) return
        _uiState.update { it.copy(importingHistory = true, shareImportStage = "正在解析链接...") }
        viewModelScope.launch {
            try {
                prepareHistoryImport()
                SharedHistoryReader.withShareInput(rawInput, appContext.cacheDir, attachmentStore, { stage ->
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
                mediaCleanup.resume()
            }
        }
    }

    private var pendingUri: Uri? = null
    private var incomingRead: Job? = null
    private var receivedInitialIntent = false

    /** 处理外部应用通过系统分享或“打开方式”传入的文件 URI（先校验 Provider 读取授权安全性）。 */
    fun handleIncomingExternalUri(uri: Uri, initial: Boolean = false) {
        if (!IncomingDocuments.accepts(appContext, uri)) {
            showToast(if (_uiState.value.settings.locale == AppLocale.EN_US)
                "Choose this file with the system picker" else "请使用系统文件选择器打开此文件")
            return
        }
        offerIncomingFile(uri, initial)
    }

    /** Only called after the exported entry has verified the provider grant. */
    internal fun offerIncomingFile(uri: Uri, initial: Boolean = false) {
        if (initial && receivedInitialIntent) return
        receivedInitialIntent = true
        incomingRead?.cancel()
        detachPendingInput()
        incomingRead = viewModelScope.launch {
            try {
                val request = withContext(Dispatchers.IO) { IncomingDocuments.describe(appContext, uri) }
                pendingUri = uri
                _uiState.update { it.copy(pendingIncomingFile = request) }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                showToast("无法读取共享文件信息，请从系统文件选择器重试")
            }
        }
    }

    private fun detachPendingInput() {
        pendingUri = null
        _uiState.update { it.copy(pendingIncomingFile = null) }
    }

    fun dismissPendingIncomingFile(request: IncomingFileRequest? = _uiState.value.pendingIncomingFile) {
        if (request == _uiState.value.pendingIncomingFile) detachPendingInput()
    }

    fun acceptPendingIncomingAsImport(request: IncomingFileRequest? = _uiState.value.pendingIncomingFile) {
        if (request == null || request != _uiState.value.pendingIncomingFile || !request.archiveCandidate) return
        val uri = pendingUri ?: return
        if (startHistoryImport { copyHistoryInput(uri).use { importHistoryFile(it.file) } }) detachPendingInput()
    }

    fun acceptPendingIncomingAsChatAttachment(request: IncomingFileRequest? = _uiState.value.pendingIncomingFile) {
        if (historyMutationBusy() || request == null || request != _uiState.value.pendingIncomingFile) return
        val uri = pendingUri ?: return
        val zip = request.fileName.endsWith(".zip", true) || request.mimeType.contains("zip", true)
        val draft = _composerDraft.value
        val capacity = if (zip) minOf(15, AttachmentStore.MAX_COUNT - draft.attachments.size - draft.pendingReads) else 1
        val accepted = readDraftFiles(capacity) { settings ->
            if (zip) {
                val cache = HistoryInputCache.copyBounded(appContext.cacheDir, 64L * AttachmentPolicy.MIB) {
                    appContext.contentResolver.openInputStream(uri)
                }
                cache.use { attachmentStore.unpackZipToAttachments(it.file, maxCount = capacity, settings = settings) }
            } else {
                val input = checkNotNull(appContext.contentResolver.openInputStream(uri)) { "无法读取共享文件" }
                input.use { listOf(attachmentStore.importStream(it, request.fileName, request.mimeType, request.fileSize, settings)) }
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
        _uiState.update {
            it.copy(importProgress = ImportProgress("saving", sessionCount = source.count, completedSessionCount = 0))
        }
        val activeSnap = _uiState.value.activeSession
        val activeId = _uiState.value.activeSessionId
        pageJob?.cancel()
        val revision = catalogChange
        val residentIds = projectHistory.rows.mapTo(hashSetOf()) { it.id } +
            searchRows.map { it.id } + backgroundSessions.ids() + listOfNotNull(activeId)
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
            }, onProgress = { completed, total ->
                _uiState.update {
                    val current = it.importProgress
                    if (current?.stage == "saving") {
                        it.copy(importProgress = current.copy(
                            sessionCount = total,
                            completedSessionCount = completed.coerceIn(0, total),
                        ))
                    } else {
                        it
                    }
                }
            }) { result ->
                val nextTl = result.active?.let { timelineProjection.build(it, prewarmInitialWindow = true) }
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
        // 合并导入原地扩展数据库记录后，必须立即取消受影响会话的在途记忆提炼并驱逐其固定的旧快照，
        // 避免切回该会话时命中陈旧 backgroundSessions 副本并在后续发消息时整树覆盖新增轮次。
        fixedNotes.forget(merge.changedIds)
        if (invalidateBackgroundAfterImport(
                changedIds = merge.changedIds,
                autoExtractionJobs = autoExtractionJobs,
                manualExtractionSource = manualExtractionSource,
                manualExtractionJob = manualExtractionJob,
                backgroundSessions = backgroundSessions,
            ) { id ->
                lastAutoExtractMsgCount.remove(id)
                summaryGate.forget(id)
            }
        ) {
            historyEpoch++
        }
        projectHistory.rewrite { changed[it.id] ?: it }
        searchRows = searchRows.map { changed[it.id] ?: it }
        val focusId = merge.outcome.focusSessionId
        catalogById = catalogById + (listOfNotNull(focusId, activeId) + merge.changedIds).mapNotNull { id ->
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

    /**
     * 将选定（或全量）历史对话流式打包导出为兼容 DeepSeek / Nuwa 格式的临时 ZIP 归档文件。
     * 导出全程校验 `catalogChange` 版本与待写队列，一旦中途发生并发写变更立即中止并抛错防止生成不一致归档。
     */
    suspend fun exportSessionsToTempZip(
        sessionIds: Set<String>? = null,
        localBackup: Boolean = false,
    ): Pair<String, File> = withContext(Dispatchers.IO) {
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
        val outFile = if (localBackup) {
            val privateDir = File(appContext.cacheDir, "backups").apply { mkdirs() }
            File(privateDir, "nuwa-private-${UUID.randomUUID()}.zip")
        } else File(dir, fileName)
        val summary = ArchiveOutput.publish(outFile, ::checkSource) { fos ->
            val source = db.exportSessions(targets, persistence::peekLatestSession).onEachIndexed { index, _ ->
                if (index % 128 == 0) checkSource()
            }
            DeepSeekArchiveCodec.exportSessionsToZipStream(
                output = fos,
                sessions = source.asIterable(),
                attachmentStore = attachmentStore,
                localBackup = localBackup,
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

    /**
     * 将选定（或全量）历史对话流式写出为 UTF-8 Markdown 文档（`.md`），供系统分享或保存到本机。
     * 与 ZIP 导出共享相同的 `catalogChange` 一致性守卫及原子临时文件替换机制。
     * 深度思考 / 消息时间两个输出选项在调用时从当前设置快照读取，仅作用于 `.md`。
     */
    suspend fun exportSessionsToTempMarkdown(
        sessionIds: Set<String>? = null,
    ): Pair<String, File> = withContext(Dispatchers.IO) {
        val markdownOptions = MarkdownExportOptions.fromSettings(_uiState.value.settings)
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
        val fileName = DeepSeekArchiveCodec.markdownExportFileName(
            singleTitle = if (count == 1) targets.first().title else null,
        )
        val dir = File(appContext.cacheDir, "exports").apply { mkdirs() }
        val outFile = File(dir, fileName)
        var exportedCount = 0
        writeFileAtomically(outFile) { fos ->
            val source = db.exportSessions(targets, persistence::peekLatestSession).onEachIndexed { index, _ ->
                if (index % 128 == 0) checkSource()
            }
            exportedCount = DeepSeekArchiveCodec.writeSessionsToMarkdown(fos, source.asIterable(), markdownOptions)
            checkSource()
        }
        check(exportedCount > 0) { "暂无可导出的对话正文内容" }
        fileName to outFile
    }

    /**
     * 将当前会话中用户勾选的若干对话轮次导出为临时 Markdown 文档或单会话 ZIP 归档。
     * Markdown 路径按当前设置中的深度思考 / 消息时间选项渲染；ZIP 路径不受这些选项影响。
     */
    suspend fun exportSelectedRoundsToTempFile(
        session: ChatSession,
        rounds: List<ContextRound>,
        asMarkdown: Boolean,
    ): Pair<String, File> = withContext(Dispatchers.IO) {
        val dir = File(appContext.cacheDir, "exports").apply { mkdirs() }
        val safeTitle = session.title.replace(UNSAFE_ROUND_TITLE, "_").take(ROUND_TITLE_MAX_CHARS).ifEmpty { "chat" }
        return@withContext if (asMarkdown) {
            val md = DeepSeekArchiveCodec.exportSelectedRoundsToMarkdown(
                session.title,
                rounds,
                MarkdownExportOptions.fromSettings(_uiState.value.settings),
            )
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

    /** 一次性写入整份 [MarkdownExportOptions]（两个开关字段同一事务持久化），供导出面板的选项卡片回调使用；仅影响后续 `.md` 导出。 */
    fun updateMarkdownExportOptions(options: MarkdownExportOptions) {
        updateSettings {
            it.copy(
                markdownExportIncludeThinking = options.includeThinking,
                markdownExportIncludeTimestamps = options.includeTimestamps,
            )
        }
    }

    /** 为导出的本地临时文件构建授予临时读权限的 `FileProvider` 系统分享 Intent。 */
    fun buildShareIntentForFile(file: File, mimeType: String): Intent {
        val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", file)
        return Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    /**
     * 将本地导出文件安全写入 SAF 目标 URI（优先使用 `"wt"` 截断写模式，避免覆盖旧大文件时残留尾部字节破坏 ZIP EOCD 结构）。
     * [deleteSourceAfter] 只在写入成功后删除临时源文件；失败时留下源文件，避免唯一副本被写坏的目标一起丢掉。
     */
    fun copyFileToUri(
        source: File,
        targetUri: Uri,
        deleteSourceAfter: Boolean = false,
        onDone: (Boolean) -> Unit,
    ) {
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
            if (ok && deleteSourceAfter) {
                runCatching { source.delete() }
            }
            withContext(Dispatchers.Main) { onDone(ok) }
        }
    }

    // MARK: - Auth, Account, Balance & Updates

    /** 完成 RankChord 账号登录/注册：持久化令牌对、按需弹出首次迁移引导，并异步预热托管 Key、执行每日签到与刷新余额。 */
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
            warmManagedKey(force = true)
            maybeRunDailyCheckin()
            refreshBalance(force = true)
        }
    }

    /** 退出当前 RankChord 账号并异步通知服务端吊销访问令牌、刷新令牌及托管 Key。 */
    fun logoutRankChordAccount() {
        val s = _uiState.value.settings
        if (!accounts.signOutRankChord()) return
        showToast(L10n.t("rcAccountLogoutSuccess", s.locale))
        viewModelScope.launch {
            accountService.logout(s.rcAccessToken, s.rcRefreshToken, s.rcRankaiApiKey)
        }
    }

    private suspend fun warmManagedKey(force: Boolean) {
        try {
            managedAccess.resolve(accounts.beginRankRequest(), force)
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            if (force) showToast("暂时无法获取个人账户授权，发送消息时会重试")
        }
    }

    /** 在互斥锁保护下按北京时间自然日尝试执行 RankAI 每日签到赠金领取。 */
    suspend fun maybeRunDailyCheckin(forceToast: Boolean = false): Boolean {
        val request = accounts.beginRankRequest()
        return dailyCheckinLock.withLock { runDailyCheckin(request, forceToast) }
    }

    private suspend fun runDailyCheckin(
        request: AccountOperations.RankRequest,
        forceToast: Boolean,
    ): Boolean {
        val s = request.settings()
        val userId = s.rcUser?.id ?: return false
        if (!s.hasPersonalRankAIKey) {
            if (forceToast) showToast("当前未获得个人账户授权，请稍后重试")
            return false
        }
        val today = RankChordAccountService.beijingDateString()
        if (!forceToast && prefs.getLastCheckinDate(userId) == today) return false
        val res = accountService.performDailyCheckin(s.rcRankaiApiKey) ?: run {
            request.settings()
            if (forceToast) showToast("无法确认签到结果，请稍后刷新")
            return false
        }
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
        if (forceToast && !res.granted) {
            showToast(if (res.alreadyClaimed) "今日已领取过签到赠金" else "未领取赠金，请查看账户状态")
        }
        return res.granted
    }

    /** 完成 DeepSeek 开放平台 Web 登录并激活对应认证模式与余额同步。 */
    fun completeDeepSeekPlatformLogin(token: String, label: String, email: String): Boolean {
        val wasConfigured = _uiState.value.settings.hasActiveCredential
        val saved = accounts.update(setOf(AuthMode.DEEPSEEK_ACCOUNT)) {
            it.copy(
                authMode = AuthMode.DEEPSEEK_ACCOUNT,
                dshToken = token,
                cachedBalance = null,
                dshAccountLabel = label.ifBlank { "DeepSeek 账号" },
                dshAccountEmail = email.trim(),
            )
        }
        if (!saved) return false
        _uiState.update {
            it.copy(showMigrationPrompt = !wasConfigured && !it.settings.migrationPromptHandled && it.sessionCount == 0)
        }
        showToast(if (_uiState.value.settings.locale == AppLocale.EN_US) "Signed in to DeepSeek" else "已登录 DeepSeek 账号")
        viewModelScope.launch { refreshBalance(force = true) }
        return true
    }

    /** 退出 DeepSeek 平台账号并异步吊销服务端会话。 */
    fun logoutDeepSeekAccount() {
        val oldToken = _uiState.value.settings.dshToken
        val saved = accounts.signOutDeepSeek()
        if (!saved) return
        showToast(if (_uiState.value.settings.locale == AppLocale.EN_US) "Signed out of DeepSeek" else "已退出 DeepSeek 账号")
        viewModelScope.launch { accountService.logoutDeepSeekPlatform(oldToken) }
    }

    /** 在线验证自定义 API Key 连通性并在验证世代未变更的前提下原子保存配置、刷新余额。 */
    suspend fun saveAndVerifyApiKey(protocol: ApiProtocol, baseUrl: String, model: String, apiKey: String) {
        val verification = accounts.beginApiVerification()
        aiClient.verifyApiKey(protocol, baseUrl, apiKey)
        kotlinx.coroutines.currentCoroutineContext().ensureActive()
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

    /** 仅在用户主动开启时允许按固定顺序使用其他聊天渠道。 */
    fun setAutoUseOtherQuotas(enabled: Boolean) {
        if (_uiState.value.settings.autoUseOtherQuotas == enabled) return
        if (accounts.update { it.copy(autoUseOtherQuotas = enabled) }) refreshBalance(force = true)
    }

    /** 手动指定渠道时同步关闭自动切换。 */
    fun switchAuthMode(mode: AuthMode) {
        if (!accounts.update { it.copy(authMode = mode, autoUseOtherQuotas = false, cachedBalance = null) }) return
        viewModelScope.launch { refreshBalance(force = true) }
    }

    /** 一键退出所有已登录账号与自定义 API Key：停止当前流式生成与朗读，吊销全部路由在途任务并通知远端登出。 */
    fun signOutAllAccounts() {
        val s = _uiState.value.settings
        stopGenerating()
        speechService.stopSpeaking()
        val saved = accounts.update(AuthMode.entries.toSet()) {
            it.copy(
                authMode = AuthMode.API_KEY,
                autoUseOtherQuotas = false,
                apiKey = "",
                dshToken = "",
                dshAccountLabel = "",
                dshAccountEmail = "",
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
        _searchGrant.value = null
        viewModelScope.launch {
            if (!withContext(Dispatchers.IO) { webSearchStore.clearAll() }) {
                showToast(if (s.locale == AppLocale.EN_US) "Couldn’t clear search credentials. Check Search & tools."
                    else "搜索密钥清除失败，请在「搜索与工具」中检查。")
            }
            accountService.logout(s.rcAccessToken, s.rcRefreshToken, s.rcRankaiApiKey)
            accountService.logoutDeepSeekPlatform(s.dshToken)
        }
        showToast("已退出登录")
    }

    /** 刷新当前活跃渠道的账户余额（非强制刷新遵守 15 秒节流窗口）。 */
    fun refreshBalance(force: Boolean = false) {
        val request = accounts.beginBalance(android.os.SystemClock.elapsedRealtime(), force) ?: return
        viewModelScope.launch {
            request.bind()
            val bal = aiClient.fetchBalance(request.settings)
            if (bal != null) {
                request.updateIfLatest { cur ->
                    cur.copy(
                        cachedBalance = bal,
                        rcDailyQuotaMode = bal.dailyQuotaMode?.takeIf { cur.isUsingRankAIFree && it.isNotBlank() } ?: cur.rcDailyQuotaMode,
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

    /** 检查客户端版本更新（`silent == true` 时遵守用户已关闭版本的 6 小时免打扰冷却期）。 */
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
                        System.currentTimeMillis() - dismissed.second < UPDATE_SNOOZE_MS
                    if (!snoozed) {
                        _uiState.update { it.copy(pendingUpdate = info) }
                    }
                } else if (!silent) {
                    showToast("当前已是最新版本 v${info.currentVersion}")
                }
            } catch (cancel: CancellationException) {
                throw cancel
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

    /** 下载待更新版本的 APK 安装包并调起系统安装器。 */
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

    /** Request one activity restart only after the chosen style is safely on disk. */
    fun switchUiStyle(target: UiStyle) {
        val current = _uiState.value
        if (current.savingUiStyle || current.pendingUiStyle != null || target == current.settings.uiStyle) return
        _uiState.update { it.copy(savingUiStyle = true) }
        viewModelScope.launch {
            val saved = withContext(Dispatchers.IO) { prefs.saveUiStyleForRestart(target) }
            _uiState.update {
                it.copy(savingUiStyle = false, pendingUiStyle = if (saved) target else null)
            }
            if (!saved) {
                showToast(
                    if (_uiState.value.settings.locale == AppLocale.EN_US) "Couldn’t save the interface style. Please try again."
                    else "界面风格保存失败，请重试"
                )
            }
        }
    }

    /** Consume the saved choice before the recreated activity renders its first frame. */
    internal fun applyUiStyleOnRestart() {
        val target = prefs.activatePendingUiStyle() ?: run {
            _uiState.update { it.copy(pendingUiStyle = null) }
            return
        }
        _uiState.update { it.copy(settings = it.settings.copy(uiStyle = target), pendingUiStyle = null) }
        val timeline = _uiState.value.activeTimeline
        viewModelScope.launch(Dispatchers.Default) { timelineProjection.prepareStyle(target, timeline) }
    }

    fun updateSettings(transform: (AppSettings) -> AppSettings) {
        accounts.update(transform = transform)
    }

    private fun persistSettings(prev: AppSettings, updated: AppSettings, clear: Set<AuthMode>): Boolean {
        val routeChanged = MemoryAccess.scope(prev) != MemoryAccess.scope(updated) ||
            updated.authMode in clear
        val summaryChanged = prev.sponsoredSummaryScope != updated.sponsoredSummaryScope
        val extractionChanged = prev.characterExtractionScope != updated.characterExtractionScope
        val saved = if (routeChanged) updated.copy(sponsoredSummaryScope = "", characterExtractionScope = "") else updated
        // Route, scopes and the legacy-notice marker commit with the encrypted account.
        if (!prefs.save(saved, clear = clear)) {
            showToast("未能安全保存账号设置，请检查设备存储后重试")
            return false
        }
        if (prev.rcUser?.id != saved.rcUser?.id || AuthMode.RANKAI_FREE in clear) {
            AvatarImageLoader.evictAll(appContext)
        }
        if (prev.dshToken.isNotBlank() && saved.dshToken.isBlank() ||
            AuthMode.DEEPSEEK_ACCOUNT in clear && saved.dshToken.isBlank()
        ) DeepSeekWebSession.signedOut()
        _uiState.update { it.copy(settings = saved) }
        if (routeChanged) pictureMemory.changedSettings(prev,saved)
        if (routeChanged) fixedNotes.routeChanged()
        if (routeChanged || summaryChanged || extractionChanged) viewModelScope.launch {
            memoryApproval.reset()
            if (routeChanged) {
                titleJobs.values.toList().forEach { it.cancel() }
                titleJobs.clear()
                speechService.cancelRecording()
                speechService.stopSpeaking()
            }
            if (!routeChanged && summaryChanged && !MemoryAccess.allowsSummary(saved)) {
                compactionJobs.values.toList().forEach { it.cancel() }
            }
            if (!routeChanged && extractionChanged && !MemoryAccess.allowsExtraction(saved)) {
                autoExtractionJobs.values.toList().forEach { it.cancel() }
                manualExtractionJob?.cancel()
            }
        }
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
    private fun settingsForTurn(settings: AppSettings, sessionId: String?, plan: SearchPlan): AppSettings =
        CharacterTurnPolicy.settings(settings, isCharacterSession(sessionId)).copy(searchEnabled = plan.enabled)

    internal fun hasSearchGrant(target: WebSearchStore.Selection, grant: SearchGrant?): Boolean =
        grant != null && grant.destination === target && grant.draft == currentDraftKey()

    private fun searchPlan(state: ChatUiState): SearchPlan {
        val target = webSearchStore.selection.value
        if (!target.provider.isIndependent && !isCharacterSession(state.activeSessionId))
            return SearchPlan(target, null, state.settings.searchEnabled)
        val permission = _searchGrant.value?.takeIf { hasSearchGrant(target, it) }
        return SearchPlan(target, permission, permission != null)
    }

    private fun validateSearch(state: ChatUiState, plan: SearchPlan, text: String): Boolean {
        if (plan != searchPlan(state)) {
            showToast(if (state.settings.locale == AppLocale.EN_US) "Search settings changed. Send again to confirm."
                else "搜索设置已变化，请确认后重新发送。")
            return false
        }
        val provider = plan.target.provider
        if (!provider.isIndependent || !plan.enabled) return true
        val problem = IndependentSearch.validate(text, webSearchStore.isConfigured(provider)) ?: return true
        showToast(WebSearchException(problem).userMessage(state.settings.locale))
        return false
    }

    fun toggleSearch() {
        val state = _uiState.value
        val plan = searchPlan(state)
        if (plan.target.provider.isIndependent || isCharacterSession(state.activeSessionId)) {
            _searchGrant.value = if (plan.enabled) null else SearchGrant(currentDraftKey(), plan.target)
        } else updateSettings { it.copy(searchEnabled = !it.searchEnabled) }
    }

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

    /** 发布 2.4 秒自动消失的独立轻提示状态（通过时间戳令牌防止误清后续新提示）。 */
    fun showToast(message: String) {
        toastJob?.cancel()
        val tick = System.currentTimeMillis()
        _toastState.value = ToastState(message, tick)
        toastJob = viewModelScope.launch {
            delay(TOAST_DURATION_MS)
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
        backgroundSessions.update(updated)
        if (updated.hasLoadedMessages && (updated.id == streamingSessionId || streamingSessions.containsKey(updated.id))) {
            streamingSessions[updated.id] = updated
        }
        val isTargetActive = makeActive || _uiState.value.activeSessionId == updated.id
        // Title/metadata updates do not change the visible message branch, context statistics,
        // or compaction anchors. Timeline construction walks the entire history, so keep the
        // previous snapshot visible and build the replacement off the caller thread below.
        val shouldBuildTimeline = updated.hasLoadedMessages && isTargetActive && !metadataOnly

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
                activeTimeline = cur.activeTimeline,
            )
        }
        if (shouldBuildTimeline) {
            val sessionForProjection = updated
            loadedTimelineJob?.cancel()
            loadedTimelineJob = viewModelScope.launch(Dispatchers.Default) {
                val timeline = timelineProjection.build(sessionForProjection)
                withContext(Dispatchers.Main) {
                    if (canApplyTimelineProjection(_uiState.value, sessionForProjection)) {
                        _uiState.update { current ->
                            if (canApplyTimelineProjection(current, sessionForProjection)) {
                                current.copy(activeTimeline = timeline)
                            } else current
                        }
                    }
                }
            }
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
                    mediaCleanup.resume()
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
                logStore.record(AppLogLevel.ERROR, "studio.load", ClientDiagnostics.failure(err))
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

    /** 导出单个创作项目分组（含参演角色卡与关联世界书）为 `.nuwa.json` 临时文件。 */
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
                val safeName = group.name.replace(UNSAFE_PROJECT_NAME, "_").take(PROJECT_NAME_MAX_CHARS).ifEmpty { "nuwa_project" }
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

    /** 将角色工坊全部角色卡、创作分组及世界书词条完整导出为单份备份 JSON 文件。 */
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

    /** 从 URI 导入 Nuwa 项目包、完整工坊备份或 SillyTavern 世界书 JSON（限制文件不超过 24 MiB）。 */
    fun importStudioPackageFromUri(uri: Uri, targetGroupId: String? = null) {
        viewModelScope.launch(Dispatchers.IO) {
            val payload = try {
                val raw = appContext.contentResolver.openInputStream(uri)?.use { StudioInput.readJson(it) }
                    ?: error("无法读取所选文件")
                StudioPackageCodec.importProjectOrWorldbookJson(raw, targetGroupId = targetGroupId)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                withContext(Dispatchers.Main) { showToast("请选择不超过 24 MiB 的有效 UTF-8 JSON 文件") }
                return@launch
            }
            if (payload == null) {
                withContext(Dispatchers.Main) { showToast("文件格式不支持（支持 Nuwa 项目包或 SillyTavern 世界书 JSON）") }
                return@launch
            }
            val attachGroupId = targetGroupId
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

        val request = accounts.beginChatRequest()
        val currentSettings = request.settings
        if (!MemoryAccess.allowsExtraction(currentSettings) ||
            MemoryAccess.scope(currentSettings) != MemoryAccess.scope(settings)
        ) return
        val source = loadedSessionById(sessionId) ?: return
        val msgs = GeneratedTurnGuard.dialogue(source.visibleMessages())
        val prevCount = lastAutoExtractMsgCount[sessionId] ?: 0
        val shouldRun = if (force) {
            msgs.size >= FORCED_EXTRACTION_MIN_MESSAGES && msgs.size > prevCount
        } else {
            msgs.size >= AUTO_EXTRACTION_MIN_MESSAGES && (msgs.size - prevCount) >= AUTO_EXTRACTION_NEW_MESSAGES
        }
        if (!shouldRun || autoExtractionJobs[sessionId]?.isActive == true) return

        val transcript = msgs.takeLast(AUTO_EXTRACTION_CONTEXT_MESSAGES).joinToString("\n\n") { m ->
            val speaker = if (m.role == "user") "【用户】" else "【${card.name}】"
            "$speaker\n${m.fullTextContent.trim()}"
        }

        val epoch = historyEpoch
        val job = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            val release = backgroundSessions.pin(source)
            try {
                request.bind()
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
                    !msgs.takeLast(AUTO_EXTRACTION_CONTEXT_MESSAGES).all { old ->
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
                release()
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
        operation: String,
        change: KnowledgeDatabase.() -> T,
        complete: (Boolean) -> Unit = {},
        publish: (T) -> Unit,
    ) {
        if (historyMutationBusy()) {
            complete(false)
            return
        }
        viewModelScope.launch {
            commitStudioEdit(
                transaction = { writeStudio(change) },
                publish = publish,
                failed = { error, committed ->
                    logStore.record(AppLogLevel.ERROR, "studio.$operation", ClientDiagnostics.failure(error))
                    if (committed) {
                        showToast("修改已保存，正在重新读取角色和项目")
                        loadCreationStudioStateAsync()
                    } else {
                        if (error is StudioEditConflict) {
                            showToast("这条记录已被修改或删除，草稿已保留，请先复制修改再重新打开核对")
                            loadCreationStudioStateAsync()
                        } else {
                            showToast("角色或项目修改未保存，请检查存储后重试")
                        }
                    }
                },
                complete = complete,
            )
        }
    }

    /** 保存新建或编辑后的角色卡（可选绑定分组及同步写入角色卡内嵌世界书，替换头像后自动回收旧头像文件）。 */
    fun saveCharacterCard(
        card: CharacterCard,
        attachToGroupId: String? = null,
        embeddedWorldbook: List<WorldbookEntry> = emptyList(),
        embeddedWorldbookName: String = "",
        complete: (Boolean) -> Unit,
    ) {
        val previousAvatar = _creationStudioState.value.characters.firstOrNull { it.id == card.id }?.avatarUri
        val updated = card.copy(updatedAt = System.currentTimeMillis())
        editStudio("saveCard", {
            saveCharacterWithLore(updated, attachToGroupId, embeddedWorldbook, embeddedWorldbookName)
        }, complete) { (chars, groups, loreMap) ->
            _creationStudioState.update {
                it.copy(characters = chars, creationGroups = groups, worldbookByGroupId = loreMap)
            }
            val loreNote = if (embeddedWorldbook.isNotEmpty()) "（同时导入 ${embeddedWorldbook.size} 条内嵌世界书）" else ""
            if (previousAvatar != null && previousAvatar != updated.avatarUri) {
                mediaCleanup.request(retired = setOf(File(previousAvatar).name))
            }
            showToast("角色卡「${updated.name}」已保存$loreNote")
        }
    }

    /** 删除指定角色卡，并级联清理其专属单聊会话、角色记忆、草稿及本地头像文件。 */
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

    /** 从相册/文件 URI 导入并裁剪压缩角色头像图片，未采纳的中间头像通过 `deliverPortrait` 自动登记回收。 */
    fun importCharacterAvatar(uri: Uri, onSavedPath: (String?) -> Unit) {
        viewModelScope.launch {
            try {
                deliverPortrait(characterAvatars::save, ::discardCharacterPortraits, { save ->
                    withContext(Dispatchers.IO) {
                        val stream = checkNotNull(appContext.contentResolver.openInputStream(uri))
                        save(stream.use { StudioInput.readBytes(it) })
                    }
                }, onSavedPath)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (failure: Exception) {
                logStore.record(AppLogLevel.WARN, "studio.avatar", ClientDiagnostics.failure(failure))
                onSavedPath(null)
                showToast("导入头像失败，请检查图片格式和大小")
            }
        }
    }

    fun discardCharacterPortraits(paths: Set<String>) {
        mediaCleanup.request(retired = paths.mapTo(hashSetOf()) { File(it).name })
    }

    private var characterImportJob: Job? = null

    fun cancelCharacterImport() {
        val previous = characterImportJob
        characterImportJob = null
        previous?.cancel()
    }

    /** 从 PNG/JSON/图片 URI 导入角色卡（支持 PNG 嵌入元数据直读，无元数据时自动走多模态识图提取角色设定）。 */
    fun importCharacterCardFromUri(
        uri: Uri,
        onProgress: (String) -> Unit,
        onResult: (CharacterCardImportOutcome) -> Unit,
    ) {
        cancelCharacterImport()
        val request = accounts.beginChatRequest()
        val selected = request.settings
        val job = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            val owner = coroutineContext[Job]
            try {
                request.bind()
                CharacterImportTask(
                    open = { appContext.contentResolver.openInputStream(uri) },
                    save = characterAvatars::save,
                    discard = ::discardCharacterPortraits,
                    prepareImage = {
                        CharacterAvatarStore.visionJpeg(it, CharacterCreationService.MAX_VISION_JPEG_BYTES)
                    },
                    visionHost = if (selected.hasActiveCredential) {
                        selected.effectiveBaseUrl.toHttpUrlOrNull()?.host
                    } else null,
                    recognize = { jpeg ->
                        val authorized = managedAccess.chatSettings(selected, request.rank)
                        request.bind()
                        withContext(Dispatchers.IO) {
                            CharacterCreationService.extractCharacterCardFromImage(aiClient, authorized, jpeg)
                        }
                    },
                    current = { characterImportJob === owner && request.isCurrent() },
                ).run(onProgress, onResult)
            } catch (cancel: CancellationException) {
                if (characterImportJob === owner) {
                    onResult(CharacterCardImportOutcome.Failure("导入已取消，请检查账号和当前模型。"))
                }
                throw cancel
            } catch (failure: Exception) {
                if (characterImportJob !== owner) return@launch
                logStore.record(AppLogLevel.WARN, "studio.cardImport", ClientDiagnostics.failure(failure))
                val code = (failure as? AiStreamException)?.httpStatus?.takeIf { it in 400..599 }
                val hint = when (code) {
                    401, 403 -> "识图未获授权，请检查账号或 API 配置"
                    413 -> "当前渠道拒绝了图片大小，请裁剪后重试"
                    429 -> "当前渠道额度或频率受限，请稍后再试"
                    in 500..599 -> "当前识图服务暂时不可用，请稍后再试"
                    else -> "导入失败，请检查文件格式、大小或当前渠道的识图能力"
                }
                onResult(CharacterCardImportOutcome.Failure(hint + (code?.let { "（HTTP $it）" } ?: "")))
            } finally {
                if (characterImportJob === owner) characterImportJob = null
            }
        }
        characterImportJob = job
        job.start()
    }

    /** 保存手动新增或修改的单条角色长期记忆（带乐观并发冲突检测）。 */
    fun saveCharacterMemory(
        memory: CharacterMemoryEntry, original: CharacterMemoryEntry?, complete: (Boolean) -> Unit,
    ) {
        // 带实时状态槽位的记忆不可置顶：召回层只从非槽位置顶记忆注入常驻区块，槽位状态另有专属通道（FL-36）。
        val updated = memory.copy(
            updatedAt = System.currentTimeMillis(),
            isPinned = memory.isPinned && MemorySlotPolicy.pinAllowed(memory.slotKey),
        )
        editStudio("saveMemory", { saveMemoryEdit(updated, original); loadAllCharacters() }, complete) { chars ->
            _creationStudioState.update { it.copy(characters = chars) }
        }
    }

    /** 删除指定角色名下的单条记忆词条。 */
    fun deleteCharacterMemory(memoryId: String, characterId: String) {
        editStudio("deleteMemory", { this.deleteCharacterMemory(memoryId, characterId); loadAllCharacters() }) { chars ->
            _creationStudioState.update { it.copy(characters = chars) }
        }
    }

    /** 手动提炼来源：仅目标角色本人的单聊会话，或群像创作会话中该角色自己的发言记录。 */
    private sealed class ManualExtractionSource {
        data object CharacterChat : ManualExtractionSource()
        data class InvocationRecord(val record: CharacterInvocationRecord) : ManualExtractionSource()
    }

    private fun sessionBindingFor(
        sessionId: String?,
        studio: CreationStudioUiState = _creationStudioState.value,
    ): SessionCreationBinding? {
        if (sessionId == null) return null
        return studio.bindingsBySessionId[sessionId]
            ?: studio.pendingNewSessionBinding?.takeIf { it.sessionId == sessionId }
    }

    /** 从当前活跃会话手动提炼角色长期记忆（严格校验会话归属，仅目标角色本人单聊可提炼并推进自动提炼游标）。 */
    fun extractCharacterMemoriesFromActiveSession(characterId: String) {
        val state = _uiState.value
        if (historyMutationBusy() || !state.settings.hasActiveCredential) {
            showToast("请先配置聊天渠道，或等待历史操作结束")
            return
        }
        val studio = _creationStudioState.value
        val card = studio.characterById(characterId) ?: return
        val decision = MemoryExtractionPolicy.forActiveSession(
            activeSessionId = state.activeSessionId,
            binding = sessionBindingFor(state.activeSessionId, studio),
            characterId = characterId,
            characterName = card.name,
        )
        if (!decision.allowed) {
            showToast(decision.denialMessage ?: "当前会话无法为该角色提炼记忆")
            return
        }
        requestManualExtraction(characterId, ManualExtractionSource.CharacterChat)
    }

    /** 从群像创作会话中该角色自身的发言记录提炼长期记忆（严禁喂入导演上帝视角正文或其他角色发言）。 */
    fun extractCharacterMemoriesFromInvocationRecord(record: CharacterInvocationRecord) {
        val state = _uiState.value
        if (historyMutationBusy() || !state.settings.hasActiveCredential) {
            showToast("请先配置聊天渠道，或等待历史操作结束")
            return
        }
        val studio = _creationStudioState.value
        val decision = MemoryExtractionPolicy.forInvocationRecord(
            activeSessionId = state.activeSessionId,
            binding = sessionBindingFor(state.activeSessionId, studio),
            record = record,
        )
        if (!decision.allowed) {
            showToast(decision.denialMessage ?: "当前发言记录无法提炼记忆")
            return
        }
        if (studio.characterById(record.characterId) == null) {
            showToast("角色数据尚未加载，请稍后重试")
            return
        }
        if (MemoryExtractionPolicy.transcriptFor(record).isBlank()) {
            showToast("该角色尚未产生可提炼的发言内容")
            return
        }
        requestManualExtraction(record.characterId, ManualExtractionSource.InvocationRecord(record))
    }

    /** 统一处理手动提炼隐私授权门禁；授权回调真正启动前会在 [startManualExtraction] 重新核验会话归属。 */
    private fun requestManualExtraction(characterId: String, source: ManualExtractionSource) {
        val state = _uiState.value
        if (MemoryAccess.allowsExtraction(state.settings)) startManualExtraction(characterId, source)
        else memoryApproval.request(MemoryApproval.Operation.EXTRACTION, state.activeSessionId, state.settings) {
            startManualExtraction(characterId, source)
        }
    }

    private fun startManualExtraction(characterId: String, source: ManualExtractionSource) {
        if (historyMutationBusy() || manualExtractionJob?.isActive == true) return
        val studio = _creationStudioState.value
        val card = studio.characterById(characterId) ?: return
        if (studio.extractingMemoryCharacterId != null) return

        val state = _uiState.value
        val activeSession = state.activeSession
        val activeId = activeSession?.id ?: state.activeSessionId
        val decision = when (source) {
            ManualExtractionSource.CharacterChat -> MemoryExtractionPolicy.forActiveSession(
                activeSessionId = activeId,
                binding = sessionBindingFor(activeId, studio),
                characterId = characterId,
                characterName = card.name,
            )
            is ManualExtractionSource.InvocationRecord -> MemoryExtractionPolicy.forInvocationRecord(
                activeSessionId = activeId,
                binding = sessionBindingFor(activeId, studio),
                record = source.record,
            )
        }
        if (!decision.allowed) {
            showToast(decision.denialMessage ?: "当前会话无法为该角色提炼记忆")
            return
        }

        val request = accounts.beginChatRequest()
        val settings = request.settings
        if (!settings.hasActiveCredential || activeSession?.id?.let { autoExtractionJobs[it]?.isActive } == true) {
            showToast("请等待自动提炼完成，或检查聊天渠道")
            return
        }
        val sourceDialogue = GeneratedTurnGuard.dialogue(activeSession?.visibleMessages().orEmpty())
        val transcript = when (source) {
            ManualExtractionSource.CharacterChat -> {
                if (sourceDialogue.isEmpty()) {
                    showToast("当前对话暂无可提炼的互动内容")
                    return
                }
                sourceDialogue.takeLast(MANUAL_EXTRACTION_CONTEXT_MESSAGES).joinToString("\n\n") { m ->
                    val speaker = if (m.role == "user") "【用户/对手戏】" else "【回复/剧情】"
                    "$speaker\n${m.fullTextContent.ifBlank { m.content }.trim()}"
                }
            }
            is ManualExtractionSource.InvocationRecord -> MemoryExtractionPolicy.transcriptFor(source.record).also {
                if (it.isBlank()) {
                    showToast("该角色尚未产生可提炼的发言内容")
                    return
                }
            }
        }

        _creationStudioState.update { it.copy(extractingMemoryCharacterId = characterId) }
        manualExtractionSource = activeSession?.id
        val job = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            val release = activeSession?.takeIf { it.hasLoadedMessages }?.let(backgroundSessions::pin)
            try {
                request.bind()
                val authorized = managedAccess.chatSettings(settings, request.rank)
                val extracted = withContext(Dispatchers.IO) {
                    CharacterCreationService.extractNewCharacterMemories(
                        aiClient = aiClient,
                        settings = authorized,
                        character = card,
                        dialogueTranscript = transcript,
                        sourceSessionId = activeSession?.id,
                    )
                }
                val existingIds = card.memories.map { it.id }.toHashSet()
                if (extracted.isNotEmpty()) {
                    if (source === ManualExtractionSource.CharacterChat && activeSession != null) {
                        val stillCurrent = GeneratedTurnGuard.dialogue(loadedSessionById(activeSession.id)?.visibleMessages().orEmpty())
                            .takeLast(MANUAL_EXTRACTION_CONTEXT_MESSAGES) == sourceDialogue.takeLast(MANUAL_EXTRACTION_CONTEXT_MESSAGES)
                        check(stillCurrent) { "会话内容已变化，请重新提炼" }
                    }
                    val chars = writeStudio {
                        applyExtractedMemories(card, extracted)
                        loadAllCharacters()
                    }
                    val updatedCount = extracted.count { it.id in existingIds }
                    val addedCount = extracted.size - updatedCount
                    withContext(Dispatchers.Main) {
                        if (decision.updateAutoExtractCursor) {
                            activeSession?.id?.let { sid -> lastAutoExtractMsgCount[sid] = sourceDialogue.size }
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
                        if (decision.updateAutoExtractCursor) {
                            activeSession?.id?.let { sid -> lastAutoExtractMsgCount[sid] = sourceDialogue.size }
                        }
                        _creationStudioState.update { it.copy(extractingMemoryCharacterId = null) }
                        showToast("未发现需要新增或更新的关键记忆")
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                logStore.record(AppLogLevel.WARN, "memory.extractManual", ClientDiagnostics.failure(e))
                showToast("记忆未更新，请检查对话内容、网络或账号配置")
            } finally {
                release?.invoke()
                if (manualExtractionJob === coroutineContext[Job]) {
                    manualExtractionJob = null
                    manualExtractionSource = null
                    _creationStudioState.update { it.copy(extractingMemoryCharacterId = null) }
                }
            }
        }
        manualExtractionJob = job
        job.start()
    }

    /** 保存新建或修改后的创作项目分组配置。 */
    fun saveCreationGroup(group: CreationGroup, complete: (Boolean) -> Unit) {
        val updated = group.copy(updatedAt = System.currentTimeMillis())
        editStudio("saveGroup", { upsertCreationGroup(updated); loadAllCreationGroups() }, complete) { groups ->
            _creationStudioState.update { it.copy(creationGroups = groups) }
            showToast("创作分组「${updated.name}」已保存")
        }
    }

    /** 删除指定创作项目分组及其专属世界书，解除关联会话分组绑定并收缩对应项目历史分页窗口。 */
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
            draftUploads.clear(key)
            draftReads.clear(key)
            draftTextBySession.remove(key)
            val discarded = draftFilesBySession.remove(key).orEmpty().mapNotNull { it.file.localFileName }
            _creationStudioState.update { cur ->
                val visible = cur.bindingsBySessionId.filterValues { it.groupId != groupId }
                cur.copy(
                    creationGroups = groups, worldbookByGroupId = loreMap, bindingsBySessionId = visible,
                    pendingNewSessionBinding = cur.pendingNewSessionBinding?.takeIf { it.groupId != groupId },
                )
            }
            if (dropped) restoreDraft(NEW_CHAT_DRAFT_KEY)
            if (discarded.isNotEmpty()) mediaCleanup.request(discarded)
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

    /** 保存新建或编辑后的世界书设定词条（含乐观冲突校验）。 */
    fun saveWorldbookEntry(
        entry: WorldbookEntry, original: WorldbookEntry?, complete: (Boolean) -> Unit,
    ) {
        val updated = entry.copy(updatedAt = System.currentTimeMillis())
        editStudio("saveLore", {
            saveLoreEdit(updated, original)
            loadAllWorldbookEntriesByGroup() to loadAllCreationGroups()
        }, complete) { (loreMap, groups) ->
            _creationStudioState.update { it.copy(worldbookByGroupId = loreMap, creationGroups = groups) }
            showToast("世界书词条「${updated.title}」已保存")
        }
    }

    /** 删除指定分组下的单条世界书词条。 */
    fun deleteWorldbookEntry(entryId: String, groupId: String) {
        editStudio("deleteLore", { this.deleteWorldbookEntry(entryId, groupId); loadAllWorldbookEntriesByGroup() }) { loreMap ->
            _creationStudioState.update { it.copy(worldbookByGroupId = loreMap) }
        }
    }

    /** 在本地知识库中按给定测试输入与目标角色视角预览世界书与角色记忆检索命中结果（遵循角色信息迷雾隔离）。 */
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

    /** 在指定创作项目分组下开启一个新的多角色导演协作创作主会话。 */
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

    /** 向当前输入框草稿光标末尾插入不重复的 `@角色名 ` 提及标记。 */
    fun insertCharacterMentionToDraft(characterName: String) {
        val cur = _composerDraft.value.text
        val mention = "@$characterName "
        if (cur.contains("@$characterName")) return
        val next = if (cur.isEmpty() || cur.endsWith(" ") || cur.endsWith("\n")) "$cur$mention" else "$cur $mention"
        updateComposerText(next)
    }

    /**
     * 创作项目主会话三阶段多智能体编排引擎（Director Pass 1 -> Cast Sub-Agent Calls -> Narrative Synthesis Pass 2）：
     * 1. 导演规划阶段（Pass 1）：携带全局世界书检索上下文流式生成导演分析与最多 3 个子角色调用指令；
     * 2. 演员子代理阶段（[CastTurnRunner]）：在严格信息迷雾（Information Fog）隔离下逐一调用受邀角色的独立对话接口并实时持久化调用记录；
     * 3. 叙事合成阶段（Pass 2）：若发生了子角色调用，将演员原声反馈汇总交由合成模型输出最终剧情正文。
     */
    private suspend fun executeCreationDirectorTurn(
        quota: ChatQuotaAttempt,
        generation: Long,
        sessionId: String,
        assistantId: String,
        initialDraft: ChatMessage,
        independentSearchText: String,
        allowNativeLinkReading: Boolean,
        imagePlan: ImageMemoryPlan?,
        currentHistory: List<ChatMessage>,
        currentQuestion: ChatMessage,
        latestReminder: String?,
        wantsTitle: Boolean,
        settings: AppSettings,
        group: CreationGroup,
        cast: List<CharacterCard>,
        groupLore: List<WorldbookEntry>,
        submittedSettings: AppSettings?,
        recoverDraft: () -> Unit,
    ) {
        val protocol = settings.effectiveProtocol
        val baseUrl = settings.effectiveBaseUrl
        val secret = settings.effectiveSecret
        val useAccount = settings.isUsingDeepSeekAccount
        val model = settings.effectiveModel(settings.thinkingEnabled)

        val recentTailText = currentHistory.takeLast(RETRIEVAL_CONTEXT_MESSAGES).joinToString("\n") { it.fullTextContent.ifBlank { it.content } }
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
            rosterForNames = cast,
        )
        val directorKnowledgePrefix = CharacterCreationService.buildDirectorTurnKnowledgePrefix(
            directorRetrieval,
            rosterForNames = cast,
        )

        val qBase = if (!initialDraft.recalledMemory?.blockText.isNullOrBlank()) {
            val b = initialDraft.recalledMemory!!.blockText!!
            currentQuestion.copy(content = if (currentQuestion.content.isBlank()) b else "$b\n\n${currentQuestion.content}")
        } else currentQuestion
        val qPass1 = if (directorKnowledgePrefix.isNotBlank()) {
            qBase.copy(content = if (qBase.content.isBlank()) directorKnowledgePrefix else "$directorKnowledgePrefix\n\n${qBase.content}")
        } else qBase

        val refreshedFor1M = loadedSessionById(sessionId)
        val route = contextRoute(sessionId, currentHistory, qPass1, settings.searchEnabled, currentQuestion.content)
        val statsDirector1M = route.stats
        val reply = DirectorReply(initialDraft, refreshedFor1M)
        val requestAiTitle = wantsTitle && !quota.backup && settings.effectiveAutoGenerateTitle
        val fixed = withContext(Dispatchers.Default) {
            FixedMemories.project(refreshedFor1M?.fixedMemories.orEmpty(), currentHistory,
                currentQuestion.content, imagePlan?.blocked.orEmpty(),
                allowFocus = currentQuestion.files.isEmpty() && imagePlan?.hits.isNullOrEmpty())
        }
        val pass1Params = StreamChatParams(
            fixedMemoryText = fixed.text,
            independentSearchText = independentSearchText,
            allowNativeLinkReading = allowNativeLinkReading,
            focusedRuleSources = fixed.coveredSources,
            protocol = protocol,
            baseUrl = baseUrl,
            secret = secret,
            useAccount = useAccount,
            model = model,
            systemPrompt = directorSysPrompt,
            history = currentHistory,
            compactions = refreshedFor1M?.compactions,
            imageMemory = imagePlan,
            question = qPass1,
            documentQuery = currentQuestion.content,
            prefixReply = null,
            thinkingEnabled = settings.thinkingEnabled,
            searchEnabled = settings.searchEnabled,
            wantsTitle = requestAiTitle,
            latestReminder = latestReminder,
            omitExtendedFor1M = route.omitExtended,
            maxOutputTokens = settings.maxOutputTokens,
        )
        fun checkTurn() {
            if (activeStreamGeneration.get() != generation) throw CancellationException()
        }

        val transport = turnTransport(pass1Params, generation, sessionId, settings)

        suspend fun runStage(params: StreamChatParams, session: ChatSession?, stage: String) {
            val files = withContext(streamWorkDispatcher) {
                var lastPublishMs = 0L
                var checkpointAt = System.nanoTime() / 1_000_000L
                var checkpointChars = reply.characters
                transport.collect(params) { event ->
                    checkTurn()
                    reply.accept(event)
                    val now = System.nanoTime() / 1_000_000L
                    if (now - lastPublishMs >= DIRECTOR_FRAME_INTERVAL_MS) {
                        lastPublishMs = now
                        val snapshot = reply.snapshot()
                        activeStreamGeneration.publish(generation) { _liveReply.value = snapshot }
                    }
                    // 与标准回复相同：长间隔或新增 600 字符后落一次 STOPPED 检查点，进程被回收仍可恢复导演开场/合成正文。
                    val sinceCheckpoint = now - checkpointAt
                    if (LiveReplyDelivery.checkpointDue(sinceCheckpoint, reply.characters - checkpointChars)) {
                        checkpointAt = now
                        checkpointChars = reply.characters
                        if (activeStreamGeneration.get() == generation) {
                            val snapshot = reply.snapshot()
                            buildLiveCheckpointSession(sessionId, snapshot, assistantId)?.let { checkpoint ->
                                if (activeStreamGeneration.get() == generation) {
                                    persistence.enqueueCheckpoint(checkpoint, expectedCommitSeq = activeStreamBaseSeq)
                                }
                            }
                        }
                    }
                }
            }
            checkTurn()
            recordContext(session, statsDirector1M.estimatedProjectedTokens, reply.usage, files, protocol, stage, imagePlan)
        }

        fun finish() {
            checkTurn()
            val questionForTitle = ChatTitleGenerator.questionSummary(currentQuestion)
            val provisionalTitle = ChatTitleGenerator.provisionalTitle(questionForTitle, fallback = group.name)
            val finalTitle = reply.title ?: if (wantsTitle) provisionalTitle else null
            val done = reply.snapshot(done = true)
            activeStreamGeneration.publish(generation) { _liveReply.value = null }
            if (!commitLiveReply(sessionId, done, title = finalTitle)) return
            if (!quota.backup) pictureMemory.afterReply(sessionId, currentQuestion, done)
            if (!quota.backup && submittedSettings != null)
                fixedNotes.afterReply(sessionId, currentQuestion, done, submittedSettings)
            if (requestAiTitle && settings.isUsingDeepSeekAccount && reply.title.isNullOrBlank() &&
                done.stopReason != "refusal" && questionForTitle.isNotBlank()
            ) {
                scheduleParallelTitleGeneration(
                    sessionId = sessionId,
                    provisionalTitle = provisionalTitle,
                    settings = settings,
                    question = questionForTitle,
                )
            }
            if (!_uiState.value.settings.ttsMuted && _uiState.value.activeSessionId == sessionId) {
                speechService.toggleSpeak(done.id, done.content, _uiState.value.settings) { showToast(it) }
            }
            viewModelScope.launch {
                delay(POST_REPLY_BALANCE_DELAY_MS)
                refreshBalance(force = true)
            }
        }

        fun currentCast(): List<CharacterCard> {
            val snap = _creationStudioState.value
            val currentGroup = checkNotNull(snap.groupById(group.id)) { "原项目已删除" }
            val currentIds = snap.castFor(currentGroup).mapTo(HashSet()) { it.id }
            return cast.filter { it.id in currentIds }.mapNotNull { snap.characterById(it.id) }
        }

        try {
            quota.firstStream(transport) { runStage(pass1Params, refreshedFor1M, "director") }
        } catch (error: AiStreamException) {
            if (quota.canAdvance(error)) throw error
            // Only the initial planning request can return an unconsumed draft.
            if (!transport.hasReceivedEvent && DraftRecovery.shouldRestore(error.kind, transport.lastAttachments)) {
                recoverDraft()
            }
            throw error
        }
        val plan = reply.finishPlan(currentCast())
        if (plan.calls.isEmpty()) return finish()
        if (plan.omitted > 0) {
            showToast(if (settings.locale == AppLocale.EN_US) "Only the first three character calls will run."
                else "本轮角色调用超过上限，仅执行前 3 次")
        }
        val resumedSnapshot = reply.snapshot()
        activeStreamGeneration.publish(generation) { _liveReply.value = resumedSnapshot }
        val previousCalls = withContext(Dispatchers.IO) { knowledgeDb.loadCharacterCallsForSession(sessionId) }
        checkTurn()
        val completedResponses = CastTurnRunner(
            sessionId, assistantId, ::currentCast, ::checkTurn,
            publish = { records ->
                _creationStudioState.update { cur ->
                    if (activeStreamGeneration.get() != generation) cur else cur.copy(
                        invocationsByMessageId = cur.invocationsByMessageId + (assistantId to records),
                    )
                }
            },
            persist = { record ->
                persistence.runSerializedMutation {
                    checkTurn()
                    knowledgeDb.upsertCharacterCall(record)
                }
            },
            dialogue = { actor, call, onDelta ->
                withContext(Dispatchers.IO) {
                    checkTurn()
                    CharacterCreationService.invokeCharacterDialogue(
                        aiClient = aiClient,
                        knowledgeDb = knowledgeDb,
                        settings = settings,
                        character = actor,
                        group = group,
                        groupWorldbook = groupLore,
                        injectedKnowledge = call.injectedKnowledge,
                        promptToCharacter = call.promptToCharacter,
                        actorHistory = CharacterTurnPolicy.actorHistory(
                            sessionId, actor.id, currentHistory, refreshedFor1M?.compactions, previousCalls,
                        ),
                        onDelta = onDelta,
                    )
                }
            },
        ).run(plan)
        checkTurn()
        val pass2Session = loadedSessionById(sessionId)
        val synthesisPrompt = plan.synthesisPrompt(qPass1.content, completedResponses)
        reply.beginSynthesis(plan, pass2Session)
        val pass2Params = pass1Params.copy(
            model = CharacterTurnPolicy.synthesisModel(settings),
            compactions = pass2Session?.compactions,
            question = currentQuestion.copy(content = synthesisPrompt),
            thinkingEnabled = false,
            wantsTitle = requestAiTitle && reply.title.isNullOrBlank(),
        )
        runStage(pass2Params, pass2Session, "synthesis")
        finish()
    }

    override fun onCleared() {
        incomingRead?.cancel()
        pendingUri = null
        pageJob?.cancel()
        activeSearchSignal?.cancel()
        searchBackfillJob?.cancel()
        flushPersistenceForBackground(blocking = true)
        activeStreamGeneration.advance()
        titleJobs.values.toList().forEach { it.cancel() }
        titleJobs.clear()
        super.onCleared()
        streamJob?.cancel()
        speechService.release()
        StreamKeepAliveService.stop(appContext)
    }

    companion object {
        private const val NEW_CHAT_DRAFT_KEY = "__new__"
        private const val MAX_RESIDENT_CATALOG_ROWS = HistoryCatalog.PAGE_SIZE * 4
        private const val SYNC_DRAWER_SNAPSHOT_LIMIT = 512
        private const val SEARCH_DEBOUNCE_MS = 120L
        private const val SEARCH_BACKFILL_DELAY_MS = 600L
        private const val DEFERRED_CATALOG_AUDIT_DELAY_MS = 30_000L

        private const val DIRECTOR_FRAME_INTERVAL_MS = 32L
        private const val RETRIEVAL_CONTEXT_MESSAGES = 4
        private const val FORCED_EXTRACTION_MIN_MESSAGES = 4
        private const val AUTO_EXTRACTION_MIN_MESSAGES = 8
        private const val AUTO_EXTRACTION_NEW_MESSAGES = 10
        private const val AUTO_EXTRACTION_CONTEXT_MESSAGES = 14
        private const val MANUAL_EXTRACTION_CONTEXT_MESSAGES = 16

        private const val POST_REPLY_BALANCE_DELAY_MS = 2_500L
        private const val BALANCE_FOLLOW_UP_DELAY_MS = 9_500L
        private const val UPDATE_SNOOZE_MS = 6 * 60 * 60 * 1_000L
        private const val TOAST_DURATION_MS = 2_400L

        // 选段允许普通空格；项目包将连续空白合并为单个下划线。
        private val UNSAFE_ROUND_TITLE = Regex("""[\\/:*?"<>|\r\n\t]""")
        private val UNSAFE_PROJECT_NAME = Regex("""[\\/:*?"<>|\s]+""")
        private const val ROUND_TITLE_MAX_CHARS = 24
        private const val PROJECT_NAME_MAX_CHARS = 36
    }
}
