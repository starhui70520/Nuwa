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

/**
 * 大规模历史会话侧边栏展开态真实触摸拖拽滚动与搜索跳转帧率压测入口。
 *
 * - **模块职责**：在已有 [LargeHistoryDeviceTest] 预置夹具的基础上，显式以 `-e phase uiScroll` 启动 [LargeHistoryUiTest.exercise] 的 `scroll = true` 模式，测量侧边栏 256 条展开页在连续手势滑动期间的 `FrameMetrics` 布局/绘制帧分布及随后的搜索跳转正确性。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动，委托 [LargeHistoryUiTest] 执行并使用同文件内的 [DrawerDrag] 向焦点窗口派发物理坐标触摸序列。
 * - **核心约束**：必须显式指定 `phase=uiScroll` 且仅向获得焦点的 `com.rankchord.nuwa.scalelab` 活动窗口派发窗口内触摸事件，严禁跨应用盲点。
 */
@RunWith(AndroidJUnit4::class)
class LargeHistoryDrawerScrollTest {
    /** 启动带抽屉手势滚动采样阶段的端到端大规模历史 UI 验证。 */
    @Test
    fun dragExpandedDrawerAndVerifySearchJump() {
        assumeTrue("Requires explicit scroll phase", InstrumentationRegistry.getArguments().getString("phase") == "uiScroll")
        LargeHistoryUiTest().exercise(scroll = true)
    }
}

/**
 * 受控窗口坐标触摸拖拽驱动器：仅在 `com.rankchord.nuwa.scalelab` 持有窗口焦点且未销毁时向 `MainActivity` 派发平滑触摸流。
 *
 * 尾段降速至每事件 1 像素步进，防止 Compose 因相邻 `ACTION_MOVE` 坐标完全重合而丢弃末尾 `ACTION_UP` 抬手事件。
 */
internal class DrawerDrag(private val activity: MainActivity, private val viewport: Rect) {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val location = IntArray(2)

    /** 在侧边栏列表视口内沿垂直方向模拟平滑拖拽手势（`older = true` 向上滑看旧记录，`false` 向下滑回顶部）。 */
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
