package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

/** One silhouette for sent messages, mirrored for replies. The smaller corners join a run. */
internal object ChatBubbleStyle {
    val MaxWidth = 500.dp
    val HorizontalPadding = 15.dp
    val VerticalPadding = 10.dp
    const val TextSize = 16f
    const val LineSpacing = 1.45f

    private val outer = 18.dp
    private val anchor = 9.dp
    private val joint = 6.dp
    val Sent = RoundedCornerShape(topStart = outer, topEnd = anchor, bottomEnd = outer, bottomStart = outer)

    private fun reply(first: Boolean, last: Boolean) = RoundedCornerShape(
        topStart = if (first) anchor else joint,
        topEnd = outer,
        bottomEnd = outer,
        bottomStart = if (last) outer else joint,
    )

    private val only = reply(first = true, last = true)
    private val firstInRun = reply(first = true, last = false)
    private val middle = reply(first = false, last = false)
    private val lastInRun = reply(first = false, last = true)

    fun received(first: Boolean, last: Boolean) = when {
        first && last -> only
        first -> firstInRun
        last -> lastInRun
        else -> middle
    }
}

/** Only short, single-paragraph prompts need help with a very short final line. */
internal fun canBalanceSentText(text: String) = text.length in 12..80 && '\n' !in text

/** Aim for two similar lines, keeping space for the longest word and the current font scale. */
internal fun Modifier.balanceSentText(): Modifier = layout { measurable, constraints ->
    val available = constraints.maxWidth
    val natural = measurable.maxIntrinsicWidth(Constraints.Infinity)
    val preferred = (natural * 0.60f).roundToInt()
    val target = if (natural > available && preferred < available) {
        maxOf(preferred, measurable.minIntrinsicWidth(Constraints.Infinity))
            .coerceIn(constraints.minWidth, available)
    } else available
    val paragraph = measurable.measure(constraints.copy(maxWidth = target))
    layout(paragraph.width, paragraph.height) { paragraph.placeRelative(0, 0) }
}
