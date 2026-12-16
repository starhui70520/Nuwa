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
internal class HistoryFrameSampler {
    private val worker = HandlerThread("history-frame-metrics")
    private val histogram = IntArray(2001)
    private var delivered = 0
    private var dropped = 0L
    private var maxMs = 0L
    private var over50 = 0
    private var over100 = 0
    private var highestTrim = 0

    private val listener = Window.OnFrameMetricsAvailableListener { _, frame, lost ->
        dropped += lost.coerceAtLeast(0)
        val ns = frame.getMetric(FrameMetrics.TOTAL_DURATION)
        if (ns >= 0) {
            val ms = (ns + 999_999L) / 1_000_000L
            histogram[ms.coerceAtMost(histogram.lastIndex.toLong()).toInt()]++
            delivered++
            if (ms > 50) over50++
            if (ms > 100) over100++
            maxMs = maxOf(maxMs, ms)
        }
    }

    fun start(window: Window) {
        worker.start()
        try {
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
            window.removeOnFrameMetricsAvailableListener(listener)
        } finally {
            worker.quitSafely()
        }
    }

    private fun percentile(percent: Int): Int {
        if (delivered == 0) return 0
        var left = (delivered * percent + 99) / 100
        for (i in histogram.indices) {
            left -= histogram[i]
            if (left <= 0) return i
        }
        error("Missing sampled frames")
    }

    /** Run off the main thread, after detach, so any pending callbacks finish first. */
    fun summary(): String {
        worker.join(TimeUnit.SECONDS.toMillis(5))
        check(!worker.isAlive) { "Frame sampler did not drain" }
        return "stage=uiFrames frames=$delivered dropped=$dropped observedTrim=$highestTrim" +
            " p50Ms=${percentile(50)} p95Ms=${percentile(95)} maxMs=$maxMs" +
            " over50=$over50 over100=$over100"
    }
}
