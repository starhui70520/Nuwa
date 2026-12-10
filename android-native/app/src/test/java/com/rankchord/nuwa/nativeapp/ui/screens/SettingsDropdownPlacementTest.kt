package com.rankchord.nuwa.nativeapp.ui.screens

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SettingsDropdownPlacementTest {

    @Test
    fun upperRowOpensBelowAndRightAlignsToTrigger() {
        val p = computeSettingsDropdownPlacement(
            anchorTopDp = 180f,
            anchorBottomDp = 232f,
            anchorRightDp = 396f, // 412dp screen - 16dp card margin
            containerWidthDp = 412f,
            containerHeightDp = 820f,
            optionCount = 3,
            fontScale = 1.0f,
        )
        assertTrue(p.openBelow)
        assertEquals(238f, p.topDp, 0.01f) // 232 + 6 gap
        assertEquals(396f, p.leftDp + p.widthDp, 0.01f) // flush right edge!
        assertTrue(p.leftDp >= 16f)
    }

    @Test
    fun lowerRowFlipsAboveCleanlyWithoutBottomOverflow() {
        val p = computeSettingsDropdownPlacement(
            anchorTopDp = 700f,
            anchorBottomDp = 752f,
            anchorRightDp = 396f,
            containerWidthDp = 412f,
            containerHeightDp = 820f,
            optionCount = 5,
            fontScale = 1.0f,
        )
        assertFalse(p.openBelow)
        assertEquals(700f - 6f - p.heightDp, p.topDp, 0.01f)
        assertTrue(p.topDp >= 16f)
        assertEquals(396f, p.leftDp + p.widthDp, 0.01f)
    }

    @Test
    fun longProvinceListCapsHeightAndStaysInsideBounds() {
        val p = computeSettingsDropdownPlacement(
            anchorTopDp = 120f,
            anchorBottomDp = 172f,
            anchorRightDp = 396f,
            containerWidthDp = 412f,
            containerHeightDp = 760f,
            optionCount = 35,
            fontScale = 1.15f,
        )
        assertTrue(p.heightDp <= 310f)
        assertTrue(p.topDp >= 16f)
        assertTrue(p.topDp + p.heightDp <= 760f - 16f)
        assertTrue(p.leftDp >= 16f)
        assertTrue(p.leftDp + p.widthDp <= 412f - 16f)
    }

    @Test
    fun leftAlignedTriggerClampsToLeftMargin() {
        val p = computeSettingsDropdownPlacement(
            anchorTopDp = 120f,
            anchorBottomDp = 160f,
            anchorRightDp = 90f,
            containerWidthDp = 412f,
            containerHeightDp = 800f,
            optionCount = 3,
            fontScale = 1.0f,
        )
        assertEquals(16f, p.leftDp, 0.01f)
    }
}
