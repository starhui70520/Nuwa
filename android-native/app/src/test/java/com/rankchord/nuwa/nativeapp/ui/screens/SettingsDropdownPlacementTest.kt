package com.rankchord.nuwa.nativeapp.ui.screens

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 设置页自适应下拉浮层定位算法（`computeSettingsDropdownPlacement`）单元测试。
 *
 * - 模块职责：验证 `NuwaSelectChip` / `SettingsSheet` 下拉菜单在屏幕上半部向下展开、靠近底部自动向上翻转、
 *   超长选项列表（如 35 个省级行政区 + 大字体缩放）最大高度封顶，以及靠左触发器左边距钳制上的几何边界。
 * - 调用链与依赖：被设置面板下拉选择器调用，根据触发器锚点矩形、容器宽高、选项数与系统 `fontScale` 计算浮层坐标与尺寸。
 * - 核心约束：
 *   1. 默认向下展开（锚点底边 + `6dp` 间距）并右对齐触发器右边缘；底部剩余空间不足时自动翻转为向上展开（锚点顶边 - `6dp` - 浮层高）。
 *   2. 无论选项多少或字体放大（如 `1.15f`），菜单高度上限不超过 `310dp`，且上下左右四边始终保持至少 `16dp` 屏幕安全内边距。
 */
class SettingsDropdownPlacementTest {
    @Test
    fun fontGridShowsSystemAndSixSizesInThreeRows() {
        val p = computeSettingsDropdownPlacement(140f, 192f, 372f, 390f, 790f, 7, 1f, fontGrid = true)
        assertEquals(p.rowHeightDp * 3 + 28f, p.heightDp, .01f)
        assertTrue(p.widthDp >= 220f)
        assertEquals(372f, p.leftDp + p.widthDp, .01f)
        assertTrue(p.heightDp < 190f)
    }

    @Test
    fun menuChoosesRoomierSideAndFitsShortOrNarrowWindows() {
        val p = computeSettingsDropdownPlacement(188f, 240f, 200f, 210f, 340f, 7, 1.5f, fontGrid = true)
        assertFalse(p.openBelow)
        assertEquals(16f, p.leftDp, .01f)
        assertEquals(16f, p.topDp, .01f)
        assertTrue(p.topDp + p.heightDp < 188f)
        assertEquals(178f, p.widthDp, .01f)
        val small = computeSettingsDropdownPlacement(42f, 80f, 131f, 144f, 126f, 10, 1.8f)
        assertTrue(small.widthDp <= 112f)
        assertTrue(small.heightDp <= 94f)
    }

    @Test
    fun shortLandscapeMenuUsesTheOtherPaneInsteadOfHidingTheSecondRow() {
        for ((left, right) in listOf(20f to 392f, 408f to 780f)) {
            val p = computeSettingsDropdownPlacement(
                111f, 163f, right, 800f, 305f, 7, 1f, fontGrid = true, anchorLeftDp = left,
            )
            assertTrue(p.beside)
            assertEquals(172f, p.heightDp, .01f)
            assertTrue(p.leftDp + p.widthDp <= left - 6f || p.leftDp >= right + 6f)
            assertTrue(p.topDp >= 16f && p.topDp + p.heightDp <= 289f)
        }
        val singlePane = computeSettingsDropdownPlacement(105f, 157f, 584f, 600f, 280f, 7, 1f,
            fontGrid = true, anchorLeftDp = 16f)
        assertFalse(singlePane.beside)
        assertEquals(172f, singlePane.heightDp, .01f)
        assertTrue(singlePane.topDp + singlePane.heightDp <= 264f)
    }

    @Test
    fun shortAndLongMenuLabelsUseDifferentWidths() {
        val short = computeSettingsDropdownPlacement(40f, 96f, 390f, 412f, 810f, 3, 1f, 45f)
        val long = computeSettingsDropdownPlacement(40f, 96f, 390f, 412f, 810f, 3, 1f, 225f)
        assertTrue(short.widthDp < 190f)
        assertTrue(long.widthDp > short.widthDp)
        assertTrue(long.widthDp <= 310f)
    }


    /**
     * 验证位于屏幕上半部的下拉触发器向下展开（间距 `6dp`），且菜单右边缘与触发器右边缘精确齐平。
     */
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

    /**
     * 验证靠近容器底部的触发器自动翻转为向上展开，确保菜单底部不溢出且顶部留足安全边距。
     */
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

    /**
     * 验证 35 项长省份列表在 `1.15x` 字体缩放下自动限制最大高度（`<= 310dp`），且四边严格处于容器 `16dp` 安全区内。
     */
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

    /**
     * 验证触发器靠近屏幕左侧（`anchorRightDp = 90dp`）时，右对齐不会导致左边缘越过 `16dp` 最小左边距。
     */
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
