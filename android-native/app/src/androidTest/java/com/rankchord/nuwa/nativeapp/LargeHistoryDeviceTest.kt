package com.rankchord.nuwa.nativeapp

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.os.Build
import android.os.CancellationSignal
import android.os.Debug
import android.os.SystemClock
import android.util.Log
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SessionPayloadReadDeviceTest
import com.rankchord.nuwa.nativeapp.data.HistoryIndexer
import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.viewmodel.DrawerRow
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicLong

/**
 * 1 万至 50 万级大规模历史会话磁盘造数、冷启动加载、FTS 检索与分页完整性核心压测套件。
 *
 * - **模块职责**：支持按独立 `phase`（`seed` / `verify` / `profile` / `repair` / `recover` / `miss` / `adjacent` / `all`）在隔离的 `com.rankchord.nuwa.scalelab` 应用中生成最多 500,000 条会话（密集双消息 `pairs` 或每百条含 50 轮长对话的 `archive` 形态），验证冷启动仅驻留 256 条目录摘要、稀有词/高频词/短词/标点近似未命中/非邻接短语未命中的 FTS4 检索效率、快速防抖搜索竞态取消、双向目录翻页及可选的 UI/时间线/工坊/导出恢复全链路联测。
 * - **调用链与依赖**：由 `AndroidJUnit4` 接收 Instrumentation 参数驱动；协调调用 [ChatDatabase]、[SearchIndexDatabase]、[HistoryIndexer]、[ChatViewModel]、[HistoryTraversalCheck]，并按需串联 [LargeHistoryUiTest]、[TimelinePagingDeviceTest]、[SessionPayloadReadDeviceTest]、[StudioHistoryScaleTest]、[LargeHistoryExportTest] 与 [LargeHistoryRestoreTest]。
 * - **核心约束**：
 *   1. 必须在无 `INTERNET` 权限的专用 `com.rankchord.nuwa.scalelab` 包名下显式传入 `phase` 方可执行，严禁触碰任何真实用户应用数据。
 *   2. 标点差异未命中（`nearMiss`，如 `"青石·街道"`）不得退化为全量语料 JSON 解码；词序非紧邻短语（`adjacentMiss`，如 `"第1卷"` vs `"第1 卷"`）必须由边界索引直接过滤（`reads == 0`）。
 */
@RunWith(AndroidJUnit4::class)
class LargeHistoryDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application
    private val args = InstrumentationRegistry.getArguments()
    private val size = (args.getString("sessions")?.toIntOrNull() ?: 300_000).also { require(it in 10_000..500_000 && it % 1_000 == 0) }
    private val dense = args.getString("shape") == "pairs"
    private val phase = args.getString("phase")
    private val samples = (args.getString("samples")?.toIntOrNull() ?: 12).coerceIn(3, 100)
    private val positions = listOf(1, size / 2, size)
    private val now = 1_730_000_000_000L
    private val clock get() = SystemClock.elapsedRealtime()
    private val heapHigh = AtomicLong()

    /** 输出统一前缀 `NW_SCALE` 的结构化压测指标到 Logcat 与标准输出。 */
    private fun report(data: String) {
        val line = "NW_SCALE $data"
        Log.i("NuwaScale", line)
        println(line)
    }

    /** 采样并更新当前测试周期观测到的最高 JVM 已分配堆字节数。 */
    private fun sampleHeap() {
        val runtime = Runtime.getRuntime()
        val bytes = runtime.totalMemory() - runtime.freeMemory()
        if (bytes > heapHigh.get()) heapHigh.set(bytes)
    }

    /** 记录指定阶段的峰值 Java 堆（KiB）与当前进程总 PSS（KiB）。 */
    private fun reportMemory(label: String) {
        sampleHeap()
        val info = Debug.MemoryInfo()
        Debug.getMemoryInfo(info)
        report("stage=$label heapHighKiB=" + heapHigh.get() / 1024 + " pssKiB=" + info.totalPss)
    }

    /** 为首条（`1`）、中位（`size / 2`）与末条（`size`）会话返回唯一稀有检索锚点词。 */
    private fun mark(i: Int): String = when (i) {
        1 -> "冷杉黎明"
        size / 2 -> "铜铃白鹭"
        size -> "瀚海紫藤"
        else -> ""
    }

    /** 按序号生成确定性合成会话夹具，故意制造每 333 条时间戳并列与置顶时间戳全并列以压力测试复合分页游标。 */
    private fun session(n: Int): ChatSession {
        val id = "scale-$n"
        // Force ties across page boundaries, including at the legacy pinned fallback.
        val ts = now + n / 333
        val prefix = if (n == 41) "青鸟藏书" else "目录"
        val rounds = when {
            dense -> 1
            n == 1 || n == size || n == size / 2 -> 50
            n % 100 == 0 && n != 100 -> 50
            else -> 0
        }
        val messages = ArrayList<ChatMessage>(rounds * 2)
        for (i in 1..rounds) {
            val user = "u$n-$i"
            val answer = "a$n-$i"
            val marker = if (i == rounds) mark(n) else ""
            messages.add(ChatMessage(
                id = user, role = "user", parentId = if (i == 1) null else "a$n-" + (i - 1),
                selectedChildId = answer, content = "继续第$i 章", createdAt = ts + i * 2L,
                status = ReplyStatus.DONE,
            ))
            messages.add(ChatMessage(
                id = answer, role = "assistant", parentId = user,
                selectedChildId = if (i < rounds) "u$n-" + (i + 1) else null,
                content = "剧情沿青石街道向前推进。$marker 记录$n", createdAt = ts + i * 2L + 1,
                status = ReplyStatus.DONE,
            ))
        }
        return ChatSession(
            id = id, title = "$prefix 第$n 卷", rootMessageId = messages.firstOrNull()?.id,
            messages = messages, createdAt = ts, updatedAt = ts,
            isPinned = n % 16_777 == 0, pinnedAt = if (n % 16_777 == 0) now else null,
        )
    }

    /** 以 200 条为一批流式生成 `size` 条会话写入主库与 FTS4 索引库，校验行数、覆盖标记并执行截断式 WAL 检查点。 */
    private fun seed() {
        val start = clock
        val databases = buildList {
            add("nuwa_native_preview.db")
            add(SearchIndexDatabase.DB_NAME)
            // Full isolated runs reuse scale-* ids. Stale project shells or character
            // bindings would attach to unrelated rows on the next run. Standalone
            // verification, profiling and recovery keep their existing fixtures.
            if (phase == "all") add(KnowledgeDatabase.DB_NAME)
        }
        for (name in databases) {
            check(!app.getDatabasePath(name).exists() || app.deleteDatabase(name))
        }
        val chat = ChatDatabase(app)
        val index = SearchIndexDatabase(app)
        var messages = 0
        var docs = 0
        var chatMs = 0L
        var indexMs = 0L
        try {
            val writer = HistoryIndexer(chat, index) { throw it }
            runBlocking { writer.backfill(index.writeGeneration, { false }, {}) }
            for (n in 1..size step 200) {
                val batch = (n..minOf(n + 199, size)).map(::session)
                messages += batch.sumOf { it.messages.size }
                val begin = clock
                chat.saveSessionsBatch(batch, updateLegacySearchIndex = false)
                chatMs += clock - begin
                val indexStart = clock
                val tickets = chat.searchJournal.tickets(batch.map { it.id })
                docs += writer.indexCommitted(batch, tickets, index.writeGeneration)
                indexMs += clock - indexStart
                sampleHeap()
                val end = n + batch.size - 1
                if (end % 25_000 == 0 || end == size) {
                    report("stage=seed rows=$end messages=$messages docs=$docs chatMs=$chatMs indexMs=$indexMs elapsedMs=" + (clock - start))
                }
            }
            assertTrue(chat.searchJournal.page(0).isEmpty())
            assertTrue(index.covers(chat.searchJournal.identity))
            assertEquals(size + messages, docs)
            assertEquals(docs.toLong(), index.getActiveDocCount())
            assertEquals(size.toLong(), chat.readableDatabase.compileStatement("SELECT count(*) FROM sessions").use { it.simpleQueryForLong() })
            assertEquals(size.toLong(), chat.readableDatabase.compileStatement("SELECT count(*) FROM session_catalog").use { it.simpleQueryForLong() })
            chat.checkpointWal(truncate = true)
            index.checkpointWal(truncate = true)
        } finally {
            index.close()
            chat.close()
        }
        val bytes = app.getDatabasePath("nuwa_native_preview.db").length() + app.getDatabasePath(SearchIndexDatabase.DB_NAME).length()
        report("stage=seeded sessions=$size messages=$messages docs=$docs bytes=$bytes chatMs=$chatMs indexMs=$indexMs totalMs=" + (clock - start))
        reportMemory("seeded")
    }

    /** 校验既有数据库目录对账（`reconcileCatalog`）与 `HistoryIndexer.backfill` 在大规模存量数据上的修复耗时与索引完整性。 */
    private fun repair() {
        ChatDatabase(app).use { chat ->
            SearchIndexDatabase(app).use { index ->
                val start = clock
                assertEquals(size, chat.prepareCatalog())
                val repaired = chat.reconcileCatalog()
                val writer = HistoryIndexer(chat, index) { throw it }
                var last = clock
                runBlocking {
                    writer.backfill(index.writeGeneration, { false }) {
                        if (it || clock - last >= 15_000) {
                            report("stage=repairing elapsedMs=" + (clock - start))
                            last = clock
                        }
                    }
                }
                val elapsed = clock - start
                assertTrue(index.covers(chat.searchJournal.identity))
                assertTrue(chat.searchJournal.page(0).isEmpty())
                assertEquals(size.toLong(), index.readableDatabase.compileStatement(
                    "SELECT count(*) FROM indexed_sessions WHERE body_updated_at IS NOT NULL",
                ).use { it.simpleQueryForLong() })
                assertEquals(size * (if (dense) 3L else 2L), index.getActiveDocCount())
                report("stage=repaired sessions=$size catalog=$repaired elapsedMs=$elapsed checkMs=" + (clock - start - elapsed))
            }
        }
    }

    /** 验证正文或标题中所有常规词均高频存在、仅连接标点不匹配（`"青石·街道"` / `"目录_第"`）时，不会触发超过阈值的全库会话加载。 */
    private fun verifyNearMiss() {
        ChatDatabase(app).use { chat ->
            SearchIndexDatabase(app).use { index ->
                assertEquals(size, chat.prepareCatalog())
                check(index.covers(chat.searchJournal.identity) && chat.searchJournal.page(0).isEmpty())
                for ((kind, query) in listOf("body" to "青石·街道", "title" to "目录_第")) {
                    var reads = 0
                    val signal = CancellationSignal()
                    fun recordRead() {
                        if (++reads > 2_000) signal.cancel()
                    }
                    val start = clock
                    val hits = index.search(
                        query,
                        { id -> recordRead(); chat.readRawSessionJson(id) },
                        { id -> recordRead(); chat.catalog.find(listOf(id)).firstOrNull()?.title },
                        cancellationSignal = signal,
                    )
                    report("stage=nearMiss kind=$kind reads=$reads ms=" + (clock - start) + " canceled=" + signal.isCanceled)
                    assertTrue(hits.isEmpty())
                    assertTrue("A punctuation-only mismatch should not load the full corpus", !signal.isCanceled)
                }
            }
        }
    }

    /** 验证所有词项与符号均存在但相邻间距不匹配（如数据为 `"第1 卷"` 而查询 `"第1卷"`）时，FTS 符号边界词条直接拦截，零次读取主库正文（`reads == 0`）。 */
    private fun verifyAdjacentMiss() {
        ChatDatabase(app).use { chat ->
            SearchIndexDatabase(app).use { index ->
                assertEquals(size, chat.prepareCatalog())
                check(index.covers(chat.searchJournal.identity) && !chat.searchJournal.hasPending())
                var complete = true
                for ((kind, query) in listOf("title" to "第1卷", "body" to "剧情。")) {
                    val signal = CancellationSignal()
                    val start = clock
                    var reads = 0
                    fun read() {
                        if (++reads > 2_000 || clock - start >= 15_000) signal.cancel()
                    }
                    val result = index.search(
                        query,
                        { id -> read(); chat.readRawSessionJson(id) },
                        { id -> read(); chat.catalog.find(listOf(id)).firstOrNull()?.title },
                        cancellationSignal = signal,
                    )
                    report("stage=adjacentMiss kind=$kind reads=$reads ms=" + (clock - start) +
                        " canceled=" + signal.isCanceled)
                    assertTrue(result.isEmpty())
                    complete = complete && !signal.isCanceled && reads == 0
                }
                assertTrue("A non-adjacent phrase still loaded a candidate session", complete)
            }
        }
    }

    /** 轮询等待异步条件在预算毫秒内达成，超时抛出断言错误。 */
    private fun waitFor(note: String, budget: Long = 30_000, ready: () -> Boolean) {
        val start = clock
        while (!ready()) {
            check(clock - start < budget) { "Timed out after $budget ms waiting for $note" }
            SystemClock.sleep(10)
        }
    }

    /** 计算并输出一组毫秒耗时样本的样本数、P50、P95 与最大值。 */
    private fun distribution(name: String, samples: List<Long>) {
        val sorted = samples.sorted()
        fun percentile(percent: Int) = sorted[(sorted.size * percent + 99) / 100 - 1]
        report("stage=$name n=" + sorted.size + " p50Ms=" + percentile(50) + " p95Ms=" + percentile(95) + " maxMs=" + sorted.last())
    }

    /** 在全量语料各分层区间抽样校验精确检索定位、会话详情加载与 1~3 字高频短词（`"青"` / `"青石"` / `"青石街"`）截断召回表现。 */
    private fun verifyDistributedHits(
        model: ChatViewModel,
        search: (String, String?) -> Long,
    ) {
        val targets = HistoryTraversalCheck.targets(size, dense, samples)
        assertEquals(targets.size, targets.toSet().size)
        val queries = mutableListOf<Long>()
        val opening = mutableListOf<Long>()
        for (i in targets) {
            val id = "scale-$i"
            val keyword = "记录$i"
            queries.add(search(keyword, id))
            val hits = model.drawerState.value.searchHitsBySessionId
            assertEquals(setOf(id), hits.keys)
            val hit = hits.getValue(id)
            val target = checkNotNull(hit.messageId)
            assertTrue(hit.snippetText.contains(keyword))
            val start = clock
            runner.runOnMainSync { model.selectSession(id, target, keyword) }
            waitFor("distributed history selection") {
                val state = model.uiState.value
                state.activeSession?.id == id && state.activeSession?.hasLoadedMessages == true &&
                    !state.activeSessionLoading && state.activeTimeline?.sessionId == id &&
                    state.pendingJumpMessageId == target
            }
            opening.add(clock - start)
            val session = checkNotNull(model.uiState.value.activeSession)
            val message = session.messages.single { it.id == target }
            assertEquals(if (dense) 2 else 100, session.messages.size)
            assertEquals("assistant", message.role)
            assertTrue(message.content.endsWith(keyword))
            sampleHeap()
        }
        distribution("spread", queries)
        distribution("spreadDetail", opening)
        for (word in listOf("青", "青石", "青石街")) {
            val ms = search(word, null)
            val hits = model.drawerState.value.searchHitsBySessionId
            assertEquals(SearchIndexDatabase.DEFAULT_SEARCH_LIMIT, hits.size)
            assertTrue(hits.values.all { it.snippetText.contains(word) })
            report("stage=shortQuery length=" + word.length + " count=" + hits.size + " ms=$ms")
        }
    }

    /** 冷实例化 [ChatViewModel] 验证 30 万目录首屏有界加载（256 条）、首中尾稀有词/高频词/标题词/不存在词检索、15 次连续防抖快速输入抗竞态，以及正反向翻页与可选的全目录游标扫盘。 */
    private fun verify() {
        val store = ViewModelStore()
        lateinit var model: ChatViewModel
        val start = clock
        runner.runOnMainSync {
            model = ViewModelProvider(store, ViewModelProvider.AndroidViewModelFactory.getInstance(app))[ChatViewModel::class.java]
        }
        val initMs = clock - start
        try {
            waitFor("cold history", 90_000) {
                model.uiState.value.let { it.historyLoaded || it.historyLoadFailed }
            }
            val cold = clock - start
            val state = model.uiState.value
            assertTrue("History failed to open", state.historyLoaded && !state.historyLoadFailed)
            assertEquals(size, state.sessionCount)
            assertEquals(size, model.drawerState.value.totalSessionCount)
            val visible = model.drawerState.value.snapshot.visibleSessionCount
            assertEquals(256, visible)
            report("stage=cold sessions=$size visible=$visible initMs=$initMs coldMs=$cold")
            reportMemory("cold")
            fun search(query: String, wanted: String? = null): Long {
                val begin = clock
                runner.runOnMainSync { model.updateSearchQuery(query) }
                waitFor("search completion for $query") {
                    val drawer = model.drawerState.value
                    drawer.searchQuery == query && !drawer.isSearching &&
                        (wanted == null || drawer.snapshot.rows.any { it is DrawerRow.Session && it.summary.id == wanted })
                }
                return clock - begin
            }
            val queries = mutableListOf<Long>()
            val opening = mutableListOf<Long>()
            val hot = mutableListOf<Long>()
            repeat(samples) { attempt ->
                val i = positions[attempt % positions.size]
                val id = "scale-$i"
                val marker = mark(i)
                queries.add(search(marker, id))
                val hit = checkNotNull(model.drawerState.value.searchHitsBySessionId[id])
                val target = "a$i-" + if (dense) 1 else 50
                assertEquals(target, hit.messageId)
                assertTrue(hit.snippetText.contains(marker))
                val begin = clock
                runner.runOnMainSync { model.selectSession(id, hit.messageId, marker) }
                waitFor("selected detail $id") {
                    val v = model.uiState.value
                    v.activeSession?.id == id && v.activeSession?.hasLoadedMessages == true &&
                        !v.activeSessionLoading && v.activeTimeline?.sessionId == id
                }
                opening.add(clock - begin)
                val session = checkNotNull(model.uiState.value.activeSession)
                assertEquals(if (dense) 2 else 100, session.messages.size)
                assertEquals(target, session.messages.last().id)
                assertTrue(session.messages.last().content.contains(marker))
                assertEquals(target, model.uiState.value.pendingJumpMessageId)
                hot.add(search("青石街道"))
                val matches = model.drawerState.value.searchHitsBySessionId
                assertEquals(minOf(SearchIndexDatabase.DEFAULT_SEARCH_LIMIT, if (dense) size else size / 100), matches.size)
                assertTrue(matches.values.all { it.snippetText.contains("青石街道") })
                sampleHeap()
            }
            distribution("rare", queries)
            distribution("hot", hot)
            distribution("detail", opening)
            val checkCoverage = args.getString("checkCoverage") == "true"
            if (checkCoverage) verifyDistributedHits(model, ::search)
            val titleMs = search("青鸟藏书", "scale-41")
            assertTrue(model.drawerState.value.searchHitsBySessionId["scale-41"]?.matchedTitle == true)
            val missMs = search("幽兰银杏不存在")
            assertTrue(model.drawerState.value.searchHitsBySessionId.isEmpty())
            // Race an already-dispatched search with rapid debounced replacements.
            runner.runOnMainSync { model.updateSearchQuery("剧情") }
            SystemClock.sleep(126)
            runner.runOnMainSync { repeat(15) { model.updateSearchQuery("卷$it") } }
            search(mark(1), "scale-1")
            SystemClock.sleep(300)
            assertEquals(setOf("scale-1"), model.drawerState.value.searchHitsBySessionId.keys)
            runner.runOnMainSync { model.updateSearchQuery("") }
            waitFor("restore catalog") { model.drawerState.value.snapshot.visibleSessionCount == visible }
            assertEquals(size, model.uiState.value.sessionCount)
            fun rowIds() = model.drawerState.value.snapshot.rows
                .filterIsInstance<DrawerRow.Session>().map { it.summary.id }
            val first = rowIds()
            fun turn(older: Boolean?): List<String> {
                val version = model.drawerState.value.paging.positionVersion
                val begin = clock
                runner.runOnMainSync { model.loadHistoryPage(older) }
                waitFor("catalog navigation") {
                    val d = model.drawerState.value
                    !d.paging.loading &&
                        if (older == null) {
                            d.snapshot.visibleSessionCount == visible
                        } else {
                            d.paging.positionVersion > version && d.snapshot.visibleSessionCount >= visible
                        }
                }
                val ids = rowIds()
                assertEquals(ids.size, ids.toSet().size)
                assertTrue(ids.size >= visible)
                report("stage=page direction=$older visible=$visible ms=" + (clock - begin))
                return ids
            }
            val seen = first.toMutableList()
            val capacity = 4 * visible
            // Reach the real window boundary. Before eviction the newest page is
            // still resident and the UI must not issue a redundant reverse query.
            repeat(4) {
                assertTrue(!model.drawerState.value.paging.newer)
                val next = turn(true)
                val added = next.takeLast(visible)
                assertTrue(added.none { it in seen })
                seen.addAll(added)
                assertEquals(seen.takeLast(capacity), next)
            }
            assertTrue(model.drawerState.value.paging.newer)
            val newer = turn(false)
            assertEquals(seen.take(capacity), newer)
            assertTrue(!model.drawerState.value.paging.newer)
            assertTrue(model.drawerState.value.paging.older)
            assertEquals(first, turn(null))
            assertEquals(size, model.drawerState.value.totalSessionCount)
            report("stage=integrity sessions=$size titleMs=$titleMs missMs=$missMs checked=$samples latestQuery=true")
            reportMemory("finished")
            if (checkCoverage) HistoryTraversalCheck(model.db.catalog, size, ::report).checkAllPages()
            val journal = model.db.searchJournal
            val firstTicket = journal.page(0).values.firstOrNull() ?: 0L
            report("stage=indexState covered=" + model.searchIndex.covers(journal.identity) +
                " firstTicket=$firstTicket backlog=" + journal.hasBacklog())
        } finally {
            runner.runOnMainSync { store.clear() }
        }
    }

    /** 压测主入口：校验离线 `scalelab` 环境与 `phase` 参数，按阶段调度造数、冷校验、未命中验证、旧版恢复或全套 UI/时间线/原子读/工坊/导出回环联测。 */
    @Test
    fun diskHistorySearchAndOpen() {
        assumeTrue("Use a dedicated lab application id", app.packageName == "com.rankchord.nuwa.scalelab")
        assumeTrue("Select an explicit lab phase", phase != null)
        check(app.checkSelfPermission(android.Manifest.permission.INTERNET) == android.content.pm.PackageManager.PERMISSION_DENIED)
        if (phase == "adjacent") {
            verifyAdjacentMiss()
            return
        }
        if (phase == "miss") {
            verifyNearMiss()
            return
        }
        check(phase in setOf("all", "seed", "verify", "profile", "repair", "recover"))
        if (phase == "repair") {
            repair()
            return
        }
        val manager = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo().also { manager.getMemoryInfo(it) }
        val cpu = Runtime.getRuntime().availableProcessors()
        val shape = if (phase == "recover") checkNotNull(args.getString("shape")) else if (dense) "pairs" else "archive"
        val debug = (app.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
        report("stage=device model=" + Build.MODEL.replace(' ', '_') + " sdk=" + Build.VERSION.SDK_INT +
            " ramMiB=" + info.totalMem / 1_048_576 + " heapMiB=" + manager.memoryClass +
            " maxHeapMiB=" + Runtime.getRuntime().maxMemory() / 1_048_576 + " lowRam=" + manager.isLowRamDevice +
            " cores=$cpu sessions=$size shape=$shape phase=$phase build=${BuildConfig.BUILD_TYPE} debuggable=$debug")
        if (phase == "recover") {
            require(shape in setOf("array", "rescue"))
            val archive = java.io.File.createTempFile("lab-legacy-", ".zip", app.cacheDir)
            val start = clock
            try {
                LegacyHistoryFixture.create(archive, size, shape)
                report("stage=fixture shape=$shape count=$size bytes=" + archive.length() + " ms=" + (clock - start))
                LargeHistoryRestoreTest().checkRestore(archive)
            } finally {
                archive.delete()
            }
            return
        }
        SettingsPrefs(app).apply {
            setLegacyWebViewMigrated(true)
            setLegacyWebViewOriginMigrated(true)
        }
        if (phase != "verify" && phase != "profile") seed()
        if (phase != "seed") verify()
        // Recheck an existing fixture without reseeding or replacing its contents.
        if (phase == "all" || phase == "profile") {
            verifyNearMiss()
            if (args.getString("runUi") == "true") LargeHistoryUiTest().exercise()
            if (args.getString("verifyTimeline") == "true") {
                require(size == 300_000 && args.getString("timelineRounds") == "2000")
                TimelinePagingDeviceTest().entireConversationCanBeReadInBothDirectionsWithBoundedRows()
                TimelinePagingDeviceTest().continuingLastReplyCanBeOpenedBeforeStreamingFinishes()
            }
            if (args.getString("verifyAtomic") == "true") {
                verifyAdjacentMiss()
                val payload = SessionPayloadReadDeviceTest()
                try {
                    payload.concurrentReadsNeverSpliceTwoVersionsOfTheSameLength()
                    payload.readsFullUnicodeSessionLargerThanCursorWindow()
                    report("stage=payloadChecked unicode=true")
                } finally {
                    payload.close()
                }
            }
            if (phase == "all" && dense && args.getString("verifyStudio") == "true") {
                require(size == 300_000 && args.getString("roundTrip") != "true")
                StudioHistoryScaleTest().exercise(seed = true, verify = true, ui = true)
            }
            if (phase == "all" && args.getString("roundTrip") == "true") {
                val archive = java.io.File(app.filesDir, "scale-roundtrip.zip")
                try {
                    LargeHistoryExportTest().checkExport(retain = true)
                    LargeHistoryRestoreTest().checkRestore()
                } finally {
                    archive.delete()
                }
            }
        }
    }
}
