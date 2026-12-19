package com.rankchord.nuwa.nativeapp.ui.theme

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 侧边抽屉与下拉弹窗手势惯性物理判定（`NuwaGesturePhysics`）单元测试。
 *
 * - 模块职责：验证 `NuwaGesturePhysics.shouldDrawerSettleOpen`（侧边栏左右快划惯性、慢拖开合阈值、误触微移回弹、中途反悔反向快划）
 *   与 `shouldSheetDismiss`（底部/下拉弹窗单次慢拖关闭、短距向下快划关闭、向上反悔取消及微小拉动回弹）的手感物理模型。
 * - 调用链与依赖：被 `ChatScreen` 侧边抽屉手势与 `NuwaPullDownSheetDialog` 半屏/全屏弹窗下拉关闭手势共享调用。
 * - 核心约束：
 *   1. 侧边栏支持短位移（`15~18dp`）配合高初速度（`350dp/s`）依靠惯性一步开合；零速度慢拖实行非对称易用阈值（关闭超过 22% 即收起，打开超过 28% 即展开），中途反向快划始终尊重用户最新意图。
 *   2. 弹窗下拉关闭在零速度慢拖超过 16% 或短距离（3%）向下快划（`420dp/s`）时单次顺滑关闭，向上快划或微小（8%）慢拉则可靠回弹不误关。
 */
class GesturePhysicsTest {

    private val density = 3f // Typical 1080p/1220p Android phone (480dpi)

    /**
     * 验证侧边栏完全打开时向左短促快划（`-15dp`, `-350dp/s`）即可凭借惯性直接收起。
     */
    @Test
    fun sidebar_briskLeftFlick_closesWithInertiaEvenOnShortTravel() {
        // User flicks left briefly (-15dp) at -350dp/s from fully open -> MUST close on one flick!
        val shouldOpen = NuwaGesturePhysics.shouldDrawerSettleOpen(
            startedOpen = true,
            currentProgress = 0.94f,
            totalDxPx = -15f * density,
            velocityXPxPerSec = -350f * density,
            density = density,
        )
        assertFalse("Short brisk left flick should close sidebar with inertia", shouldOpen)
    }

    /**
     * 验证侧边栏关闭时向右短促快划（`+18dp`, `+350dp/s`）即可凭借惯性直接展开。
     */
    @Test
    fun sidebar_briskRightFlick_opensWithInertiaEvenOnShortTravel() {
        // User flicks right briefly (+18dp) at +350dp/s from closed -> MUST open on one flick!
        val shouldOpen = NuwaGesturePhysics.shouldDrawerSettleOpen(
            startedOpen = false,
            currentProgress = 0.06f,
            totalDxPx = 18f * density,
            velocityXPxPerSec = 350f * density,
            density = density,
        )
        assertTrue("Short brisk right flick should open sidebar with inertia", shouldOpen)
    }

    /**
     * 验证将已打开的侧边栏缓慢左拖超过 22%（至 `progress = 0.75`）后静止松手即可顺滑关闭，无需拖满全程。
     */
    @Test
    fun sidebar_slowLeftDragPast22Percent_closesWithoutForcingEdgeToEdge() {
        // User slowly drags open sidebar 25% closed (progress = 0.75) and releases at 0 velocity -> closes!
        val shouldOpen = NuwaGesturePhysics.shouldDrawerSettleOpen(
            startedOpen = true,
            currentProgress = 0.75f,
            totalDxPx = -78f * density,
            velocityXPxPerSec = 0f,
            density = density,
        )
        assertFalse("Slow drag past 22% closed should settle closed", shouldOpen)
    }

    /**
     * 验证从关闭态缓慢右拖超过 28%（至 `progress = 0.30`）后静止松手即可展开侧边栏。
     */
    @Test
    fun sidebar_slowRightDragPast28Percent_opensCleanly() {
        val shouldOpen = NuwaGesturePhysics.shouldDrawerSettleOpen(
            startedOpen = false,
            currentProgress = 0.30f,
            totalDxPx = 93f * density,
            velocityXPxPerSec = 0f,
            density = density,
        )
        assertTrue("Slow drag past 28% open should settle open", shouldOpen)
    }

    /**
     * 验证仅 10% 幅度且低速的意外轻触滑动在开启态与关闭态下均自动回弹至原状态。
     */
    @Test
    fun sidebar_smallAccidentalNudge_snapsBack() {
        assertTrue(
            "Tiny 10% nudge from open should snap back open",
            NuwaGesturePhysics.shouldDrawerSettleOpen(
                startedOpen = true,
                currentProgress = 0.90f,
                totalDxPx = -30f * density,
                velocityXPxPerSec = -40f * density,
                density = density,
            ),
        )
        assertFalse(
            "Tiny 10% nudge from closed should snap back closed",
            NuwaGesturePhysics.shouldDrawerSettleOpen(
                startedOpen = false,
                currentProgress = 0.10f,
                totalDxPx = 30f * density,
                velocityXPxPerSec = 40f * density,
                density = density,
            ),
        )
    }

    /**
     * 验证拖拽过半后用户改变主意反向快划时，以松手瞬间的反向挥动速度方向为准决定最终开合。
     */
    @Test
    fun sidebar_midDragReverseFlick_honorsUserChangeOfMind() {
        // Pulled 40% closed, then flicked right back open
        assertTrue(
            "Reversing flick right while closing should keep sidebar open",
            NuwaGesturePhysics.shouldDrawerSettleOpen(
                startedOpen = true,
                currentProgress = 0.60f,
                totalDxPx = -120f * density,
                velocityXPxPerSec = 360f * density,
                density = density,
            ),
        )
        // Pulled 40% open, then flicked left back closed
        assertFalse(
            "Reversing flick left while opening should snap sidebar closed",
            NuwaGesturePhysics.shouldDrawerSettleOpen(
                startedOpen = false,
                currentProgress = 0.40f,
                totalDxPx = 120f * density,
                velocityXPxPerSec = -360f * density,
                density = density,
            ),
        )
    }

    /**
     * 验证弹窗向下慢拖超过 16%（`progress = 0.18`）松手时一次滑动即可关闭弹窗。
     */
    @Test
    fun sheet_singleSlowDragPast16Percent_dismissesInOneSwipe() {
        assertTrue(
            "Slow drag 18% down at 0 velocity should dismiss on the first swipe",
            NuwaGesturePhysics.shouldSheetDismiss(
                currentProgress = 0.18f,
                velocityYPxPerSec = 0f,
                density = density,
            ),
        )
    }

    /**
     * 验证弹窗仅下拉 3% 但伴随向下快划（`420dp/s`）时立即凭惯性关闭。
     */
    @Test
    fun sheet_singleBriskDownFlick_dismissesEvenAtSmallTravel() {
        assertTrue(
            "Brisk downward flick at 3% travel should dismiss immediately with inertia",
            NuwaGesturePhysics.shouldSheetDismiss(
                currentProgress = 0.03f,
                velocityYPxPerSec = 420f * density,
                density = density,
            ),
        )
    }

    /**
     * 验证下拉 25% 后向上快划取消，或仅下拉 8% 低速松手时均稳健回弹不关闭弹窗。
     */
    @Test
    fun sheet_upwardCancelFlickOrTinyPull_snapsBack() {
        assertFalse(
            "Deliberate upward flick should cancel dismiss even after pulling 25% down",
            NuwaGesturePhysics.shouldSheetDismiss(
                currentProgress = 0.25f,
                velocityYPxPerSec = -450f * density,
                density = density,
            ),
        )
        assertFalse(
            "Tiny 8% slow pull should snap back up",
            NuwaGesturePhysics.shouldSheetDismiss(
                currentProgress = 0.08f,
                velocityYPxPerSec = 50f * density,
                density = density,
            ),
        )
    }
}
