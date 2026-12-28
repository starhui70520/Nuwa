package com.rankchord.nuwa.nativeapp.ui.screens

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NuwaAboutLayoutTest {
    @Test
    fun phoneRotationReflowsAndRestoresTheSameLayout() {
        val portrait = aboutLayout(412f, 914f, 1f)
        val landscape = aboutLayout(914f, 412f, 1f)
        assertFalse(portrait.split)
        assertTrue(landscape.split)
        assertTrue(landscape.profileSize < portrait.profileSize)
        assertEquals(portrait, aboutLayout(412f, 914f, 1f))
    }

    @Test
    fun splitScreenDoesNotForceTwoPanesAtTheExpenseOfText() {
        assertFalse(aboutLayout(430f, 310f, 1f).split)
        assertTrue(aboutLayout(520f, 320f, 1f).split)
        assertFalse(aboutLayout(520f, 320f, 1.5f).split)
        assertTrue(aboutLayout(640f, 360f, 1.5f).split)
        assertFalse(aboutLayout(820f, 1080f, 1f).split)
    }

    @Test
    fun lowLandscapeShowsTwoRowsAboveTheGestureArea() {
        val tiny = aboutLayout(640f, 289f, 1f)
        assertTrue(tiny.grid)
        assertTrue(2 * tiny.rowHeight + tiny.groupGap <= 289 - 24 - 6 - 50 - 24 - 18)
        assertTrue(aboutLayout(640f, 320f, 1.375f).grid)
        assertFalse(aboutLayout(914f, 412f, 1f).grid)
        assertFalse(aboutLayout(320f, 640f, 1f).grid)
    }

    @Test
    fun shortWindowsKeepFullTouchTargetsAndSpaceForTheMark() {
        for (width in listOf(320, 360, 412, 500, 540, 640, 720, 914, 1200)) {
            for (height in listOf(280, 320, 364, 365, 411, 500, 640, 820, 1024)) {
                for (scale in listOf(.8f, 1f, 1.3f, 1.5f)) {
                    val layout = aboutLayout(width.toFloat(), height.toFloat(), scale)
                    assertTrue(layout.rowHeight >= 48)
                    val room = minOf(864, width) - 40 - layout.sectionGap
                    val markWidth = if (layout.split) room * (if (layout.grid) .35f else .40f) else width - 40f
                    assertTrue(layout.profileSize <= markWidth)
                    assertTrue(layout.wordmarkWidth <= markWidth)
                    if (layout.split) assertTrue(room * .60f >= 218)
                }
            }
        }
    }
}
