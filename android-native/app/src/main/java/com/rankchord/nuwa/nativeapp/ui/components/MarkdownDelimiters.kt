package com.rankchord.nuwa.nativeapp.ui.components

/**
 * 模块职责：流式 Markdown 分块器与最终 AST 渲染器共享的块级数学公式边界与平衡括号超链接定界器。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[NativeMarkdownView] 中的流式块切分器与行内链接解析器。
 *
 * 语法一致性核心约束：
 * - 流式增量切分阶段与静态完整渲染阶段必须对 `$$...$$` 及 `\[...\]` 公式块的闭合位置保持 100% 一致（跳过 `\` 转义字符），避免流式吐字完成瞬间公式块跳变。
 * - [link] 解析 Markdown 链接目标 `(...)` 时支持 URL 内部嵌套成对圆括号（如维基百科词条链接）与反斜杠转义，且仅放行显式 `http://`、`https://` 或 `mailto:` 协议以阻断 `javascript:` 等危险 Scheme。
 */
internal object MarkdownDelimiters {
    /** 识别 `start` 处是否为块级数学公式起点（`$$` 或 `\[`），并返回对应的闭合定界符字符串。 */
    fun mathCloser(text: String, start: Int, end: Int): String? = when {
        start + 2 > end -> null
        text.startsWith("$$", start) -> "$$"
        text.startsWith("\\[", start) -> "\\]"
        else -> null
    }

    /** 从 `start` 起向后扫描非转义的公式闭合定界符 `closer`，未闭合时返回 `-1`。 */
    fun mathEnd(text: String, start: Int, end: Int, closer: String): Int {
        var cursor = start
        while (cursor + 1 < end) {
            if (text.startsWith(closer, cursor)) return cursor
            cursor += if (text[cursor] == '\\') 2 else 1
        }
        return -1
    }

    /** 跨段落追踪尚未闭合的块级数学公式闭合符；若区间内全部公式均已闭合则返回 `null`。 */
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

    /** 解析成功后的安全超链接（`http://` / `https://` / `mailto:`）目标地址与紧随外层右括号之后的下一个字符索引。 */
    data class Destination(val url: String, val next: Int)

    /** 校验并裁剪安全超链接地址：仅允许非空且不含控制字符的 `http://`、`https://` 或 `mailto:` 地址，其余危险或相对路径一律返回 `null`。 */
    fun sanitizeSafeUrl(raw: String): String? {
        val url = raw.trim()
        if (url.isEmpty()) return null
        for (ch in url) {
            if (ch.code <= 0x1F || ch.code == 0x7F || ch.isWhitespace()) return null
        }
        return when {
            url.startsWith("https://", ignoreCase = true) && url.length > 8 -> url
            url.startsWith("http://", ignoreCase = true) && url.length > 7 -> url
            url.startsWith("mailto:", ignoreCase = true) && url.length > 7 &&
                !url.startsWith("mailto://", ignoreCase = true) -> url
            else -> null
        }
    }

    /** 解析从左括号之后 `start` 开始的 Markdown 链接目标，正确平衡 URL 内嵌括号并仅放行通过 [sanitizeSafeUrl] 校验的安全协议地址。 */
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
                    val safeUrl = sanitizeSafeUrl(destination.toString()) ?: return null
                    return Destination(safeUrl, cursor)
                } else depth--
            }
            destination.append(c)
        }
        return null
    }
}
