package com.rankchord.nuwa.nativeapp.ui.screens

import kotlin.math.roundToInt

internal data class WelcomePlacement(
    val logoSize: Int,
    val logoX: Int,
    val logoY: Int,
    val labelX: Int,
    val labelY: Int,
)

/** All dimensions are measured pixels inside the space between the header and composer. */
internal fun placeWelcome(
    width: Int,
    height: Int,
    labelWidth: Int,
    labelHeight: Int,
    density: Float,
    typing: Boolean,
): WelcomePlacement? {
    fun dp(value: Int) = (value * density).roundToInt()
    if (width < labelWidth || labelWidth <= 0 || labelHeight <= 0 || height < labelHeight + dp(12)) {
        return null
    }
    // Match Compose Alignment.Center on odd pixel differences.
    fun center(space: Int, extent: Int) = (space - extent + 1) / 2
    val centeredTextX = center(width, labelWidth)
    val centeredTextY = center(height, labelHeight)
    val spare = height - labelHeight - dp(16)
    val gap = (spare - dp(62)).coerceIn(dp(6), dp(10))
    val side = minOf(width, dp(62), spare - gap)
    if (side >= dp(40)) {
        val top = center(height, side + gap + labelHeight)
        return WelcomePlacement(side, center(width, side), top, centeredTextX, top + side + gap)
    }
    // Don't switch rows halfway through the keyboard animation.
    if (typing) return null
    val compactSide = minOf(dp(38), height - dp(12))
    val rowWidth = compactSide + dp(8) + labelWidth
    if (compactSide >= dp(30) && width >= rowWidth) {
        val start = center(width, rowWidth)
        return WelcomePlacement(
            compactSide, start, center(height, compactSide),
            start + compactSide + dp(8), centeredTextY,
        )
    }
    return WelcomePlacement(0, 0, 0, centeredTextX, centeredTextY)
}
