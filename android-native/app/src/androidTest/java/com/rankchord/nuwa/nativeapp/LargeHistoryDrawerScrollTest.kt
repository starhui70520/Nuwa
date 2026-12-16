package com.rankchord.nuwa.nativeapp

import android.graphics.Rect
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Use -e phase uiScroll with an existing LargeHistoryDeviceTest fixture and matching shape. */
@RunWith(AndroidJUnit4::class)
class LargeHistoryDrawerScrollTest {
    @Test
    fun dragExpandedDrawerAndVerifySearchJump() {
        assumeTrue("Requires explicit scroll phase", InstrumentationRegistry.getArguments().getString("phase") == "uiScroll")
        LargeHistoryUiTest().exercise(scroll = true)
    }
}

/** Deliver touches only to the focused scale-lab Activity, in window coordinates. */
internal class DrawerDrag(private val activity: MainActivity, private val viewport: Rect) {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val location = IntArray(2)

    fun drag(older: Boolean) {
        val start = viewport.top + viewport.height() * if (older) 0.86f else 0.14f
        val distance = viewport.height() * if (older) -0.72f else 0.72f
        var down = 0L
        fun send(action: Int, fraction: Float) {
            var accepted = false
            runner.runOnMainSync {
                if (activity.packageName != "com.rankchord.nuwa.scalelab" || !activity.hasWindowFocus() ||
                    activity.isFinishing || activity.isDestroyed
                ) return@runOnMainSync
                val decor = activity.window.decorView
                decor.getLocationOnScreen(location)
                val x = viewport.exactCenterX() - location[0]
                val y = start + distance * fraction - location[1]
                if (x < 0 || y < 0 || x >= decor.width || y >= decor.height) return@runOnMainSync
                val now = SystemClock.uptimeMillis()
                if (action == MotionEvent.ACTION_DOWN) down = now
                val event = MotionEvent.obtain(down, now, action, x, y, 0)
                try {
                    event.source = InputDevice.SOURCE_TOUCHSCREEN
                    accepted = activity.dispatchTouchEvent(event)
                } finally {
                    event.recycle()
                }
            }
            check(accepted) { "Scale lab lost the drawer touch target" }
        }

        send(MotionEvent.ACTION_DOWN, 0f)
        val tail = 1f / kotlin.math.abs(distance)
        for (step in 1..16) {
            SystemClock.sleep(16)
            send(MotionEvent.ACTION_MOVE, step / 16f * (1f - 3 * tail))
        }
        // Slow down to one pixel per event. Compose can reject a MOVE at exactly
        // the preceding coordinates, which would also discard the final UP.
        for (remaining in 2 downTo 0) {
            SystemClock.sleep(45)
            send(MotionEvent.ACTION_MOVE, 1f - remaining * tail)
        }
        send(MotionEvent.ACTION_UP, 1f)
    }
}
