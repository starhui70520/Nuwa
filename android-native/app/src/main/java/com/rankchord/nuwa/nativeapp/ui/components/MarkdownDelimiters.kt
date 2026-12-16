package com.rankchord.nuwa.nativeapp.ui.components

/** The streaming splitter and the final renderer must agree where a display formula ends. */
internal object MarkdownDelimiters {
    fun mathCloser(text: String, start: Int, end: Int): String? = when {
        start + 2 > end -> null
        text.startsWith("$$", start) -> "$$"
        text.startsWith("\\[", start) -> "\\]"
        else -> null
    }

    fun mathEnd(text: String, start: Int, end: Int, closer: String): Int {
        var cursor = start
        while (cursor + 1 < end) {
            if (text.startsWith(closer, cursor)) return cursor
            cursor += if (text[cursor] == '\\') 2 else 1
        }
        return -1
    }

    fun remainingMath(text: String, start: Int, end: Int, previous: String?): String? {
        var cursor = start
        var pending = previous
        while (cursor < end) {
            val closer = pending ?: mathCloser(text, cursor, end) ?: return null
            val body = if (pending == null) cursor + 2 else cursor
            val close = mathEnd(text, body, end, closer)
            if (close == -1) return closer
            cursor = close + closer.length
            while (cursor < end && text[cursor].isWhitespace()) cursor++
            pending = null
        }
        return pending
    }

    data class Destination(val url: String, val next: Int)

    /** Consume the outer ')' only after any balanced parentheses in the URL. */
    fun link(text: String, start: Int): Destination? {
        var depth = 0
        var cursor = start
        val destination = StringBuilder()
        while (cursor < text.length) {
            val c = text[cursor++]
            when (c) {
                '\r', '\n' -> return null
                '\\' -> if (cursor < text.length && text[cursor] in "()\\") {
                    destination.append(text[cursor++])
                    continue
                }
                '(' -> depth++
                ')' -> if (depth == 0) {
                    val url = destination.toString().trim()
                    if (!url.startsWith("https://") && !url.startsWith("http://")) return null
                    return Destination(url, cursor)
                } else depth--
            }
            destination.append(c)
        }
        return null
    }
}
