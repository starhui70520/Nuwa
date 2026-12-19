package com.rankchord.nuwa.nativeapp

import android.content.Intent
import android.os.Debug
import android.os.SystemClock
import android.util.Log
import android.view.InputDevice
import android.view.MotionEvent
import android.view.WindowManager
import androidx.activity.compose.setContent
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.service.ContextStats
import com.rankchord.nuwa.nativeapp.ui.screens.ChatHistoryWindowRange
import com.rankchord.nuwa.nativeapp.ui.screens.ChatHistoryWindowState
import com.rankchord.nuwa.nativeapp.ui.screens.ChatTimelinePane
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaNativeTheme
import com.rankchord.nuwa.nativeapp.viewmodel.ActiveTimeline
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 对话时间线滑动窗口（[ChatHistoryWindowState] + [ChatTimelinePane]）有界消息投影与流式追尾跳转真机测试。
 *
 * - **模块职责**：直接在真实 `MainActivity` Compose 宿主中挂载 [ChatTimelinePane]，无需模拟上千次慢速手指滑动即可精确将 `LazyListState` 推至每一页窗口边界：
 *   1. 验证流式回复生成期间（`stream = true`）用户手动上滑脱离底部追尾（disengage bottom follower）并滚到顶后，触发指向末尾流式消息的程序化跳转（`pendingJumpMessageId = "tm23"`）无需等待下一帧流式事件即可精确落回底部流式页脚；
 *   2. 验证 140 至 2,000 轮（最多 4,000 条消息）超长对话从默认尾部 40 条窗口逐页向历史顶部回溯至 `u_tm0`，再逐页向底部推进至 `af_tm(total-1)` 的全过程中，视觉锚点不丢失且单次投影到 Compose 树的消息数始终严格受控（`<= 120` 条）。
 * - **调用链与依赖**：在 `com.rankchord.nuwa.scalelab` 中独立运行，或由 [LargeHistoryDeviceTest] 在 `verifyTimeline=true`（2,000 轮 = 4,000 条消息）时调用。
 * - **核心约束**：构造纯内存 `ActiveTimeline` 渲染，不读取也不修改磁盘上的任何已有会话。
 */
@RunWith(AndroidJUnit4::class)
class TimelinePagingDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val args = InstrumentationRegistry.getArguments()
    private val list = LazyListState()
    private val jump = mutableStateOf<String?>(null)
    private lateinit var window: ChatHistoryWindowState
    private lateinit var scope: CoroutineScope
    private var totalMessages = 0
    /** 格式化当前 `LazyListState` 与滑动窗口的隐藏边界、可见首尾键及跳转状态供超时断言诊断。 */
    private fun details(): String {
        val layout = list.layoutInfo
        val r = range(totalMessages)
        val first = layout.visibleItemsInfo.firstOrNull()
        val last = layout.visibleItemsInfo.lastOrNull()
        return "before=${r.hiddenBefore} after=${r.hiddenAfter} rows=${layout.totalItemsCount} " +
            "first=${first?.key} last=${last?.key} waiting=${window.isProgrammaticJumping}"
    }

    private val clock get() = SystemClock.elapsedRealtime()

    /** 在主线程轮询检查 Compose 列表布局状态，20 秒超时则附带窗口详情抛出 `AssertionError`。 */
    private fun await(label: String, check: () -> Boolean) {
        val deadline = clock + 20_000
        do {
            var ok = false
            runner.runOnMainSync { ok = check() }
            if (ok) return
            SystemClock.sleep(25)
        } while (clock < deadline)
        throw AssertionError("Timeline never reached $label ${details()}")
    }

    /** 启动 `MainActivity` 并挂载包含 `rounds * 2` 条四段式长消息的真实 [ChatTimelinePane] 组合树，待初始尾部落位后执行测试闭包。 */
    private fun display(rounds: Int, stream: Boolean, exercise: () -> Unit) {
        totalMessages = rounds * 2 - if (stream) 1 else 0
        val app = runner.targetContext
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")
        val intent = Intent(app, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK,
        )
        val activity = runner.startActivitySync(intent) as MainActivity
        try {
            val messages = List(rounds * 2) { i ->
                val assistant = i % 2 == 1
                val text = if (assistant) (1..4).joinToString("\n\n") { part ->
                    "段落$i/$part " + "夜间古桥旁传来回声。".repeat(9)
                } else "第$i 次提问"
                ChatMessage(
                    id = "tm$i", content = text, role = if (assistant) "assistant" else "user",
                    parentId = if (i == 0) null else "tm${i - 1}",
                    selectedChildId = if (i + 1 == rounds * 2) null else "tm${i + 1}",
                    status = if (stream && i + 1 == rounds * 2) ReplyStatus.STREAMING else ReplyStatus.DONE,
                )
            }
            val timeline = ActiveTimeline(
                "timeline-lab", 1L, messages, emptyMap(),
                ContextStats(rounds, 0, rounds, 0, 0, 0.0, emptyList(), emptyList(), false, false),
                emptyMap(),
            )
            val settings = AppSettings()
            val studio = CreationStudioUiState()
            runner.runOnMainSync {
                activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                val model = ViewModelProvider(activity)[ChatViewModel::class.java]
                window = ChatHistoryWindowState(timeline, null)
                activity.setContent {
                    val uiScope = rememberCoroutineScope()
                    SideEffect { scope = uiScope }
                    NuwaNativeTheme(settings) {
                        ChatTimelinePane(
                            viewModel = model,
                            studioState = studio,
                            listState = list,
                            windowState = window,
                            timeline = timeline,
                            activeSessionId = timeline.sessionId,
                            settings = settings,
                            locale = settings.locale,
                            isGenerating = stream,
                            anySessionGenerating = stream,
                            pendingJumpMessageId = jump.value,
                            pendingJumpQuery = null,
                            pendingJumpToken = if (jump.value == null) 0L else 1L,
                            speakingMessageId = null,
                            compactProgress = null,
                            topContentPadding = 0.dp,
                            bottomContentPadding = 0.dp,
                            editingMessageId = null,
                            isCharacterSession = false,
                            activeCharacter = null,
                            isAtBottom = !list.canScrollForward,
                            canPullUpNewChat = false,
                            isDrawerOpenProvider = { false },
                            isPushingUpOut = false,
                            pushUpStartOffsetPx = 0f,
                            contentAreaHeightPx = app.resources.displayMetrics.heightPixels,
                            pushUpProgressProvider = { 0f },
                            hapticEnabled = false,
                            onPullUpNewChat = {},
                            onSetEditingMessageId = {},
                            onOpenSources = { _, _ -> },
                            onPreviewBitmap = {},
                            onOpenBilling = {},
                            onOpenUrl = {},
                            onOpenApiKeySettings = {},
                            onOpenTopUp = {},
                        )
                    }
                }
            }
            await("initial tail") { list.layoutInfo.totalItemsCount > 0 && !list.canScrollForward }
            SystemClock.sleep(1_000)
            exercise()
        } finally {
            runner.runOnMainSync { activity.finishAndRemoveTask() }
        }
    }

    /** 在主线程通过 Compose 协程将 `LazyListState` 直接滚动至指定索引。 */
    private fun moveTo(index: Int) {
        runner.runOnMainSync { scope.launch { list.scrollToItem(index) } }
    }

    /** 注入真实的向下触摸拖拽手势使时间线向上滚离底部，从而解除流式回复的自动追尾锁定。 */
    // A requestScrollToItem alone does not disengage the live reply's bottom follower.
    private fun dragAwayFromTail() {
        val screen = runner.targetContext.resources.displayMetrics
        val down = SystemClock.uptimeMillis()
        fun send(action: Int, y: Float) {
            val e = MotionEvent.obtain(
                down, SystemClock.uptimeMillis(), action, screen.widthPixels * 0.48f, screen.heightPixels * y, 0,
            )
            try {
                e.source = InputDevice.SOURCE_TOUCHSCREEN
                runner.sendPointerSync(e)
            } finally {
                e.recycle()
            }
        }
        send(MotionEvent.ACTION_DOWN, 0.24f)
        repeat(22) { i ->
            SystemClock.sleep(30)
            send(MotionEvent.ACTION_MOVE, 0.24f + (i + 1) * 0.024f)
        }
        SystemClock.sleep(150)
        send(MotionEvent.ACTION_UP, 0.768f)
        await("detach from tail") { list.canScrollForward && !list.isScrollInProgress }
    }

    /** 验证流式生成中途手动滑离底部滚至顶端后，在无新流式 chunk 到达的静默期仍可通过 `pendingJumpMessageId` 立即跳回正在生成的末条回复。 */
    @Test
    fun continuingLastReplyCanBeOpenedBeforeStreamingFinishes() {
        display(12, stream = true) {
            dragAwayFromTail()
            moveTo(0)
            await("top before live search") { !list.canScrollBackward && list.canScrollForward }
            SystemClock.sleep(300)
            assertTrue(list.canScrollForward)
            val started = clock
            runner.runOnMainSync { jump.value = "tm23" }
            SystemClock.sleep(300)
            await("live search without another stream event") {
                !window.isProgrammaticJumping && !list.canScrollForward &&
                    list.layoutInfo.visibleItemsInfo.any { it.key == "live_ftr_tm23" }
            }
            val fields = "NW_SCALE stage=timelineLive messages=24 settled=true ms=${clock - started}"
            Log.i("NuwaScale", fields)
            println(fields)
        }
    }

    /** 查询当前 `ChatHistoryWindowState` 针对消息总数计算出的可视切片区间。 */
    private fun range(total: Int): ChatHistoryWindowRange = window.range(total)

    /** 输出时间线双向分页步进页数、最大并发投影消息数及堆/PSS 内存的 `NW_SCALE` 指标。 */
    private fun report(step: String, total: Int, pages: Int, maximum: Int, started: Long) {
        val runtime = Runtime.getRuntime()
        val fields = "NW_SCALE stage=timeline step=$step messages=$total pages=$pages maximum=$maximum " +
            "ms=${clock - started} maxHeapMiB=${runtime.maxMemory() / 1048576} " +
            "heapKiB=${(runtime.totalMemory() - runtime.freeMemory()) / 1024} pssKiB=${Debug.getPss()}"
        Log.i("NuwaScale", fields)
        println(fields)
    }

    /** 验证多达 2,000 轮（4,000 条消息）的长对话可按 40 条步长向早滑到首条再向晚滑回末条，每次扩容均保持锚点可见且任一时刻活跃窗口不超过 120 条消息。 */
    @Test
    fun entireConversationCanBeReadInBothDirectionsWithBoundedRows() {
        val rounds = (args.getString("timelineRounds") ?: "200").toInt()
        require(rounds in 140..2000)
        val total = rounds * 2
        display(rounds, stream = false) {
            var old = range(total)
            assertEquals(total - 40, old.startIndex)
            assertEquals(0, old.hiddenAfter)
            var maximum = 40
            for (earlier in listOf(true, false)) {
                val started = clock
                val step = if (earlier) "earlier" else "later"
                var pages = 0
                while ((if (earlier) old.hiddenBefore else old.hiddenAfter) > 0) {
                    val anchor = if (earlier) "u_tm${old.startIndex}" else "af_tm${old.endIndexExclusive - 1}"
                    moveTo(if (earlier) 1 else list.layoutInfo.totalItemsCount - 3)
                    await("$step boundary at ${old.startIndex} / ${old.endIndexExclusive}") {
                        val cur = range(total)
                        val moved = if (earlier) cur.startIndex < old.startIndex else cur.endIndexExclusive > old.endIndexExclusive
                        moved && list.layoutInfo.visibleItemsInfo.any { it.key == anchor }
                    }
                    // Check the remeasured list too. A range update can precede visual anchor recovery.
                    SystemClock.sleep(90)
                    await("retained $step anchor $anchor") { list.layoutInfo.visibleItemsInfo.any { it.key == anchor } }
                    val cur = range(total)
                    if (earlier) {
                        assertEquals((old.startIndex - 40).coerceAtLeast(0), cur.startIndex)
                        assertTrue(cur.endIndexExclusive > old.startIndex)
                    } else {
                        assertEquals((old.endIndexExclusive + 40).coerceAtMost(total), cur.endIndexExclusive)
                        assertTrue(cur.startIndex < old.endIndexExclusive)
                    }
                    old = cur
                    maximum = maxOf(maximum, cur.endIndexExclusive - cur.startIndex)
                    pages++
                    if (pages == 1 || pages % 20 == 0) report(step, total, pages, maximum, started)
                }
                report(step, total, pages, maximum, started)
                moveTo(if (earlier) 0 else list.layoutInfo.totalItemsCount - 1)
                await("$step end") {
                    val key = if (earlier) "u_tm0" else "af_tm${total - 1}"
                    list.layoutInfo.visibleItemsInfo.any { it.key == key }
                }
            }
            assertTrue("Projected $maximum messages", maximum <= 120)
        }
    }
}
