package com.rankchord.nuwa.nativeapp

import android.app.ActivityManager
import android.os.Handler
import android.os.HandlerThread
import android.view.FrameMetrics
import android.view.Window
import java.util.concurrent.TimeUnit

/**
 * Bounded window-level counters, including Compose work, rendering and accessibility.
 * The listener starts when startActivitySync returns. Launch is timed separately.
 * Totals above 2 seconds share the last histogram bucket, but retain their exact max.
 */
internal class HistoryFrameSampler(private val splitPhases: Boolean = false) {
    private val worker = HandlerThread("history-frame-metrics")
    private val total = Durations()
    private var highestTrim = 0
    @Volatile private var phase: Phase? = null
    private var endNs = 0L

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

    // Publish a fully initialized bucket. Only the listener thread writes its counters.
    private class Phase(val name: String, val previous: Phase?) {
        val total = Durations()
        val layout = Durations()
        val draw = Durations()
        val startNs = System.nanoTime()
    }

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

    fun samplePressure() {
        val info = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(info)
        highestTrim = maxOf(highestTrim, info.lastTrimLevel)
    }

    fun detach(window: Window) {
        try {
            endNs = System.nanoTime()
            window.removeOnFrameMetricsAvailableListener(listener)
        } finally {
            worker.quitSafely()
        }
    }

    /** Run off the main thread, after detach, so any pending callbacks finish first. */
    fun summary(): String {
        worker.join(TimeUnit.SECONDS.toMillis(5))
        check(!worker.isAlive) { "Frame sampler did not drain" }
        return "stage=uiFrames frames=${total.delivered} dropped=${total.dropped} observedTrim=$highestTrim " +
            total.summary()
    }

    /** Call after summary(). Lost callbacks are reported on the next delivered frame. */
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

    fun requireSamples(name: String) {
        check(generateSequence(phase) { it.previous }.any { it.name == name && it.total.delivered > 0 }) {
            "Missing frame metrics for $name"
        }
    }
}
