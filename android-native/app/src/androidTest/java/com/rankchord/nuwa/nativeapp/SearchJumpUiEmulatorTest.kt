package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.app.UiAutomation
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Bundle
import android.os.Debug
import android.os.SystemClock
import android.util.Log
import android.view.InputDevice
import android.view.MotionEvent
import android.view.accessibility.AccessibilityNodeInfo
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.HistoryCleanup
import com.rankchord.nuwa.nativeapp.data.HistoryStorage
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import java.util.UUID
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.After
import org.junit.Assume.assumeTrue
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.FileOutputStream

/**
 * 侧边栏全文检索 -> 点击结果 -> 时间线精确段落居中跳转与折叠思考块自动展开真机 UI 测试。
 *
 * - **模块职责**：在离线 `com.rankchord.nuwa.scalelab` 真实 UI 环境中预置 100 轮（或参数化 678 / 1,000 / 2,000 轮）含思考过程与 6~8 段长回复的修仙连载会话，启动 [MainActivity] 并通过 `UiAutomation` 真实手势与软键盘输入验证：
 *   1. 快速向上连滑（Fling）与点击顶部“上滑或点击加载更早记录”胶囊均可平滑跨越 40 条初始尾窗口边界向上扩容至第 1 章（回归防护 `MutationInterruptedException` 死锁）；
 *   2. 搜索窗口外早期轮次（第 12 轮第 6 段）、会话内近期轮次（倒数第 3 轮第 5 段）以及仅存在于折叠思考块内的关键词（`"上古剑阵"`），点击命中后均精确将目标段落滚动至屏幕视觉中心（高度比 `0.25..0.72`），自动展开思考块且不被拉回底部，并在 100 轮模式下保存闪烁期与稳定期 PNG 截图供视觉审查。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；使用 [HistoryStorage] 写入临时置顶会话并在 `@After` 中通过 `HistoryCleanup.recover` 完整擦除。
 * - **核心约束**：侧边栏搜索摘要严禁显示冗余轮次角标（如 `"第12轮"`）；超百轮压测模式自动跳过全屏位图截图分配以免干扰受限堆内存测量。
 */
@RunWith(AndroidJUnit4::class)
class SearchJumpUiEmulatorTest {

    private val tag = "SearchJumpUiTest"
    private val novelId = UUID.randomUUID().toString()
    private val otherId = UUID.randomUUID().toString()
    private lateinit var storage: HistoryStorage
    private val rounds = (InstrumentationRegistry.getArguments().getString("novelRounds") ?: "100")
        .toInt().also { require(it in setOf(100, 678, 1000, 2000)) }
    private val lateRound = rounds - 2

    /** 记录长篇连载构造、主库提交、FTS 索引与各跳转阶段的内存及耗时指标。 */
    private fun record(step: String, started: Long, bytes: Long = 0L) {
        val runtime = Runtime.getRuntime()
        val mark = "NW_SCALE stage=novel step=$step rounds=$rounds messages=${rounds * 2} bytes=$bytes " +
            "ms=${SystemClock.elapsedRealtime() - started} maxHeapMiB=${runtime.maxMemory() / 1048576} " +
            "heapKiB=${(runtime.totalMemory() - runtime.freeMemory()) / 1024} pssKiB=${Debug.getPss()}"
        Log.i("NuwaScale", mark)
        println(mark)
    }

    /** 生成普通轮次章节正文（超百轮模式下扩展为 400 字多段文本以模拟真实长篇体积）。 */
    private fun chapter(r: Int): String {
        val line = "第${r}章正文：青石长街细雨蒙蒙，主角沿着古道继续前行，沿途整理线索并推进主线剧情。"
        if (rounds == 100) return line
        return buildString(400) {
            while (length < 400) {
                append(line)
                append(" 行程标记 $r-$length。\n\n")
            }
            setLength(400)
        }
    }

    /** 在 `scalelab` 隔离存储中预置带多段正文与思考块的连载会话及对照会话，并同步建立全文索引。 */
    @Before
    fun setUp() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as Application
        assumeTrue(ctx.packageName == "com.rankchord.nuwa.scalelab")
        check(ctx.checkSelfPermission(android.Manifest.permission.INTERNET) == android.content.pm.PackageManager.PERMISSION_DENIED)
        storage = HistoryStorage.get(ctx)

        // Ensure onboarding is skipped cleanly and light/modern mode is active
        val prefs = SettingsPrefs(ctx)
        val settings = prefs.load().copy(apiKey = "test-emulator-ui-key", alwaysExpandThinking = false)
        prefs.save(settings)

        prefs.setLegacyWebViewMigrated(true)
        prefs.setLegacyWebViewOriginMigrated(true)
        runBlocking {
            val started = SystemClock.elapsedRealtime()
            val baseTs = System.currentTimeMillis() - maxOf(3_600_000L, rounds * 2_000L + 2_000L)
            val novelMsgs = ArrayList<ChatMessage>(rounds * 2)
            var prev: String? = null
            for (r in 1..rounds) {
                val uId = "u-novel-$r"
                val aId = "a-novel-$r"
                val isTarget12 = (r == 12)
                val isLateTarget = (r == lateRound)
                val reasoning = when {
                    isTarget12 -> "需要仔细构思第十二章的叙事节奏。\n\n先写青云宗禁地的风声，再让神秘玉佩触发上古剑阵，最后留下悬念。"
                    isLateTarget -> "检查第${lateRound}章结尾伏笔，确认星海秘境入口的坐标描写前后连贯。"
                    else -> "构思第${r}章剧情推进。"
                }
                val answer = when {
                    isTarget12 -> listOf(
                        "第一段开场：夜色如墨，青云宗主殿内外灯火通明，长老们依次落座，神色凝重地望向殿中青年。",
                        "第二段铺垫：山谷间寒风呼啸，远处的古钟连响三声，预示着百年一度的宗门大比即将揭开序幕。",
                        "第三段冲突：二长老冷哼一声，挥袖震碎案前茶盏，质疑林辰区区筑基初期如何能承接太上长老的遗命。",
                        "第四段对峙：大殿两侧的弟子纷纷低声议论，气氛瞬间紧绷到极点，连空气都仿佛凝固了一般。",
                        "第五段转折：林辰不慌不忙向前迈出三步，目光扫过在场众人，嘴角浮现出一抹从容淡定的笑意。",
                        "第六段核心伏笔：林辰在祭坛深处缓缓取出太古龙血玉佩，整座大殿顿时金光冲天，沉睡千年的禁制轰然开启。",
                        "第七段震慑：金光化作九条虚影盘旋在大殿穹顶之上，二长老脸色骤变，踉跄着向后退了整整三步。",
                        "第八段收尾：宗主缓缓起身拱手行礼，宣布自今日起青云宗一切典籍与秘境皆向林辰敞开。",
                    ).joinToString("\n\n")
                    isLateTarget -> listOf(
                        "第${lateRound}章第一段：星舰穿过小行星带，舰桥警报声逐渐平息。",
                        "第${lateRound}章第二段：导航员重新校准引力透镜参数，屏幕浮现淡蓝色星图。",
                        "第${lateRound}章第三段：船长翻阅旧纪元日志，比对三年前失踪舰队的最后轨迹。",
                        "第${lateRound}章第四段：舱外粒子流骤然增强，护盾能量读数跌至七成。",
                        "第${lateRound}章第五段：星海量子信标在深空发出微弱脉冲，照亮了隐藏在星云后的未知航道。",
                        "第${lateRound}章第六段：全体船员系好安全带，准备启动折跃引擎。",
                    ).joinToString("\n\n")
                    else -> chapter(r)
                }
                novelMsgs.add(
                    ChatMessage(
                        id = uId,
                        parentId = prev,
                        selectedChildId = aId,
                        role = "user",
                        content = "请继续写第${r}章",
                        status = ReplyStatus.DONE,
                        createdAt = baseTs + r * 2000L,
                    )
                )
                novelMsgs.add(
                    ChatMessage(
                        id = aId,
                        parentId = uId,
                        selectedChildId = if (r == rounds) null else "u-novel-${r + 1}",
                        role = "assistant",
                        content = answer,
                        reasoning = reasoning,
                        thinkingSeconds = 4.2,
                        blocks = listOf(
                            ReplyBlock.Thinking(id = "th-$r", text = reasoning, elapsedSeconds = 4.2),
                            ReplyBlock.Text(id = "tx-$r", text = answer),
                        ),
                        status = ReplyStatus.DONE,
                        createdAt = baseTs + r * 2000L + 1000L,
                    )
                )
                prev = aId
            }

            val novelSession = ChatSession(
                id = novelId,
                title = "青云修仙连载",
                // The disposable lab may already contain 300k sessions and 17 pins.
                // Keep the synthetic tail test directly selectable without deleting them.
                isPinned = true,
                pinnedAt = System.currentTimeMillis(),
                rootMessageId = "u-novel-1",
                messages = novelMsgs,
                createdAt = baseTs,
                updatedAt = baseTs + maxOf(250_000L, rounds * 2_000L + 1000L),
            )

            val otherSession = ChatSession(
                id = otherId,
                title = "日常随手记",
                rootMessageId = "u-other-1",
                messages = listOf(
                    ChatMessage(
                        id = "u-other-1",
                        parentId = null,
                        selectedChildId = "a-other-1",
                        role = "user",
                        content = "今天天气真好",
                        status = ReplyStatus.DONE,
                        createdAt = baseTs + 400_000L,
                    ),
                    ChatMessage(
                        id = "a-other-1",
                        parentId = "u-other-1",
                        selectedChildId = null,
                        role = "assistant",
                        content = "是的，适合出门散步和整理笔记。",
                        blocks = listOf(ReplyBlock.Text(id = "tx-o1", text = "是的，适合出门散步和整理笔记。")),
                        status = ReplyStatus.DONE,
                        createdAt = baseTs + 401_000L,
                    ),
                ),
                createdAt = baseTs + 400_000L,
                updatedAt = baseTs + 500_000L,
            )

            val sessions = listOf(novelSession, otherSession)
            record("constructed", started)
            val saveStart = SystemClock.elapsedRealtime()
            val tickets = storage.persistence.runSerializedMutation {
                storage.db.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
                storage.db.searchJournal.tickets(sessions.map { it.id })
            }
            val bytes = storage.db.readableDatabase.compileStatement(
                "SELECT length(CAST(payload_json AS BLOB)) FROM sessions WHERE id = ?"
            ).use {
                it.bindString(1, novelId)
                it.simpleQueryForLong()
            }
            check(bytes > 0)
            record("committed", saveStart, bytes)
            val indexStart = SystemClock.elapsedRealtime()
            withContext(storage.searchWriter) {
                storage.indexer.indexCommitted(sessions, tickets, storage.searchIndex.writeGeneration)
            }
            record("indexed", indexStart)
        }
    }

    /** 从主库、持久化协调器与二级索引库中彻底清除本轮测试插入的两条临时会话。 */
    @After
    fun tearDown() {
        if (!::storage.isInitialized) return
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext
        val ids = setOf(novelId, otherId)
        runBlocking {
            storage.persistence.runSerializedMutation {
                storage.db.deleteSessions(ids)
                storage.persistence.markDeleted(ids)
                HistoryCleanup.recover(storage.db, storage.knowledgeDb, AttachmentStore(ctx), storage.searchIndex)
            }
        }
    }

    /** 在启动 UI 前校验刚落盘的连载会话首尾章节、第 12 轮思考文本及末段锚点均已无损解码。 */
    private fun verifySavedChapter() {
        val stored = checkNotNull(storage.db.loadSession(novelId))
        check(stored.messages.size == rounds * 2)
        check(stored.messages.first().id == "u-novel-1")
        check(stored.messages.last().id == "a-novel-$rounds")
        check(stored.messages.last().content == chapter(rounds))
        check(stored.messages[23].reasoning.orEmpty().contains("上古剑阵"))
        check(stored.messages[lateRound * 2 - 1].content.contains("星海量子信标"))
    }

    /** 在 100 轮基准模式下截取当前屏幕快照并保存为外部文件目录中的 PNG，供人工或流水线核验高亮闪烁效果。 */
    private fun saveScreenshot(ui: UiAutomation, fileName: String) {
        if (rounds > 100) return // Keep full-display bitmap allocations out of the constrained runs.
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val dir = ctx.getExternalFilesDir(null) ?: ctx.cacheDir
        val outFile = File(dir, fileName)
        val bmp = ui.takeScreenshot()
        assertNotNull("takeScreenshot() returned null for $fileName", bmp)
        FileOutputStream(outFile).use { fos ->
            bmp!!.compress(Bitmap.CompressFormat.PNG, 100, fos)
        }
        bmp!!.recycle()
        Log.i(tag, "SAVED_SCREENSHOT: ${outFile.absolutePath}")
    }

    /** 递归收集无障碍节点子树中的所有节点。 */
    private fun collectNodes(root: AccessibilityNodeInfo?, out: MutableList<AccessibilityNodeInfo>) {
        if (root == null) return
        out.add(root)
        for (i in 0 until root.childCount) {
            collectNodes(root.getChild(i), out)
        }
    }

    /** 清空（API 34+）并刷新当前活动窗口无障碍根节点。 */
    private fun freshRoot(ui: UiAutomation): AccessibilityNodeInfo? {
        if (android.os.Build.VERSION.SDK_INT >= 34) {
            runCatching { ui.clearCache() }
        }
        return ui.rootInActiveWindow?.also { runCatching { it.refresh() } }
    }

    /** 在指定超时毫秒内轮询无障碍树直至找到首个满足谓词的节点。 */
    private fun findNode(
        ui: UiAutomation,
        timeoutMs: Long = 8_000L,
        predicate: (AccessibilityNodeInfo) -> Boolean,
    ): AccessibilityNodeInfo? {
        val deadline = SystemClock.uptimeMillis() + timeoutMs
        while (SystemClock.uptimeMillis() < deadline) {
            val root = freshRoot(ui)
            if (root != null) {
                val all = ArrayList<AccessibilityNodeInfo>(128)
                collectNodes(root, all)
                val match = all.firstOrNull(predicate)
                if (match != null) return match
            }
            SystemClock.sleep(150)
        }
        return null
    }

    /** 导出当前屏幕可视高度范围内所有非空文本或无障碍描述节点及其屏幕矩形坐标。 */
    private fun dumpVisibleTexts(ui: UiAutomation): List<Pair<String, Rect>> {
        val root = freshRoot(ui) ?: return emptyList()
        val all = ArrayList<AccessibilityNodeInfo>(128)
        collectNodes(root, all)
        val dm = InstrumentationRegistry.getInstrumentation().targetContext.resources.displayMetrics
        val out = ArrayList<Pair<String, Rect>>()
        for (n in all) {
            val txt = n.text?.toString()?.takeIf { it.isNotBlank() }
                ?: n.contentDescription?.toString()?.takeIf { it.isNotBlank() }
                ?: continue
            val r = Rect()
            n.getBoundsInScreen(r)
            if (r.width() > 0 && r.height() > 0 && r.bottom > 0 && r.top < dm.heightPixels) {
                out.add(txt to r)
            }
        }
        return out
    }

    /** 向给定屏幕矩形中心点注入真实的按下与抬起触摸事件。 */
    private fun tapBoundsCenter(ui: UiAutomation, rect: Rect) {
        val cx = rect.exactCenterX()
        val cy = rect.exactCenterY()
        val downTime = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, cx, cy, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val up = MotionEvent.obtain(downTime, downTime + 45, MotionEvent.ACTION_UP, cx, cy, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        ui.injectInputEvent(down, true)
        SystemClock.sleep(45)
        ui.injectInputEvent(up, true)
        down.recycle()
        up.recycle()
    }

    private fun isWideTabletViewport(): Boolean {
        val dm = InstrumentationRegistry.getInstrumentation().targetContext.resources.displayMetrics
        return (dm.widthPixels / dm.density) >= 680f
    }

    private fun findTopSearchBox(ui: UiAutomation, timeoutMs: Long): AccessibilityNodeInfo? =
        findNode(ui, timeoutMs) { n ->
            if (!n.isEditable || !n.isVisibleToUser) return@findNode false
            val rect = Rect()
            n.getBoundsInScreen(rect)
            rect.width() > 0 && rect.height() > 0 && rect.top in 0..420
        }

    /** 确保侧边栏抽屉处于展开状态（宽屏平板常驻双栏已打开时直接复用，绝不误点收起），并断言顶部可编辑搜索框可见。 */
    private fun openDrawer(ui: UiAutomation) {
        if (findTopSearchBox(ui, 900L) != null) return
        val menuNode = findNode(ui, 8_000L) { n ->
            val cd = n.contentDescription?.toString().orEmpty()
            cd.contains("边栏") || cd.contains("sidebar", ignoreCase = true)
        }
        if (menuNode == null) {
            saveScreenshot(ui, "jump_verify_0_failed_open.png")
            val vis = dumpVisibleTexts(ui).joinToString(" | ") { "${it.first}@${it.second}" }
            Log.e(tag, "FAILED_OPEN_DRAWER_VISIBLE: $vis")
        }
        assertNotNull("Could not find sidebar drawer toggle button", menuNode)
        val r = Rect()
        menuNode!!.getBoundsInScreen(r)
        tapBoundsCenter(ui, r)
        val searchBox = findTopSearchBox(ui, 6_000L)
        assertNotNull("Drawer did not open (top search EditText not found)", searchBox)
    }

    /** 点击聚焦侧边栏搜索框唤起软键盘、填入查询词、校验摘要片段存在且不含禁用轮次角标，点击命中后等待抽屉关闭及目标段落落位（可选截取闪烁峰值与消退后截图）。 */
    private fun searchAndSelectHit(
        ui: UiAutomation,
        query: String,
        expectedSnippetText: String,
        forbiddenRoundLabel: String,
        drawerShotName: String,
        midBlinkShotName: String? = null,
    ) {
        val searchBox = findNode(ui, 6_000L) { n ->
            if (!n.isEditable) return@findNode false
            val rect = Rect()
            n.getBoundsInScreen(rect)
            rect.top in 0..420
        }
        assertNotNull("Top sidebar search EditText not found", searchBox)
        val sbRect = Rect()
        searchBox!!.getBoundsInScreen(sbRect)
        // Tap search box to focus & open real soft keyboard (IME) just like a real user!
        tapBoundsCenter(ui, sbRect)
        SystemClock.sleep(450)

        val refreshedBox = findNode(ui, 4_000L) { n ->
            if (!n.isEditable) return@findNode false
            val rect = Rect()
            n.getBoundsInScreen(rect)
            rect.top in 0..420
        } ?: searchBox
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, query)
        }
        refreshedBox.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        SystemClock.sleep(700)

        val hitNode = findNode(ui, 8_000L) { n ->
            val t = n.text?.toString().orEmpty()
            val r = Rect()
            n.getBoundsInScreen(r)
            t.contains(expectedSnippetText) && r.top > 280
        }
        val drawerVisible = dumpVisibleTexts(ui)
        if (hitNode == null) {
            Log.e(tag, "FAILED to find hit '$expectedSnippetText'. Visible: " + drawerVisible.joinToString(" | ") { "${it.first}@${it.second}" })
        }
        assertNotNull("Expected search hit containing '$expectedSnippetText' for query '$query'", hitNode)
        assertFalse(
            "Sidebar search snippet must NOT show round badge '$forbiddenRoundLabel'!",
            drawerVisible.any { it.first.contains(forbiddenRoundLabel) },
        )
        saveScreenshot(ui, drawerShotName)

        val hitRect = Rect()
        hitNode!!.getBoundsInScreen(hitRect)
        tapBoundsCenter(ui, hitRect)
        val isWideTablet = isWideTabletViewport()
        val mainPaneMinLeft = if (isWideTablet) sbRect.right else 0
        // Wait until the drawer closes on compact phones (permanent sidebar stays open on >= 680dp tablets) AND the jumped paragraph lands in the chat pane
        val waitDeadline = SystemClock.uptimeMillis() + 4_500L
        while (SystemClock.uptimeMillis() < waitDeadline) {
            val nowTexts = dumpVisibleTexts(ui)
            val drawerStillOpen = nowTexts.any { it.first == "清空搜索" || it.first == "设置" }
            if ((isWideTablet || !drawerStillOpen) &&
                nowTexts.any { it.first.contains(expectedSnippetText) && it.second.top > 250 && it.second.left >= mainPaneMinLeft }
            ) {
                break
            }
            SystemClock.sleep(40)
        }
        if (midBlinkShotName != null) {
            // Capture during Blink #1/#2 peak right after drawer settles & paragraph lands
            SystemClock.sleep(320)
            saveScreenshot(ui, midBlinkShotName)
            // Wait well past Blink #3 end (~1.6s total) so settled shot proves clean fade-out to alpha 0!
            SystemClock.sleep(2_000)
        } else {
            SystemClock.sleep(2_300)
        }
    }

    /** 断言包含目标关键词的可见段落垂直中心点落在屏幕高度的 `0.25..0.72` 视觉居中区间内。 */
    private fun assertVisuallyCentered(caseName: String, visible: List<Pair<String, Rect>>, needle: String) {
        val dm = InstrumentationRegistry.getInstrumentation().targetContext.resources.displayMetrics
        val hit = visible.firstOrNull { it.first.contains(needle) }
        assertNotNull("$caseName: matched paragraph '$needle' MUST be visible on screen!", hit)
        val rect = hit!!.second
        val midY = (rect.top + rect.bottom) / 2f
        val ratio = midY / dm.heightPixels.toFloat()
        Log.i(tag, "$caseName CENTER_CHECK: '$needle' rect=$rect midY=$midY screenH=${dm.heightPixels} ratio=${"%.3f".format(ratio)}")
        assertTrue(
            "$caseName: paragraph '$needle' should land near visual center (0.25..0.72 of screen), got ratio=${"%.3f".format(ratio)} rect=$rect",
            ratio in 0.25f..0.72f,
        )
    }

    /** 在屏幕指定 X 坐标上按给定步数与步间延迟注入平滑垂直滑动手势。 */
    private fun dragScreen(
        ui: UiAutomation,
        x: Float,
        startY: Float,
        endY: Float,
        steps: Int = 12,
        stepDelayMs: Long = 14L,
    ) {
        val downTime = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, x, startY, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        ui.injectInputEvent(down, true)
        down.recycle()
        for (i in 1..steps) {
            SystemClock.sleep(stepDelayMs)
            val frac = i.toFloat() / steps.toFloat()
            val cy = startY + (endY - startY) * frac
            val evTime = SystemClock.uptimeMillis()
            val move = MotionEvent.obtain(downTime, evTime, MotionEvent.ACTION_MOVE, x, cy, 0).apply {
                source = InputDevice.SOURCE_TOUCHSCREEN
            }
            ui.injectInputEvent(move, true)
            move.recycle()
        }
        SystemClock.sleep(stepDelayMs)
        val upTime = SystemClock.uptimeMillis()
        val up = MotionEvent.obtain(downTime, upTime, MotionEvent.ACTION_UP, x, endY, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        ui.injectInputEvent(up, true)
        up.recycle()
    }

    /** 从当前屏幕可见文本列表中提取出现的最小章节号（`第N章`）。 */
    private fun extractMinChapterVisible(visible: List<Pair<String, Rect>>): Int? {
        val regex = Regex("第(\\d+)章")
        var minChap: Int? = null
        for ((txt, _) in visible) {
            regex.findAll(txt).forEach { m ->
                val n = m.groupValues[1].toIntOrNull() ?: return@forEach
                if (minChap == null || n < minChap!!) minChap = n
            }
        }
        return minChap
    }

    /** 从顶部“加载更早...还有 N 条”提示胶囊中解析剩余未展开的历史消息条数。 */
    private fun extractEarlierRemaining(visible: List<Pair<String, Rect>>): Int? {
        val regex = Regex("还有\\s*(\\d+)\\s*条")
        for ((txt, _) in visible) {
            if (txt.contains("加载更早")) {
                val n = regex.find(txt)?.groupValues?.get(1)?.toIntOrNull()
                if (n != null) return n
            }
        }
        return null
    }

    /** 验证在 100 轮长对话中通过快速连续下滑（向上翻历史）与点击“加载更早”胶囊均能正常跨越 40 条窗口边界直至回溯到第 1 章。 */
    @Test
    fun realUi_loadEarlierHistoryWorksByFastSwipeAndByTap() {
        val inst = InstrumentationRegistry.getInstrumentation()
        val ctx = inst.targetContext
        val ui = inst.uiAutomation
        val dm = ctx.resources.displayMetrics
        val midX = if (isWideTabletViewport()) dm.widthPixels * 0.68f else dm.widthPixels * 0.5f

        val launchIntent = Intent(ctx, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        }
        val activity = inst.startActivitySync(launchIntent)
        assertNotNull(activity)
        SystemClock.sleep(1_400)

        try {
            // Open the 100-round session (200 msgs -> initial tail window renders Rounds #81..#100, hiddenBefore=160)
            openDrawer(ui)
            val sessionNode = findNode(ui, 8_000L) { n ->
                val t = n.text?.toString().orEmpty()
                val r = Rect()
                n.getBoundsInScreen(r)
                t == "青云修仙连载" && n.isVisibleToUser && !r.isEmpty
            }
            assertNotNull("Expected '青云修仙连载' in sidebar", sessionNode)
            val sr = Rect()
            sessionNode!!.getBoundsInScreen(sr)
            tapBoundsCenter(ui, sr)
            SystemClock.sleep(1_500)

            // 1. Rapidly fling upward (finger dragging down) through Rounds #100 -> #81 -> #60 to stress-test auto-expand!
            // Before our fix, `scrollToItem` threw MutationInterruptedException on active fling and permanently deadlocked isExpandingHistory!
            var minChapterReached = 100
            var pillTappedAndVerified = false
            for (swipe in 1..28) {
                val vis = dumpVisibleTexts(ui)
                val minNow = extractMinChapterVisible(vis)
                if (minNow != null && minNow < minChapterReached) {
                    minChapterReached = minNow
                }
                // If the "上滑或点击加载更早记录" pill is visible on screen, explicitly test TAPPING it!
                val pillPair = vis.firstOrNull { it.first.contains("加载更早") }
                if (pillPair != null && !pillTappedAndVerified) {
                    val beforeRem = extractEarlierRemaining(vis) ?: -1
                    Log.i(tag, "LOAD_EARLIER_PILL_FOUND swipe=$swipe text='${pillPair.first}' rect=${pillPair.second} beforeRem=$beforeRem")
                    saveScreenshot(ui, "load_earlier_1_before_tap.png")
                    tapBoundsCenter(ui, pillPair.second)
                    SystemClock.sleep(600)
                    val afterVis = dumpVisibleTexts(ui)
                    val afterRem = extractEarlierRemaining(afterVis) ?: 0
                    val afterMin = extractMinChapterVisible(afterVis) ?: 999
                    Log.i(tag, "LOAD_EARLIER_AFTER_TAP beforeRem=$beforeRem afterRem=$afterRem afterMin=$afterMin")
                    saveScreenshot(ui, "load_earlier_2_after_tap.png")
                    assertTrue(
                        "Tapping '上滑或点击加载更早记录' MUST reduce remaining count (before=$beforeRem, after=$afterRem)",
                        beforeRem < 0 || afterRem < beforeRem,
                    )
                    pillTappedAndVerified = true
                    if (afterMin < minChapterReached) minChapterReached = afterMin
                }
                if (minChapterReached <= 55) break
                // Fast fling downward (scrolling UP into earlier history)
                dragScreen(ui, midX, dm.heightPixels * 0.28f, dm.heightPixels * 0.82f, steps = 8, stepDelayMs = 10L)
                SystemClock.sleep(220)
            }
            Log.i(tag, "LOAD_EARLIER_SWIPE_RESULT minChapterReached=$minChapterReached pillTapped=$pillTappedAndVerified")
            saveScreenshot(ui, "load_earlier_3_after_flings.png")
            assertTrue(
                "Swiping up through 100-round chat MUST cross the 40-msg window boundary (Round #80) into earlier chapters! minChapterReached=$minChapterReached",
                minChapterReached <= 75,
            )

            // 2. Also jump via search to Round #12 (centered window has hiddenBefore=3) and verify swiping/tapping reaches Round #1!
            openDrawer(ui)
            searchAndSelectHit(
                ui = ui,
                query = "太古龙血玉佩",
                expectedSnippetText = "太古龙血玉佩",
                forbiddenRoundLabel = "第12轮",
                drawerShotName = "load_earlier_4_drawer_r12.png",
                midBlinkShotName = null,
            )
            var reachedChapter1 = false
            for (swipe in 1..20) {
                val vis = dumpVisibleTexts(ui)
                if (vis.any { it.first.contains("第1章") || it.first.contains("请继续写第1章") }) {
                    reachedChapter1 = true
                    break
                }
                val pillPair = vis.firstOrNull { it.first.contains("加载更早") }
                if (pillPair != null) {
                    Log.i(tag, "LOAD_EARLIER_R12_TAP_PILL text='${pillPair.first}' rect=${pillPair.second}")
                    saveScreenshot(ui, "load_earlier_5_r12_pill.png")
                    tapBoundsCenter(ui, pillPair.second)
                    SystemClock.sleep(600)
                    val afterTapVis = dumpVisibleTexts(ui)
                    if (afterTapVis.any { it.first.contains("第1章") || it.first.contains("请继续写第1章") }) {
                        reachedChapter1 = true
                        break
                    }
                }
                dragScreen(ui, midX, dm.heightPixels * 0.28f, dm.heightPixels * 0.82f, steps = 10, stepDelayMs = 12L)
                SystemClock.sleep(240)
            }
            saveScreenshot(ui, "load_earlier_6_reached_ch1.png")
            assertTrue("Scrolling/tapping earlier history from Round #12 MUST load all the way to Round #1!", reachedChapter1)
        } finally {
            inst.runOnMainSync { activity.finish() }
        }
    }

    /** 验证从侧边栏搜索跳转至窗口外早期段落、同会话近期段落及折叠思考块内关键词时，目标段落均精确居中呈现且思考块自动展开。 */
    @Test
    fun realUi_searchJumpLandsOnExactParagraphAndAutoExpandsThoughtWithoutBlueBox() {
        val readStart = SystemClock.elapsedRealtime()
        verifySavedChapter()
        record("decoded", readStart)
        val inst = InstrumentationRegistry.getInstrumentation()
        val ctx = inst.targetContext
        val ui = inst.uiAutomation

        val launchIntent = Intent(ctx, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        }
        val activity = inst.startActivitySync(launchIntent)
        assertNotNull(activity)
        SystemClock.sleep(1_400)

        try {
            val early = SystemClock.elapsedRealtime()
            // === CASE 1: Jump from sidebar search to Round #12 (far outside 40-msg tail window) -> Paragraph #6 ===
            openDrawer(ui)
            searchAndSelectHit(
                ui = ui,
                query = "太古龙血玉佩",
                expectedSnippetText = "太古龙血玉佩",
                forbiddenRoundLabel = "第12轮",
                drawerShotName = "jump_center_1_drawer.png",
                midBlinkShotName = "jump_center_2a_midblink.png",
            )
            saveScreenshot(ui, "jump_center_2b_settled.png")

            val visibleAfterJump1 = dumpVisibleTexts(ui)
            Log.i(tag, "CASE1_VISIBLE: " + visibleAfterJump1.joinToString(" | ") { "${it.first.take(36)}@${it.second.top}..${it.second.bottom}" })
            assertVisuallyCentered("CASE1", visibleAfterJump1, "太古龙血玉佩")
            assertFalse(
                "Should NOT be yanked back to the last round!",
                visibleAfterJump1.any { it.first.contains("第${rounds}章") },
            )

            record("early", early)
            val late = SystemClock.elapsedRealtime()
            // Jump within the same session to the fifth paragraph two rounds before the end.
            openDrawer(ui)
            searchAndSelectHit(
                ui = ui,
                query = "星海量子信标",
                expectedSnippetText = "星海量子信标",
                forbiddenRoundLabel = "第${lateRound}轮",
                drawerShotName = "jump_center_3_drawer_r98.png",
                midBlinkShotName = "jump_center_4a_r98_midblink.png",
            )
            saveScreenshot(ui, "jump_center_4b_r98_settled.png")

            val visibleAfterJump2 = dumpVisibleTexts(ui)
            Log.i(tag, "CASE2_VISIBLE: " + visibleAfterJump2.joinToString(" | ") { "${it.first.take(36)}@${it.second.top}..${it.second.bottom}" })
            assertVisuallyCentered("CASE2", visibleAfterJump2, "星海量子信标")

            record("late", late)
            val thought = SystemClock.elapsedRealtime()
            // === CASE 3: Search keyword that lives ONLY inside collapsed Thinking of Round #12 ===
            openDrawer(ui)
            searchAndSelectHit(
                ui = ui,
                query = "上古剑阵",
                expectedSnippetText = "上古剑阵",
                forbiddenRoundLabel = "第12轮",
                drawerShotName = "jump_center_5_drawer_thought.png",
                midBlinkShotName = "jump_center_6a_thought_midblink.png",
            )
            saveScreenshot(ui, "jump_center_6b_thought_settled.png")

            val visibleAfterJump3 = dumpVisibleTexts(ui)
            Log.i(tag, "CASE3_VISIBLE: " + visibleAfterJump3.joinToString(" | ") { "${it.first.take(36)}@${it.second.top}..${it.second.bottom}" })
            assertVisuallyCentered("CASE3", visibleAfterJump3, "上古剑阵")
            record("thought", thought)
        } finally {
            inst.runOnMainSync { activity.finish() }
        }
    }
}
