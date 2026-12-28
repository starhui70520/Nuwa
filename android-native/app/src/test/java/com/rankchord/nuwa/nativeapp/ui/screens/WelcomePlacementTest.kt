package com.rankchord.nuwa.nativeapp.ui.screens

import kotlin.math.abs
import kotlin.math.roundToInt
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WelcomePlacementTest {
    @Test
    fun regularViewportKeepsTheOriginalCenteredStack() {
        val result = requireNotNull(placeWelcome(380, 600, 186, 25, 1f, false))
        assertEquals(62, result.logoSize)
        assertEquals(10, result.labelY - result.logoY - result.logoSize)
        assertEquals(380, 2 * result.logoX + result.logoSize)
        assertEquals(380, 2 * result.labelX + 186)
        assertTrue(abs(result.logoY - (600 - result.labelY - 25)) <= 1)
        assertEquals(result, placeWelcome(380, 600, 186, 25, 1f, true))
    }

    @Test
    fun noSpaceBehindKeyboardDoesNotLeaveAnEmptyCanvas() {
        assertNull(placeWelcome(1019, 0, 323, 44, 1.75f, true))
        assertNull(placeWelcome(1019, 43, 323, 44, 1.75f, false))
        assertNull(placeWelcome(0, 160, 0, 44, 1.75f, false))
    }

    @Test
    fun shortWindowKeepsBothItemsButNeverReflowsDuringTyping() {
        val row = requireNotNull(placeWelcome(608, 62, 186, 25, 1f, false))
        assertEquals(38, row.logoSize)
        assertEquals(8, row.labelX - row.logoX - row.logoSize)
        assertEquals(row.logoX, 608 - row.labelX - 186)
        assertNull(placeWelcome(608, 62, 186, 25, 1f, true))
    }

    @Test
    fun largeTextKeepsItsFullHeightBeforeTheMarkGetsSpace() {
        val result = requireNotNull(placeWelcome(288, 64, 283, 38, 1f, false))
        assertEquals(0, result.logoSize)
        assertEquals(13, result.labelY)
        val multiline = requireNotNull(placeWelcome(240, 142, 229, 76, 1f, false))
        assertEquals(44, multiline.logoSize)
        assertTrue(multiline.labelY + 76 <= 142)
    }

    @Test
    fun allVisibleElementsFitDuringResizeAndKeyboardAnimation() {
        for (density in listOf(1f, 1.75f, 2.625f, 3.5f)) {
            fun px(dp: Int) = (dp * density).roundToInt()
            for (w in listOf(188, 260, 320, 600)) {
                val width = px(w)
                for (text in listOf(186 to 25, 229 to 31, 280 to 38, 181 to 76)) {
                    val tw = minOf(width, px(text.first))
                    val th = px(text.second)
                    for (height in 0..px(200)) {
                        for (typing in listOf(false, true)) {
                            val p = placeWelcome(width, height, tw, th, density, typing) ?: continue
                            assertTrue(p.labelX >= 0 && p.labelX + tw <= width)
                            assertTrue(p.labelY >= 0 && p.labelY + th <= height)
                            if (p.logoSize == 0) continue
                            assertTrue(p.logoSize in px(30)..px(62))
                            assertTrue(p.logoX >= 0 && p.logoX + p.logoSize <= width)
                            assertTrue(p.logoY >= 0 && p.logoY + p.logoSize <= height)
                            assertTrue(p.logoY + p.logoSize < p.labelY || p.logoX + p.logoSize < p.labelX)
                        }
                    }
                }
            }
        }
    }
}
