package com.rankchord.nuwa.nativeapp

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Compose 语义树与窗口首帧绘制慢响应诊断探针（仅供 `androidTest` UI 压测使用）。
 *
 * - **模块职责**：当 `UiAutomation` 无障碍节点轮询等待超过 750ms 时，在主线程对 `ViewRootForTest` 的未合并 Compose 语义树执行一次性只读快照检查，区分“视图尚未重绘”、“Compose 布局中已存在目标行但无障碍树缓存滞后”或“视图已卸载”三类慢因。
 * - **调用链与依赖**：由 [LargeHistoryUiTest] 挂载到 `MainActivity` 的 `ViewTreeObserver.OnDrawListener`，在抽屉打开、展开与翻页动作前后通过 [start] / [expect] / [finish] 输出脱敏的 `stage=uiObserve` 统计指标。
 * - **核心约束**：
 *   1. 探针仅用于诊断归因，绝不替代常规 `UiAutomation` 可见性断言来判定测试通过。
 *   2. 严禁在日志中打印任何屏幕原始文本内容，仅输出布尔标志与行数计数，确保隐私与日志安全。
 */
internal class HistoryVisibilityProbe(activity: Activity, private val report: (String) -> Unit) {
    private val decor = activity.window.decorView
    private val handler = Handler(Looper.getMainLooper())
    @Volatile private var current: Sample? = null
    private val observer = ViewTreeObserver.OnDrawListener {
        current?.let {
            it.draws.incrementAndGet()
            it.firstDraw.compareAndSet(-1L, SystemClock.elapsedRealtime() - it.started)
        }
    }

    /** 单次 UI 交互动作（如 `Open`、`Next`）的绘制计数、首帧延迟与语义树探测结果快照。 */
    private class Sample(val action: String, val started: Long, val ordinal: Int) {
        val draws = AtomicInteger()
        val firstDraw = AtomicLong(-1L)
        @Volatile var expected: String? = null
        @Volatile var observed: String = "probed=false"
    }

    private val inspect = Runnable {
        val sample = current ?: return@Runnable
        val elapsed = SystemClock.elapsedRealtime() - sample.started
        val target = sample.expected
        var roots = 0
        var targetSeen = false
        var nextSeen = false
        var rows = 0
        fun read(node: SemanticsNode) {
            val text = node.config.getOrNull(SemanticsProperties.Text)
            if (!text.isNullOrEmpty()) {
                val rect = node.boundsInWindow
                if (rect.width > 0 && rect.height > 0 && rect.right > 0 && rect.bottom > 0 &&
                    rect.left < decor.width && rect.top < decor.height
                ) {
                    for (part in text) {
                        if (target != null && part.text.contains(target)) targetSeen = true
                        if (part.text == "下一页" || part.text == "Next") nextSeen = true
                        if (part.text.startsWith("目录 第")) rows++
                    }
                }
            }
            node.children.forEach(::read)
        }
        fun visit(view: View) {
            if (!view.isShown) return
            if (view is ViewRootForTest) {
                roots++
                read(view.semanticsOwner.unmergedRootSemanticsNode)
            } else if (view is ViewGroup) {
                for (i in 0 until view.childCount) visit(view.getChildAt(i))
            }
        }
        sample.observed = try {
            visit(decor)
            "probed=true sampleMs=$elapsed roots=$roots rowLabels=$rows nextInLayout=$nextSeen " +
                "targetKnown=${target != null} targetInLayout=$targetSeen"
        } catch (_: IllegalStateException) {
            "probed=false detached=true"
        }
    }

    /** 向宿主窗口顶层 `DecorView` 注册重绘监听器。 */
    fun attach() = decor.viewTreeObserver.addOnDrawListener(observer)

    /** 取消待执行的延迟探测任务并安全注销重绘监听器。 */
    fun detach() {
        handler.removeCallbacks(inspect)
        if (decor.viewTreeObserver.isAlive) decor.viewTreeObserver.removeOnDrawListener(observer)
    }

    /** 启动一次新的受控 UI 动作观测，并排入 750ms 慢响应语义树检查定时器。 */
    fun start(action: String, ordinal: Int) {
        check(action in setOf("Open", "Expand", "ContinuousScroll", "Next", "Previous", "Latest"))
        check(current == null)
        current = Sample(action, SystemClock.elapsedRealtime(), ordinal)
        // Probe the Compose tree once if the accessibility wait lasts over 750 ms.
        handler.postDelayed(inspect, 750L)
    }

    /** 设置当前翻页/交互期望出现在窗口可视区域内的目标行文本。 */
    fun expect(label: String) {
        current?.expected = label
    }

    /** 结束当前动作观测、移除未触发的延迟探针并输出 `stage=uiObserve` 汇总指标。 */
    fun finish(completed: Boolean) {
        val sample = current ?: return
        current = null
        handler.removeCallbacks(inspect)
        report(
            "stage=uiObserve action=${sample.action} ordinal=${sample.ordinal} completed=$completed " +
                "elapsedMs=${SystemClock.elapsedRealtime() - sample.started} draws=${sample.draws.get()} " +
                "firstDrawMs=${sample.firstDraw.get()} ${sample.observed}",
        )
    }
}
