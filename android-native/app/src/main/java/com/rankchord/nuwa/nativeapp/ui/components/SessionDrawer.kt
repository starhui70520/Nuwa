package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.CallSplit
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.rounded.MenuBook
import androidx.compose.material.icons.outlined.ChatBubbleOutline
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Download
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.FolderOpen
import androidx.compose.material.icons.outlined.Forum
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Download
import androidx.compose.material.icons.rounded.MoreHoriz
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.rounded.RadioButtonUnchecked
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.data.HistorySearchNotice
import com.rankchord.nuwa.nativeapp.data.SearchHit
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.ProjectHistoryWindow
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.ui.screens.CharacterAvatarBadge
import com.rankchord.nuwa.nativeapp.ui.screens.RankChordAvatarImage
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.viewmodel.DrawerRow
import com.rankchord.nuwa.nativeapp.viewmodel.DrawerRowsSnapshot
import com.rankchord.nuwa.nativeapp.viewmodel.HistoryPaging

/**
 * 模块职责：左侧滑出式历史会话、角色单聊与创作项目三合一侧边栏组件（Unified Characters, Projects & Chats Sidebar Drawer）。
 *
 * 状态流与事件调用链：
 * - 上游状态源：订阅 `ChatViewModel.drawerState`（预构建快照、分页游标、全文检索命中摘要）与 `creationStudioState`（角色卡、创作项目分组、有界项目历史窗口）。
 * - 三段式导航结构：
 *   1. 角色区（Characters）：展示独立单聊角色卡（默认折叠展示前 3 位），长按弹出角色配置/角色中心/级联删除菜单；
 *   2. 项目区（Projects）：可折叠创作分组目录（最多并发维持 `ProjectHistoryWindow.MAX_EXPANDED` 个展开窗口并各自独立双向分页），支持新建导演会话与管理世界书；
 *   3. 聊天区（Chats / Search Results）：普通历史对话列表（连续滚动并按需双向数据库分页）、FTS 全文搜索关键词高亮片段预览及跨分页批量多选（置顶/导出/删除）。
 *
 * UI线程、手势与重组性能约束：
 * - 列表顶部边缘分隔线与底部羽化遮罩读取的滚动偏移封装在 `derivedStateOf` 内并下沉至 [DrawerListEdges]，确保快速滑动列表时外层抽屉零重组。
 * - 底部账户资料与余额入口栏将 `navigationBarsPadding()` 包裹在不透明背景色内部，防止任何系统字号缩放比例下滚动列表项透出到底部状态栏下方。
 * - 多选状态 `selected` 以 `Map<SessionId, IsPinned>` 跨页驻留，使用户翻页勾选不同分页的会话后仍能准确计算“全部取消置顶 / 批量置顶”语义。
 */

private val SessionRowShape = RoundedCornerShape(16.dp)
private val ActionButtonShape = RoundedCornerShape(10.dp)
private val AccountRowShape = RoundedCornerShape(14.dp)
private val MultiSelectGlyphShape = RoundedCornerShape(8.dp)
private const val HISTORY_PREFETCH_DISTANCE = 24

/** 侧边栏主视图组件：承载全局搜索框、角色/项目/普通会话三级列表、多选操作栏与底部个人账户栏。 */
@Composable
fun SessionDrawer(
    snapshot: DrawerRowsSnapshot,
    paging: HistoryPaging = HistoryPaging(),
    onPage: (Boolean?) -> Unit = {},
    onShowProjects: (Set<String>) -> Unit = {},
    onProjectPage: (String, Boolean?) -> Unit = { _, _ -> },
    totalSessionCount: Int,
    activeSessionId: String?,
    searchQuery: String,
    isSearching: Boolean,
    searchHitsBySessionId: Map<String, SearchHit> = emptyMap(),
    searchNotice: HistorySearchNotice? = null,
    settings: AppSettings,
    studioState: CreationStudioUiState = CreationStudioUiState(),
    onSearchChange: (String) -> Unit,
    onCloseDrawer: () -> Unit = {},
    onNewChat: () -> Unit,
    onSelectSession: (String, String?) -> Unit,
    onTogglePin: (String) -> Unit,
    onBatchSetPinned: (Set<String>, Boolean) -> Unit,
    onBranchSession: (String) -> Unit,
    onRequestRename: (SessionSummary) -> Unit,
    onExportSession: (SessionSummary) -> Unit,
    onBatchExport: (Set<String>) -> Unit,
    onShareSession: (SessionSummary) -> Unit,
    onDeleteSession: (String) -> Unit,
    onBatchDelete: (Set<String>) -> Unit,
    onOpenSettings: () -> Unit,
    onOpenBalance: () -> Unit,
    onOpenCharacterHub: (CharacterCard?) -> Unit = {},
    onCreateCharacter: (String?) -> Unit = {},
    onStartCharacterChat: (String, String?) -> Unit = { _, _ -> },
    onDeleteCharacter: (String) -> Unit = {},
    onOpenCreationGroupSheet: (CreationGroup?) -> Unit = {},
    onOpenNewInGroupChoice: (CreationGroup) -> Unit = {},
    onStartCreationSession: (String) -> Unit = {},
    onDeleteCreationGroup: (String) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val locale = settings.locale
    val listState = rememberLazyListState()
    var multiSelectMode by remember { mutableStateOf(false) }
    // Keep selection metadata when its rows have scrolled out of the database page.
    var selected by remember { mutableStateOf<Map<String, Boolean>>(emptyMap()) }
    val selectedIds = selected.keys
    var menuSessionId by remember { mutableStateOf<String?>(null) }
    var menuCharacterId by remember { mutableStateOf<String?>(null) }
    var menuGroupId by remember { mutableStateOf<String?>(null) }
    var deleteConfirmSingle by remember { mutableStateOf<SessionSummary?>(null) }
    var deleteConfirmBatch by remember { mutableStateOf(false) }
    var deleteConfirmCharacter by remember { mutableStateOf<CharacterCard?>(null) }
    var deleteConfirmGroup by remember { mutableStateOf<CreationGroup?>(null) }
    var charactersExpanded by remember { mutableStateOf(false) }
    var expandedGroupIds by remember { mutableStateOf(studioState.projectWindows.keys.toSet()) }
    val untitledLabel = remember(locale) { L10n.t("untitledChat", locale) }

    LaunchedEffect(studioState.creationGroups) {
        val available = studioState.creationGroups.mapTo(hashSetOf()) { it.id }
        val expanded = expandedGroupIds.intersect(available)
        expandedGroupIds = if (expanded.isEmpty() && studioState.creationGroups.isNotEmpty()) {
            setOf(studioState.creationGroups.first().id)
        } else expanded
    }
    LaunchedEffect(expandedGroupIds) {
        onShowProjects(expandedGroupIds)
    }

    val trimmedQuery = searchQuery.trim()
    val isSearchMode = trimmedQuery.isNotEmpty()

    // Keep database keyset pagination behind the familiar continuous scroll. One
    // page is requested per user drag/fling, so an already-visible sentinel cannot
    // cascade into an unbounded chain of reads while a page is being appended.
    val currentPaging = rememberUpdatedState(paging)
    val currentStudioState = rememberUpdatedState(studioState)
    val currentOnPage = rememberUpdatedState(onPage)
    val currentOnProjectPage = rememberUpdatedState(onProjectPage)
    LaunchedEffect(listState, isSearchMode) {
        var armed = true
        var previousFirstIndex = -1
        snapshotFlow {
            val info = listState.layoutInfo
            Triple(
                listState.isScrollInProgress,
                info.visibleItemsInfo.firstOrNull()?.index to info.visibleItemsInfo.lastOrNull()?.index,
                currentPaging.value to currentStudioState.value.projectWindows,
            )
        }.collect { (scrolling, indices, payload) ->
            val firstIndex = indices.first ?: return@collect
            val lastIndex = indices.second ?: firstIndex
            val direction = if (previousFirstIndex < 0) 0 else firstIndex.compareTo(previousFirstIndex)
            previousFirstIndex = firstIndex
            val state = payload
            if (!scrolling) {
                armed = true
                return@collect
            }
            if (!armed || isSearchMode) return@collect
            if (!isSearchMode && !state.first.loading) {
                when {
                    direction > 0 && state.first.older &&
                        lastIndex >= (listState.layoutInfo.totalItemsCount - HISTORY_PREFETCH_DISTANCE).coerceAtLeast(0) -> {
                        armed = false
                        currentOnPage.value(true)
                        return@collect
                    }
                    direction < 0 && state.first.newer && firstIndex <= HISTORY_PREFETCH_DISTANCE -> {
                        armed = false
                        currentOnPage.value(false)
                        return@collect
                    }
                }
            }
            val visibleItems = listState.layoutInfo.visibleItemsInfo
            val project = state.second.entries.firstOrNull { (id, window) ->
                if (direction == 0) return@firstOrNull false
                if (window.loading) return@firstOrNull false
                val start = if (direction < 0) 0 else (window.rows.size - HISTORY_PREFETCH_DISTANCE).coerceAtLeast(0)
                val end = if (direction < 0) minOf(window.rows.size, HISTORY_PREFETCH_DISTANCE) else window.rows.size
                val shouldLoad = if (direction < 0) window.newer else window.older
                if (!shouldLoad) return@firstOrNull false
                val prefix = "proj_${id}_s_"
                visibleItems.any { info ->
                    val key = info.key as? String ?: return@any false
                    if (!key.startsWith(prefix)) return@any false
                    val sessionId = key.removePrefix(prefix)
                    (start until end).any { index -> window.rows[index].id == sessionId }
                }
            } ?: return@collect
            armed = false
            val id = project.key
            // loadProjectPage uses true for older rows, just like the ordinary drawer.
            currentOnProjectPage.value(id, direction > 0)
        }
    }

    val allSummaries = remember(snapshot.version, snapshot.rows) {
        snapshot.rows.mapNotNull { (it as? DrawerRow.Session)?.summary }
    }

    val activeBinding = remember(activeSessionId, studioState.bindingsBySessionId, studioState.pendingNewSessionBinding) {
        studioState.activeBinding(activeSessionId)
    }

    val filteredCharacters = remember(studioState.characters, trimmedQuery) {
        filterDrawerCharacters(studioState.characters, trimmedQuery)
    }

    val filteredGroups = remember(studioState.creationGroups, trimmedQuery) {
        filterDrawerGroups(studioState.creationGroups, trimmedQuery)
    }

    val allBoundSessionIds = remember(studioState.bindingsBySessionId) {
        studioState.bindingsBySessionId.keys.toHashSet()
    }

    val ordinarySummaries = remember(allSummaries, allBoundSessionIds, isSearchMode) {
        if (isSearchMode || allBoundSessionIds.isEmpty()) allSummaries
        else allSummaries.filter { it.id !in allBoundSessionIds }
    }

    val maxCollapsedChars = 3
    val visibleCharacters = remember(filteredCharacters, charactersExpanded, isSearchMode) {
        if (charactersExpanded || isSearchMode || filteredCharacters.size <= maxCollapsedChars) {
            filteredCharacters
        } else {
            filteredCharacters.take(maxCollapsedChars)
        }
    }

    val visibleChats = remember(ordinarySummaries) { ordinarySummaries }

    val exitMultiSelect: () -> Unit = {
        multiSelectMode = false
        selected = emptyMap()
    }

    Column(
        modifier = modifier
            .fillMaxHeight()
            .background(palette.sidebarFill)
            .statusBarsPadding(),
    ) {
        DrawerHeader(
            multiSelectMode = multiSelectMode,
            selectedCount = selectedIds.size,
            searchQuery = searchQuery,
            locale = locale,
            palette = palette,
            classicUi = classicUi,
            onSearchChange = onSearchChange,
            onExitMultiSelect = exitMultiSelect,
        )

        if (!multiSelectMode && isSearchMode && searchNotice != null) {
            DrawerSearchNotice(
                searchNotice = searchNotice,
                resultCount = if (searchNotice == HistorySearchNotice.RESULT_LIMIT) searchHitsBySessionId.size else 0,
                locale = locale,
                palette = palette,
            )
        }

        // Keep reads of the scroll flags local to DrawerListEdges.
        val showTopEdgeDivider = remember {
            derivedStateOf { listState.firstVisibleItemIndex > 0 || listState.firstVisibleItemScrollOffset > 4 }
        }
        val showBottomEdgeFade = remember {
            derivedStateOf { listState.canScrollForward }
        }

        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .clipToBounds(),
        ) {
            val listBottomPad = if (classicUi) 12.dp else 20.dp
            if (isSearching && snapshot.visibleSessionCount == 0 && filteredCharacters.isEmpty() && filteredGroups.isEmpty()) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(bottom = listBottomPad),
                    contentAlignment = Alignment.Center,
                ) {
                    CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.brand)
                }
            } else {
                LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(
                        start = 10.dp,
                        end = 10.dp,
                        top = 2.dp,
                        bottom = listBottomPad,
                    ),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    // =========================================================
                    // 1. 角色 (Header + button, flat vertical rows, long-press menu)
                    // =========================================================
                    if (!multiSelectMode && (!isSearchMode || filteredCharacters.isNotEmpty())) {
                        item(key = "__sec_characters__", contentType = "flat_sec_header") {
                            FlatDrawerSectionHeader(
                                title = if (locale == AppLocale.EN_US) "Characters" else "角色",
                                topPadding = 4.dp,
                                palette = palette,
                                addContentDescription = if (locale == AppLocale.EN_US) "New character" else "新角色",
                                onAdd = if (!isSearchMode) {
                                    { onCreateCharacter(null) }
                                } else null,
                            )
                        }
                        items(
                            items = visibleCharacters,
                            key = { "char_${it.id}" },
                            contentType = { "flat_char_row" },
                        ) { card ->
                            val isActiveChar = activeBinding?.mode == SessionRoleMode.CHARACTER_CHAT &&
                                activeBinding.characterId == card.id
                            FlatCharacterDrawerRow(
                                card = card,
                                isActive = isActiveChar,
                                showMenu = menuCharacterId == card.id,
                                palette = palette,
                                onClick = { onStartCharacterChat(card.id, null) },
                                onOpenMenu = { menuCharacterId = card.id },
                                onDismissMenu = { if (menuCharacterId == card.id) menuCharacterId = null },
                                onEditCard = {
                                    menuCharacterId = null
                                    onOpenCharacterHub(card)
                                },
                                onOpenHub = {
                                    menuCharacterId = null
                                    onOpenCharacterHub(null)
                                },
                                onRequestDelete = {
                                    menuCharacterId = null
                                    deleteConfirmCharacter = card
                                },
                            )
                        }
                        if (!isSearchMode && filteredCharacters.size > maxCollapsedChars) {
                            item(key = "__char_expand_toggle__", contentType = "flat_expand_btn") {
                                Text(
                                    text = if (charactersExpanded) "收起" else "展开",
                                    fontSize = 14.sp,
                                    color = palette.labelTertiary,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(10.dp))
                                        .clickable { charactersExpanded = !charactersExpanded }
                                        .padding(start = 48.dp, top = 8.dp, bottom = 8.dp, end = 10.dp),
                                )
                            }
                        }
                    }

                    // =========================================================
                    // 2. 项目 (Header + button, expandable projects, long-press menu)
                    // =========================================================
                    if (!multiSelectMode && (!isSearchMode || filteredGroups.isNotEmpty())) {
                        item(key = "__sec_projects__", contentType = "flat_sec_header") {
                            FlatDrawerSectionHeader(
                                title = if (locale == AppLocale.EN_US) "Projects" else "项目",
                                topPadding = 16.dp,
                                palette = palette,
                                addContentDescription = if (locale == AppLocale.EN_US) "New project" else "新项目",
                                onAdd = if (!isSearchMode) {
                                    { onOpenCreationGroupSheet(null) }
                                } else null,
                            )
                        }

                        for (group in filteredGroups) {
                            val isOpen = group.id in expandedGroupIds
                            item(key = "proj_${group.id}", contentType = "flat_proj_row") {
                                FlatProjectDrawerRow(
                                    group = group,
                                    isOpen = isOpen,
                                    showMenu = menuGroupId == group.id,
                                    palette = palette,
                                    onClick = {
                                        expandedGroupIds = if (isOpen) expandedGroupIds - group.id else {
                                            (expandedGroupIds + group.id).toList()
                                                .takeLast(ProjectHistoryWindow.MAX_EXPANDED).toSet()
                                        }
                                    },
                                    onOpenMenu = { menuGroupId = group.id },
                                    onDismissMenu = { if (menuGroupId == group.id) menuGroupId = null },
                                    onNewCreationSession = {
                                        menuGroupId = null
                                        onStartCreationSession(group.id)
                                    },
                                    onNewInGroupChoice = {
                                        menuGroupId = null
                                        onOpenNewInGroupChoice(group)
                                    },
                                    onOpenWorldbook = {
                                        menuGroupId = null
                                        onOpenCreationGroupSheet(group)
                                    },
                                    onRequestDelete = {
                                        menuGroupId = null
                                        deleteConfirmGroup = group
                                    },
                                )
                            }

                            if (isOpen && !isSearchMode) {
                                val window = studioState.projectWindows[group.id]
                                if (window == null || window.loading || window.failed) {
                                    item(key = "proj_${group.id}_load_state", contentType = "project_nav") {
                                        HistoryLoadSentinel(
                                            locale = locale,
                                            loading = window?.loading != false,
                                            failed = window?.failed == true,
                                            onRetry = { onProjectPage(group.id, null) },
                                        )
                                    }
                                } else if (window.newer) {
                                    item(key = "proj_${group.id}_load_newer__", contentType = "project_nav") {
                                        HistoryLoadSentinel(
                                            locale = locale,
                                            loading = window.loading,
                                            failed = window.failed,
                                            onRetry = { onProjectPage(group.id, false) },
                                        )
                                    }
                                }
                                items(
                                    items = window?.rows.orEmpty(),
                                    key = { "proj_${group.id}_s_${it.id}" },
                                    contentType = { "drawer_session" },
                                ) { summary ->
                                    DrawerSessionRow(
                                        summary = summary,
                                        untitledLabel = untitledLabel,
                                        leadingIcon = Icons.Outlined.ChatBubbleOutline,
                                        indented = true,
                                        isActive = summary.id == activeSessionId,
                                        multiSelectMode = false,
                                        isChecked = false,
                                        showMenu = menuSessionId == summary.id,
                                        searchHit = null,
                                        locale = locale,
                                        palette = palette,
                                        classicUi = classicUi,
                                        onClick = { onSelectSession(summary.id, null) },
                                        onOpenMenu = { menuSessionId = summary.id },
                                        onDismissMenu = { if (menuSessionId == summary.id) menuSessionId = null },
                                        onTogglePin = { menuSessionId = null; onTogglePin(summary.id) },
                                        onBranchSession = { menuSessionId = null; onBranchSession(summary.id) },
                                        onStartMultiSelect = null,
                                        onRequestRename = { menuSessionId = null; onRequestRename(summary) },
                                        onExportSession = { menuSessionId = null; onExportSession(summary) },
                                        onShareSession = { menuSessionId = null; onShareSession(summary) },
                                        onRequestDelete = { menuSessionId = null; deleteConfirmSingle = summary },
                                    )
                                }

                                if (window != null && window.older) {
                                    item(key = "proj_${group.id}_load_older__", contentType = "project_nav") {
                                        HistoryLoadSentinel(
                                            locale = locale,
                                            loading = window.loading,
                                            failed = window.failed,
                                            onRetry = { onProjectPage(group.id, true) },
                                        )
                                    }
                                }
                                item(key = "proj_${group.id}_actions", contentType = "flat_proj_actions") {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(start = 34.dp, end = 8.dp, top = 2.dp, bottom = 6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Text(
                                            text = "+ 新建会话",
                                            fontSize = 12.5.sp,
                                            fontWeight = FontWeight.Medium,
                                            color = palette.brandText,
                                            modifier = Modifier
                                                .clip(RoundedCornerShape(8.dp))
                                                .clickable { onStartCreationSession(group.id) }
                                                .padding(horizontal = 6.dp, vertical = 4.dp),
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // =========================================================
                    // 3. 聊天 (Header + button, clean flat chat list, long-press menu)
                    // =========================================================
                    val showChatsSection = !isSearchMode || visibleChats.isNotEmpty() || (filteredCharacters.isEmpty() && filteredGroups.isEmpty())
                    if (showChatsSection) {
                    item(key = "__sec_chats__", contentType = "flat_sec_header") {
                        FlatDrawerSectionHeader(
                            title = when {
                                isSearchMode -> if (locale == AppLocale.EN_US) "Search Results" else "搜索结果"
                                else -> if (locale == AppLocale.EN_US) "Chats" else "聊天"
                            },
                            topPadding = if (multiSelectMode) 6.dp else 16.dp,
                            palette = palette,
                            addContentDescription = if (locale == AppLocale.EN_US) "New chat" else "新建聊天",
                            onAdd = if (!multiSelectMode && !isSearchMode) {
                                {
                                    menuSessionId = null
                                    onNewChat()
                                }
                            } else null,
                        )
                    }

                    val showScrollHistory = !isSearchMode
                    if (showScrollHistory && paging.newer) {
                        item(key = "__chats_load_newer__", contentType = "history_nav") {
                            HistoryLoadSentinel(
                                locale = locale,
                                loading = paging.loading,
                                failed = false,
                                onRetry = { onPage(false) },
                            )
                        }
                    }
                    if (visibleChats.isEmpty()) {
                        item(key = "__chats_empty__", contentType = "empty_state") {
                            Text(
                                text = if (isSearchMode && searchNotice != null) {
                                    if (locale == AppLocale.EN_US) "No matches so far" else "暂未找到匹配的会话"
                                } else if (isSearchMode) L10n.t("emptySearch", locale)
                                else if (locale == AppLocale.EN_US) "No chats yet — tap to start" else "暂无聊天记录，点击开始聊天",
                                fontSize = 14.sp,
                                color = palette.labelTertiary,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(10.dp))
                                    .then(if (!isSearchMode) Modifier.clickable(onClick = onNewChat) else Modifier)
                                    .padding(horizontal = 12.dp, vertical = 10.dp),
                            )
                        }
                    } else {
                        items(
                            items = visibleChats,
                            key = { "chat_${it.id}" },
                            contentType = { "drawer_session" },
                        ) { summary ->
                            val isActive = summary.id == activeSessionId
                            val isChecked = multiSelectMode && (summary.id in selectedIds)
                            val showMenu = menuSessionId == summary.id
                            val searchHit = if (isSearchMode) searchHitsBySessionId[summary.id] else null
                            val charMeta = remember(summary.id, studioState.bindingsBySessionId, studioState.characters) {
                                val bind = studioState.bindingsBySessionId[summary.id]
                                if (bind?.mode == SessionRoleMode.CHARACTER_CHAT) {
                                    val c = studioState.characterById(bind.characterId)
                                    true to (if (c != null) "${c.name} · " else "角色 · ")
                                } else false to ""
                            }
                            DrawerSessionRow(
                                summary = summary,
                                untitledLabel = untitledLabel,
                                titlePrefix = charMeta.second,
                                leadingIcon = if (charMeta.first) Icons.Outlined.Person else null,
                                indented = false,
                                isActive = isActive,
                                multiSelectMode = multiSelectMode,
                                isChecked = isChecked,
                                showMenu = showMenu,
                                searchHit = searchHit,
                                locale = locale,
                                palette = palette,
                                classicUi = classicUi,
                                onClick = {
                                    if (multiSelectMode) {
                                        selected = if (isChecked) selected - summary.id
                                        else selected + (summary.id to summary.isPinned)
                                    } else {
                                        onSelectSession(
                                            summary.id,
                                            searchHit?.takeIf { !it.matchedTitle }?.messageId,
                                        )
                                    }
                                },
                                onOpenMenu = { if (!multiSelectMode) menuSessionId = summary.id },
                                onDismissMenu = { if (menuSessionId == summary.id) menuSessionId = null },
                                onTogglePin = { menuSessionId = null; onTogglePin(summary.id) },
                                onBranchSession = if (charMeta.first) null else ({ menuSessionId = null; onBranchSession(summary.id) }),
                                onStartMultiSelect = {
                                    menuSessionId = null
                                    multiSelectMode = true
                                    selected = mapOf(summary.id to summary.isPinned)
                                },
                                onRequestRename = { menuSessionId = null; onRequestRename(summary) },
                                onExportSession = { menuSessionId = null; onExportSession(summary) },
                                onShareSession = { menuSessionId = null; onShareSession(summary) },
                                onRequestDelete = { menuSessionId = null; deleteConfirmSingle = summary },
                            )
                        }

                    }
                    if (showScrollHistory && paging.older) {
                        item(key = "__chats_load_older__", contentType = "history_nav") {
                            HistoryLoadSentinel(
                                locale = locale,
                                loading = paging.loading,
                                failed = false,
                                onRetry = { onPage(true) },
                            )
                        }
                    }
                    }
                }

                DrawerListEdges(
                    showTopEdgeDivider = showTopEdgeDivider,
                    showBottomEdgeFade = showBottomEdgeFade,
                    classicUi = classicUi,
                    palette = palette,
                )
            }
        }

        // Solid bottom footer (Modern & Classic) with navigationBarsPadding INSIDE the opaque background
        // so scrolled list items NEVER bleed behind or underneath the user profile row at any fontScale!
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .background(palette.sidebarFill)
                .navigationBarsPadding(),
        ) {
            if (classicUi) {
                HorizontalDivider(thickness = 0.6.dp, color = palette.rowDivider)
            }
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp)
                    .padding(top = if (classicUi) 10.dp else 6.dp, bottom = 10.dp),
            ) {
                if (multiSelectMode) {
                    DrawerSelectionActions(
                        selected = selected,
                        locale = locale,
                        palette = palette,
                        onBatchSetPinned = onBatchSetPinned,
                        onBatchExport = onBatchExport,
                        onRequestDelete = { deleteConfirmBatch = true },
                        onExitMultiSelect = exitMultiSelect,
                    )
                } else {
                    DrawerAccountRow(
                        settings = settings,
                        palette = palette,
                        classicUi = classicUi,
                        onOpenSettings = onOpenSettings,
                        onOpenBalance = onOpenBalance,
                    )
                }
            }
        }
    }

    deleteConfirmSingle?.let { target ->
        DrawerDeleteDialog(
            title = "永久删除对话",
            message = "删除后，该对话将不可恢复。确认删除吗？",
            errorColor = palette.error,
            onDismiss = { deleteConfirmSingle = null },
            onConfirm = {
                onDeleteSession(target.id)
                deleteConfirmSingle = null
            },
        )
    }

    if (deleteConfirmBatch) {
        DrawerDeleteDialog(
            title = "删除选中的 ${selectedIds.size} 个对话",
            message = "删除后将无法恢复，确认继续吗？",
            errorColor = palette.error,
            onDismiss = { deleteConfirmBatch = false },
            onConfirm = {
                onBatchDelete(selectedIds)
                selected = emptyMap()
                multiSelectMode = false
                deleteConfirmBatch = false
            },
        )
    }

    deleteConfirmCharacter?.let { card ->
        DrawerDeleteDialog(
            title = "删除角色「${card.name}」",
            message = "将删除此角色卡、全部角色记忆和专属单聊记录。项目对话会保留。此操作不可撤销。",
            errorColor = palette.error,
            onDismiss = { deleteConfirmCharacter = null },
            onConfirm = {
                onDeleteCharacter(card.id)
                deleteConfirmCharacter = null
            },
        )
    }

    deleteConfirmGroup?.let { grp ->
        DrawerDeleteDialog(
            title = "删除项目「${grp.name}」",
            message = "确定删除该项目及其全部世界书词条？已有对话不会被删除。",
            errorColor = palette.error,
            onDismiss = { deleteConfirmGroup = null },
            onConfirm = {
                onDeleteCreationGroup(grp.id)
                deleteConfirmGroup = null
            },
        )
    }
}

private fun filterDrawerCharacters(characters: List<CharacterCard>, trimmedQuery: String): List<CharacterCard> =
    if (trimmedQuery.isEmpty()) characters
    else characters.filter { c ->
        c.name.contains(trimmedQuery, ignoreCase = true) ||
            c.aliases.any { it.contains(trimmedQuery, ignoreCase = true) } ||
            c.combinedPersona.contains(trimmedQuery, ignoreCase = true) ||
            c.openingGreeting.contains(trimmedQuery, ignoreCase = true) ||
            c.memories.any { m ->
                m.content.contains(trimmedQuery, ignoreCase = true) ||
                    m.keywords.any { it.contains(trimmedQuery, ignoreCase = true) }
            }
    }

private fun filterDrawerGroups(groups: List<CreationGroup>, trimmedQuery: String): List<CreationGroup> =
    if (trimmedQuery.isEmpty()) groups
    else groups.filter { g ->
        g.name.contains(trimmedQuery, ignoreCase = true) ||
            g.description.contains(trimmedQuery, ignoreCase = true)
    }

/** 侧边栏顶部栏：普通态渲染圆形胶囊搜索框（支持一键清空），多选态切换为已选计数与退出多选按钮。 */
@Composable
private fun DrawerHeader(
    multiSelectMode: Boolean,
    selectedCount: Int,
    searchQuery: String,
    locale: AppLocale,
    palette: NuwaPalette,
    classicUi: Boolean,
    onSearchChange: (String) -> Unit,
    onExitMultiSelect: () -> Unit,
) {
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp)
            .padding(top = 10.dp, bottom = 12.dp),
    ) {
        if (multiSelectMode) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    text = if (locale == AppLocale.EN_US) "$selectedCount selected" else "已选择 $selectedCount 个对话",
                    fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                        .clickable(onClick = onExitMultiSelect),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        if (classicUi) ClassicWebViewIcons.CloseOutline16 else Icons.Rounded.Close,
                        contentDescription = "退出多选",
                        tint = palette.labelPrimary,
                        modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
                    )
                }
            }
        } else {
            val searchFocusRequester = remember { FocusRequester() }
            val searchBorderColor = if (classicUi) {
                if (palette.isDark) Color(0x14FFFFFF) else Color(0x0D000000)
            } else {
                palette.controlBorder
            }
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 44.dp)
                    .clip(CircleShape)
                    .background(palette.sidebarSearchFill)
                    .border(if (classicUi) 1.dp else 0.75.dp, searchBorderColor, CircleShape)
                    .clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = { searchFocusRequester.requestFocus() },
                    )
                    .padding(horizontal = 14.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    if (classicUi) ClassicWebViewIcons.SearchOutline16 else Icons.Rounded.Search,
                    contentDescription = null,
                    tint = palette.labelTertiary,
                    modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
                )
                BasicTextField(
                    value = searchQuery,
                    onValueChange = onSearchChange,
                    singleLine = true,
                    textStyle = TextStyle(color = palette.labelPrimary, fontSize = 15.sp),
                    cursorBrush = SolidColor(palette.brand),
                    modifier = Modifier
                        .weight(1f)
                        .focusRequester(searchFocusRequester),
                    decorationBox = { inner ->
                        if (searchQuery.isEmpty()) {
                            Text(L10n.t("searchPlaceholder", locale), fontSize = 15.sp, color = palette.labelTertiary)
                        }
                        inner()
                    },
                )
                if (searchQuery.isNotEmpty()) {
                    Icon(
                        imageVector = if (classicUi) ClassicWebViewIcons.CloseFill14 else Icons.Rounded.Close,
                        contentDescription = "清空搜索",
                        tint = palette.labelTertiary,
                        modifier = Modifier
                            .size(if (classicUi) 15.dp else 17.dp)
                            .clickable { onSearchChange("") },
                    )
                }
            }
        }
    }
}

@Composable
private fun DrawerSearchNotice(
    searchNotice: HistorySearchNotice,
    resultCount: Int,
    locale: AppLocale,
    palette: NuwaPalette,
) {
    val english = locale == AppLocale.EN_US
    val notice = when (searchNotice) {
        HistorySearchNotice.INDEX_PENDING -> if (english) "Some messages are not indexed yet."
            else "部分消息尚未建好索引，搜索结果可能不全"
        HistorySearchNotice.INDEX_UNAVAILABLE -> if (english) "Message search is limited. Try again later."
            else "正文搜索暂时受限，请稍后重试"
        HistorySearchNotice.RESULT_LIMIT -> {
            if (english) "Showing up to $resultCount chats. Add a keyword to narrow the results."
            else "最多显示 $resultCount 个会话，添加关键词可缩小范围"
        }
    }
    Text(
        text = notice,
        color = palette.labelSecondary,
        fontSize = 12.sp,
        modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 6.dp),
    )
}

/** 侧边栏列表上下滚动边缘装饰层：按需渲染顶部分隔渐变与底部柔和消隐唇边（读取局部 `State<Boolean>` 隔离重组）。 */
@Composable
private fun BoxScope.DrawerListEdges(
    showTopEdgeDivider: State<Boolean>,
    showBottomEdgeFade: State<Boolean>,
    classicUi: Boolean,
    palette: NuwaPalette,
) {
    if (showTopEdgeDivider.value) {
        if (classicUi) {
            Column(modifier = Modifier.align(Alignment.TopCenter).fillMaxWidth()) {
                HorizontalDivider(thickness = 0.6.dp, color = palette.rowDivider)
                val classicTopFade = remember(palette.sidebarFill) {
                    Brush.verticalGradient(
                        0.0f to palette.sidebarFill.copy(alpha = 0.85f),
                        1.0f to Color.Transparent,
                    )
                }
                Box(modifier = Modifier.fillMaxWidth().height(8.dp).background(classicTopFade))
            }
        } else {
            val topFadeBrush = remember(palette.sidebarFill) {
                Brush.verticalGradient(
                    0.0f to palette.sidebarFill,
                    0.45f to palette.sidebarFill.copy(alpha = 0.65f),
                    1.0f to Color.Transparent,
                )
            }
            Box(
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .height(16.dp)
                    .background(topFadeBrush),
            )
        }
    }

    // Soft bottom melt lip sits STRICTLY ABOVE the solid footer (zero overlap with user info!)
    if (!classicUi && showBottomEdgeFade.value) {
        val bottomFadeBrush = remember(palette.sidebarFill) {
            Brush.verticalGradient(
                0.0f to Color.Transparent,
                0.42f to palette.sidebarFill.copy(alpha = 0.55f),
                0.82f to palette.sidebarFill.copy(alpha = 0.92f),
                1.0f to palette.sidebarFill,
            )
        }
        Box(
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .height(24.dp)
                .background(bottomFadeBrush),
        )
    }
}

/** 多选模式底部三联批量操作栏（批量置顶或取消置顶 / 批量导出 / 批量删除）。 */
@Composable
private fun DrawerSelectionActions(
    selected: Map<String, Boolean>,
    locale: AppLocale,
    palette: NuwaPalette,
    onBatchSetPinned: (Set<String>, Boolean) -> Unit,
    onBatchExport: (Set<String>) -> Unit,
    onRequestDelete: () -> Unit,
    onExitMultiSelect: () -> Unit,
) {
    val selectedIds = selected.keys
    val allSelectedPinned = selected.isNotEmpty() && selected.values.all { it }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 44.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .weight(1f)
                .heightIn(min = 44.dp)
                .clip(ActionButtonShape)
                .clickable(enabled = selectedIds.isNotEmpty()) {
                    onBatchSetPinned(selectedIds, !allSelectedPinned)
                    onExitMultiSelect()
                }
                .padding(horizontal = 4.dp, vertical = 8.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = L10n.t(if (allSelectedPinned) "unpin" else "pin", locale),
                fontSize = 15.sp,
                fontWeight = FontWeight.Medium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                color = if (selectedIds.isEmpty()) palette.labelTertiary else palette.labelPrimary,
            )
        }
        Box(modifier = Modifier.width(0.75.dp).height(18.dp).background(palette.controlBorder))
        Box(
            modifier = Modifier
                .weight(1f)
                .heightIn(min = 44.dp)
                .clip(ActionButtonShape)
                .clickable(enabled = selectedIds.isNotEmpty()) {
                    onExitMultiSelect()
                    onBatchExport(selectedIds)
                }
                .padding(horizontal = 4.dp, vertical = 8.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = "导出",
                fontSize = 15.sp,
                fontWeight = FontWeight.Medium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                color = if (selectedIds.isEmpty()) palette.labelTertiary else palette.labelPrimary,
            )
        }
        Box(modifier = Modifier.width(0.75.dp).height(18.dp).background(palette.controlBorder))
        Box(
            modifier = Modifier
                .weight(1f)
                .heightIn(min = 44.dp)
                .clip(ActionButtonShape)
                .clickable(enabled = selectedIds.isNotEmpty(), onClick = onRequestDelete)
                .padding(horizontal = 4.dp, vertical = 8.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = L10n.t("delete", locale),
                fontSize = 15.sp,
                fontWeight = FontWeight.Medium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                color = if (selectedIds.isEmpty()) palette.labelTertiary else palette.error,
            )
        }
    }
}

/** 侧边栏底部常驻个人资料、实时余额胶囊（低余额标红警示，点击直达账单页）与设置入口行。 */
@Composable
private fun DrawerAccountRow(
    settings: AppSettings,
    palette: NuwaPalette,
    classicUi: Boolean,
    onOpenSettings: () -> Unit,
    onOpenBalance: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = if (classicUi) 48.dp else 50.dp)
            .clip(AccountRowShape)
            .clickable(onClick = onOpenSettings)
            .padding(horizontal = 4.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        RankChordAvatarImage(
            urlString = if (settings.isUsingRankAIFree) settings.rcUser?.avatarUrl else null,
            size = if (classicUi) 32.dp else 34.dp,
            fallback = settings.authMode.takeIf { settings.hasActiveCredential },
        )
        Text(
            text = settings.profileDisplayName,
            fontSize = if (classicUi) 15.sp else 15.5.sp,
            fontWeight = FontWeight.Medium,
            color = palette.labelPrimary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        val balText = settings.visibleBalanceText
        if (balText != null) {
            val isLow = settings.cachedBalance?.isLow == true
            val balTint = when {
                isLow -> palette.error
                classicUi -> if (palette.isDark) Color(0xFF85A5FF) else Color(0xFF4D6BFE)
                else -> palette.brandText
            }
            val balBg = when {
                isLow -> palette.error.copy(alpha = 0.14f)
                classicUi -> Color(0xFF4D6BFE).copy(alpha = if (palette.isDark) 0.18f else 0.10f)
                else -> palette.brand.copy(alpha = 0.14f)
            }
            Text(
                text = balText,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = balTint,
                style = TextStyle(fontFeatureSettings = "tnum"),
                modifier = Modifier
                    .clip(CircleShape)
                    .background(balBg)
                    .clickable(onClick = onOpenBalance)
                    .padding(horizontal = 8.dp, vertical = 3.dp),
            )
        }
        Icon(
            if (classicUi) ClassicWebViewIcons.EllipsisOutline16 else Icons.Rounded.MoreHoriz,
            contentDescription = "设置",
            tint = palette.labelTertiary,
            modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
        )
    }
}

@Composable
private fun DrawerDeleteDialog(
    title: String,
    message: String,
    errorColor: Color,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { NuwaProvideFontScale { Text(title) } },
        text = { NuwaProvideFontScale { Text(message) } },
        confirmButton = {
            NuwaProvideFontScale {
                TextButton(onClick = onConfirm) { Text("删除", color = errorColor) }
            }
        },
        dismissButton = {
            NuwaProvideFontScale {
                TextButton(onClick = onDismiss) { Text("取消") }
            }
        },
    )
}

/** Invisible edge marker for continuous history loading, with a compact retry affordance on failure. */
@Composable
private fun HistoryLoadSentinel(
    locale: AppLocale,
    loading: Boolean,
    failed: Boolean,
    onRetry: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .height(if (failed || loading) 30.dp else 2.dp)
            .then(if (failed) Modifier.clickable(onClick = onRetry) else Modifier),
        contentAlignment = Alignment.Center,
    ) {
        when {
            failed -> Text(
                text = if (english) "Tap to retry loading history" else "点此重试加载历史记录",
                fontSize = 12.sp,
                color = palette.brandText,
            )
            loading -> CircularProgressIndicator(
                modifier = Modifier.size(16.dp),
                strokeWidth = 1.5.dp,
                color = palette.labelTertiary,
            )
        }
    }
}

@Composable
private fun FlatDrawerSectionHeader(
    title: String,
    topPadding: androidx.compose.ui.unit.Dp,
    palette: NuwaPalette,
    addContentDescription: String? = null,
    onAdd: (() -> Unit)? = null,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 12.dp, end = 6.dp, top = topPadding, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = title,
            fontSize = 13.sp,
            fontWeight = FontWeight.Medium,
            color = palette.labelTertiary,
        )
        if (onAdd != null) {
            Box(
                modifier = Modifier
                    .size(width = 32.dp, height = 28.dp)
                    .clip(MultiSelectGlyphShape)
                    .clickable(onClick = onAdd),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = Icons.Rounded.Add,
                    contentDescription = addContentDescription,
                    tint = palette.labelTertiary,
                    modifier = Modifier.size(18.dp),
                )
            }
        }
    }
}

/** 侧边栏角色单聊条目行：点击进入该角色的唯一持久化单聊，长按唤起角色设定与删除上下文菜单。 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FlatCharacterDrawerRow(
    card: CharacterCard,
    isActive: Boolean,
    showMenu: Boolean,
    palette: NuwaPalette,
    onClick: () -> Unit,
    onOpenMenu: () -> Unit,
    onDismissMenu: () -> Unit,
    onEditCard: () -> Unit,
    onOpenHub: () -> Unit,
    onRequestDelete: () -> Unit,
) {
    val displayTitle = remember(card.name, card.aliases) {
        val shortAlias = card.aliases.firstOrNull()?.takeIf { it.isNotBlank() && it.length <= 6 }
        if (shortAlias != null) "${card.name} · $shortAlias" else card.name
    }
    Box(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 44.dp)
                .clip(RoundedCornerShape(12.dp))
                .background(
                    when {
                        showMenu -> palette.cardBg
                        isActive -> palette.sidebarActive
                        else -> Color.Transparent
                    }
                )
                .then(
                    if (showMenu) Modifier.border(0.75.dp, palette.controlBorder, RoundedCornerShape(12.dp))
                    else Modifier
                )
                .combinedClickable(onClick = onClick, onLongClick = onOpenMenu)
                .padding(start = 10.dp, end = 12.dp, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            CharacterAvatarBadge(
                name = card.name,
                preset = card.avatarPreset,
                avatarUri = card.avatarUri,
                size = 28.dp,
            )
            Text(
                text = displayTitle,
                fontSize = 15.sp,
                fontWeight = if (isActive) FontWeight.Medium else FontWeight.Normal,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            if (isActive) {
                Box(
                    modifier = Modifier
                        .size(7.dp)
                        .clip(CircleShape)
                        .background(palette.brand),
                )
            }
        }
        DropdownMenu(
            expanded = showMenu,
            onDismissRequest = onDismissMenu,
            offset = DpOffset(x = 12.dp, y = 4.dp),
            shape = RoundedCornerShape(16.dp),
            containerColor = palette.cardBg,
            tonalElevation = 0.dp,
            shadowElevation = 10.dp,
            border = BorderStroke(0.5.dp, palette.controlBorder.copy(alpha = 0.7f)),
            modifier = Modifier.widthIn(min = 204.dp, max = 264.dp),
        ) {
            NuwaProvideFontScale {
            Column {
            MinimalContextMenuRow(
                label = "配置角色卡与记忆",
                trailingIcon = Icons.Outlined.Edit,
                textColor = palette.labelPrimary,
                iconTint = palette.labelSecondary,
                onClick = onEditCard,
            )
            MinimalContextMenuRow(
                label = "打开角色卡中心",
                trailingIcon = Icons.Outlined.Person,
                textColor = palette.labelPrimary,
                iconTint = palette.labelSecondary,
                onClick = onOpenHub,
            )
            HorizontalDivider(
                modifier = Modifier.padding(horizontal = 14.dp, vertical = 4.dp),
                thickness = 0.5.dp,
                color = palette.rowDivider,
            )
            MinimalContextMenuRow(
                label = "删除角色",
                trailingIcon = Icons.Outlined.Delete,
                textColor = palette.error,
                iconTint = palette.error,
                fontWeight = FontWeight.Medium,
                onClick = onRequestDelete,
            )
            }
            }
        }
    }
}

/** 侧边栏创作项目文件夹行：点击展开/折叠该项目专属历史分页窗口，长按唤起新建项目会话、世界书管理与删除菜单。 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FlatProjectDrawerRow(
    group: CreationGroup,
    isOpen: Boolean,
    showMenu: Boolean,
    palette: NuwaPalette,
    onClick: () -> Unit,
    onOpenMenu: () -> Unit,
    onDismissMenu: () -> Unit,
    onNewCreationSession: () -> Unit,
    onNewInGroupChoice: () -> Unit,
    onOpenWorldbook: () -> Unit,
    onRequestDelete: () -> Unit,
) {
    Box(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 44.dp)
                .clip(RoundedCornerShape(12.dp))
                .background(if (showMenu) palette.cardBg else Color.Transparent)
                .then(
                    if (showMenu) Modifier.border(0.75.dp, palette.controlBorder, RoundedCornerShape(12.dp))
                    else Modifier
                )
                .combinedClickable(onClick = onClick, onLongClick = onOpenMenu)
                .padding(start = 12.dp, end = 12.dp, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(
                imageVector = if (isOpen) Icons.Outlined.FolderOpen else Icons.Outlined.Folder,
                contentDescription = null,
                tint = palette.labelSecondary,
                modifier = Modifier.size(20.dp),
            )
            Text(
                text = group.name,
                fontSize = 15.sp,
                fontWeight = FontWeight.Medium,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
        }
        DropdownMenu(
            expanded = showMenu,
            onDismissRequest = onDismissMenu,
            offset = DpOffset(x = 12.dp, y = 4.dp),
            shape = RoundedCornerShape(16.dp),
            containerColor = palette.cardBg,
            tonalElevation = 0.dp,
            shadowElevation = 10.dp,
            border = BorderStroke(0.5.dp, palette.controlBorder.copy(alpha = 0.7f)),
            modifier = Modifier.widthIn(min = 204.dp, max = 264.dp),
        ) {
            NuwaProvideFontScale {
            Column {
            MinimalContextMenuRow(
                label = "新建项目会话",
                trailingIcon = Icons.Outlined.Forum,
                textColor = palette.labelPrimary,
                iconTint = palette.labelSecondary,
                onClick = onNewCreationSession,
            )
            MinimalContextMenuRow(
                label = "世界书与引用角色卡",
                trailingIcon = Icons.AutoMirrored.Rounded.MenuBook,
                textColor = palette.labelPrimary,
                iconTint = palette.labelSecondary,
                onClick = onOpenWorldbook,
            )
            HorizontalDivider(
                modifier = Modifier.padding(horizontal = 14.dp, vertical = 4.dp),
                thickness = 0.5.dp,
                color = palette.rowDivider,
            )
            MinimalContextMenuRow(
                label = "删除项目",
                trailingIcon = Icons.Outlined.Delete,
                textColor = palette.error,
                iconTint = palette.error,
                fontWeight = FontWeight.Medium,
                onClick = onRequestDelete,
            )
            }
            }
        }
    }
}

/**
 * 侧边栏单条历史会话行组件：
 * 支持置顶图钉、搜索命中标题/正文片段品牌色高亮、多选勾选框，以及长按唤起的二级上下文菜单（置顶、重命名、克隆分支、分享、导出、多选、删除）。
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun DrawerSessionRow(
    summary: SessionSummary,
    untitledLabel: String,
    titlePrefix: String = "",
    leadingIcon: ImageVector? = null,
    indented: Boolean = false,
    isActive: Boolean,
    multiSelectMode: Boolean,
    isChecked: Boolean,
    showMenu: Boolean,
    searchHit: SearchHit?,
    locale: AppLocale,
    palette: NuwaPalette,
    classicUi: Boolean = false,
    onClick: () -> Unit,
    onOpenMenu: () -> Unit,
    onDismissMenu: () -> Unit,
    onTogglePin: () -> Unit,
    onBranchSession: (() -> Unit)?,
    onStartMultiSelect: (() -> Unit)?,
    onRequestRename: () -> Unit,
    onExportSession: () -> Unit,
    onShareSession: () -> Unit,
    onRequestDelete: () -> Unit,
) {
    val rowShape = if (indented) RoundedCornerShape(10.dp) else SessionRowShape
    val bgColor = when {
        showMenu -> palette.cardBg
        multiSelectMode && isChecked -> palette.sidebarActive.copy(alpha = 0.65f)
        !multiSelectMode && isActive -> palette.sidebarActive
        else -> Color.Transparent
    }
    val activeLabelColor = if (classicUi) palette.sidebarActiveText else palette.brandText
    Box(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = if (indented) 40.dp else 44.dp)
                .clip(rowShape)
                .background(bgColor)
                .then(
                    if (showMenu) Modifier.border(0.75.dp, palette.controlBorder, rowShape)
                    else Modifier
                )
                .combinedClickable(
                    onClick = onClick,
                    onLongClick = onOpenMenu,
                )
                .padding(
                    start = if (indented) 32.dp else 12.dp,
                    end = 12.dp,
                    top = 6.dp,
                    bottom = 6.dp,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
        if (multiSelectMode) {
            if (classicUi) {
                Box(
                    modifier = Modifier
                        .size(18.dp)
                        .clip(CircleShape)
                        .background(if (isChecked) palette.brand else Color.Transparent)
                        .then(
                            if (!isChecked) Modifier.border(1.5.dp, palette.labelTertiary, CircleShape)
                            else Modifier
                        ),
                    contentAlignment = Alignment.Center,
                ) {
                    if (isChecked) {
                        Icon(
                            imageVector = ClassicWebViewIcons.CheckMark12,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(12.dp),
                        )
                    }
                }
            } else {
                Icon(
                    imageVector = if (isChecked) Icons.Rounded.CheckCircle else Icons.Rounded.RadioButtonUnchecked,
                    contentDescription = null,
                    tint = if (isChecked) palette.brand else palette.labelTertiary,
                    modifier = Modifier.size(20.dp),
                )
            }
        } else if (summary.isPinned) {
            Icon(
                imageVector = if (classicUi) ClassicWebViewIcons.PinOutline16 else Icons.Rounded.PushPin,
                contentDescription = null,
                tint = if (isActive && classicUi) activeLabelColor else palette.brandText,
                modifier = Modifier.size(13.dp),
            )
        } else if (leadingIcon != null) {
            Icon(
                imageVector = leadingIcon,
                contentDescription = null,
                tint = if (isActive) activeLabelColor else palette.labelTertiary,
                modifier = Modifier.size(16.dp),
            )
        }

        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            val rawTitle = titlePrefix + summary.title.ifBlank { untitledLabel }
            val titleColor = if (isActive && !multiSelectMode) activeLabelColor else palette.labelPrimary
            val titleFontSize = if (indented) 14.sp else 15.sp
            if (searchHit != null && searchHit.matchedTitle && searchHit.highlightEnd > searchHit.highlightStart) {
                val annotatedTitle = remember(titlePrefix, rawTitle, searchHit, palette.brandText, titleColor) {
                    val s = searchHit.snippetText
                    val hs = searchHit.highlightStart.coerceIn(0, s.length)
                    val he = searchHit.highlightEnd.coerceIn(hs, s.length)
                    buildAnnotatedString {
                        if (titlePrefix.isNotEmpty() && !s.startsWith(titlePrefix)) {
                            append(titlePrefix)
                        }
                        append(s.substring(0, hs))
                        withStyle(SpanStyle(color = palette.brandText, fontWeight = FontWeight.SemiBold)) {
                            append(s.substring(hs, he))
                        }
                        append(s.substring(he))
                    }
                }
                Text(
                    text = annotatedTitle,
                    fontSize = titleFontSize,
                    fontWeight = if (isActive && !multiSelectMode) FontWeight.Medium else FontWeight.Normal,
                    color = titleColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            } else {
                Text(
                    text = rawTitle,
                    fontSize = titleFontSize,
                    fontWeight = if (isActive && !multiSelectMode) FontWeight.Medium else FontWeight.Normal,
                    color = titleColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            if (searchHit != null && !searchHit.matchedTitle && searchHit.snippetText.isNotEmpty()) {
                val annotatedSnippet = remember(searchHit, palette.brandText, palette.labelTertiary) {
                    val s = searchHit.snippetText
                    val hs = searchHit.highlightStart.coerceIn(0, s.length)
                    val he = searchHit.highlightEnd.coerceIn(hs, s.length)
                    buildAnnotatedString {
                        append(s.substring(0, hs))
                        if (he > hs) {
                            withStyle(SpanStyle(color = palette.brandText, fontWeight = FontWeight.SemiBold)) {
                                append(s.substring(hs, he))
                            }
                        }
                        append(s.substring(he))
                    }
                }
                Text(
                    text = annotatedSnippet,
                    fontSize = 12.sp,
                    lineHeight = 16.sp,
                    color = palette.labelTertiary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        }

        if (showMenu) {
            var moreSubmenu by remember { mutableStateOf(false) }
            DropdownMenu(
                expanded = true,
                onDismissRequest = onDismissMenu,
                offset = DpOffset(x = 12.dp, y = 4.dp),
                shape = RoundedCornerShape(16.dp),
                containerColor = palette.cardBg,
                tonalElevation = 0.dp,
                shadowElevation = 10.dp,
                border = BorderStroke(0.5.dp, palette.controlBorder.copy(alpha = 0.7f)),
                modifier = Modifier.widthIn(min = 204.dp, max = 264.dp),
            ) {
                NuwaProvideFontScale {
                Column {
                if (!moreSubmenu) {
                    MinimalContextMenuRow(
                        label = L10n.t(if (summary.isPinned) "unpin" else "pin", locale),
                        trailingIcon = if (classicUi) ClassicWebViewIcons.PinOutline16 else Icons.Outlined.PushPin,
                        textColor = if (summary.isPinned) palette.brandText else palette.labelPrimary,
                        iconTint = if (summary.isPinned) palette.brandText else palette.labelSecondary,
                        onClick = onTogglePin,
                    )
                    val regenerateSessionTitle = LocalRegenerateSessionTitle.current
                    MinimalContextMenuRow(
                        label = L10n.t("rename", locale),
                        trailingIcon = if (classicUi) ClassicWebViewIcons.EditOutline16 else Icons.Outlined.Edit,
                        textColor = palette.labelPrimary,
                        iconTint = palette.labelSecondary,
                        onClick = onRequestRename,
                    )
                    if (regenerateSessionTitle != null) {
                        MinimalContextMenuRow(
                            label = L10n.t("aiGenerateTitle", locale),
                            trailingIcon = if (classicUi) ClassicWebViewIcons.SparkleOutline18 else Icons.Rounded.AutoAwesome,
                            textColor = palette.labelPrimary,
                            iconTint = palette.labelSecondary,
                            onClick = {
                                onDismissMenu()
                                regenerateSessionTitle(summary.id)
                            },
                        )
                    }
                    MinimalContextMenuRow(
                        label = if (locale == AppLocale.EN_US) "More" else "更多操作",
                        trailingIcon = Icons.AutoMirrored.Rounded.KeyboardArrowRight,
                        textColor = palette.labelPrimary,
                        iconTint = palette.labelTertiary,
                        iconSize = 18.dp,
                        onClick = { moreSubmenu = true },
                    )
                    HorizontalDivider(
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 4.dp),
                        thickness = 0.5.dp,
                        color = palette.rowDivider,
                    )
                    MinimalContextMenuRow(
                        label = L10n.t("delete", locale),
                        trailingIcon = if (classicUi) ClassicWebViewIcons.TrashOutline16 else Icons.Outlined.Delete,
                        textColor = palette.error,
                        iconTint = palette.error,
                        fontWeight = FontWeight.Medium,
                        onClick = onRequestDelete,
                    )
                } else {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 6.dp)
                            .clip(RoundedCornerShape(10.dp))
                            .clickable { moreSubmenu = false }
                            .padding(horizontal = 10.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Rounded.KeyboardArrowLeft,
                            contentDescription = null,
                            tint = palette.labelTertiary,
                            modifier = Modifier.size(18.dp),
                        )
                        Text(
                            text = if (locale == AppLocale.EN_US) "Back" else "返回",
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.labelTertiary,
                        )
                    }
                    HorizontalDivider(
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 3.dp),
                        thickness = 0.5.dp,
                        color = palette.rowDivider,
                    )
                    if (onBranchSession != null) {
                        MinimalContextMenuRow(
                            label = L10n.t("branchSession", locale),
                            trailingIcon = Icons.AutoMirrored.Rounded.CallSplit,
                            textColor = palette.labelPrimary,
                            iconTint = palette.labelSecondary,
                            onClick = onBranchSession,
                        )
                    }
                    MinimalContextMenuRow(
                        label = if (locale == AppLocale.EN_US) "Share chat" else "分享对话",
                        trailingIcon = Icons.Outlined.Share,
                        textColor = palette.labelPrimary,
                        iconTint = palette.labelSecondary,
                        onClick = onShareSession,
                    )
                    MinimalContextMenuRow(
                        label = L10n.t("exportSession", locale),
                        trailingIcon = if (classicUi) ClassicWebViewIcons.DownloadOutline16 else Icons.Outlined.Download,
                        textColor = palette.labelPrimary,
                        iconTint = palette.labelSecondary,
                        onClick = onExportSession,
                    )
                    if (onStartMultiSelect != null) {
                        MinimalContextMenuRow(
                            label = L10n.t("multiSelect", locale),
                            trailingIcon = if (classicUi) ClassicWebViewIcons.MultiSelectOutline16 else Icons.Outlined.CheckCircle,
                            textColor = palette.labelPrimary,
                            iconTint = palette.labelSecondary,
                            onClick = onStartMultiSelect,
                        )
                    }
                }
                }
                }
            }
        }
    }
}

@Composable
private fun MinimalContextMenuRow(
    label: String,
    trailingIcon: ImageVector,
    textColor: Color,
    iconTint: Color,
    fontWeight: FontWeight = FontWeight.Normal,
    iconSize: androidx.compose.ui.unit.Dp = 17.dp,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 6.dp)
            .clip(RoundedCornerShape(10.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = label,
            fontSize = 14.5.sp,
            fontWeight = fontWeight,
            color = textColor,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f, fill = false),
        )
        Spacer(Modifier.width(12.dp))
        Icon(
            imageVector = trailingIcon,
            contentDescription = null,
            tint = iconTint,
            modifier = Modifier.size(iconSize),
        )
    }
}
