package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaClassicDarkPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaClassicLightPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaDarkPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaLightPalette
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatBubbleStyleTest {
    @Test
    fun sentAndReceivedBubblesMirrorTheAnchorAndJoinOnlyWithinAGroup() {
        val sent = ChatBubbleStyle.Sent
        val single = ChatBubbleStyle.received(first = true, last = true)
        assertEquals(sent.topEnd, single.topStart)
        assertEquals(sent.topStart, single.topEnd)
        assertEquals(single.bottomStart, single.bottomEnd)
        val first = ChatBubbleStyle.received(first = true, last = false)
        val middle = ChatBubbleStyle.received(first = false, last = false)
        val last = ChatBubbleStyle.received(first = false, last = true)
        assertEquals(single.topStart, first.topStart)
        assertEquals(first.bottomStart, middle.topStart)
        assertEquals(middle.bottomStart, last.topStart)
        assertNotEquals(single.bottomStart, first.bottomStart)
        assertEquals(single.bottomStart, last.bottomStart)
    }

    @Test
    fun darkAndLightBubblesKeepReadableContrastInBothStyles() {
        fun contrast(a: Color, b: Color): Float {
            val x = a.luminance()
            val y = b.luminance()
            return (maxOf(x, y) + 0.05f) / (minOf(x, y) + 0.05f)
        }
        for (p in listOf(NuwaLightPalette, NuwaDarkPalette, NuwaClassicLightPalette, NuwaClassicDarkPalette)) {
            assertTrue(contrast(p.userBubbleText, p.userBubbleBg) >= 7f)
            assertTrue(contrast(p.labelPrimary, p.replyBubbleBg) >= 7f)
            assertNotEquals(p.userBubbleBg, p.replyBubbleBg)
        }
    }

    @Test
    fun preservesExplicitParagraphsAndLeavesVeryShortOrLongTextAlone() {
        assertTrue(canBalanceSentText("如果只带一支镜头，想拍人物和远处的灯塔呢？"))
        assertFalse(canBalanceSentText("好。"))
        assertFalse(canBalanceSentText("明天五点半集合。\n老车站门口见。"))
        assertFalse(canBalanceSentText("拍照".repeat(90)))
    }
}
