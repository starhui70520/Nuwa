package com.rankchord.nuwa.nativeapp.ui.theme

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GesturePhysicsTest {

    private val density = 3f // Typical 1080p/1220p Android phone (480dpi)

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
