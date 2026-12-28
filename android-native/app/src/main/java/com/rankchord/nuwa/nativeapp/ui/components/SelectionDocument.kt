package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.ui.text.TextRange

/** A position in the rendered message. Rows and columns are only used for tables. */
internal data class MessagePiece(val block: Int, val row: Int = 0, val column: Int = 0) : Comparable<MessagePiece> {
    override fun compareTo(other: MessagePiece): Int =
        compareValuesBy(this, other, MessagePiece::block, MessagePiece::row, MessagePiece::column)
}

/** One snapshot per gesture, never a second copy of the entire conversation. */
internal class SelectionDocument(val key: String, pieces: Map<MessagePiece, String>) {
    private val offsets = mutableMapOf<MessagePiece, TextRange>()
    val text = buildString {
        var previous: MessagePiece? = null
        for ((piece, content) in pieces.toSortedMap()) {
            val last = previous
            if (last != null) append(when {
                piece.block != last.block -> "\n\n"
                piece.row != last.row -> "\n"
                else -> "\t"
            })
            offsets[piece] = TextRange(length, length + content.length)
            append(content)
            previous = piece
        }
    }

    fun bounds(piece: MessagePiece) = offsets[piece]

    fun blockAt(offset: Int): Int? = offsets.entries.firstOrNull { it.value.end > offset }?.key?.block

    fun intersection(piece: MessagePiece, selection: TextRange): TextRange? {
        val section = offsets[piece] ?: return null
        val lo = maxOf(selection.min, section.start)
        val hi = minOf(selection.max, section.end)
        if (lo >= hi) return null
        return TextRange(lo - section.start, hi - section.start)
    }

    fun copy(range: TextRange): String =
        MessageTextSelectionHelper.extractRange(text, range.min, range.max)
            .replace("\uFFFC", "").replace("\u2009", "")
}
