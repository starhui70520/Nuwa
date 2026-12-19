package com.rankchord.nuwa.nativeapp

import android.app.ActivityManager
import android.os.Handler
import android.os.HandlerThread
import android.view.FrameMetrics
import android.view.Window
import java.util.concurrent.TimeUnit

/**
 * 窗口级 UI 帧率、渲染阶段耗时与内存压力有界采样器（FrameMetrics 压测辅助工具）。
 *
 * - **模块职责**：为大规模历史 UI 压测（如 [LargeHistoryUiTest]）采集包含 Compose 重组、测量布局、绘制及无障碍开销在内的真实 `Window.OnFrameMetricsAvailableListener` 帧耗时分布与进程最高 `lastTrimLevel`。
 * - **调用链与依赖**：在 `startActivitySync` 返回后由主线程挂载到 `Activity.window`，通过独立 `HandlerThread("history-frame-metrics")` 接收帧回调；界面销毁前调用 [detach]，随后在非主线程调用 [summary] 与 [reportPhases] 输出 `NW_SCALE` 指标。
 * - **核心约束**：
 *   1. 采用固定长度 `IntArray(2001)` 毫秒直方图实现 O(1) 零分配采样，超过 2000ms 的慢帧归入末桶但单独保留精确 `maxMs`。
 *   2. 开启 `splitPhases = true` 时，必须依据帧真实 `VSYNC_TIMESTAMP`（而非异步回调送达时刻）将帧归入对应阶段桶，消除跨阶段回调延迟偏差。
 */
internal class HistoryFrameSampler(private val splitPhases: Boolean = false) {
    private val worker = HandlerThread("history-frame-metrics")
    private val total = Durations()
    private var highestTrim = 0
    @Volatile private var phase: Phase? = null
    private var endNs = 0L

    /** 有界 0..2000ms 帧耗时直方图与超时阈值（>50ms / >100ms）累加器，仅由帧监听线程单线程更新。 */
    private class Durations {
        private val histogram = IntArray(2001)
        var delivered = 0
        var dropped = 0L
        private var maxMs = 0L
        private var over50 = 0
        private var over100 = 0

        fun add(ns: Long, lost: Int = 0) {
            dropped += lost.coerceAtLeast(0)
            if (ns < 0) return
            val ms = (ns + 999_999L) / 1_000_000L
            histogram[ms.coerceAtMost(histogram.lastIndex.toLong()).toInt()]++
            delivered++
            if (ms > 50) over50++
            if (ms > 100) over100++
            maxMs = maxOf(maxMs, ms)
        }

        fun percentile(percent: Int): Int {
            if (delivered == 0) return 0
            var left = (delivered * percent + 99) / 100
            for (i in histogram.indices) {
                left -= histogram[i]
                if (left <= 0) return i
            }
            error("Missing sampled frames")
        }

        fun summary() = "p50Ms=${percentile(50)} p95Ms=${percentile(95)} maxMs=$maxMs" +
            " over50=$over50 over100=$over100"
    }

    /** 单向链表式 UI 压测阶段桶，记录阶段起始纳秒时间戳以及总耗时、测量布局、绘制三维度的帧分布。 */
    // Publish a fully initialized bucket. Only the listener thread writes its counters.
    private class Phase(val name: String, val previous: Phase?) {
        val total = Durations()
        val layout = Durations()
        val draw = Durations()
        val startNs = System.nanoTime()
    }

    /** 在开启阶段切分时压入新的命名阶段（如 `"drawer"`、`"scrollOlder"`），供后续 VSYNC 时间戳归档。 */
    fun mark(name: String) {
        if (splitPhases) phase = Phase(name, phase)
    }

    private val listener = Window.OnFrameMetricsAvailableListener { _, frame, lost ->
        val ns = frame.getMetric(FrameMetrics.TOTAL_DURATION)
        total.add(ns, lost)
        if (splitPhases) {
            // Callbacks can arrive after a boundary. Assign by actual VSYNC, not delivery time.
            val vsync = frame.getMetric(FrameMetrics.VSYNC_TIMESTAMP)
            var bucket = phase
            while (bucket != null && bucket.startNs > vsync) bucket = bucket.previous
            if (bucket != null) {
                bucket.total.add(ns, lost)
                bucket.layout.add(frame.getMetric(FrameMetrics.LAYOUT_MEASURE_DURATION))
                bucket.draw.add(frame.getMetric(FrameMetrics.DRAW_DURATION))
            }
        }
    }

    /** 启动后台采集线程并向目标 [Window] 注册 `FrameMetrics` 监听器，若注册异常则安全退出后台线程。 */
    fun start(window: Window) {
        worker.start()
        try {
            mark("startup")
            window.addOnFrameMetricsAvailableListener(listener, Handler(worker.looper))
        } catch (failure: Throwable) {
            worker.quitSafely()
            throw failure
        }
    }

    /** 读取当前进程内存裁剪状态并更新采样期观测到的最高 `lastTrimLevel`。 */
    fun samplePressure() {
        val info = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(info)
        highestTrim = maxOf(highestTrim, info.lastTrimLevel)
    }

    /** 记录结束时间戳、从 [Window] 移除帧监听器并请求后台采集线程安全退出。 */
    fun detach(window: Window) {
        try {
            endNs = System.nanoTime()
            window.removeOnFrameMetricsAvailableListener(listener)
        } finally {
            worker.quitSafely()
        }
    }

    /** 在 [detach] 后于非主线程调用，等待后台监听队列排空并返回全局帧率与掉帧统计摘要。 */
    fun summary(): String {
        worker.join(TimeUnit.SECONDS.toMillis(5))
        check(!worker.isAlive) { "Frame sampler did not drain" }
        return "stage=uiFrames frames=${total.delivered} dropped=${total.dropped} observedTrim=$highestTrim " +
            total.summary()
    }

    /** 在 [summary] 排空线程后按时间正序输出各命名阶段的持续时间与总耗时/布局/绘制 P95 指标。 */
    fun reportPhases(report: (String) -> Unit) {
        val buckets = generateSequence(phase) { it.previous }.toList().asReversed()
        for ((index, bucket) in buckets.withIndex()) {
            val end = buckets.getOrNull(index + 1)?.startNs ?: endNs
            val ms = (end - bucket.startNs) / 1_000_000L
            val stats = bucket.total
            val timings = if (stats.delivered == 0) "unavailable=true" else
                stats.summary() + " layoutP95Ms=${bucket.layout.percentile(95)} drawP95Ms=${bucket.draw.percentile(95)}"
            report("stage=uiPhase phase=${bucket.name} durationMs=$ms frames=${stats.delivered}" +
                " droppedBefore=${stats.dropped} $timings")
        }
    }

    /** 断言指定名称的阶段确实采集到了至少 1 帧有效渲染数据，防止空滑或漏采导致假阳性通过。 */
    fun requireSamples(name: String) {
        check(generateSequence(phase) { it.previous }.any { it.name == name && it.total.delivered > 0 }) {
            "Missing frame metrics for $name"
        }
    }
}
