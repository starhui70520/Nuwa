package com.rankchord.nuwa.nativeapp

import android.Manifest
import android.app.KeyguardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Debug
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo
import androidx.lifecycle.ViewModelProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
import com.rankchord.nuwa.nativeapp.viewmodel.DrawerRow
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 30 万级历史库真机冷启动 UI 浏览、抽屉连续滚动、全文检索与精确跳转无障碍端到端压测。
 *
 * - **模块职责**：在已预置大规模会话的离线 `com.rankchord.nuwa.scalelab` 进程中真实启动 [MainActivity]，通过 `UiAutomation` 无障碍树驱动并测量：冷启动首屏就绪、窄屏/宽屏侧边栏打开与展开、历史目录连续滚动与提前预取、真实触摸拖拽滚动帧率（配合 [HistoryFrameSampler] 与 [HistoryVisibilityProbe]）、前台极端内存裁剪回调（`TRIM_MEMORY_RUNNING_CRITICAL`）、标题与正文关键词搜索高亮渲染、点击搜索命中跳转至目标轮次及软键盘弹出时输入框布局自适应，另提供项目分组窗口连续滚动的 [exerciseProject] 验证。
 * - **调用链与依赖**：在 `-e phase ui` 下独立运行，或由 [LargeHistoryDeviceTest]、[LargeHistoryDrawerScrollTest]、[StudioHistoryScaleTest] 内部组合调用。
 * - **核心约束**：
 *   1. 所有无障碍节点查找与点击均强制校验 `node.packageName == "com.rankchord.nuwa.scalelab"` 且实时 `refresh()` 可见可点，兼容 API <= 33 子树缓存刷新，严禁跨包误点或泄露界面文本到失败诊断日志。
 *   2. 多轮温启动复测（`uiRepeats`）必须在上一轮 `Activity.isDestroyed` 彻底完成后再开启新窗口。
 */
@RunWith(AndroidJUnit4::class)
class LargeHistoryUiTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext
    private val automation by lazy { runner.uiAutomation }
    private val screen get() = app.resources.displayMetrics
    private val wide get() = app.resources.configuration.screenWidthDp >= 680
    private val clock get() = SystemClock.elapsedRealtime()
    private lateinit var model: ChatViewModel
    private var iteration = 1
    private lateinit var probe: HistoryVisibilityProbe

    private companion object {
        const val LAB = "com.rankchord.nuwa.scalelab"
        const val PAGE_SIZE = 256
        const val TITLE = "青鸟藏书"
        const val BODY = "冷杉黎明"
    }

    /** 输出附加当前迭代轮次（`iteration=`）的 `NW_SCALE` UI 压测日志。 */
    private fun report(fields: String) {
        val line = "NW_SCALE $fields iteration=$iteration"
        Log.i("NuwaScale", line)
        println(line)
    }

    /** 轮询等待条件满足，超过指定毫秒预算抛出 `AssertionError`。 */
    private fun await(label: String, timeoutMs: Long = 30_000, check: () -> Boolean) {
        val deadline = clock + timeoutMs
        while (!check()) {
            if (clock >= deadline) throw AssertionError("Timed out waiting for $label")
            SystemClock.sleep(25)
        }
    }

    /** 获取无障碍节点在屏幕坐标系中的矩形边界。 */
    private fun AccessibilityNodeInfo.bounds() = Rect().also { getBoundsInScreen(it) }

    /** 在活动窗口无障碍树中安全查找属于 `scalelab` 包、处于屏幕视口内且经 `refresh()` 二次确认匹配的节点（兼容 API < 34 递归刷新）。 */
    private fun find(
        refreshDescendants: Boolean = false,
        match: (AccessibilityNodeInfo) -> Boolean,
    ): AccessibilityNodeInfo? {
        if (Build.VERSION.SDK_INT >= 34) automation.clearCache()
        val root = automation.rootInActiveWindow ?: return null
        if (root.packageName?.toString() != LAB || !root.refresh()) return null
        val viewport = Rect(0, 0, screen.widthPixels, screen.heightPixels)
        fun visit(node: AccessibilityNodeInfo): AccessibilityNodeInfo? {
            if (node.packageName?.toString() != LAB) return null
            // Older UiAutomation caches descendants even after root.refresh(). A recycled
            // LazyColumn row must still expose the requested label and screen bounds.
            if (node.isVisibleToUser && match(node) && node.refresh() &&
                node.packageName?.toString() == LAB && node.isVisibleToUser && match(node) &&
                Rect.intersects(viewport, node.bounds())
            ) return node
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                // API 33 and earlier lack UiAutomation.clearCache(). A stale non-matching
                // child can hide the updated subtree even if root.refresh() succeeded.
                if (refreshDescendants && Build.VERSION.SDK_INT < 34 && !child.refresh()) continue
                visit(child)?.let { return it }
            }
            return null
        }
        return visit(root)
    }

    /** 在 30 秒超时内持续轮询（每 500ms 强制刷新子树缓存），直至目标无障碍节点在屏幕中真实可见。 */
    private fun visible(
        label: String,
        match: (AccessibilityNodeInfo) -> Boolean,
    ): AccessibilityNodeInfo {
        val deadline = clock + 30_000
        var refreshAt = clock + 500
        do {
            val refresh = clock >= refreshAt
            find(refresh, match)?.let { return it }
            if (refresh) refreshAt = clock + 500
            SystemClock.sleep(65)
        } while (clock < deadline)
        throw AssertionError("No visible $label in the isolated test app")
    }

    /** 沿匹配标签节点向上最多回溯 5 层寻找属于实验室包且已启用的可点击父容器并执行 `ACTION_CLICK`。 */
    // Compose can expose the label and its clickable row as separate nodes.
    // Never fall back to blind taps or key events outside the verified package.
    private fun click(node: AccessibilityNodeInfo) {
        var current = node
        repeat(5) {
            check(current.packageName?.toString() == LAB && current.isVisibleToUser)
            if (current.isClickable) {
                check(current.refresh() && current.packageName?.toString() == LAB &&
                    current.isVisibleToUser && current.isClickable && current.isEnabled) {
                    "Lab UI lost the enabled click target"
                }
                check(current.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                    "Lab UI rejected an enabled click"
                }
                return
            }
            current = current.parent ?: error("Missing clickable parent")
        }
        error("Clickable parent too far from label")
    }

    /** 判断节点是否为位于屏幕顶部四分之一区域内的侧边栏搜索输入框。 */
    private fun searchField(node: AccessibilityNodeInfo): Boolean =
        node.isEditable && node.bounds().centerY() < screen.heightPixels / 4

    /** 在侧边栏可滚动列表中查找中英文双语匹配且位置已稳定的操作按钮（必要时自动执行最多 5 次无障碍滚动）。 */
    private fun drawerButton(zh: String, en: String, forward: Boolean = false): AccessibilityNodeInfo {
        val action = if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
            else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
        var nextScroll = clock + 700
        var attempts = 0
        val deadline = clock + 30_000
        val labels = setOf(zh, en)
        var before: Rect? = null
        var refreshAt = clock + 500
        do {
            val refresh = clock >= refreshAt
            val button = find(refresh) { it.isEnabled && it.text?.toString() in labels }
            if (refresh) refreshAt = clock + 500
            if (button != null) {
                val bounds = button.bounds()
                if (before == bounds) return button
                before = bounds
                nextScroll = clock + 700
            } else {
                before = null
            }
            if (clock >= nextScroll && attempts < 5) {
                val list = find { node ->
                    node.isScrollable && !node.isEditable && node.bounds().centerX() < screen.widthPixels / 2 &&
                        node.actionList.any { it.id == action }
                }
                if (list?.performAction(action) == true) attempts++
                nextScroll = clock + 700
            }
            SystemClock.sleep(75)
        } while (clock < deadline)
        throw AssertionError("Drawer button $en unavailable")
    }

    /** 提取当前抽屉状态快照中的所有可见会话 ID 列表。 */
    private fun ids() = model.drawerState.value.snapshot.rows
        .filterIsInstance<DrawerRow.Session>().map { it.summary.id }

    /** 在当前 256 条展开页内使用 [DrawerDrag] 执行 4 次向旧拖拽与 4+1 次向新回顶拖拽，验证页内滚动帧率且不意外触发跨页或改变选中会话。 */
    private fun scrollDrawer(activity: MainActivity, first: List<String>, frames: HistoryFrameSampler) {
        val version = model.drawerState.value.paging.positionVersion
        val selected = model.uiState.value.activeSessionId
        val titles = first.mapIndexed { index, id ->
            "目录 第" + id.removePrefix("scale-") + " 卷" to index
        }.toMap()
        fun row(node: AccessibilityNodeInfo) = if (node.isEditable) null else titles[node.text?.toString()]
        val origin = visible("first session before drag") { row(it) == 0 }.bounds()
        val viewport = visible("expanded history list") { node ->
            node.isScrollable && !node.isEditable && node.bounds().contains(origin.centerX(), origin.centerY()) &&
                node.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SCROLL_FORWARD }
        }.bounds()
        val driver = DrawerDrag(activity, viewport)
        fun checkPage() {
            assertTrue("Resident history lost rows after a drag", ids().containsAll(first))
            assertEquals(version, model.drawerState.value.paging.positionVersion)
            assertEquals(selected, model.uiState.value.activeSessionId)
            assertTrue(model.drawerState.value.searchQuery.isEmpty())
        }

        // No accessibility traversal or database work from the test during either drag sequence.
        frames.mark("scrollOlder")
        repeat(4) { driver.drag(older = true) }
        frames.mark("checkOlder")
        val later = visible("later session from the same page") {
            (row(it) ?: -1) >= 5 && viewport.contains(it.bounds().centerX(), it.bounds().centerY())
        }
        val reached = checkNotNull(row(later))
        await("first session scrolled away") { find { row(it) == 0 } == null }
        checkPage()

        frames.mark("scrollNewer")
        repeat(4) { driver.drag(older = false) }
        frames.mark("checkNewer")
        // A final unmeasured drag absorbs rounding differences and reaches the upper boundary.
        driver.drag(older = false)
        await("original first row at the same position") {
            find { row(it) == 0 && kotlin.math.abs(it.bounds().top - origin.top) <= 2 } != null
        }
        checkPage()
        report("stage=uiScroll rows=${first.size} reachedIndex=$reached viewportPx=${viewport.height()}" +
            " olderDrags=4 newerDrags=4 homeDrags=1 restored=true")
    }

    /** 连续向旧记录滚动，验证在距离底部仍有预留行时已经开始加载下一批，并可顺畅回到顶部。 */
    private fun scrollAndPrefetchOlder(activity: MainActivity, first: List<String>, frames: HistoryFrameSampler) {
        val origin = visible("first session before prefetch") { it.text?.toString()?.contains("目录 第") == true }.bounds()
        val list = visible("expanded history list for prefetch") { node ->
            node.isScrollable && !node.isEditable && node.bounds().contains(origin.centerX(), origin.centerY()) &&
                node.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SCROLL_FORWARD }
        }
        val driver = DrawerDrag(activity, list.bounds())
        val firstTitle = "目录 第" + first.first().removePrefix("scale-") + " 卷"
        frames.mark("prefetchOlder")
        val started = clock
        var olderDrags = 0
        var newerDrags = 0
        for (step in 0 until 48) {
            driver.drag(older = true)
            olderDrags++
            if (model.drawerState.value.snapshot.visibleSessionCount >= PAGE_SIZE * 2) break
        }
        await("older history prefetch") {
            model.drawerState.value.snapshot.visibleSessionCount >= PAGE_SIZE * 2
        }
        val loaded = ids()
        val loadedMs = clock - started
        assertTrue("Unexpected prefetch window", loaded.size in (PAGE_SIZE * 2)..(PAGE_SIZE * 4))
        assertEquals(0, loaded.size % PAGE_SIZE)
        assertEquals(first, loaded.take(first.size))
        assertEquals(loaded.size, loaded.toSet().size)
        frames.mark("prefetchOlderLoaded")
        for (step in 0 until 48) {
            driver.drag(older = false)
            newerDrags++
            if (find { it.text?.toString() == firstTitle } != null) {
                break
            }
        }
        await("return to latest history") {
            find { it.text?.toString() == firstTitle } != null
        }
        val restoredMs = clock - started
        val resident = ids()
        assertTrue("Unbounded history after scrolling back", resident.size <= PAGE_SIZE * 4)
        assertEquals(0, resident.size % PAGE_SIZE)
        assertEquals(loaded, resident.take(loaded.size))
        assertEquals(resident.size, resident.toSet().size)
        report("stage=scrollPrefetch first=${first.size} loaded=${loaded.size} resident=${resident.size} restored=true" +
            " olderDrags=$olderDrags newerDrags=$newerDrags loadedMs=$loadedMs restoredMs=$restoredMs")
    }

    /** 向侧边栏搜索框填入查询词，等待首帧命中与完整搜索结束，核对标题/正文高亮切片坐标并返回渲染出的命中节点。 */
    private fun search(query: String, expectedId: String, expectedText: String): AccessibilityNodeInfo {
        val field = visible("drawer search field", ::searchField)
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, query)
        }
        val start = clock
        check(field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) {
            "Could not set drawer query"
        }
        await("first verified result $expectedId") {
            val d = model.drawerState.value
            d.searchQuery == query && expectedId in d.searchHitsBySessionId
        }
        val resultMs = clock - start
        fun rendered() = visible("rendered hit $expectedId") {
            !it.isEditable && it.text?.contains(expectedText) == true &&
                (!wide || it.bounds().centerX() < screen.widthPixels * 0.35f)
        }
        val first = rendered()
        val firstVisibleMs = clock - start
        val incomplete = model.drawerState.value.isSearching
        await("complete search result $expectedId") {
            val d = model.drawerState.value
            d.searchQuery == query && !d.isSearching && expectedId in d.searchHitsBySessionId
        }
        val hits = model.drawerState.value.searchHitsBySessionId
        assertEquals(setOf(expectedId), hits.keys)
        assertEquals(listOf(expectedId), ids())
        val hit = hits.getValue(expectedId)
        assertEquals(query == TITLE, hit.matchedTitle)
        assertEquals(query, hit.snippetText.substring(hit.highlightStart, hit.highlightEnd))
        val node = if (incomplete) rendered() else first
        report("stage=uiSearch target=$expectedId resultMs=$resultMs firstVisibleMs=$firstVisibleMs visibleMs=" +
            (clock - start))
        return node
    }

    /** 独立 UI 压测阶段入口：要求运行在 `com.rankchord.nuwa.scalelab` 且 `-e phase ui`。 */
    @Test
    fun coldLaunchBrowseSearchAndJump() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue("Requires isolated scale lab and explicit UI phase",
            app.packageName == LAB && args.getString("phase") == "ui")
        exercise()
    }

    /** 按 `uiRepeats`（1..5 次）循环执行完整窗口冷/温启动浏览、连续滚动与搜索跳转验证。 */
    internal fun exercise(scroll: Boolean = InstrumentationRegistry.getArguments().getString("uiScroll") == "true") {
        val times = InstrumentationRegistry.getArguments().getString("uiRepeats")?.toInt() ?: 1
        require(times in 1..5)
        for (attempt in 1..times) {
            iteration = attempt
            exerciseOnce(scroll = scroll, awaitFinish = attempt < times ||
                InstrumentationRegistry.getArguments().getString("verifyStudio") == "true" ||
                InstrumentationRegistry.getArguments().getString("verifyTimeline") == "true")
        }
    }

    /** 若长耗时前置导入导致测试设备息屏，则通过 `KEYCODE_WAKEUP` 唤醒屏幕至可交互态（绝不解锁锁屏或触碰其他应用）。 */
    // A long synthetic import can outlast the lab screen timeout. Connect the
    // accessibility service before launch. Never dismiss the lock or tap another app.
    private fun prepareWindow() {
        val power = app.getSystemService(PowerManager::class.java)
        val service = automation
        if (!power.isInteractive) {
            ParcelFileDescriptor.AutoCloseInputStream(
                service.executeShellCommand("input keyevent KEYCODE_WAKEUP"),
            ).use { it.readBytes() }
            await("interactive display", 5_000) { power.isInteractive }
        }
    }

    /** 窗口级异常脱敏诊断：仅记录前台窗口归属类别（`none`/`app`/`other`）、焦点、亮屏与锁屏布尔状态，绝不转储屏幕文字或第三方包名。 */
    // Report categories only. Never publish on-screen text, other package names
    // or a screen dump. Preserve the original assertion if the probe itself fails.
    private fun reportWindowFailure(activity: MainActivity) {
        runCatching {
            val root = automation.rootInActiveWindow
            val owner = when (root?.packageName?.toString()) {
                null -> "none"
                LAB -> "app"
                else -> "other"
            }
            val power = app.getSystemService(PowerManager::class.java)
            val keyguard = app.getSystemService(KeyguardManager::class.java)
            var focused = false
            runner.runOnMainSync { focused = activity.hasWindowFocus() }
            report("stage=uiUnavailable owner=$owner focused=$focused wide=$wide" +
                " interactive=" + power.isInteractive + " locked=" + keyguard.isKeyguardLocked +
                " children=" + (root?.childCount ?: 0))
        }
    }

    /** 点击底部聊天输入框唤起系统软键盘（IME），验证输入框紧贴键盘上方（位于可视区域下半屏）且未遮挡对话时间线。 */
    private fun checkComposer(activity: MainActivity) {
        fun insets(): Pair<Int, Int> {
            val frame = Rect()
            var height = 0
            runner.runOnMainSync {
                val decor = activity.window.decorView
                decor.getWindowVisibleDisplayFrame(frame)
                height = decor.height
            }
            return height to frame.bottom
        }
        fun sample(label: String): Boolean {
            val (height, bottom) = insets()
            val input = find { it.isEditable && it.text?.contains(BODY) != true }
            val center = input?.bounds()?.centerY() ?: -1
            var top = -1
            var available = 0
            runner.runOnMainSync {
                val content = activity.findViewById<android.view.View>(android.R.id.content)
                val location = IntArray(2)
                content.getLocationInWindow(location)
                top = location[1]
                available = content.height
            }
            report("stage=uiInput step=$label screenPx=$height visiblePx=$bottom topPx=$top" +
                " contentPx=$available centerPx=$center")
            return center in bottom / 2 until bottom
        }
        // Explicit software-keyboard devices only. No input, coordinates or shell key injection.
        SystemClock.sleep(550)
        sample("settled")
        val composer = visible("composer") { it.isEditable && it.text?.contains(BODY) != true }
        click(composer)
        await("visible software keyboard", 5_000) {
            val (height, bottom) = insets()
            height - bottom > 96 * screen.density
        }
        SystemClock.sleep(500)
        assertTrue("Composer must stay close to the keyboard without hiding the conversation", sample("editing"))
    }

    /** 在真实无障碍 UI 中验证创作工坊项目组折叠窗口的连续滚动预取和反向回顶。 */
    internal fun exerciseProject() {
        check(app.packageName == LAB)
        check(app.packageManager.checkPermission(Manifest.permission.INTERNET, LAB) == PackageManager.PERMISSION_DENIED)
        prepareWindow()
        val activity = runner.startActivitySync(Intent(app, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK,
        )) as MainActivity
        try {
            runner.runOnMainSync {
                activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                model = ViewModelProvider(activity)[ChatViewModel::class.java]
            }
            await("project catalog", 90_000) {
                model.uiState.value.historyLoaded && model.creationStudioState.value.creationGroups.size == 2
            }
            if (!wide) click(visible("open project drawer") { it.contentDescription?.contains("打开边栏") == true })
            visible("project search", ::searchField)
            val group = model.creationStudioState.value.creationGroups.first().id
            fun projectRows(): List<String> {
                await("project page") {
                    val window = model.creationStudioState.value.projectWindows[group]
                    check(window?.failed != true)
                    window != null && !window.loading && window.rows.isNotEmpty()
                }
                val rows = model.creationStudioState.value.projectWindows.getValue(group).rows.map { it.id }
                assertEquals(rows.size, rows.toSet().size)
                return rows
            }
            val first = projectRows()
            val anchor = visible("project first row") { it.text?.toString()?.contains("目录 第") == true }.bounds()
            val list = visible("project history list") { node ->
                node.isScrollable && node.bounds().contains(anchor.centerX(), anchor.centerY()) &&
                    node.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SCROLL_FORWARD }
            }
            val driver = DrawerDrag(activity, list.bounds())
            for (step in 0 until 48) {
                driver.drag(older = true)
                if (model.creationStudioState.value.projectWindows.getValue(group).rows.size > first.size) break
            }
            await("project older history prefetch") {
                val window = model.creationStudioState.value.projectWindows.getValue(group)
                !window.loading && window.rows.size > first.size
            }
            val loaded = projectRows()
            assertEquals(first, loaded.take(first.size))
            assertEquals(loaded.size, loaded.toSet().size)
            val firstTitle = "目录 第" + first.first().removePrefix("scale-") + " 卷"
            for (step in 0 until 48) {
                driver.drag(older = false)
                if (find { it.text?.toString() == firstTitle } != null) break
            }
            await("project latest history") { find { it.text?.toString() == firstTitle } != null }
            val id = first.first()
            val number = id.removePrefix("scale-")
            val title = "目录 第$number 卷"
            click(drawerButton(title, title))
            await("selected project and loaded timeline") {
                val view = model.uiState.value
                view.activeSession?.id == id && view.activeSession?.hasLoadedMessages == true &&
                    view.activeTimeline?.sessionId == id && !view.activeSessionLoading
            }
            assertEquals(group, model.creationStudioState.value.activeBinding(id)?.groupId)
            assertEquals("a$number-1", model.uiState.value.activeSession?.messages?.lastOrNull()?.id)
            visible("project answer") {
                !it.isEditable && it.text?.contains("记录$number") == true &&
                    (!wide || it.bounds().centerX() > screen.widthPixels * 0.35f)
            }
            assertEquals(300_000, model.uiState.value.sessionCount)
        } catch (failure: Throwable) {
            reportWindowFailure(activity)
            throw failure
        } finally {
            runner.runOnMainSync { activity.finish() }
        }
        await("project activity destruction") { activity.isDestroyed }
    }

    /** 单轮完整 UI 压测执行体：串联启动、抽屉展开、连续滚动预取、可选内存裁剪、标题/正文搜索、点击跳转及帧率采集收尾。 */
    private fun exerciseOnce(scroll: Boolean, awaitFinish: Boolean) {
        val args = InstrumentationRegistry.getArguments()
        check(app.packageName == LAB)
        check(app.packageManager.checkPermission(Manifest.permission.INTERNET, LAB) == PackageManager.PERMISSION_DENIED)
        val size = args.getString("sessions")?.toInt() ?: 300_000
        val shape = args.getString("shape") ?: "archive"
        require(size in 10_000..500_000 && size % 1_000 == 0 && shape in setOf("archive", "pairs"))
        for (name in listOf("nuwa_native_preview.db", SearchIndexDatabase.DB_NAME)) {
            check(app.getDatabasePath(name).isFile) { "Seed the scale lab before UI verification" }
        }

        prepareWindow()
        val intent = Intent(app, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK,
        )
        val start = clock
        val activity = runner.startActivitySync(intent) as MainActivity
        val frames = HistoryFrameSampler(splitPhases = scroll)
        var attached = false
        try {
            runner.runOnMainSync {
                activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                model = ViewModelProvider(activity)[ChatViewModel::class.java]
                frames.start(activity.window)
                probe = HistoryVisibilityProbe(activity, ::report)
                probe.attach()
                attached = true
            }
            await("cold history", 90_000) {
                val state = model.uiState.value
                state.historyLoadFailed || (state.historyLoaded && model.drawerState.value.totalSessionCount > 0)
            }
            val historyMs = clock - start
            frames.samplePressure()
            val state = model.uiState.value
            assertTrue("History failed to open", state.historyLoaded && !state.historyLoadFailed)
            assertEquals(size, state.sessionCount)
            assertEquals(size, model.drawerState.value.totalSessionCount)
            val first = ids()
            assertEquals(PAGE_SIZE, first.size)
            assertEquals(PAGE_SIZE, first.toSet().size)
            assertTrue(first.all { it.startsWith("scale-") })
            assertTrue("scale-1" !in first && "scale-41" !in first)
            assertTrue(model.drawerState.value.paging.older && !model.drawerState.value.paging.newer)
            val menu = if (wide) null else visible("open drawer") {
                it.contentDescription?.contains("打开边栏") == true
            }
            if (wide) visible("open sidebar", ::searchField)
            report("stage=uiCold sessions=$size shape=$shape historyMs=$historyMs readyMs=" +
                (clock - start) + " processAgeMs=" + (clock - Process.getStartElapsedRealtime()))

            frames.mark("drawer")
            probe.start("Open", 0)
            val open = clock
            if (menu != null) click(menu)
            visible("drawer search field", ::searchField)
            visible("first page row") { !it.isEditable && it.text?.contains("目录 第") == true }
            report("stage=uiDrawer wide=$wide visibleMs=" + (clock - open))
            probe.finish(completed = true)
            frames.mark("continuousScroll")
            probe.start("ContinuousScroll", 0)
            scrollAndPrefetchOlder(activity, first, frames)
            probe.finish(completed = true)
            if (scroll) {
                frames.mark("scrollSetup")
                scrollDrawer(activity, first, frames)
            }

            frames.samplePressure()
            // Optional deterministic test for devices that already report foreground
            // critical pressure and reject an equivalent am send-trim-memory command.
            if (args.getString("trim") == "critical") {
                @Suppress("DEPRECATION")
                runner.runOnMainSync { activity.onTrimMemory(android.content.ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL) }
                report("stage=uiTrim level=15 source=callback")
            }
            frames.mark("titleSearch")
            search(TITLE, "scale-41", "$TITLE 第41 卷")
            frames.mark("bodySearch")
            val body = search(BODY, "scale-1", "$BODY 记录1")
            val rounds = if (shape == "pairs") 1 else 50
            val target = "a1-$rounds"
            assertEquals(target, model.drawerState.value.searchHitsBySessionId.getValue("scale-1").messageId)
            val before = model.uiState.value.pendingJumpToken
            frames.mark("jump")
            val jump = clock
            click(body)
            await("loaded timeline and consumed jump") {
                val s = model.uiState.value
                s.activeSessionId == "scale-1" && s.activeSession?.hasLoadedMessages == true &&
                    !s.activeSessionLoading && !s.activeSessionLoadFailed && s.activeTimeline?.sessionId == "scale-1" &&
                    s.pendingJumpToken > before && s.pendingJumpMessageId == null
            }
            val consumedMs = clock - jump
            frames.mark("jumpVisibility")
            val session = checkNotNull(model.uiState.value.activeSession)
            assertEquals("scale-1", session.id)
            assertEquals(rounds * 2, session.messages.size)
            assertEquals(target, session.messages.last().id)
            assertTrue(session.messages.last().content.contains("$BODY 记录1"))
            if (!wide) await("closed drawer") {
                find { searchField(it) && it.text?.contains(BODY) == true } == null
            }
            if (!wide && args.getString("imeProbe") == "true") checkComposer(activity)
            visible("target answer in timeline") {
                !it.isEditable && it.text?.contains("$BODY 记录1") == true &&
                    (!wide || it.bounds().centerX() > screen.widthPixels * 0.35f)
            }
            val visibleMs = clock - jump
            frames.mark("teardown")
            assertEquals(size, model.uiState.value.sessionCount)
            val memory = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }
            report("stage=uiJump target=$target messages=" + session.messages.size +
                " consumedMs=$consumedMs visibleMs=$visibleMs pssKiB=" + memory.totalPss)
            frames.samplePressure()
        } catch (failure: Throwable) {
            if (attached) probe.finish(completed = false)
            reportWindowFailure(activity)
            throw failure
        } finally {
            runner.runOnMainSync {
                try {
                    if (attached) {
                        probe.detach()
                        frames.detach(activity.window)
                    }
                } finally {
                    activity.finish()
                }
            }
            if (attached) {
                report(frames.summary())
                if (scroll) frames.reportPhases(::report)
            }
        }
        if (scroll) {
            frames.requireSamples("scrollOlder")
            frames.requireSamples("scrollNewer")
        }
        // Later iterations are warm process reopens. Finish any prior Activity and
        // ViewModel before starting a new one and collecting an independent window.
        if (awaitFinish) await("prior activity destruction") { activity.isDestroyed }
    }
}
