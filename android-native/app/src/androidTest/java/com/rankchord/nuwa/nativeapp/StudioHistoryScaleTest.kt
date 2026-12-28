package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.os.Debug
import android.os.SystemClock
import android.util.Log
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.HistoryCleanup
import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
import com.rankchord.nuwa.nativeapp.data.StudioHistory
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.ProjectHistoryWindow
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 30 万总会话 + 27 万创作工坊绑定（项目群聊与角色私聊）超大规模内存有界性与批量清理压测。
 *
 * - **模块职责**：在 [LargeHistoryDeviceTest] 预置 300,000 条 `pairs` 会话的离线 `com.rankchord.nuwa.scalelab` 环境中，利用递归 CTE 一次性灌入 270,000 条工坊绑定（密集项目 224,000 条、稀疏项目 16,000 条、专属角色私聊 30,000 条，剩余 30,000 条为普通会话），验证：
 *   1. [ChatViewModel] 启动常驻绑定不超 256，展开双项目后验证连续追加、窗口淘汰、反向翻页及绑定总量；
 *   2. 跨离页项目会话、专属角色会话与普通会话的全文检索跳转、窗口驱逐后点击迟到恢复绑定，以及加载失败会话拦截误发并无损保留草稿；
 *   3. 独立 `cleanup` 阶段一次性删除含 30,000 条私聊的角色卡，随后 `clearAllSessions` 清空剩余 270,000 条会话后的三库彻底归零与冷重开一致性。
 * - **调用链与依赖**：通过 `-e studioScale seed|check|ui|cleanup` 显式选入执行，或由 [LargeHistoryDeviceTest] 与 [HistoryLifecycleScaleTest] 内部调用。
 * - **核心约束**：严禁在非 `com.rankchord.nuwa.scalelab` 或具备网络权限的真实用户包中运行；UI 内存绝不允许全量拷贝 27 万条 `SessionCreationBinding`。
 */
@RunWith(AndroidJUnit4::class)
class StudioHistoryScaleTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application
    private val clock get() = SystemClock.elapsedRealtime()
    private val primary = "scale-studio-main"
    private val other = "scale-studio-side"
    private val character = "scale-studio-cast"

    /** 采集当前 JVM 堆与进程总 PSS 并输出 `NW_SCALE stage=studio` 日志。 */
    private fun record(marker: String) {
        val stats = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }
        val rt = Runtime.getRuntime()
        val bytes = rt.totalMemory() - rt.freeMemory()
        val message = "NW_SCALE stage=studio $marker heapKiB=${bytes / 1024} pssKiB=${stats.totalPss}"
        Log.i("NuwaScale", message)
        println(message)
    }

    /** 校验 300,000 条主库基准会话已就绪，并在 `seed = true` 时用单条 SQL 递归 CTE 批量生成 270,000 条项目与角色会话绑定。 */
    private fun fixture(seed: Boolean) {
        ChatDatabase(app).use { db ->
            check(db.prepareCatalog() == 300_000)
            db.readableDatabase.rawQuery(
                "SELECT count(*) FROM session_catalog WHERE id = 'scale-' || CAST(CAST(substr(id, 7) AS INTEGER) AS TEXT) " +
                    "AND CAST(substr(id, 7) AS INTEGER) BETWEEN 1 AND 300000", null,
            ).use { check(it.moveToFirst() && it.getInt(0) == 300_000) }
            check(db.loadSession("scale-1")?.messages?.lastOrNull()?.id == "a1-1")
        }
        KnowledgeDatabase(app).use { studio ->
            val sql = studio.writableDatabase
            if (seed) {
                val start = clock
                studio.writeTransaction {
                    check(studio.loadAllCreationGroups().isEmpty() && studio.loadAllCharacters().isEmpty())
                    sql.rawQuery("SELECT 1 FROM session_creation_bindings LIMIT 1", null).use { check(!it.moveToFirst()) }
                    studio.upsertCreationGroup(CreationGroup(primary, "测试长项目"))
                    studio.upsertCreationGroup(CreationGroup(other, "测试稀疏项目"))
                    studio.upsertCharacter(CharacterCard(character, "测试角色", persona = "test"))
                    sql.execSQL(
                        """WITH RECURSIVE gen(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM gen WHERE n < 270000)
                           INSERT INTO session_creation_bindings (session_id, mode, group_id, character_id, created_at)
                           SELECT 'scale-' || n, CASE WHEN n > 240000 THEN ? ELSE ? END,
                                  CASE WHEN n > 240000 THEN NULL WHEN n % 15 = 0 THEN ? ELSE ? END,
                                  CASE WHEN n > 240000 THEN ? ELSE NULL END, 1730000000000 + n
                           FROM gen""",
                        arrayOf(SessionRoleMode.CHARACTER_CHAT.key, SessionRoleMode.CREATION_SESSION.key,
                            other, primary, character),
                    )
                }
                record("step=seed bindings=270000 ms=${clock - start}")
            }
            sql.rawQuery("SELECT count(*) FROM session_creation_bindings", null).use {
                check(it.moveToFirst() && it.getInt(0) == 270_000)
            }
        }
    }

    /** 轮询等待异步条件达成，超时 120 秒抛出异常。 */
    private fun waitUntil(label: String, ready: () -> Boolean) {
        val deadline = clock + 120_000
        while (!ready()) {
            check(clock < deadline) { "Timeout waiting for $label" }
            SystemClock.sleep(10)
        }
    }

    /** 按 `studioScale` 参数（`seed` / `check` / `ui`）执行工坊大规模绑定造数、ViewModel 校验或真实无障碍 UI 项目翻页测试。 */
    @Test
    fun projectDrawerAndSearch() {
        val phase = InstrumentationRegistry.getArguments().getString("studioScale")
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab" && phase in setOf("seed", "check", "ui"))
        exercise(seed = phase == "seed", verify = phase == "check", ui = phase == "ui")
    }

    /** 内部组合执行入口：校验离线实验室身份后按标志运行夹具准备、ViewModel 项目校验与真实 UI 项目抽屉验证。 */
    internal fun exercise(seed: Boolean, verify: Boolean, ui: Boolean) {
        check(app.packageName == "com.rankchord.nuwa.scalelab")
        check(app.checkSelfPermission(android.Manifest.permission.INTERNET) == android.content.pm.PackageManager.PERMISSION_DENIED)
        fixture(seed)
        if (verify) verifyProjects()
        if (ui) {
            val start = clock
            LargeHistoryUiTest().exerciseProject()
            record("step=ui pages=3 selected=true ms=${clock - start}")
        }
    }

    /**
     * 独立选入的破坏性大规模删除压测（`studioScale=cleanup`）：先删除绑定了 30,000 条私聊的角色卡，再一键清空剩余 270,000 条会话，验证三库冷重开后彻底归零且项目壳结构保留。
     */
    @Test
    fun clearSyntheticProjectFixture() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab" &&
            args.getString("studioScale") == "cleanup" && args.getString("fixture") == "pairs-300000")
        check(app.checkSelfPermission(android.Manifest.permission.INTERNET) == android.content.pm.PackageManager.PERMISSION_DENIED)
        fixture(false)
        KnowledgeDatabase(app).use { studio ->
            check(studio.loadAllCreationGroups().map { it.id }.toSet() == setOf(primary, other))
            check(studio.loadAllCharacters().map { it.id } == listOf(character))
            studio.readableDatabase.rawQuery(
                "SELECT count(*) FROM session_creation_bindings WHERE " +
                    "session_id = 'scale-' || CAST(CAST(substr(session_id,7) AS INTEGER) AS TEXT) " +
                    "AND CAST(substr(session_id,7) AS INTEGER) BETWEEN 1 AND 270000 " +
                    "AND (group_id IN (?,?) OR character_id=?)", arrayOf(primary, other, character),
            ).use { check(it.moveToFirst() && it.getInt(0) == 270_000) }
        }
        val owner = ViewModelStore()
        lateinit var model: ChatViewModel
        runner.runOnMainSync {
            model = ViewModelProvider(owner, ViewModelProvider.AndroidViewModelFactory.getInstance(app))[ChatViewModel::class.java]
        }
        try {
            waitUntil("role to delete") {
                model.uiState.value.historyLoaded && model.creationStudioState.value.characterById(character) != null
            }
            runner.runOnMainSync { model.openCharacterSession(character) }
            waitUntil("role detail") {
                model.uiState.value.activeSession?.let { it.id == "scale-270000" && it.hasLoadedMessages } == true
            }
            runner.runOnMainSync {
                model.updateComposerText("synthetic unsent draft")
                model.updateSearchQuery("瀚海紫藤")
            }
            waitUntil("ordinary match") {
                val drawer = model.drawerState.value
                !drawer.isSearching && "scale-300000" in drawer.searchHitsBySessionId
            }
            runner.runOnMainSync {
                model.selectSession("scale-300000")
                model.updateSearchQuery("")
            }
            waitUntil("ordinary detail") {
                model.uiState.value.activeSession?.let { it.id == "scale-300000" && it.hasLoadedMessages } == true
            }
            runner.runOnMainSync { model.showProjectWindows(setOf(primary, other)) }
            waitUntil("evicted role") {
                val state = model.creationStudioState.value
                state.projectWindows[primary]?.rows?.size == 48 && "scale-270000" !in state.bindingsBySessionId
            }
            val before = clock
            runner.runOnMainSync { model.deleteCharacterCard(character) }
            waitUntil("committed character deletion") {
                model.uiState.value.sessionCount == 270_000 && model.creationStudioState.value.characterById(character) == null
            }
            assertEquals("scale-300000", model.uiState.value.activeSessionId)
            assertTrue(model.db.loadSession("scale-270000") == null && model.db.loadSession("scale-240001") == null)
            assertEquals("scale-240000", model.db.loadSession("scale-240000")?.id)
            assertEquals(270_000, model.db.prepareCatalog())
            record("step=deletedRole removed=30000 kept=270000 ms=${clock - before}")
            val start = clock
            runner.runOnMainSync { model.clearAllSessions() }
            waitUntil("committed clear") {
                model.uiState.value.sessionCount == 0 && model.uiState.value.activeSessionId == null &&
                    model.creationStudioState.value.bindingsBySessionId.isEmpty()
            }
            record("step=cleared removed=270000 ms=${clock - start}")
        } finally {
            runner.runOnMainSync { owner.clear() }
        }
        ChatDatabase(app).use { db ->
            assertEquals(0, db.prepareCatalog())
            assertTrue(db.catalog.page().rows.isEmpty())
            assertTrue(!db.searchJournal.hasPending())
            db.readableDatabase.rawQuery("SELECT 1 FROM ${HistoryCleanup.TABLE} LIMIT 1", null).use {
                assertTrue(!it.moveToFirst())
            }
        }
        KnowledgeDatabase(app).use { studio ->
            assertTrue(studio.historyIdPages().none())
            assertTrue(studio.loadAllCharacters().isEmpty())
            assertEquals(setOf(primary, other), studio.loadAllCreationGroups().map { it.id }.toSet())
        }
        SearchIndexDatabase(app).use { index -> assertEquals(0L, index.getActiveDocCount()) }
        record("step=reopened sessions=0 roles=0 links=0 projects=2 documents=0")
    }

    /** 验证 27 万绑定规模下 ViewModel 驻留绑定有界性、双项目窗口独立分页、离页项目/角色会话全文搜索跳转、窗口驱逐后点击恢复绑定，以及缺失会话防误发草稿保护。 */
    private fun verifyProjects() {
        record("step=start")
        val store = ViewModelStore()
        lateinit var model: ChatViewModel
        val start = clock
        runner.runOnMainSync {
            model = ViewModelProvider(store, ViewModelProvider.AndroidViewModelFactory.getInstance(app))[ChatViewModel::class.java]
        }
        try {
            waitUntil("catalog") { model.uiState.value.historyLoaded }
            assertEquals(300_000, model.uiState.value.sessionCount)
            record("step=history ms=${clock - start}")
            waitUntil("groups") { model.creationStudioState.value.groupById(primary) != null }
            runner.waitForIdleSync()
            val resident = model.creationStudioState.value.bindingsBySessionId.size
            val rows = model.drawerState.value.snapshot.visibleSessionCount
            record("step=ready bindings=$resident visible=$rows ms=${clock - start}")
            assertTrue("The studio must not copy the full directory", resident <= 256 && rows == 256)
            val expand = clock
            runner.runOnMainSync { model.showProjectWindows(setOf(primary, other)) }
            val batch = StudioHistory.PROJECT_SIZE
            val limit = ProjectHistoryWindow.MAX_RESIDENT_ROWS
            fun projectRows(group: String, newer: Boolean, count: Int = batch): List<String> {
                waitUntil("project window $group") {
                    val window = model.creationStudioState.value.projectWindows[group]
                    check(window?.failed != true) { "Project window failed" }
                    window != null && !window.loading && window.newer == newer && window.rows.size == count
                }
                val state = model.creationStudioState.value
                val ids = state.projectWindows.getValue(group).rows.map { it.id }
                assertTrue(ids.all { state.bindingsBySessionId[it]?.groupId == group })
                assertEquals(count, ids.toSet().size)
                return ids
            }
            val first = projectRows(primary, false)
            val secondGroup = projectRows(other, false)
            assertTrue(first.intersect(secondGroup.toSet()).isEmpty())
            record("step=expanded ms=${clock - expand}")
            val flip = clock
            val observed = first.toMutableList()
            // Exercise the first eviction as well as the overlap between consecutive pages.
            while (observed.size <= limit) {
                runner.runOnMainSync { model.loadProjectPage(primary, true) }
                val expectedSize = observed.size + batch
                val window = projectRows(primary, expectedSize > limit, minOf(expectedSize, limit))
                val added = window.takeLast(batch)
                assertTrue(added.none { it in observed })
                observed.addAll(added)
                assertEquals(observed.takeLast(limit), window)
                assertEquals(secondGroup, projectRows(other, false))
                runner.waitForIdleSync()
                assertEquals((window + secondGroup).toSet(), model.creationStudioState.value.bindingsBySessionId.keys)
            }
            runner.runOnMainSync { model.loadProjectPage(primary, false) }
            assertEquals(observed.take(limit), projectRows(primary, false, limit))
            assertEquals(secondGroup, projectRows(other, false))
            runner.waitForIdleSync()
            assertEquals((observed.take(limit) + secondGroup).toSet(), model.creationStudioState.value.bindingsBySessionId.keys)
            record("step=page ms=${clock - flip}")
            for ((n, marker, project) in listOf(Triple(1, "冷杉黎明", primary),
                Triple(150_000, "铜铃白鹭", other), Triple(300_000, "瀚海紫藤", null))) {
                val begin = clock
                val id = "scale-$n"
                runner.runOnMainSync { model.updateSearchQuery(marker) }
                waitUntil("off-page hit $n") {
                    val view = model.drawerState.value
                    !view.isSearching && view.searchHitsBySessionId.containsKey(id)
                }
                val hit = checkNotNull(model.drawerState.value.searchHitsBySessionId[id])
                assertEquals("a$n-1", hit.messageId)
                assertEquals(project, model.creationStudioState.value.bindingsBySessionId[id]?.groupId)
                runner.runOnMainSync { model.selectSession(id, hit.messageId, marker) }
                waitUntil("detail $n") {
                    val state = model.uiState.value
                    state.activeSession?.id == id && state.activeSession?.hasLoadedMessages == true &&
                        state.activeTimeline?.sessionId == id && !state.activeSessionLoading
                }
                runner.runOnMainSync { model.updateSearchQuery("") }
                assertEquals(project, model.creationStudioState.value.activeBinding(id)?.groupId)
                assertTrue(model.uiState.value.activeSession!!.messages.last().content.contains(marker))
                record("step=search target=$n ms=${clock - begin}")
            }
            // Keep 240001 cold for the independent eviction check below.
            val roleStart = clock
            val roleId = "scale-246801"
            val marker = "记录246801"
            runner.runOnMainSync { model.updateSearchQuery(marker) }
            waitUntil("dedicated character search") {
                val drawer = model.drawerState.value
                !drawer.isSearching && drawer.searchHitsBySessionId[roleId]?.messageId == "a246801-1"
            }
            runner.runOnMainSync { model.selectSession(roleId, "a246801-1", marker) }
            waitUntil("dedicated character search detail") {
                val current = model.uiState.value
                current.activeSession?.id == roleId && current.activeSession?.hasLoadedMessages == true &&
                    current.activeTimeline?.sessionId == roleId && !current.activeSessionLoading
            }
            runner.runOnMainSync { model.updateSearchQuery("") }
            val found = model.creationStudioState.value.activeBinding(roleId)
            assertEquals(SessionRoleMode.CHARACTER_CHAT, found?.mode)
            assertEquals(character, found?.characterId)
            assertTrue(model.uiState.value.activeSession!!.messages.last().content.contains(marker))
            record("step=roleSearch target=246801 ms=${clock - roleStart}")
            val begin = clock
            runner.runOnMainSync { model.openCharacterSession(character) }
            waitUntil("dedicated session") {
                val current = model.uiState.value
                current.activeSession?.id == "scale-270000" && current.activeSession?.hasLoadedMessages == true
            }
            val link = model.creationStudioState.value.activeBinding("scale-270000")
            assertEquals(SessionRoleMode.CHARACTER_CHAT, link?.mode)
            assertEquals(character, link?.characterId)
            record("step=character ms=${clock - begin}")
            runner.runOnMainSync { model.showProjectWindows(emptySet()) }
            val final = model.creationStudioState.value
            assertTrue(final.projectWindows.isEmpty())
            assertTrue(final.bindingsBySessionId.size <= 2)
            assertEquals(character, final.activeBinding("scale-270000")?.characterId)
            // A click can be delivered after its source window has been evicted. The row
            // must still open in its own project. Also exercise a non-resident role thread.
            for ((id, group) in listOf(first.first() to primary, "scale-240001" to null)) {
                assertTrue(id !in model.creationStudioState.value.bindingsBySessionId)
                runner.runOnMainSync { model.selectSession(id) }
                waitUntil("evicted row $id") {
                    val current = model.uiState.value
                    check(!current.activeSessionLoadFailed)
                    current.activeSession?.id == id && current.activeSession?.hasLoadedMessages == true
                }
                val studio = model.creationStudioState.value
                val recovered = checkNotNull(studio.activeBinding(id)) { "Lost binding after window eviction: $id" }
                assertEquals(group, recovered.groupId)
                assertEquals(if (group == null) character else null, recovered.characterId)
                assertTrue(studio.bindingsBySessionId.size <= 2)
            }
            // A missing row is not a blank chat. Sending before a retry must leave the
            // original draft intact, without attempting authentication or starting a stream.
            runner.runOnMainSync { model.selectSession("scale-no-such-row") }
            waitUntil("missing detail") { model.uiState.value.activeSessionLoadFailed }
            runner.runOnMainSync {
                model.updateComposerText("留在原会话的草稿")
                model.sendCurrentDraft()
                assertEquals("对话加载失败，请重试后再发送", model.toastState.value?.message)
                assertEquals("留在原会话的草稿", model.composerDraft.value.text)
                assertEquals("scale-no-such-row", model.uiState.value.activeSessionId)
                assertEquals(300_000, model.uiState.value.sessionCount)
            }
            val remaining = model.creationStudioState.value.bindingsBySessionId.size
            record("step=complete bindings=$remaining ms=${clock - start}")
        } finally {
            runner.runOnMainSync { store.clear() }
        }
    }
}
