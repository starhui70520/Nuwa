package com.rankchord.nuwa.nativeapp.ui.components

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Typeface
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.TextPaint
import android.text.method.LinkMovementMethod
import android.text.style.BackgroundColorSpan
import android.text.style.ForegroundColorSpan
import android.text.style.RelativeSizeSpan
import android.text.style.ReplacementSpan
import android.text.style.StrikethroughSpan
import android.text.style.StyleSpan
import android.text.style.SubscriptSpan
import android.text.style.SuperscriptSpan
import android.text.style.TypefaceSpan
import android.text.style.URLSpan
import android.text.style.UnderlineSpan
import android.util.TypedValue
import android.view.MotionEvent
import android.view.View
import android.widget.TextView
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.InlineTextContent
import androidx.compose.foundation.text.appendInlineContent
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.Placeholder
import androidx.compose.ui.text.PlaceholderVerticalAlign
import androidx.compose.ui.text.PlatformTextStyle
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineBreak
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.text.style.BaselineShift
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.rankchord.nuwa.nativeapp.model.NuwaVisualTier
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaVisualTier
import com.rankchord.nuwa.nativeapp.ui.theme.LocalUseClassicTextView
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaSystemThemeFonts
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import kotlinx.coroutines.delay
import java.net.URI
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 模块职责：Nuwa 原生高性能 Markdown 块级/行内解析器、流式前缀增量切分器、纯原生 LaTeX 数学排版转换器、多语言代码语法高亮及双引擎（Compose Text / Classic TextView）视图渲染器。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatTimelineRows`、`LiveReplyRows`、`CharacterMessageRows`、`ReplyProcessView` 调用 [parseMarkdownBlocksCached]、[splitStreamingMarkdownPrefix]、
 *   [NativeMarkdownView] 与 [RenderNuwaMdBlock]；`TimelineProjection` 在后台线程预热 [parseMarkdownBlocksCached]；低内存时调用 [trimMarkdownMemoryCaches]。
 * - 下游依赖：共享 [MarkdownDelimiters] 处理数学公式块与嵌套括号链接边界，使用 `NuwaSystemThemeFonts` 直连系统字重渲染。
 *
 * UI线程与内存/帧率性能约束：
 * - 字符预算有界 LRU 缓存（`NuwaMemCache`）：块级 AST（上限 32 万字符）、行内富文本（上限 24 万字符）与代码高亮（上限 12 万字符）均按字符总权重淘汰，
 *   超长文本（>64K 块 / >16K 代码）自动绕过缓存，杜绝 10 万字长篇小说撑爆 Java 堆内存。
 * - O(1) 尾部流式增量切分（[splitStreamingMarkdownPrefix]）：将流式增长中的回复在顶层安全空行处切分为不可变 `stablePrefix` 与极短的 `activeTail`，
 *   历史已完成段落仅解析一次，每帧仅重解析与渐显末尾百余字活跃块，结合 210ms 逐波淡入（`StreamingRevealWave`）实现 120fps 丝滑吐字。
 * - 双渲染管线兼容：默认走纯 Compose Skia `Text` + `InlineTextContent` 角标气泡；若用户开启系统主题字体兼容开关（`LocalUseClassicTextView`），
 *   无缝切换至 [ClassicAndroidText]（`SpannableStringBuilder` + 自定义 `CitationBubbleSpan` 触控命中检测）。
 */

/** 将指定纯文本写入系统剪贴板。 */
fun copyToClipboard(context: Context, text: String) {
    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
    cm.setPrimaryClip(ClipData.newPlainText("Nuwa", text))
}

// MARK: - Preserved Legacy Exports for Unit Tests

internal sealed class MdSegment {
    data class Prose(val text: String) : MdSegment()
    data class CodeBlock(val language: String, val code: String) : MdSegment()
}

internal sealed class InlinePart {
    data class Plain(val text: String) : InlinePart()
    data class Code(val text: String) : InlinePart()
    data class BoldItalic(val text: String) : InlinePart()
    data class Bold(val text: String) : InlinePart()
    data class Italic(val text: String) : InlinePart()
    data class Strike(val text: String) : InlinePart()
    data class Link(val label: String, val url: String) : InlinePart()
    data class Math(val formula: String) : InlinePart()
    /** Safe, attribute-free inline HTML styles supported by the web renderer. */
    data class Styled(val tag: String, val text: String) : InlinePart()
    data class Citation(val index: Int) : InlinePart()
}

private val SAFE_INLINE_STYLE_TAGS = setOf("u", "ins", "mark", "b", "strong", "i", "em", "s", "del", "sup", "sub")

internal fun splitMarkdownSegments(raw: String): List<MdSegment> {
    if (raw.isEmpty()) return emptyList()
    val normalized = raw.replace("\r\n", "\n").replace('\r', '\n')
    val segments = mutableListOf<MdSegment>()
    val lines = normalized.split('\n')
    val proseBuf = StringBuilder()
    val codeBuf = StringBuilder()
    var inCode = false
    var fenceChar = '`'
    var fenceLen = 3
    var codeLang = ""

    fun flushProse() {
        val text = proseBuf.toString().trim('\n')
        if (text.isNotEmpty()) segments.add(MdSegment.Prose(text))
        proseBuf.clear()
    }

    for (line in lines) {
        val trimmed = line.trimStart()
        if (!inCode && (trimmed.startsWith("```") || trimmed.startsWith("~~~"))) {
            val ch = trimmed[0]
            val len = trimmed.takeWhile { it == ch }.length
            val rest = trimmed.drop(len)
            if (ch == '`' && rest.contains('`') && !rest.trimEnd().endsWith("`".repeat(len))) {
                if (proseBuf.isNotEmpty()) proseBuf.append('\n')
                proseBuf.append(line)
            } else if (rest.trimEnd().endsWith(ch.toString().repeat(len)) && rest.trimEnd().length > len) {
                flushProse()
                val inner = rest.trimEnd().dropLast(len).trim()
                segments.add(MdSegment.CodeBlock("", inner))
            } else {
                flushProse()
                inCode = true
                fenceChar = ch
                fenceLen = len
                codeLang = rest.trim()
                codeBuf.clear()
            }
        } else if (inCode && trimmed.startsWith(fenceChar.toString().repeat(fenceLen)) &&
            trimmed.trimEnd().all { it == fenceChar }
        ) {
            segments.add(MdSegment.CodeBlock(codeLang, codeBuf.toString().trimEnd('\n')))
            codeBuf.clear()
            inCode = false
            codeLang = ""
        } else if (inCode) {
            if (codeBuf.isNotEmpty()) codeBuf.append('\n')
            codeBuf.append(line)
        } else {
            if (proseBuf.isNotEmpty()) proseBuf.append('\n')
            proseBuf.append(line)
        }
    }
    if (inCode) {
        segments.add(MdSegment.CodeBlock(codeLang, codeBuf.toString().trimEnd('\n')))
    } else {
        flushProse()
    }
    return segments
}

// MARK: - Rich Block Markdown Parser (Headings, Lists, Blockquotes, Tables, Code, Block LaTeX, HR)

/** 不可变块级 Markdown 语法树节点（涵盖标题、段落、引用块、列表项、围栏代码、块级 LaTeX、GFM 表格与水平分割线），供 `LazyColumn` 按 `typeTag` 复用槽位。 */
@Immutable
sealed class NuwaMdBlock {
    abstract val typeTag: String

    @Immutable
    data class Heading(val level: Int, val text: String) : NuwaMdBlock() {
        override val typeTag: String get() = "md_heading"
    }

    @Immutable
    data class Paragraph(val text: String) : NuwaMdBlock() {
        override val typeTag: String get() = "md_para"
    }

    @Immutable
    data class Blockquote(val text: String) : NuwaMdBlock() {
        override val typeTag: String get() = "md_quote"
    }

    @Immutable
    data class ListItem(val marker: String, val text: String) : NuwaMdBlock() {
        override val typeTag: String get() = "md_list"
    }

    @Immutable
    data class Code(val language: String, val code: String) : NuwaMdBlock() {
        override val typeTag: String get() = "md_code"
    }

    @Immutable
    data class MathBlock(val formula: String) : NuwaMdBlock() {
        override val typeTag: String get() = "md_math"
    }

    @Immutable
    data class Table(val headers: List<String>, val rows: List<List<String>>) : NuwaMdBlock() {
        override val typeTag: String get() = "md_table"
    }

    @Immutable
    data object Divider : NuwaMdBlock() {
        override val typeTag: String get() = "md_hr"
    }
}

private class NuwaMemCache<K : Any, V : Any>(
    private val maxEntries: Int,
    private val maxWeight: Int,
    private val weightOf: (K, V) -> Int,
) {
    private val map = LinkedHashMap<K, V>(minOf(maxEntries, 128), 0.75f, true)
    private var currentWeight = 0

    @Synchronized
    fun get(key: K): V? = map[key]

    @Synchronized
    fun put(key: K, value: V) {
        val w = weightOf(key, value).coerceAtLeast(1)
        if (w > maxWeight) return
        val prev = map.put(key, value)
        if (prev != null) {
            currentWeight -= weightOf(key, prev).coerceAtLeast(1)
        }
        currentWeight += w
        trimToBudget(maxEntries, maxWeight)
    }

    @Synchronized
    fun trimToFraction(fraction: Float) {
        val targetEntries = (maxEntries * fraction).toInt().coerceAtLeast(0)
        val targetWeight = (maxWeight * fraction).toInt().coerceAtLeast(0)
        trimToBudget(targetEntries, targetWeight)
    }

    @Synchronized
    fun clear() {
        map.clear()
        currentWeight = 0
    }

    private fun trimToBudget(entryLimit: Int, weightLimit: Int) {
        val iter = map.entries.iterator()
        while (iter.hasNext() && (map.size > entryLimit || currentWeight > weightLimit)) {
            val eldest = iter.next()
            currentWeight -= weightOf(eldest.key, eldest.value).coerceAtLeast(1)
            iter.remove()
        }
        if (currentWeight < 0) currentWeight = 0
    }
}

private const val MAX_CACHED_MARKDOWN_CHARS = 64_000

// Strict character-budgeted LRU caches so 100k+ char novels can never quietly bloat Java heap!
private val markdownBlocksCache = NuwaMemCache<String, List<NuwaMdBlock>>(
    maxEntries = 128,
    maxWeight = 320_000,
    weightOf = { k, _ -> k.length },
)
private val inlineAnnotatedCache = NuwaMemCache<String, AnnotatedString>(
    maxEntries = 512,
    maxWeight = 240_000,
    weightOf = { k, _ -> k.length },
)
private val codeHighlightCache = NuwaMemCache<String, AnnotatedString>(
    maxEntries = 64,
    maxWeight = 120_000,
    weightOf = { k, _ -> k.length },
)

/** 按需收缩或彻底清空进程级 Markdown 块解析、行内富文本与代码语法高亮三组内存缓存。 */
fun trimMarkdownMemoryCaches(aggressive: Boolean) {
    if (aggressive) {
        markdownBlocksCache.clear()
        inlineAnnotatedCache.clear()
        codeHighlightCache.clear()
    } else {
        markdownBlocksCache.trimToFraction(0.35f)
        inlineAnnotatedCache.trimToFraction(0.35f)
        codeHighlightCache.trimToFraction(0.35f)
    }
}

/** 预热只处理能实际进入缓存的正文，免去超长正文的首次无效解析。 */
internal fun prewarmMarkdownBlocks(rawInput: String) {
    if (rawInput.length <= MAX_CACHED_MARKDOWN_CHARS) parseMarkdownBlocksCached(rawInput)
}

/** 带线程安全字符权重 LRU 缓存的块级 Markdown 解析入口（超过 64,000 字符的超长文档不入缓存直接解析）。 */
fun parseMarkdownBlocksCached(rawInput: String): List<NuwaMdBlock> {
    if (rawInput.isEmpty()) return emptyList()
    if (rawInput.length <= MAX_CACHED_MARKDOWN_CHARS) {
        markdownBlocksCache.get(rawInput)?.let { return it }
    }
    val parsed = parseMarkdownBlocks(rawInput)
    if (rawInput.length <= MAX_CACHED_MARKDOWN_CHARS) {
        markdownBlocksCache.put(rawInput, parsed)
    }
    return parsed
}

private fun lineContainsPipe(raw: String, start: Int, end: Int): Boolean {
    var k = start
    while (k < end) {
        if (raw[k] == '|') return true
        k += 1
    }
    return false
}

private fun isStandaloneSafeBlockLine(raw: String, s: Int, e: Int): Boolean {
    if (s >= e || lineContainsPipe(raw, s, e)) return false
    val first = raw[s]
    // Bullet list item (`- `, `* `, `• `)
    if ((first == '-' || first == '*' || first == '•') && s + 1 < e && raw[s + 1] == ' ') return true
    // Ordered list item (`1. `, `10. `, ...)
    if (first in '0'..'9') {
        var k = s
        while (k < e && raw[k] in '0'..'9') k += 1
        if (k + 1 < e && raw[k] == '.' && (raw[k + 1] == ' ' || raw[k + 1] == '\t')) return true
    }
    // ATX Heading (`# `..`###### `)
    if (first == '#') {
        var level = 0
        while (s + level < e && raw[s + level] == '#' && level < 7) level += 1
        if (level in 1..6 && s + level < e && (raw[s + level] == ' ' || raw[s + level] == '\t')) return true
    }
    // Horizontal rule (`---`, `___`, `***`)
    if ((first == '-' || first == '_' || first == '*') && e - s >= 3) {
        var k = s
        while (k < e && raw[k] == first) k += 1
        if (k == e) return true
    }
    return false
}

/**
 * Stateful incremental splitter for streaming Markdown replies (`O(Δ)` per append instead of rescanning from 0).
 * Keeps complete blocks — separated by blank lines, closed code fences, or standalone lines such as compact list items,
 * ATX headings, and horizontal rules (outside open code fences / display math / table headers) — in `stablePrefix`
 * while strictly guaranteeing `parseMarkdownBlocks(prefix) + parseMarkdownBlocks(tail) == parseMarkdownBlocks(raw)`.
 */
internal class StreamingMarkdownPrefixSplitter {
    private var scannedLineOffset = 0
    private var scannedTailSig = ""
    private var inCode = false
    private var fenceChar = ' '
    private var fenceLen = 0
    private var displayCloser: String? = null
    private var lastSafeSplit = 0
    private var pendingBlankSplit = -1
    private var pendingStandaloneSplit = -1

    fun reset() {
        scannedLineOffset = 0
        scannedTailSig = ""
        inCode = false
        fenceChar = ' '
        fenceLen = 0
        displayCloser = null
        lastSafeSplit = 0
        pendingBlankSplit = -1
        pendingStandaloneSplit = -1
    }

    fun findSplitIndex(raw: String): Int {
        val n = raw.length
        if (n == 0) {
            reset()
            return 0
        }
        val canResume = scannedLineOffset in 1..n &&
            scannedTailSig.isNotEmpty() &&
            raw.regionMatches(
                scannedLineOffset - scannedTailSig.length,
                scannedTailSig,
                0,
                scannedTailSig.length,
            )
        if (!canResume) {
            reset()
        }

        // Resolve any pending split boundary from a previously scanned trailing newline once follow-up chars arrive.
        if (pendingStandaloneSplit in 1 until n) {
            lastSafeSplit = pendingStandaloneSplit
            pendingStandaloneSplit = -1
        }
        if (pendingBlankSplit in 1 until n) {
            var ns = pendingBlankSplit
            while (ns < n && (raw[ns] == ' ' || raw[ns] == '\t')) ns += 1
            if (ns < n) {
                if (raw[ns] != '|') {
                    lastSafeSplit = pendingBlankSplit
                }
                pendingBlankSplit = -1
            }
        }

        var i = scannedLineOffset
        while (i < n) {
            val lineStart = i
            while (i < n && raw[i] != '\n') i += 1
            if (i >= n) {
                // Incomplete trailing line: stop here so next append resumes from `lineStart`.
                break
            }
            val lineEnd = if (i > lineStart && raw[i - 1] == '\r') i - 1 else i
            val nextLineStart = i + 1

            var s = lineStart
            while (s < lineEnd && (raw[s] == ' ' || raw[s] == '\t')) s += 1
            var e = lineEnd
            while (e > s && (raw[e - 1] == ' ' || raw[e - 1] == '\t')) e -= 1

            if (s == e) {
                if (!inCode && displayCloser == null) {
                    if (nextLineStart < n) {
                        var ns = nextLineStart
                        while (ns < n && (raw[ns] == ' ' || raw[ns] == '\t')) ns += 1
                        if (ns < n) {
                            if (raw[ns] != '|') lastSafeSplit = nextLineStart
                        } else {
                            pendingBlankSplit = nextLineStart
                        }
                    } else {
                        pendingBlankSplit = nextLineStart
                    }
                }
                i = nextLineStart
                scannedLineOffset = nextLineStart
                continue
            }

            val firstCh = raw[s]
            if (!inCode && displayCloser == null && (firstCh == '`' || firstCh == '~')) {
                var count = 0
                while (s + count < e && raw[s + count] == firstCh) count += 1
                if (count >= 3) {
                    val after = raw.substring(s + count, e)
                    val token = firstCh.toString().repeat(count)
                    val isSingleLineClosed = after.endsWith(token) && after.length > count
                    if (isSingleLineClosed) {
                        if (nextLineStart < n) lastSafeSplit = nextLineStart else pendingStandaloneSplit = nextLineStart
                    } else if (firstCh == '~' || !after.contains('`')) {
                        inCode = true
                        fenceChar = firstCh
                        fenceLen = count
                    }
                    i = nextLineStart
                    scannedLineOffset = nextLineStart
                    continue
                }
            } else if (inCode && firstCh == fenceChar) {
                var count = 0
                while (s + count < e && raw[s + count] == fenceChar) count += 1
                if (count >= fenceLen && s + count == e) {
                    inCode = false
                    fenceLen = 0
                    if (displayCloser == null) {
                        if (nextLineStart < n) lastSafeSplit = nextLineStart else pendingStandaloneSplit = nextLineStart
                    }
                }
                i = nextLineStart
                scannedLineOffset = nextLineStart
                continue
            }

            if (!inCode) {
                val hadMath = displayCloser != null
                displayCloser = MarkdownDelimiters.remainingMath(raw, s, e, displayCloser)
                if (!hadMath && displayCloser == null && isStandaloneSafeBlockLine(raw, s, e)) {
                    if (nextLineStart < n) {
                        lastSafeSplit = nextLineStart
                    } else {
                        pendingStandaloneSplit = nextLineStart
                    }
                }
            }

            i = nextLineStart
            scannedLineOffset = nextLineStart
        }

        if (scannedLineOffset > 0) {
            val sigStart = (scannedLineOffset - 48).coerceAtLeast(0)
            scannedTailSig = raw.substring(sigStart, scannedLineOffset)
        } else {
            scannedTailSig = ""
        }
        return if (lastSafeSplit in 1 until n) lastSafeSplit else 0
    }
}

private const val STREAMING_CHUNK_MIN_CHARS = 480
private const val STREAMING_SPLIT_LOOKAHEAD = 64
internal const val STREAMING_SPLIT_MIN_LENGTH = STREAMING_CHUNK_MIN_CHARS + STREAMING_SPLIT_LOOKAHEAD

/**
 * Finds a safe sentence/line split offset within `[minChars, maxChars]` of an ultra-long streaming plain paragraph
 * so `LiveReplyRows` can freeze completed chunks into `LazyColumn` without breaking inline Markdown delimiters.
 * Returns `0` if no balanced boundary exists in that window.
 */
internal fun findSafeStreamingParagraphSplit(text: String, minChars: Int = STREAMING_CHUNK_MIN_CHARS, maxChars: Int = 640): Int {
    val n = text.length
    if (n < minChars + STREAMING_SPLIT_LOOKAHEAD) return 0
    val limit = minOf(maxChars, n - 32)
    if (limit < minChars) return 0

    var inBacktick = false
    var backtickLen = 0
    var inDollarMath = false
    var dollarMathLen = 0
    var inParenMath = false
    var inBracketMath = false
    var boldStar = false
    var boldUnder = false
    var strike = false
    var singleStar = false
    var bracketDepth = 0
    var parenDepth = 0
    var bestSplit = 0

    var i = 0
    while (i < limit) {
        val c = text[i]
        if (c == '\\' && !inBacktick && i + 1 < n) {
            val next = text[i + 1]
            if (!inDollarMath) {
                if (next == '(' && !inBracketMath) inParenMath = true
                else if (next == ')' && inParenMath) inParenMath = false
                else if (next == '[' && !inParenMath) inBracketMath = true
                else if (next == ']' && inBracketMath) inBracketMath = false
            }
            i += 2
            continue
        }
        if (c == '`') {
            var count = 0
            while (i + count < n && text[i + count] == '`') count += 1
            if (!inBacktick) {
                inBacktick = true
                backtickLen = count
            } else if (count == backtickLen) {
                inBacktick = false
                backtickLen = 0
            }
            i += count
            continue
        }
        if (!inBacktick) {
            if (c == '$' && !inParenMath && !inBracketMath) {
                val count = if (i + 1 < n && text[i + 1] == '$') 2 else 1
                if (!inDollarMath) {
                    inDollarMath = true
                    dollarMathLen = count
                } else if (count == dollarMathLen) {
                    inDollarMath = false
                    dollarMathLen = 0
                }
                i += count
                continue
            }
            val inMath = inDollarMath || inParenMath || inBracketMath
            if (!inMath) {
                if (c == '*' && i + 1 < n && text[i + 1] == '*') {
                    boldStar = !boldStar
                    i += 2
                    continue
                }
                if (c == '_' && i + 1 < n && text[i + 1] == '_') {
                    boldUnder = !boldUnder
                    i += 2
                    continue
                }
                if (c == '~' && i + 1 < n && text[i + 1] == '~') {
                    strike = !strike
                    i += 2
                    continue
                }
                if (c == '*') {
                    singleStar = !singleStar
                    i += 1
                    continue
                }
                if (c == '[') bracketDepth += 1
                else if (c == ']' && bracketDepth > 0) bracketDepth -= 1
                else if (c == '(' && bracketDepth == 0) parenDepth += 1
                else if (c == ')' && parenDepth > 0) parenDepth -= 1
            }
        }

        val nextPos = i + 1
        if (nextPos >= minChars &&
            !inBacktick && !inDollarMath && !inParenMath && !inBracketMath &&
            !boldStar && !boldUnder && !strike && !singleStar &&
            bracketDepth == 0 && parenDepth == 0
        ) {
            val isBoundary = when (c) {
                '\n', '。', '！', '？', '；' -> true
                '.', '!', '?' -> nextPos < n && (text[nextPos] == ' ' || text[nextPos] == '\n')
                else -> false
            }
            if (isBoundary) {
                bestSplit = if ((c == '.' || c == '!' || c == '?') && nextPos < n && text[nextPos] == ' ') {
                    nextPos + 1
                } else {
                    nextPos
                }
            }
        }
        i = nextPos
    }
    return bestSplit
}

/**
 * Splits an actively streaming Markdown reply into:
 * - `first` (`stablePrefix`): immutable completed blocks before the last safe split boundary
 *   (outside open code fences / display math blocks / table headers), so they are parsed once and never re-parsed.
 * - `second` (`activeTail`): only the currently growing last block (typically < 200 chars).
 */
fun splitStreamingMarkdownPrefix(raw: String): Pair<String, String> {
    if (raw.isEmpty()) return "" to ""
    val split = StreamingMarkdownPrefixSplitter().findSplitIndex(raw)
    return if (split in 1 until raw.length) {
        raw.substring(0, split) to raw.substring(split)
    } else {
        "" to raw
    }
}

private const val STREAM_FADE_DURATION_NANOS = 210_000_000L

private data class StreamingRevealWave(
    val start: Int,
    val end: Int,
    val bornNanos: Long,
)

private val CITATION_TAG_REGEX = Regex("""\[citation:(\d+)\]""")
private val ORDERED_LIST_REGEX = Regex("""^(\d+\.)\s+(.*)$""")
private val TABLE_SEP_REGEX = Regex("""^\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?$""")
private val HR_REGEX = Regex("""^(?:---+|___+|\*\*\*+)$""")
private val BR_ONLY_LINE_REGEX = Regex("""^(?:<br\s*/?>\s*)+$""", RegexOption.IGNORE_CASE)
private val WHITESPACE_REGEX = Regex("""\s+""")

/**
 * Canonical DeepSeek-authentic vertical gap (in base dp at 1.0x font scale) before [block]
 * when preceded by [previous]. Matches `chat-demo/src/components/markdown/markdown.css` so
 * consecutive paragraphs always show unmistakable blank-line separation instead of crowding together.
 */
internal fun markdownBlockTopGapDp(
    block: NuwaMdBlock,
    previous: NuwaMdBlock?,
    muted: Boolean = false,
    classicUi: Boolean = false,
): Float {
    if (previous == null) return 0f
    if (muted) {
        return when {
            block is NuwaMdBlock.ListItem && previous is NuwaMdBlock.ListItem -> 4f
            block is NuwaMdBlock.Heading -> 14f
            else -> 12f
        }
    }
    return when {
        block is NuwaMdBlock.Heading && block.level <= 3 -> if (classicUi) 32f else 24f
        block is NuwaMdBlock.Heading -> 16f
        block is NuwaMdBlock.ListItem && previous is NuwaMdBlock.ListItem -> 6f
        block is NuwaMdBlock.ListItem && previous is NuwaMdBlock.Heading && previous.level >= 4 -> 8f
        block is NuwaMdBlock.Divider -> if (classicUi) 20f else 16f
        else -> if (classicUi) 16f else 15f
    }
}

private fun matchInlineBrLength(text: String, start: Int): Int {
    val n = text.length
    if (start + 3 >= n || text[start] != '<') return 0
    val c1 = text[start + 1]
    val c2 = text[start + 2]
    if ((c1 != 'b' && c1 != 'B') || (c2 != 'r' && c2 != 'R')) return 0
    var j = start + 3
    while (j < n && (text[j] == ' ' || text[j] == '\t')) j += 1
    if (j < n && text[j] == '/') j += 1
    while (j < n && (text[j] == ' ' || text[j] == '\t')) j += 1
    return if (j < n && text[j] == '>') (j - start + 1) else 0
}

internal fun parseMarkdownBlocks(rawInput: String): List<NuwaMdBlock> {
    if (rawInput.isEmpty()) return emptyList()
    val cleaned = rawInput.replace("\r\n", "\n").replace('\r', '\n')
    val lines = cleaned.split('\n').toMutableList()
    val result = mutableListOf<NuwaMdBlock>()
    val paraBuf = mutableListOf<String>()

    fun flushPara() {
        val joined = paraBuf.joinToString("\n").trim()
        if (joined.isNotEmpty()) result.add(NuwaMdBlock.Paragraph(joined))
        paraBuf.clear()
    }

    var i = 0
    while (i < lines.size) {
        val line = lines[i]
        val trimmed = line.trim()

        if (trimmed.isEmpty() || BR_ONLY_LINE_REGEX.matches(trimmed)) {
            flushPara()
            i += 1
            continue
        }

        // Fenced code block (supports ```, ~~~, and 4+ nested backtick/tilde fences + single-line fences)
        val fenceChar = trimmed.firstOrNull()
        if (fenceChar == '`' || fenceChar == '~') {
            val fenceLen = trimmed.takeWhile { it == fenceChar }.length
            if (fenceLen >= 3) {
                val fenceToken = fenceChar.toString().repeat(fenceLen)
                val afterOpen = trimmed.substring(fenceLen)
                // Single-line closed fence e.g. ```text```
                if (afterOpen.endsWith(fenceToken) && afterOpen.length > fenceLen) {
                    val inner = afterOpen.dropLast(fenceLen).trim()
                    flushPara()
                    result.add(NuwaMdBlock.Code("", inner))
                    i += 1
                    continue
                }
                if (fenceChar == '~' || !afterOpen.contains('`')) {
                    flushPara()
                    val lang = afterOpen.trim().split(WHITESPACE_REGEX).firstOrNull().orEmpty()
                    val codeBuf = mutableListOf<String>()
                    i += 1
                    while (i < lines.size) {
                        val candidate = lines[i].trim()
                        val closeLen = candidate.takeWhile { it == fenceChar }.length
                        if (closeLen >= fenceLen && candidate.length == closeLen) {
                            i += 1
                            break
                        }
                        codeBuf.add(lines[i])
                        i += 1
                    }
                    result.add(NuwaMdBlock.Code(lang, codeBuf.joinToString("\n")))
                    continue
                }
            }
        }

        val closer = MarkdownDelimiters.mathCloser(trimmed, 0, trimmed.length)
        if (closer != null) {
            flushPara()
            val mathBuf = mutableListOf<String>()
            var current = trimmed.substring(2)
            while (true) {
                val close = MarkdownDelimiters.mathEnd(current, 0, current.length, closer)
                if (close >= 0) {
                    mathBuf.add(current.substring(0, close))
                    val suffix = current.substring(close + closer.length).trimStart()
                    // Reparse the part after the delimiter so even an adjacent block survives.
                    if (suffix.isEmpty()) i++ else lines[i] = suffix
                    break
                }
                mathBuf.add(current)
                i++
                if (i == lines.size) break
                current = lines[i]
            }
            result.add(NuwaMdBlock.MathBlock(mathBuf.joinToString("\n").trim()))
            continue
        }

        // Horizontal rule
        if (HR_REGEX.matches(trimmed)) {
            flushPara()
            result.add(NuwaMdBlock.Divider)
            i += 1
            continue
        }

        // ATX Heading (# to ######)
        if (trimmed.startsWith("#")) {
            val level = trimmed.takeWhile { it == '#' }.length
            if (level in 1..6 && trimmed.length > level && trimmed[level] in " \t") {
                flushPara()
                result.add(NuwaMdBlock.Heading(level, trimmed.substring(level + 1).trim()))
                i += 1
                continue
            }
        }

        // GFM Table
        if (trimmed.contains('|') && i + 1 < lines.size && TABLE_SEP_REGEX.matches(lines[i + 1].trim())) {
            flushPara()
            val headers = splitTableRow(trimmed)
            val rows = mutableListOf<List<String>>()
            i += 2
            while (i < lines.size && lines[i].trim().contains('|')) {
                rows.add(splitTableRow(lines[i].trim()))
                i += 1
            }
            result.add(NuwaMdBlock.Table(headers, rows))
            continue
        }

        // Blockquote
        if (trimmed.startsWith(">")) {
            flushPara()
            val quoteLines = mutableListOf<String>()
            while (i < lines.size && lines[i].trimStart().startsWith(">")) {
                quoteLines.add(lines[i].trimStart().removePrefix(">").removePrefix(" "))
                i += 1
            }
            result.add(NuwaMdBlock.Blockquote(quoteLines.joinToString("\n")))
            continue
        }

        // Bullet list
        if (trimmed.startsWith("- ") || trimmed.startsWith("* ") || trimmed.startsWith("• ")) {
            flushPara()
            result.add(NuwaMdBlock.ListItem("•", trimmed.substring(2)))
            i += 1
            continue
        }

        // Ordered list
        val orderedMatch = ORDERED_LIST_REGEX.matchEntire(trimmed)
        if (orderedMatch != null) {
            flushPara()
            result.add(NuwaMdBlock.ListItem(orderedMatch.groupValues[1], orderedMatch.groupValues[2]))
            i += 1
            continue
        }

        paraBuf.add(line)
        i += 1
    }

    flushPara()
    return result
}

private fun splitTableRow(row: String): List<String> =
    row.trim().removePrefix("|").removeSuffix("|").split('|').map { it.trim() }

// MARK: - Inline Parser (Code, BoldItalic, Bold, Italic, Strike, Link, Inline LaTeX $...$ & \(...\))

internal fun parseInlineParts(text: String): List<InlinePart> {
    val out = mutableListOf<InlinePart>()
    val plain = StringBuilder()
    var i = 0
    val n = text.length

    fun flushPlain() {
        if (plain.isNotEmpty()) {
            out.add(InlinePart.Plain(plain.toString()))
            plain.clear()
        }
    }

    while (i < n) {
        val c = text[i]
        // Inline code
        if (c == '`') {
            val end = text.indexOf('`', i + 1)
            if (end > i + 1) {
                flushPlain()
                out.add(InlinePart.Code(text.substring(i + 1, end)))
                i = end + 1
                continue
            }
        }
        // Inline LaTeX \(...\)
        if (c == '\\' && i + 1 < n && text[i + 1] == '(') {
            val end = text.indexOf("\\)", i + 2)
            if (end > i + 2) {
                flushPlain()
                out.add(InlinePart.Math(text.substring(i + 2, end)))
                i = end + 2
                continue
            }
        }
        // Inline LaTeX $...$ (single dollar, non-currency heuristic)
        if (c == '$' && (i + 1 < n && text[i + 1] != '$' && text[i + 1] != ' ')) {
            val end = text.indexOf('$', i + 1)
            if (end > i + 1 && text[end - 1] != ' ' && !text.substring(i + 1, end).contains('\n')) {
                val inside = text.substring(i + 1, end)
                val looksCurrency = inside.all { it.isDigit() || it == '.' || it == ',' }
                if (!looksCurrency) {
                    flushPlain()
                    out.add(InlinePart.Math(inside))
                    i = end + 1
                    continue
                }
            }
        }
        // BoldItalic ***...***
        if (text.startsWith("***", i)) {
            val end = text.indexOf("***", i + 3)
            if (end > i + 3) {
                flushPlain()
                out.add(InlinePart.BoldItalic(text.substring(i + 3, end)))
                i = end + 3
                continue
            }
        }
        // Bold **...**
        if (text.startsWith("**", i)) {
            val end = text.indexOf("**", i + 2)
            if (end > i + 2) {
                flushPlain()
                out.add(InlinePart.Bold(text.substring(i + 2, end)))
                i = end + 2
                continue
            }
        }
        // Strike ~~...~~
        if (text.startsWith("~~", i)) {
            val end = text.indexOf("~~", i + 2)
            if (end > i + 2) {
                flushPlain()
                out.add(InlinePart.Strike(text.substring(i + 2, end)))
                i = end + 2
                continue
            }
        }
        // Inline citation badge [citation:N]
        if (c == '[' && text.startsWith("[citation:", i)) {
            val numStart = i + 10
            var numEnd = numStart
            while (numEnd < n && text[numEnd] in '0'..'9') numEnd += 1
            if (numEnd > numStart && numEnd < n && text[numEnd] == ']') {
                val num = text.substring(numStart, numEnd).toIntOrNull()
                if (num != null && num > 0) {
                    flushPlain()
                    out.add(InlinePart.Citation(num))
                    i = numEnd + 1
                    continue
                }
            }
        }
        // Link [label](url)
        if (c == '[') {
            val closeBracket = text.indexOf(']', i + 1)
            if (closeBracket > i + 1 && closeBracket + 1 < n && text[closeBracket + 1] == '(') {
                val destination = MarkdownDelimiters.link(text, closeBracket + 2)
                if (destination != null) {
                    flushPlain()
                    out.add(InlinePart.Link(text.substring(i + 1, closeBracket), destination.url))
                    i = destination.next
                    continue
                }
            }
        }
        // HTML inline line break <br> / <br/> (outside backtick code spans)
        if (c == '<') {
            // Safe, attribute-free inline styles. Unknown tags and tags with attributes
            // remain literal text, while the allowlist is rendered as native spans.
            val openingEnd = text.indexOf('>', i + 1)
            if (openingEnd > i + 1) {
                val tag = text.substring(i + 1, openingEnd).trim().lowercase()
                if (tag in SAFE_INLINE_STYLE_TAGS && tag.none { it.isWhitespace() }) {
                    val closing = "</$tag>"
                    val closeStart = text.indexOf(closing, openingEnd + 1, ignoreCase = true)
                    if (closeStart > openingEnd + 1) {
                        flushPlain()
                        out.add(InlinePart.Styled(tag, text.substring(openingEnd + 1, closeStart)))
                        i = closeStart + closing.length
                        continue
                    }
                }
            }
            val brLen = matchInlineBrLength(text, i)
            if (brLen > 0) {
                plain.append('\n')
                i += brLen
                continue
            }
        }
        // Italic *...*
        if (c == '*' && (i + 1 < n && text[i + 1] != '*' && text[i + 1] != ' ')) {
            val end = text.indexOf('*', i + 1)
            if (end > i + 1 && text[end - 1] != ' ') {
                flushPlain()
                out.add(InlinePart.Italic(text.substring(i + 1, end)))
                i = end + 1
                continue
            }
        }
        plain.append(c)
        i += 1
    }
    flushPlain()
    return out
}

// MARK: - Native LaTeX Pretty-Renderer (Greek, Operators, Fractions, Sqrt, Sup/Sub, Colorbox)

/**
 * 纯原生零 WebView 开销的 LaTeX 数学公式美化转换器：
 * 支持希腊字母、微积分/集合/逻辑算子、`cases` 分段函数花括号、`pmatrix`/`bmatrix`/`array` 矩阵排版、多层嵌套分式/根式、上下标 Unicode 映射及 `\colorbox`/`\fcolorbox` 高亮卡片提取。
 */
object LatexFormatter {
    private val SYMBOLS = mapOf(
        "alpha" to "α", "beta" to "β", "gamma" to "γ", "delta" to "δ", "epsilon" to "ε", "varepsilon" to "ε",
        "zeta" to "ζ", "eta" to "η", "theta" to "θ", "vartheta" to "ϑ", "iota" to "ι", "kappa" to "κ",
        "lambda" to "λ", "mu" to "μ", "nu" to "ν", "xi" to "ξ", "pi" to "π", "rho" to "ρ", "sigma" to "σ",
        "tau" to "τ", "upsilon" to "υ", "phi" to "φ", "varphi" to "ϕ", "chi" to "χ", "psi" to "ψ", "omega" to "ω",
        "Gamma" to "Γ", "Delta" to "Δ", "Theta" to "Θ", "Lambda" to "Λ", "Xi" to "Ξ", "Pi" to "Π",
        "Sigma" to "Σ", "Phi" to "Φ", "Psi" to "Ψ", "Omega" to "Ω",
        "infty" to "∞", "pm" to "±", "mp" to "∓", "times" to "×", "div" to "÷", "cdot" to "·", "cdots" to "⋯",
        "ldots" to "…", "dots" to "…", "leq" to "≤", "le" to "≤", "geq" to "≥", "ge" to "≥", "neq" to "≠", "ne" to "≠",
        "approx" to "≈", "equiv" to "≡", "sim" to "∼", "propto" to "∝", "subset" to "⊂", "subseteq" to "⊆",
        "supset" to "⊃", "supseteq" to "⊇", "in" to "∈", "notin" to "∉", "cup" to "∪", "cap" to "∩",
        "emptyset" to "∅", "forall" to "∀", "exists" to "∃", "nabla" to "∇", "partial" to "∂",
        "sum" to "∑", "prod" to "∏", "int" to "∫", "iint" to "∬", "oint" to "∮",
        "mid" to "∣", "vert" to "∣", "lvert" to "∣", "rvert" to "∣", "nmid" to "∤",
        "rightarrow" to "→", "to" to "→", "leftarrow" to "←", "leftrightarrow" to "↔",
        "Rightarrow" to "⇒", "Leftarrow" to "⇐", "Leftrightarrow" to "⇔", "iff" to "⇔", "mapsto" to "↦",
        "quad" to "  ", "qquad" to "    ", "," to " ", ";" to " ", " " to " ",
        "degree" to "°", "angle" to "∠", "perp" to "⊥", "parallel" to "∥", "therefore" to "∴", "because" to "∵",
        "star" to "★", "bullet" to "•", "circ" to "∘", "oplus" to "⊕", "otimes" to "⊗",
    )

    private val SUPERSCRIPTS = mapOf(
        '0' to '⁰', '1' to '¹', '2' to '²', '3' to '³', '4' to '⁴', '5' to '⁵', '6' to '⁶', '7' to '⁷', '8' to '⁸', '9' to '⁹',
        '+' to '⁺', '-' to '⁻', '=' to '⁼', '(' to '⁽', ')' to '⁾', 'n' to 'ⁿ', 'i' to 'ⁱ', 'x' to 'ˣ',
    )
    private val SUBSCRIPTS = mapOf(
        '0' to '₀', '1' to '₁', '2' to '₂', '3' to '₃', '4' to '₄', '5' to '₅', '6' to '₆', '7' to '₇', '8' to '₈', '9' to '₉',
        '+' to '₊', '-' to '₋', '=' to '₌', '(' to '₍', ')' to '₎', 'a' to 'ₐ', 'e' to 'ₑ', 'i' to 'ᵢ', 'n' to 'ₙ', 'x' to 'ₓ',
    )

    private val FCOLORBOX_REGEX = Regex("""^\\fcolorbox\{([^}]*)\}\{([^}]*)\}\{([\s\S]+)\}$""")
    private val COLORBOX_REGEX = Regex("""^\\colorbox\{([^}]*)\}\{([\s\S]+)\}$""")
    private val CASES_REGEX = Regex("""\\begin\{cases\}([\s\S]*?)\\end\{cases\}""")
    private val MATRIX_REGEX = Regex("""\\begin\{(pmatrix|bmatrix|matrix|array)\}(?:\{[^}]*\})?([\s\S]*?)\\end\{\1\}""")
    private val BEGIN_ENV_REGEX = Regex("""\\begin\{(?:aligned|align\*?|equation\*?|gather\*?)\}(?:\{[^}]*\})?""")
    private val END_ENV_REGEX = Regex("""\\end\{(?:aligned|align\*?|equation\*?|gather\*?)\}""")
    private val COLOR_CMD_REGEX = Regex("""\\(?:colorbox|textcolor|fcolorbox)\{[^}]*\}(?:\{[^}]*\})?\{([^{}]*)\}""")
    private val TEXT_CMD_REGEX = Regex("""\\(?:text|textbf|textit|mathrm|mathbf|mathit|mathbb|mathcal|operatorname|fbox|underline|overline)\{([^{}]*)\}""")
    private val FRAC_REGEX = Regex("""\\(?:d|t|c)?frac\{([^{}]+)\}\{([^{}]+)\}""")
    private val SQRT_REGEX = Regex("""\\sqrt(?:\[([^\]]+)\])?\{([^{}]+)\}""")
    private val SYMBOL_CMD_REGEX = Regex("""\\([A-Za-z]+|[,; ])""")
    private val SUP_BRACE_REGEX = Regex("""\^\{([^{}]+)\}""")
    private val SUP_SINGLE_REGEX = Regex("""\^([0-9n+-])""")
    private val SUB_BRACE_REGEX = Regex("""_\{([^{}]+)\}""")
    private val SUB_SINGLE_REGEX = Regex("""_([0-9ainx+-])""")

    private fun consumeBraceGroup(input: String, start: Int): Pair<String, Int>? {
        if (start >= input.length || input[start] != '{') return null
        var depth = 0
        for (index in start until input.length) {
            when (input[index]) {
                '{' -> depth += 1
                '}' -> {
                    depth -= 1
                    if (depth == 0) return input.substring(start + 1, index) to (index + 1)
                }
            }
        }
        return null
    }

    /** Replaces nested brace commands without relying on a flat regex. */
    private fun replaceBraceCommand(input: String, command: String, arity: Int, replacement: (List<String>) -> String): String {
        var cursor = 0
        val result = StringBuilder(input.length)
        while (cursor < input.length) {
            val marker = "\\$command"
            val markerAt = input.indexOf(marker, cursor)
            if (markerAt < 0) {
                result.append(input.substring(cursor))
                break
            }
            result.append(input.substring(cursor, markerAt))
            var position = markerAt + marker.length
            val args = mutableListOf<String>()
            repeat(arity) {
                while (position < input.length && input[position].isWhitespace()) position += 1
                val group = consumeBraceGroup(input, position) ?: return@repeat
                args += group.first
                position = group.second
            }
            if (args.size != arity) {
                result.append(marker)
                cursor = markerAt + marker.length
            } else {
                result.append(replacement(args))
                cursor = position
            }
        }
        return result.toString()
    }

    data class ColorboxCard(
        val accentHex: String?,
        val body: String,
    )

    fun extractColorboxCard(raw: String): ColorboxCard? {
        val clean = raw.trim()
            .removePrefix("$$").removeSuffix("$$")
            .removePrefix("\\[").removeSuffix("\\]")
            .trim()
        val fMatch = FCOLORBOX_REGEX.matchEntire(clean)
        if (fMatch != null) {
            return ColorboxCard(
                accentHex = fMatch.groupValues[1].ifBlank { fMatch.groupValues[2] },
                body = toReadableMath(fMatch.groupValues[3]),
            )
        }
        val cMatch = COLORBOX_REGEX.matchEntire(clean)
        if (cMatch != null) {
            return ColorboxCard(
                accentHex = cMatch.groupValues[1],
                body = toReadableMath(cMatch.groupValues[2]),
            )
        }
        return null
    }

    fun toReadableMath(raw: String): String {
        var s = raw.trim()
            .removePrefix("$$").removeSuffix("$$")
            .removePrefix("\\[").removeSuffix("\\]")
            .removePrefix("\\(").removeSuffix("\\)")

        if (s.contains("\\begin{cases}")) {
            // Format cases environment with left brace prefix per row
            s = CASES_REGEX.replace(s) { m ->
                m.groupValues[1].trim().split("\\\\")
                    .map { row -> "⎧ " + row.replace("&", "  ").trim() }
                    .joinToString("\n")
            }
        }
        if (s.contains("\\begin{")) {
            // Format matrix/array environments with bracketed rows
            s = MATRIX_REGEX.replace(s) { m ->
                val env = m.groupValues[1]
                val (lBr, rBr) = when (env) {
                    "pmatrix" -> "(" to ")"
                    "bmatrix" -> "[" to "]"
                    else -> "│" to "│"
                }
                m.groupValues[2].trim().split("\\\\")
                    .filter { it.isNotBlank() }
                    .map { row -> "$lBr " + row.split("&").joinToString("   ") { it.trim() } + " $rBr" }
                    .joinToString("\n")
            }
            s = s.replace(BEGIN_ENV_REGEX, "").replace(END_ENV_REGEX, "")
        }

        if (s.contains('\\')) {
            s = s.replace("\\\\", "\n")
                .replace("&", "  ")
                .replace("\\left", "")
                .replace("\\right", "")

            // Handle nested fractions and roots before the legacy flat regex pass.
            // This keeps expressions such as `\\frac{P(B\\mid A)}{P(A)}` intact.
            repeat(4) {
                val previous = s
                s = replaceBraceCommand(s, "dfrac", 2) { args -> "(${args[0]}) / (${args[1]})" }
                s = replaceBraceCommand(s, "tfrac", 2) { args -> "(${args[0]}) / (${args[1]})" }
                s = replaceBraceCommand(s, "frac", 2) { args -> "(${args[0]}) / (${args[1]})" }
                s = replaceBraceCommand(s, "sqrt", 1) { args -> "√(${args[0]})" }
                if (s == previous) return@repeat
            }

            // Iteratively unwrap nested \text{...}, \textbf{...}, \mathrm{...}, \colorbox{c}{...}, \textcolor{c}{...}
            if (s.contains('{')) {
                repeat(4) {
                    val prev = s
                    s = COLOR_CMD_REGEX.replace(s) { it.groupValues[1] }
                    s = TEXT_CMD_REGEX.replace(s) { it.groupValues[1] }
                    if (s == prev) return@repeat
                }
                // Fractions \frac{a}{b} -> (a)/(b) across nested levels
                if (s.contains("frac{")) {
                    repeat(4) {
                        val prev = s
                        s = FRAC_REGEX.replace(s) { m ->
                            val a = m.groupValues[1].trim()
                            val b = m.groupValues[2].trim()
                            val aWrap = if (a.length > 2 && !a.startsWith("(")) "($a)" else a
                            val bWrap = if (b.length > 2 && !b.startsWith("(")) "($b)" else b
                            "$aWrap / $bWrap"
                        }
                        if (s == prev) return@repeat
                    }
                }
                // Sqrt \sqrt{x} -> √(x) across nested levels
                if (s.contains("\\sqrt")) {
                    repeat(3) {
                        val prev = s
                        s = SQRT_REGEX.replace(s) { m ->
                            val deg = m.groupValues[1]
                            val inner = m.groupValues[2]
                            val prefix = if (deg.isNotBlank()) "${toSup(deg)}√" else "√"
                            if (inner.length <= 2) "$prefix$inner" else "$prefix($inner)"
                        }
                        if (s == prev) return@repeat
                    }
                }
            }
            // Replace \command symbols
            s = SYMBOL_CMD_REGEX.replace(s) { m ->
                val cmd = m.groupValues[1]
                SYMBOLS[cmd] ?: cmd
            }
        }
        // Superscripts ^{...} or ^x
        if (s.contains('^')) {
            s = SUP_BRACE_REGEX.replace(s) { toSup(it.groupValues[1]) }
            s = SUP_SINGLE_REGEX.replace(s) { toSup(it.groupValues[1]) }
        }
        // Subscripts _{...} or _x
        if (s.contains('_')) {
            s = SUB_BRACE_REGEX.replace(s) { toSub(it.groupValues[1]) }
            s = SUB_SINGLE_REGEX.replace(s) { toSub(it.groupValues[1]) }
        }

        return s.replace("{", "").replace("}", "").trim()
    }

    private fun toSup(input: String): String =
        if (input.all { it in SUPERSCRIPTS }) input.map { SUPERSCRIPTS[it]!! }.joinToString("") else "^($input)"

    private fun toSub(input: String): String =
        if (input.all { it in SUBSCRIPTS }) input.map { SUBSCRIPTS[it]!! }.joinToString("") else "_($input)"
}

// MARK: - Syntax Highlighting (Matching GlassModifier.swift & MarkdownMessageView.swift)

private val CODE_TOKEN_REGEX = Regex(
    """(//[^\n]*|#[^\n]*|/\*[\s\S]*?\*/)|("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|\b(func|var|let|val|const|class|struct|enum|interface|protocol|extension|import|package|return|if|else|for|while|when|switch|case|break|continue|try|catch|throw|throws|async|await|suspend|public|private|internal|protected|override|open|sealed|data|object|companion|fun|def|from|as|in|is|not|and|or|true|false|null|nil|None|True|False|void|int|long|float|double|boolean|bool|string|String|Int|Boolean)\b|\b(\d+(?:\.\d+)?)\b"""
)

private fun highlightCode(code: String, palette: NuwaPalette): AnnotatedString {
    if (code.length > 16_000) return AnnotatedString(code)
    val cacheKey = "${palette.isDark}|$code"
    codeHighlightCache.get(cacheKey)?.let { return it }
    val result = buildAnnotatedString {
        append(code)
        for (m in CODE_TOKEN_REGEX.findAll(code)) {
            val color = when {
                m.groups[1] != null -> palette.syntaxComment
                m.groups[2] != null -> palette.syntaxString
                m.groups[3] != null -> palette.syntaxKeyword
                m.groups[4] != null -> palette.syntaxNumber
                else -> null
            }
            if (color != null) {
                addStyle(SpanStyle(color = color), m.range.first, m.range.last + 1)
            }
        }
    }
    codeHighlightCache.put(cacheKey, result)
    return result
}

// MARK: - Classic Android TextView Wrapper (Native Theme Font Support!)

private class ClassicTextState(
    var textRef: CharSequence? = null,
    var argb: Int = 0,
    var sizeDp: Float = -1f,
    var lineSpacing: Float = -1f,
    var bold: Boolean? = null,
    var maxLines: Int = -1,
    var selectable: Boolean? = null,
    var hasLinks: Boolean? = null,
    var onCitationClick: ((Int) -> Unit)? = null,
    var onOpenUrl: ((String) -> Unit)? = null,
)

/** 经典原生 `TextView` 模式下的安全 Markdown 超链接 Span：仅放行通过 [MarkdownDelimiters.sanitizeSafeUrl] 校验的 URL 并优先分发给视图绑定的 `onOpenUrl` 回调。 */
internal class SafeMarkdownUrlSpan(
    url: String,
    private val linkColorArgb: Int,
) : URLSpan(url) {
    override fun updateDrawState(ds: TextPaint) {
        super.updateDrawState(ds)
        ds.color = linkColorArgb
        ds.isUnderlineText = true
    }

    override fun onClick(widget: View) {
        val safe = MarkdownDelimiters.sanitizeSafeUrl(url) ?: return
        val handler = (widget.tag as? ClassicTextState)?.onOpenUrl
        if (handler != null) {
            handler(safe)
            return
        }
        super.onClick(widget)
    }
}

/** 基于原生 `android.widget.TextView` 封装的富文本组件（用于深度定制 ROM 字体兼容模式，通过 `ClassicTextState` 脏字段比对避免无效 `setText` 重排，并支持引用气泡角标与行内超链接点击分发）。 */
@Composable
fun ClassicAndroidText(
    text: CharSequence,
    modifier: Modifier = Modifier,
    baseTextSizeSp: Float = 16f,
    color: Color = LocalNuwaPalette.current.labelPrimary,
    bold: Boolean = false,
    selectable: Boolean = false,
    maxLines: Int = Int.MAX_VALUE,
    lineSpacingMultiplier: Float = 1.56f,
    onCitationClick: ((Int) -> Unit)? = null,
    onOpenUrl: ((String) -> Unit)? = null,
    selectionRow: Int = 0,
    selectionColumn: Int = 0,
) {
    val selectionNode = rememberSelectionNode(text, selectionRow, selectionColumn)
    val scale = LocalNuwaFontScale.current
    val argb = color.toArgb()
    val sizeDp = baseTextSizeSp * scale
    AndroidView(
        modifier = modifier.messageSelection(selectionNode),
        factory = { ctx ->
            TextView(ctx).apply {
                setTypeface(Typeface.DEFAULT, if (bold) Typeface.BOLD else Typeface.NORMAL)
                includeFontPadding = false
                setLineSpacing(0f, lineSpacingMultiplier)
                applySelectableMode(this, selectable, hasLinks = false)
                if (maxLines < Int.MAX_VALUE) {
                    this.maxLines = maxLines
                    ellipsize = android.text.TextUtils.TruncateAt.END
                }
                tag = ClassicTextState(
                    bold = bold,
                    lineSpacing = lineSpacingMultiplier,
                    maxLines = maxLines,
                    selectable = selectable,
                    hasLinks = false,
                    onCitationClick = onCitationClick,
                    onOpenUrl = onOpenUrl,
                )
            }
        },
        update = { tv ->
            selectionNode?.view = tv
            val st = (tv.tag as? ClassicTextState) ?: ClassicTextState().also { tv.tag = it }
            st.onCitationClick = onCitationClick
            st.onOpenUrl = onOpenUrl
            if (st.bold != bold) {
                st.bold = bold
                tv.setTypeface(Typeface.DEFAULT, if (bold) Typeface.BOLD else Typeface.NORMAL)
            }
            if (st.argb != argb) {
                st.argb = argb
                tv.setTextColor(argb)
            }
            if (st.sizeDp != sizeDp) {
                st.sizeDp = sizeDp
                tv.setTextSize(TypedValue.COMPLEX_UNIT_DIP, sizeDp)
            }
            if (st.lineSpacing != lineSpacingMultiplier) {
                st.lineSpacing = lineSpacingMultiplier
                tv.setLineSpacing(0f, lineSpacingMultiplier)
            }
            if (st.maxLines != maxLines) {
                st.maxLines = maxLines
                if (maxLines < Int.MAX_VALUE) {
                    tv.maxLines = maxLines
                    tv.ellipsize = android.text.TextUtils.TruncateAt.END
                } else {
                    tv.maxLines = Int.MAX_VALUE
                    tv.ellipsize = null
                }
            }
            val hasLinkSpans = text is Spanned &&
                text.getSpans(0, text.length, URLSpan::class.java).isNotEmpty()
            if (st.selectable != selectable || st.hasLinks != hasLinkSpans) {
                st.selectable = selectable
                st.hasLinks = hasLinkSpans
                applySelectableMode(tv, selectable, hasLinks = hasLinkSpans)
            }
            if (st.textRef !== text && (text is Spanned || tv.text.toString() != text.toString())) {
                st.textRef = text
                tv.text = text
            }
            val hasCitationSpans = text is Spanned &&
                text.getSpans(0, text.length, CitationBubbleSpan::class.java).isNotEmpty()
            if (hasCitationSpans && onCitationClick != null) {
                tv.setOnTouchListener { v, event ->
                    val view = v as TextView
                    val spanned = view.text as? Spanned ?: return@setOnTouchListener false
                    val layout = view.layout ?: return@setOnTouchListener false
                    val x = (event.x - view.totalPaddingLeft + view.scrollX).toInt().coerceAtLeast(0)
                    val y = (event.y - view.totalPaddingTop + view.scrollY).toInt().coerceAtLeast(0)
                    val line = layout.getLineForVertical(y)
                    val offset = layout.getOffsetForHorizontal(line, x.toFloat())
                    val spans = spanned.getSpans(
                        (offset - 1).coerceAtLeast(0),
                        (offset + 1).coerceAtMost(spanned.length),
                        CitationBubbleSpan::class.java,
                    )
                    val hit = spans.firstOrNull { span ->
                        val spanStart = spanned.getSpanStart(span)
                        if (spanStart < 0) return@firstOrNull false
                        val charX = layout.getPrimaryHorizontal(spanStart)
                        val slop = view.resources.displayMetrics.density * 8f
                        x >= charX - slop && x <= charX + span.lastMeasuredWidth + slop
                    }
                    when (event.actionMasked) {
                        MotionEvent.ACTION_DOWN -> hit != null
                        MotionEvent.ACTION_UP -> {
                            if (hit != null) {
                                (view.tag as? ClassicTextState)?.onCitationClick?.invoke(hit.citationNumber)
                                true
                            } else false
                        }
                        else -> false
                    }
                }
            } else {
                tv.setOnTouchListener(null)
            }
        },
    )
}

private fun applySelectableMode(tv: TextView, selectable: Boolean, hasLinks: Boolean = false) {
    if (selectable) {
        tv.setTextIsSelectable(true)
        if (hasLinks) {
            tv.linksClickable = true
        }
    } else if (hasLinks) {
        tv.setTextIsSelectable(false)
        tv.linksClickable = true
        tv.movementMethod = LinkMovementMethod.getInstance()
        tv.isLongClickable = false
    } else {
        tv.movementMethod = null
        tv.setTextIsSelectable(false)
        tv.isClickable = false
        tv.isLongClickable = false
        tv.isFocusable = false
    }
}

/** 根据 `LocalUseClassicTextView` 自动在原生 Compose `Text` 与 [ClassicAndroidText] 之间切换的自适应纯文本组件。 */
@Composable
fun AdaptiveNuwaText(
    text: String,
    useClassicTextView: Boolean = LocalUseClassicTextView.current,
    modifier: Modifier = Modifier,
    baseTextSizeSp: Float = 16f,
    color: Color = LocalNuwaPalette.current.labelPrimary,
    bold: Boolean = false,
    selectable: Boolean = false,
    maxLines: Int = Int.MAX_VALUE,
    lineSpacingMultiplier: Float = 1.42f,
    balanceLines: Boolean = false,
) {
    if (useClassicTextView) {
        ClassicAndroidText(
            text = text,
            modifier = modifier,
            baseTextSizeSp = baseTextSizeSp,
            color = color,
            bold = bold,
            selectable = selectable,
            maxLines = maxLines,
            lineSpacingMultiplier = lineSpacingMultiplier,
        )
    } else {
        val selectionNode = rememberSelectionNode(text)
        val node: @Composable () -> Unit = {
            Text(
                text = text,
                modifier = modifier.messageSelection(selectionNode),
                onTextLayout = { selectionNode?.layout = it },
                style = if (balanceLines) LocalTextStyle.current.copy(lineBreak = LineBreak.Heading) else LocalTextStyle.current,
                color = color,
                fontSize = baseTextSizeSp.sp,
                lineHeight = (baseTextSizeSp * lineSpacingMultiplier).sp,
                fontWeight = if (bold) FontWeight.SemiBold else FontWeight.Normal,
                fontFamily = if (bold) NuwaSystemThemeFonts.semiBold else NuwaSystemThemeFonts.regular,
                maxLines = maxLines,
                overflow = if (maxLines < Int.MAX_VALUE) TextOverflow.Ellipsis else TextOverflow.Clip,
            )
        }
        if (selectable) SelectionContainer { node() } else node()
    }
}

// MARK: - Complete Nuwa Markdown Message View

/** 完整多块 Markdown 消息视图（适合思考片段、折叠卡片或短文本整体渲染，底部可选附带引用来源横滑胶囊条）。 */
@Composable
fun NativeMarkdownView(
    markdown: String,
    useClassicTextView: Boolean = LocalUseClassicTextView.current,
    modifier: Modifier = Modifier,
    baseTextSizeSp: Float = 16f,
    textColor: Color = LocalNuwaPalette.current.labelPrimary,
    selectable: Boolean = false,
    citations: List<TextCitation> = emptyList(),
    onOpenUrl: ((String) -> Unit)? = null,
) {
    val blocks = remember(markdown) { parseMarkdownBlocksCached(markdown) }
    val fontScale = LocalNuwaFontScale.current
    val classicUi = LocalNuwaClassicUi.current
    val isMuted = baseTextSizeSp < 15f

    Column(
        modifier = modifier.fillMaxWidth(),
    ) {
        blocks.forEachIndexed { idx, block ->
            val topGapDp = if (idx == 0) 0f else markdownBlockTopGapDp(block, blocks[idx - 1], muted = isMuted, classicUi = classicUi) * fontScale
            Box(modifier = Modifier.fillMaxWidth().padding(top = topGapDp.dp)) {
                RenderNuwaMdBlock(
                    block = block,
                    useClassicTextView = useClassicTextView,
                    baseTextSizeSp = baseTextSizeSp,
                    textColor = textColor,
                    selectable = selectable,
                    onOpenUrl = onOpenUrl,
                )
            }
        }

        if (citations.isNotEmpty()) {
            Box(modifier = Modifier.padding(top = (10f * fontScale).dp)) {
                CitationChipsStrip(
                    citations = citations.take(8),
                    onOpenUrl = onOpenUrl,
                )
            }
        }
    }
}

/** 渲染单个 [NuwaMdBlock] 块级节点（可直接作为外层聊天时间线 `LazyColumn` 的独立虚拟化子行渲染超长回复）。 */
@Composable
fun RenderNuwaMdBlock(
    block: NuwaMdBlock,
    useClassicTextView: Boolean = LocalUseClassicTextView.current,
    baseTextSizeSp: Float = 16f,
    textColor: Color = LocalNuwaPalette.current.labelPrimary,
    selectable: Boolean = false,
    isStreamingTail: Boolean = false,
    validCitationCount: Int = 0,
    onCitationClick: ((Int) -> Unit)? = null,
    onOpenUrl: ((String) -> Unit)? = null,
    fitTextWidth: Boolean = false,
) {
    val palette = LocalNuwaPalette.current
    when (block) {
        is NuwaMdBlock.Heading -> {
            val mult = when (block.level) {
                1 -> 1.5f
                2 -> 1.375f
                3 -> 1.25f
                else -> 1.0f
            }
            InlineMarkdownText(
                raw = block.text,
                fitTextWidth = fitTextWidth,
                useClassicTextView = useClassicTextView,
                baseTextSizeSp = baseTextSizeSp * mult,
                textColor = textColor,
                bold = true,
                selectable = selectable,
                streamingFade = isStreamingTail,
                validCitationCount = validCitationCount,
                onCitationClick = onCitationClick,
                onOpenUrl = onOpenUrl,
            )
        }

        is NuwaMdBlock.Paragraph -> {
            InlineMarkdownText(
                raw = block.text,
                fitTextWidth = fitTextWidth,
                useClassicTextView = useClassicTextView,
                baseTextSizeSp = baseTextSizeSp,
                textColor = textColor,
                selectable = selectable,
                streamingFade = isStreamingTail,
                validCitationCount = validCitationCount,
                onCitationClick = onCitationClick,
                onOpenUrl = onOpenUrl,
            )
        }

        is NuwaMdBlock.Blockquote -> {
            val classicUi = LocalNuwaClassicUi.current
            val barColor = if (classicUi) palette.labelCaption else palette.brand.copy(alpha = 0.6f)
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(vertical = 2.dp)
                    .drawBehind {
                        if (classicUi) {
                            drawRect(
                                color = barColor,
                                topLeft = Offset.Zero,
                                size = Size(2.dp.toPx(), size.height),
                            )
                        } else {
                            drawRoundRect(
                                color = barColor,
                                topLeft = Offset.Zero,
                                size = Size(3.dp.toPx(), size.height),
                                cornerRadius = CornerRadius(2.dp.toPx()),
                            )
                        }
                    }
                    .padding(start = if (classicUi) 14.dp else 13.dp),
            ) {
                InlineMarkdownText(
                    raw = block.text,
                    useClassicTextView = useClassicTextView,
                    baseTextSizeSp = if (classicUi) baseTextSizeSp else baseTextSizeSp * 0.9375f,
                    textColor = palette.labelSecondary,
                    selectable = selectable,
                    streamingFade = isStreamingTail,
                    validCitationCount = validCitationCount,
                    onCitationClick = onCitationClick,
                    onOpenUrl = onOpenUrl,
                )
            }
        }

        is NuwaMdBlock.ListItem -> {
            val lineHeightMult = if (LocalNuwaClassicUi.current) 1.75f else 1.62f
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.Top,
            ) {
                Text(
                    text = block.marker,
                    fontSize = baseTextSizeSp.sp,
                    lineHeight = (baseTextSizeSp * lineHeightMult).sp,
                    color = palette.labelSecondary,
                    fontFamily = NuwaSystemThemeFonts.regular,
                    modifier = Modifier.widthIn(min = 16.dp),
                )
                InlineMarkdownText(
                    raw = block.text,
                    useClassicTextView = useClassicTextView,
                    baseTextSizeSp = baseTextSizeSp,
                    textColor = textColor,
                    selectable = selectable,
                    streamingFade = isStreamingTail,
                    validCitationCount = validCitationCount,
                    onCitationClick = onCitationClick,
                    onOpenUrl = onOpenUrl,
                    modifier = Modifier.weight(1f),
                )
            }
        }

        is NuwaMdBlock.Code -> {
            if (block.language.trim().lowercase() in setOf("mermaid", "mmd")) {
                MermaidDiagramCard(block.code, selectable = selectable)
            } else {
                CodeBlockCard(
                    language = block.language,
                    code = block.code,
                    codeFontSizeSp = baseTextSizeSp * 0.8125f,
                    selectable = selectable,
                )
            }
        }

        is NuwaMdBlock.MathBlock -> {
            LatexBlockCard(
                formula = block.formula,
                baseTextSizeSp = baseTextSizeSp,
                selectable = selectable,
            )
        }

        is NuwaMdBlock.Table -> {
            MarkdownTableView(
                headers = block.headers,
                rows = block.rows,
                fontSizeSp = baseTextSizeSp * 0.9375f,
                useClassicTextView = useClassicTextView,
                selectable = selectable,
                validCitationCount = validCitationCount,
                onCitationClick = onCitationClick,
                onOpenUrl = onOpenUrl,
            )
        }

        is NuwaMdBlock.Divider -> {
            HorizontalDivider(
                modifier = Modifier.padding(vertical = 4.dp),
                thickness = 0.75.dp,
                color = palette.controlBorder,
            )
        }
    }
}

@Composable
internal fun InlineMarkdownText(
    raw: String,
    useClassicTextView: Boolean,
    baseTextSizeSp: Float,
    textColor: Color,
    bold: Boolean = false,
    selectable: Boolean = false,
    streamingFade: Boolean = false,
    validCitationCount: Int = 0,
    onCitationClick: ((Int) -> Unit)? = null,
    onOpenUrl: ((String) -> Unit)? = null,
    modifier: Modifier = Modifier,
    fitTextWidth: Boolean = false,
    selectionRow: Int = 0,
    selectionColumn: Int = 0,
) {
    val textModifier = if (fitTextWidth) modifier else modifier.fillMaxWidth()
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val visualTier = LocalNuwaVisualTier.current
    val context = LocalContext.current
    val fallbackUriHandler = LocalUriHandler.current
    val safeUriHandler = remember(onOpenUrl, fallbackUriHandler) {
        object : UriHandler {
            override fun openUri(uri: String) {
                val safe = MarkdownDelimiters.sanitizeSafeUrl(uri) ?: return
                if (onOpenUrl != null) {
                    onOpenUrl(safe)
                } else {
                    runCatching { fallbackUriHandler.openUri(safe) }
                }
            }
        }
    }
    val effectiveLineHeightMult = if (classicUi) 1.75f else 1.62f
    val effectiveStreamingFade = streamingFade && !classicUi && visualTier != NuwaVisualTier.SMOOTH
    if (useClassicTextView) {
        val density = context.resources.displayMetrics.density
        val spanned = remember(raw, palette.isDark, classicUi, textColor, bold, validCitationCount, density) {
            buildInlineSpanned(raw, palette, textColor, bold, validCitationCount, density, classicUi)
        }
        ClassicAndroidText(
            text = spanned,
            selectionRow = selectionRow,
            selectionColumn = selectionColumn,
            modifier = textModifier,
            baseTextSizeSp = baseTextSizeSp,
            color = textColor,
            bold = bold,
            selectable = selectable,
            lineSpacingMultiplier = if (classicUi) 1.64f else 1.56f,
            onCitationClick = onCitationClick,
            onOpenUrl = onOpenUrl,
        )
    } else if (effectiveStreamingFade) {
        val built = remember(raw, palette.isDark, bold, validCitationCount) {
            buildInlineAnnotatedWithCitations(raw, palette, bold, validCitationCount, useCache = false)
        }
        val baseAnnotated = built.annotated
        val inlineContentMap = remember(built.citationNumbers, palette.isDark, classicUi, onCitationClick) {
            buildCitationInlineContentMap(built.citationNumbers, palette, classicUi, onCitationClick)
        }
        val fadeState = remember {
            object {
                var initialized = false
                var prevLen = 0
                val waves = ArrayList<StreamingRevealWave>(24)
            }
        }
        var waveActive by remember { mutableStateOf(false) }
        var frameNowNanos by remember { mutableLongStateOf(0L) }

        val curLen = baseAnnotated.length
        val syncNow = System.nanoTime()
        if (!fadeState.initialized) {
            fadeState.initialized = true
            if (curLen in 1..48) {
                fadeState.waves.add(StreamingRevealWave(0, curLen, syncNow))
                waveActive = true
            }
            fadeState.prevLen = curLen
        } else if (curLen > fadeState.prevLen) {
            fadeState.waves.add(StreamingRevealWave(fadeState.prevLen, curLen, syncNow))
            fadeState.prevLen = curLen
            waveActive = true
        } else if (curLen < fadeState.prevLen) {
            fadeState.prevLen = curLen
            val iter = fadeState.waves.iterator()
            while (iter.hasNext()) {
                if (iter.next().start >= curLen) iter.remove()
            }
        }

        LaunchedEffect(waveActive) {
            if (!waveActive) return@LaunchedEffect
            while (true) {
                val now = withFrameNanos { it }
                fadeState.waves.removeAll { (now - it.bornNanos) >= STREAM_FADE_DURATION_NANOS }
                frameNowNanos = now
                if (fadeState.waves.isEmpty()) {
                    waveActive = false
                    break
                }
            }
        }

        val displayText = if (fadeState.waves.isEmpty()) {
            baseAnnotated
        } else {
            val now = maxOf(frameNowNanos, syncNow)
            buildAnnotatedString {
                append(baseAnnotated)
                for (wave in fadeState.waves) {
                    val s = wave.start.coerceIn(0, curLen)
                    val e = wave.end.coerceIn(0, curLen)
                    if (e <= s) continue
                    val progress = ((now - wave.bornNanos).coerceAtLeast(0L).toFloat() / STREAM_FADE_DURATION_NANOS.toFloat())
                        .coerceIn(0f, 1f)
                    val eased = 1f - (1f - progress) * (1f - progress)
                    val alpha = (0.08f + 0.92f * eased).coerceIn(0.08f, 1f)
                    addStyle(SpanStyle(color = textColor.copy(alpha = alpha)), s, e)
                }
            }
        }

        CompositionLocalProvider(LocalUriHandler provides safeUriHandler) {
            Text(
                text = displayText,
                inlineContent = inlineContentMap,
                modifier = textModifier,
                color = textColor,
                fontSize = baseTextSizeSp.sp,
                lineHeight = (baseTextSizeSp * effectiveLineHeightMult).sp,
                fontWeight = if (bold) FontWeight.Bold else FontWeight.Normal,
                fontFamily = if (bold) NuwaSystemThemeFonts.bold else NuwaSystemThemeFonts.regular,
            )
        }
    } else {
        val built = remember(raw, palette.isDark, bold, validCitationCount, streamingFade) {
            buildInlineAnnotatedWithCitations(raw, palette, bold, validCitationCount, useCache = !streamingFade)
        }
        val inlineContentMap = remember(built.citationNumbers, palette.isDark, classicUi, onCitationClick) {
            buildCitationInlineContentMap(built.citationNumbers, palette, classicUi, onCitationClick)
        }
        val selectionNode = rememberSelectionNode(built.annotated.text, selectionRow, selectionColumn)
        val textNode: @Composable () -> Unit = {
            CompositionLocalProvider(LocalUriHandler provides safeUriHandler) {
                Text(
                    text = built.annotated,
                    inlineContent = inlineContentMap,
                    modifier = textModifier.messageSelection(selectionNode),
                    onTextLayout = { selectionNode?.layout = it },
                    color = textColor,
                    fontSize = baseTextSizeSp.sp,
                    lineHeight = (baseTextSizeSp * effectiveLineHeightMult).sp,
                    fontWeight = if (bold) FontWeight.Bold else FontWeight.Normal,
                    fontFamily = if (bold) NuwaSystemThemeFonts.bold else NuwaSystemThemeFonts.regular,
                )
            }
        }
        if (selectable) SelectionContainer { textNode() } else textNode()
    }
}

@Composable
private fun MermaidDiagramCard(code: String, selectable: Boolean = false) {
    val palette = LocalNuwaPalette.current
    val model = remember(code) { parseMermaidFlowchart(code) }
    val fallback: @Composable () -> Unit = {
        CodeBlockCard(language = "mermaid", code = code, codeFontSizeSp = 13f, selectable = selectable)
    }
    if (model == null || model.nodes.isEmpty() || model.edges.isEmpty()) {
        fallback()
        return
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(palette.codeBlockFill)
            .border(0.9.dp, palette.controlBorder, RoundedCornerShape(14.dp)),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(palette.codeBannerFill)
                .padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = "mermaid · ${if (model.direction == MermaidDirection.HORIZONTAL) "LR" else "TD"}",
                fontSize = 12.5.sp,
                fontFamily = FontFamily.Monospace,
                color = palette.labelSecondary,
            )
            Text(
                text = "原生图表",
                fontSize = 12.sp,
                color = palette.brandText,
            )
        }
        AndroidView(
            factory = { MermaidDiagramView(it) },
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 150.dp),
            update = { view ->
                view.setDiagram(
                    model = model,
                    background = palette.codeBlockFill.toArgb(),
                    nodeFill = palette.controlFill.toArgb(),
                    nodeBorder = palette.brandText.toArgb(),
                    textColor = palette.labelPrimary.toArgb(),
                    edgeColor = palette.labelSecondary.toArgb(),
                )
            },
        )
    }
}

private enum class MermaidDirection { VERTICAL, HORIZONTAL }

private enum class MermaidNodeShape { RECTANGLE, ROUND, DIAMOND, OVAL }

private data class MermaidNode(val id: String, var label: String, var shape: MermaidNodeShape)

private data class MermaidEdge(val from: String, val to: String, val label: String?)

private data class MermaidFlowchart(
    val direction: MermaidDirection,
    val nodes: List<MermaidNode>,
    val edges: List<MermaidEdge>,
)

private val MERMAID_NODE_TOKEN_REGEX = Regex("""([A-Za-z][\w-]*)\s*(\[[^\]]*\]|\{[^}]*\}|\(\([^)]*\)\)|\([^)]*\))""")
private val MERMAID_EDGE_REGEX = Regex(
    """([A-Za-z][\w-]*)(?:\s*(\[[^\]]*\]|\{[^}]*\}|\(\([^)]*\)\)|\([^)]*\)))?\s*(?:-+>|-+|=+>)\s*(?:\|([^|]*)\|\s*)?([A-Za-z][\w-]*)(?:\s*(\[[^\]]*\]|\{[^}]*\}|\(\([^)]*\)\)|\([^)]*\)))?""",
)
private fun parseMermaidFlowchart(source: String): MermaidFlowchart? {
    val lines = source.replace("\r\n", "\n").replace('\r', '\n').lines()
    val header = lines.firstOrNull { it.trim().isNotEmpty() }?.trim() ?: return null
    val direction = Regex("""^(?:flowchart|graph)\s+(LR|RL|TD|TB|BT)\b""", RegexOption.IGNORE_CASE)
        .find(header)?.groupValues?.getOrNull(1)?.uppercase()
        ?.let { if (it == "LR" || it == "RL") MermaidDirection.HORIZONTAL else MermaidDirection.VERTICAL }
        ?: return null
    val nodes = linkedMapOf<String, MermaidNode>()
    val edges = linkedSetOf<MermaidEdge>()

    fun readNode(id: String, token: String?) {
        val cleanId = id.trim()
        if (cleanId.isEmpty()) return
        val existing = nodes[cleanId]
        if (token.isNullOrBlank()) {
            if (existing == null) nodes[cleanId] = MermaidNode(cleanId, cleanId, MermaidNodeShape.ROUND)
            return
        }
        val shape = when {
            token.startsWith("{") -> MermaidNodeShape.DIAMOND
            token.startsWith("((") -> MermaidNodeShape.OVAL
            token.startsWith("(") -> MermaidNodeShape.ROUND
            else -> MermaidNodeShape.RECTANGLE
        }
        val label = token
            .removePrefix("[[").removeSuffix("]]" )
            .removePrefix("[").removeSuffix("]")
            .removePrefix("{").removeSuffix("}")
            .removePrefix("((").removeSuffix("))")
            .removePrefix("(").removeSuffix(")")
            .trim()
        nodes[cleanId] = MermaidNode(cleanId, label.ifBlank { cleanId }, shape)
    }

    for (line in lines.drop(1)) {
        val trimmed = line.trim()
        if (trimmed.isEmpty() || trimmed.startsWith("%%")) continue
        MERMAID_NODE_TOKEN_REGEX.findAll(trimmed).forEach { match ->
            readNode(match.groupValues[1], match.groupValues[2])
        }
        MERMAID_EDGE_REGEX.findAll(trimmed).forEach { match ->
            val from = match.groupValues[1]
            val to = match.groupValues[4]
            readNode(from, match.groupValues.getOrNull(2))
            readNode(to, match.groupValues.getOrNull(5))
            edges += MermaidEdge(from, to, match.groupValues.getOrNull(3)?.trim()?.ifBlank { null })
        }
    }
    if (nodes.isEmpty() || edges.isEmpty()) return null
    return MermaidFlowchart(direction, nodes.values.toList(), edges.toList())
}

private class MermaidDiagramView(context: Context) : View(context) {
    private var model: MermaidFlowchart? = null
    private var backgroundColor = 0
    private var nodeFill = 0
    private var nodeBorder = 0
    private var textColor = 0
    private var edgeColor = 0
    private val density = resources.displayMetrics.density
    private val nodePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val nodeBorderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 1.6f * density }
    private val edgePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 1.6f * density }
    private val textPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { textSize = 14f * density; typeface = Typeface.DEFAULT }
    private val edgeTextPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { textSize = 11f * density; typeface = Typeface.DEFAULT }

    fun setDiagram(
        model: MermaidFlowchart,
        background: Int,
        nodeFill: Int,
        nodeBorder: Int,
        textColor: Int,
        edgeColor: Int,
    ) {
        this.model = model
        this.backgroundColor = background
        this.nodeFill = nodeFill
        this.nodeBorder = nodeBorder
        this.textColor = textColor
        this.edgeColor = edgeColor
        requestLayout()
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec).takeIf { it > 0 } ?: (360 * density).roundToInt()
        val rows = layoutNodes(width.toFloat()).values.maxOfOrNull { it.second / (76f * density) }?.roundToInt() ?: 0
        val height = maxOf((150 * density).roundToInt(), ((rows + 1) * 76 * density).roundToInt())
        setMeasuredDimension(width, resolveSize(height, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        canvas.drawColor(backgroundColor)
        val current = model ?: return
        val positions = layoutNodes(width.toFloat())
        edgePaint.color = edgeColor
        nodePaint.color = nodeFill
        nodeBorderPaint.color = nodeBorder
        val nodeRects = positions.mapValues { (id, pos) ->
            val node = current.nodes.first { it.id == id }
            val width = nodeWidth(node)
            val height = 42f * density
            RectF(pos.first - width / 2f, pos.second, pos.first + width / 2f, pos.second + height)
        }
        current.edges.forEach { edge ->
            val from = nodeRects[edge.from] ?: return@forEach
            val to = nodeRects[edge.to] ?: return@forEach
            if (current.direction == MermaidDirection.HORIZONTAL) {
                val start = Offset(from.right, from.centerY())
                val end = Offset(to.left, to.centerY())
                canvas.drawLine(start.x, start.y, end.x, end.y, edgePaint)
                drawArrow(canvas, end.x, end.y, 0f, if (end.x >= start.x) 1f else -1f)
                edge.label?.let { drawEdgeLabel(canvas, it, (start.x + end.x) / 2f, start.y - 8f * density) }
            } else {
                val start = Offset(from.centerX(), from.bottom)
                val end = Offset(to.centerX(), to.top)
                canvas.drawLine(start.x, start.y, end.x, end.y, edgePaint)
                drawArrow(canvas, end.x, end.y, if (end.y >= start.y) 1f else -1f, 0f)
                edge.label?.let { drawEdgeLabel(canvas, it, (start.x + end.x) / 2f, (start.y + end.y) / 2f) }
            }
        }
        textPaint.color = textColor
        current.nodes.forEach { node ->
            val rect = nodeRects[node.id] ?: return@forEach
            drawNode(canvas, node, rect)
        }
    }

    private fun layoutNodes(canvasWidth: Float): Map<String, Pair<Float, Float>> {
        val current = model ?: return emptyMap()
        val levels = current.nodes.associate { it.id to 0 }.toMutableMap()
        repeat(current.nodes.size) {
            current.edges.forEach { edge -> levels[edge.to] = maxOf(levels[edge.to] ?: 0, (levels[edge.from] ?: 0) + 1) }
        }
        val grouped = current.nodes.groupBy { levels[it.id] ?: 0 }
        val result = linkedMapOf<String, Pair<Float, Float>>()
        grouped.toSortedMap().forEach { (level, nodes) ->
            nodes.forEachIndexed { index, node ->
                val slot = (index + 1).toFloat() / (nodes.size + 1).toFloat()
                val x = if (current.direction == MermaidDirection.HORIZONTAL) {
                    (24f + level * 170f) * density
                } else {
                    canvasWidth * slot
                }
                val y = if (current.direction == MermaidDirection.HORIZONTAL) {
                    canvasHeightFor(current) * slot
                } else {
                    (20f + level * 76f) * density
                }
                result[node.id] = x to y
            }
        }
        return result
    }

    private fun canvasHeightFor(current: MermaidFlowchart): Float = maxOf(150f * density, current.nodes.size * 54f * density)

    private fun nodeWidth(node: MermaidNode): Float = minOf(230f * density, maxOf(76f * density, textPaint.measureText(node.label) + 28f * density))

    private fun drawNode(canvas: Canvas, node: MermaidNode, rect: RectF) {
        when (node.shape) {
            MermaidNodeShape.DIAMOND -> {
                val path = Path().apply { moveTo(rect.centerX(), rect.top); lineTo(rect.right, rect.centerY()); lineTo(rect.centerX(), rect.bottom); lineTo(rect.left, rect.centerY()); close() }
                canvas.drawPath(path, nodePaint)
                canvas.drawPath(path, nodeBorderPaint)
            }
            MermaidNodeShape.OVAL -> { canvas.drawOval(rect, nodePaint); canvas.drawOval(rect, nodeBorderPaint) }
            MermaidNodeShape.ROUND -> { canvas.drawRoundRect(rect, 20f * density, 20f * density, nodePaint); canvas.drawRoundRect(rect, 20f * density, 20f * density, nodeBorderPaint) }
            MermaidNodeShape.RECTANGLE -> { canvas.drawRoundRect(rect, 6f * density, 6f * density, nodePaint); canvas.drawRoundRect(rect, 6f * density, 6f * density, nodeBorderPaint) }
        }
        val fm = textPaint.fontMetrics
        val baseline = rect.centerY() - (fm.ascent + fm.descent) / 2f
        canvas.drawText(node.label, rect.centerX() - textPaint.measureText(node.label) / 2f, baseline, textPaint)
    }

    private fun drawEdgeLabel(canvas: Canvas, label: String, x: Float, y: Float) {
        edgeTextPaint.color = edgeColor
        canvas.drawText(label, x - edgeTextPaint.measureText(label) / 2f, y, edgeTextPaint)
    }

    private fun drawArrow(canvas: Canvas, x: Float, y: Float, vertical: Float, horizontal: Float) {
        val size = 7f * density
        val path = Path()
        if (vertical != 0f) {
            path.moveTo(x, y); path.lineTo(x - size, y - vertical * size); path.lineTo(x + size, y - vertical * size)
        } else {
            path.moveTo(x, y); path.lineTo(x - horizontal * size, y - size); path.lineTo(x - horizontal * size, y + size)
        }
        path.close(); nodePaint.color = edgeColor; canvas.drawPath(path, nodePaint); nodePaint.color = nodeFill
    }
}

@Composable
private fun CodeBlockCard(
    language: String,
    code: String,
    codeFontSizeSp: Float,
    selectable: Boolean = false,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val context = LocalContext.current
    var copied by remember(code) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500)
            copied = false
        }
    }

    val highlighted = remember(code, palette.isDark) { highlightCode(code, palette) }
    val cornerRadius = if (classicUi) 12.dp else 14.dp

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(cornerRadius))
            .background(palette.codeBlockFill)
            .then(
                if (classicUi) {
                    Modifier
                } else {
                    Modifier.border(0.9.dp, palette.controlBorder, RoundedCornerShape(cornerRadius))
                }
            ),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(palette.codeBannerFill)
                .padding(
                    horizontal = if (classicUi) 8.dp else 12.dp,
                    vertical = if (classicUi) 6.dp else 8.dp,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = language.ifBlank { "code" }.lowercase(),
                fontSize = if (classicUi) 12.sp else 12.5.sp,
                fontFamily = FontFamily.Monospace,
                color = if (classicUi) palette.labelPrimary else palette.labelSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = if (classicUi) Modifier.padding(start = 6.dp) else Modifier,
            )
            Row(
                modifier = Modifier
                    .clip(RoundedCornerShape(8.dp))
                    .clickable {
                        copyToClipboard(context, code)
                        copied = true
                    }
                    .padding(horizontal = if (classicUi) 8.dp else 6.dp, vertical = if (classicUi) 4.dp else 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                Icon(
                    imageVector = if (classicUi) {
                        if (copied) ClassicWebViewIcons.CheckOutline16 else ClassicWebViewIcons.CopyOutline16
                    } else {
                        if (copied) Icons.Rounded.Check else Icons.Rounded.ContentCopy
                    },
                    contentDescription = "复制代码",
                    tint = if (copied) Color(0xFF22C55E) else palette.labelSecondary,
                    modifier = Modifier.size(14.dp),
                )
                Text(
                    text = if (copied) "已复制" else "复制",
                    fontSize = if (classicUi) 13.sp else 12.5.sp,
                    color = if (copied) Color(0xFF22C55E) else palette.labelSecondary,
                )
            }
        }
        if (!classicUi) {
            HorizontalDivider(thickness = 0.5.dp, color = palette.controlBorder)
        }
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState())
                .padding(
                    horizontal = if (classicUi) 16.dp else 12.dp,
                    vertical = if (classicUi) 14.dp else 12.dp,
                ),
        ) {
            val selectionNode = rememberSelectionNode(highlighted.text)
            val codeText: @Composable () -> Unit = {
                Text(
                    text = highlighted,
                    modifier = Modifier.messageSelection(selectionNode),
                    onTextLayout = { selectionNode?.layout = it },
                    fontSize = codeFontSizeSp.sp,
                    lineHeight = (codeFontSizeSp * if (classicUi) 1.65f else 1.45f).sp,
                    fontFamily = FontFamily.Monospace,
                    color = palette.labelPrimary,
                )
            }
            if (selectable) SelectionContainer { codeText() } else codeText()
        }
    }
}

@Composable
private fun LatexBlockCard(formula: String, baseTextSizeSp: Float, selectable: Boolean = false) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val colorbox = remember(formula) { LatexFormatter.extractColorboxCard(formula) }
    val rendered = remember(formula, colorbox) { colorbox?.body ?: LatexFormatter.toReadableMath(formula) }

    val selectionNode = rememberSelectionNode(rendered)
    if (classicUi && colorbox == null) {
        // v0.1.39 `.ds-markdown-math.katex-display`: centered borderless math on bgBase (padding 4dp)
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState())
                .padding(4.dp),
            contentAlignment = Alignment.Center,
        ) {
            val mathText: @Composable () -> Unit = {
                Text(
                    text = rendered,
                    modifier = Modifier.messageSelection(selectionNode),
                    onTextLayout = { selectionNode?.layout = it },
                    fontSize = (baseTextSizeSp * 1.05f).sp,
                    lineHeight = (baseTextSizeSp * 1.55f).sp,
                    fontFamily = FontFamily.Serif,
                    color = palette.labelPrimary,
                )
            }
            if (selectable) SelectionContainer { mathText() } else mathText()
        }
        return
    }

    val cardFill = if (colorbox != null) palette.toggleActiveFill else palette.controlFill
    val cardBorder = if (colorbox != null) palette.toggleActiveBorder else palette.controlBorder

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(cardFill)
            .border(0.85.dp, cardBorder, RoundedCornerShape(12.dp))
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = 14.dp, vertical = 12.dp),
        contentAlignment = Alignment.CenterStart,
    ) {
        val mathText: @Composable () -> Unit = {
            Text(
                text = rendered,
                modifier = Modifier.messageSelection(selectionNode),
                onTextLayout = { selectionNode?.layout = it },
                fontSize = (baseTextSizeSp * if (colorbox != null) 0.96f else 1.05f).sp,
                lineHeight = (baseTextSizeSp * 1.55f).sp,
                fontFamily = if (colorbox != null) NuwaSystemThemeFonts.regular else FontFamily.Serif,
                color = palette.labelPrimary,
            )
        }
        if (selectable) SelectionContainer { mathText() } else mathText()
    }
}

@Composable
private fun MarkdownTableView(
    headers: List<String>,
    rows: List<List<String>>,
    fontSizeSp: Float,
    useClassicTextView: Boolean,
    selectable: Boolean = false,
    validCitationCount: Int = 0,
    onCitationClick: ((Int) -> Unit)? = null,
    onOpenUrl: ((String) -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val colCount = maxOf(headers.size, rows.maxOfOrNull { it.size } ?: 0)
    if (colCount == 0) return

    if (classicUi) {
        val headerRule = if (palette.isDark) Color(0x29FFFFFF) else Color(0x1F000000)
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState()),
        ) {
            Column {
                Row {
                    for (c in 0 until colCount) {
                        Box(
                            modifier = Modifier
                                .widthIn(min = 96.dp, max = 240.dp)
                                .padding(
                                    start = if (c == 0) 0.dp else 16.dp,
                                    end = 16.dp,
                                    top = 10.dp,
                                    bottom = 10.dp,
                                ),
                        ) {
                            InlineMarkdownText(
                                raw = headers.getOrElse(c) { "" },
                                selectionColumn = c,
                                useClassicTextView = useClassicTextView,
                                baseTextSizeSp = fontSizeSp,
                                textColor = palette.labelPrimary,
                                bold = true,
                                selectable = selectable,
                                validCitationCount = validCitationCount,
                                onCitationClick = onCitationClick,
                                onOpenUrl = onOpenUrl,
                            )
                        }
                    }
                }
                HorizontalDivider(thickness = 1.dp, color = headerRule)
                rows.forEachIndexed { rIdx, row ->
                    Row {
                        for (c in 0 until colCount) {
                            Box(
                                modifier = Modifier
                                    .widthIn(min = 96.dp, max = 240.dp)
                                    .padding(
                                        start = if (c == 0) 0.dp else 16.dp,
                                        end = 16.dp,
                                        top = 10.dp,
                                        bottom = 10.dp,
                                    ),
                            ) {
                                InlineMarkdownText(
                                    raw = row.getOrElse(c) { "" },
                                    selectionRow = rIdx + 1,
                                    selectionColumn = c,
                                    useClassicTextView = useClassicTextView,
                                    baseTextSizeSp = fontSizeSp,
                                    textColor = palette.labelPrimary,
                                    selectable = selectable,
                                    validCitationCount = validCitationCount,
                                    onCitationClick = onCitationClick,
                                    onOpenUrl = onOpenUrl,
                                )
                            }
                        }
                    }
                    HorizontalDivider(thickness = 1.dp, color = palette.controlBorder)
                }
            }
        }
        return
    }

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .border(0.75.dp, palette.labelPrimary.copy(alpha = 0.10f), RoundedCornerShape(12.dp))
            .horizontalScroll(rememberScrollState()),
    ) {
        Column {
            Row(
                modifier = Modifier.background(palette.labelPrimary.copy(alpha = 0.05f)),
            ) {
                for (c in 0 until colCount) {
                    Box(
                        modifier = Modifier
                            .widthIn(min = 96.dp, max = 240.dp)
                            .padding(horizontal = 10.dp, vertical = 8.dp),
                    ) {
                        InlineMarkdownText(
                            raw = headers.getOrElse(c) { "" },
                            selectionColumn = c,
                            useClassicTextView = useClassicTextView,
                            baseTextSizeSp = fontSizeSp,
                            textColor = palette.labelPrimary,
                            bold = true,
                            selectable = selectable,
                            validCitationCount = validCitationCount,
                            onCitationClick = onCitationClick,
                            onOpenUrl = onOpenUrl,
                        )
                    }
                }
            }
            rows.forEachIndexed { rIdx, row ->
                HorizontalDivider(thickness = 0.5.dp, color = palette.labelPrimary.copy(alpha = 0.08f))
                val rowBg = if (rIdx % 2 == 1) palette.labelPrimary.copy(alpha = 0.02f) else Color.Transparent
                Row(modifier = Modifier.background(rowBg)) {
                    for (c in 0 until colCount) {
                        Box(
                            modifier = Modifier
                                .widthIn(min = 96.dp, max = 240.dp)
                                .padding(horizontal = 10.dp, vertical = 7.dp),
                        ) {
                            InlineMarkdownText(
                                raw = row.getOrElse(c) { "" },
                                selectionRow = rIdx + 1,
                                selectionColumn = c,
                                useClassicTextView = useClassicTextView,
                                baseTextSizeSp = fontSizeSp,
                                textColor = palette.labelPrimary,
                                selectable = selectable,
                                validCitationCount = validCitationCount,
                                onCitationClick = onCitationClick,
                                onOpenUrl = onOpenUrl,
                            )
                        }
                    }
                }
            }
        }
    }
}

/** 消息底部的横向可滚动引用链接胶囊条。 */
@Composable
fun CitationChipsStrip(
    citations: List<TextCitation>,
    onOpenUrl: ((String) -> Unit)?,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(top = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        citations.forEachIndexed { idx, cit ->
            val label = cit.title?.takeIf { it.isNotBlank() }
                ?: runCatching { URI(cit.url).host?.removePrefix("www.") }.getOrNull()
                ?: cit.url
            Row(
                modifier = Modifier
                    .nuwaPillSurface(palette)
                    .clickable { onOpenUrl?.invoke(cit.url) }
                    .padding(horizontal = 8.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                Box(
                    modifier = Modifier
                        .size(16.dp)
                        .clip(CircleShape)
                        .background(palette.brand),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = (idx + 1).toString(),
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White,
                    )
                }
                Text(
                    text = label,
                    fontSize = 12.sp,
                    color = palette.labelSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.widthIn(max = 180.dp),
                )
            }
        }
    }
}

private class CitationBubbleSpan(
    val citationNumber: Int,
    private val bgArgb: Int,
    private val borderArgb: Int,
    private val textArgb: Int,
    private val density: Float,
    private val sharpBottomLeft: Boolean = false,
) : ReplacementSpan() {
    private val label = citationNumber.toString()
    private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = bgArgb
        style = Paint.Style.FILL
    }
    private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = borderArgb
        style = Paint.Style.STROKE
        strokeWidth = 0.65f * density
    }
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = textArgb
        typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        textAlign = Paint.Align.CENTER
    }
    private val textBounds = Rect()
    var lastMeasuredWidth: Float = 0f
        private set

    override fun getSize(paint: Paint, text: CharSequence?, start: Int, end: Int, fm: Paint.FontMetricsInt?): Int {
        textPaint.textSize = (paint.textSize * 0.60f).coerceIn(9.5f * density, 13.5f * density)
        val pillH = max(15f * density, ceil(textPaint.textSize * 1.48f))
        val textW = textPaint.measureText(label)
        val pillW = max(pillH, ceil(textW) + 8f * density)
        val total = pillW + 4f * density
        lastMeasuredWidth = total
        return total.roundToInt()
    }

    override fun draw(
        canvas: Canvas,
        text: CharSequence?,
        start: Int,
        end: Int,
        x: Float,
        top: Int,
        y: Int,
        bottom: Int,
        paint: Paint,
    ) {
        textPaint.textSize = (paint.textSize * 0.60f).coerceIn(9.5f * density, 13.5f * density)
        val pillH = max(15f * density, ceil(textPaint.textSize * 1.48f))
        val textW = textPaint.measureText(label)
        val pillW = max(pillH, ceil(textW) + 8f * density)
        val left = x + 2f * density
        val bodyFm = paint.fontMetrics
        val lineMid = y + (bodyFm.ascent + bodyFm.descent) / 2f
        val maxTop = (bottom - pillH).coerceAtLeast(top.toFloat())
        val rectTop = (lineMid - pillH / 2f).coerceIn(top.toFloat(), maxTop)
        val rect = RectF(left, rectTop, left + pillW, rectTop + pillH)
        val r = (pillH / 2f).coerceAtMost(if (sharpBottomLeft) 6f * density else 7.5f * density)
        val bl = if (sharpBottomLeft) 0f else 2.5f * density
        val radii = floatArrayOf(r, r, r, r, r, r, bl, bl)
        val path = Path().apply { addRoundRect(rect, radii, Path.Direction.CW) }
        canvas.drawPath(path, bgPaint)
        canvas.drawPath(path, borderPaint)

        textPaint.getTextBounds(label, 0, label.length, textBounds)
        val textBaseline = rect.centerY() - textBounds.exactCenterY()
        canvas.drawText(label, rect.centerX(), textBaseline, textPaint)
    }
}

private data class AnnotatedWithCitations(
    val annotated: AnnotatedString,
    val citationNumbers: List<Int>,
)

private fun citationBubbleBgColor(palette: NuwaPalette, classicUi: Boolean = false): Color =
    if (classicUi) palette.markdownPlaceholder
    else if (palette.isDark) Color.White.copy(alpha = 0.15f) else Color(0xFFECEFF5)

private fun citationBubbleBorderColor(palette: NuwaPalette, classicUi: Boolean = false): Color =
    if (classicUi) palette.rowDivider
    else if (palette.isDark) Color.White.copy(alpha = 0.20f) else Color.Black.copy(alpha = 0.10f)

private fun citationBubbleTextColor(palette: NuwaPalette, classicUi: Boolean = false): Color =
    if (classicUi) palette.labelTertiary
    else if (palette.isDark) Color(0xFFE5E7EB) else Color(0xFF404C5C)

@Suppress("DEPRECATION")
private fun buildCitationInlineContentMap(
    citationNumbers: List<Int>,
    palette: NuwaPalette,
    classicUi: Boolean = false,
    onCitationClick: ((Int) -> Unit)?,
): Map<String, InlineTextContent> {
    if (citationNumbers.isEmpty()) return emptyMap()
    val bgColor = citationBubbleBgColor(palette, classicUi)
    val borderColor = citationBubbleBorderColor(palette, classicUi)
    val textColor = citationBubbleTextColor(palette, classicUi)
    val bubbleShape = if (classicUi) {
        RoundedCornerShape(topStart = 6.dp, topEnd = 6.dp, bottomEnd = 6.dp, bottomStart = 0.dp)
    } else {
        RoundedCornerShape(topStart = 7.5.dp, topEnd = 7.5.dp, bottomEnd = 7.5.dp, bottomStart = 2.5.dp)
    }
    val map = LinkedHashMap<String, InlineTextContent>(citationNumbers.size)
    for (num in citationNumbers) {
        val id = "cite_$num"
        val widthSp = if (num >= 100) 27.sp else if (num >= 10) 22.sp else if (classicUi) 17.sp else 18.sp
        map[id] = InlineTextContent(
            placeholder = Placeholder(
                width = widthSp,
                height = if (classicUi) 15.sp else 16.sp,
                placeholderVerticalAlign = if (classicUi) PlaceholderVerticalAlign.TextTop else PlaceholderVerticalAlign.TextCenter,
            ),
        ) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(horizontal = 1.5.dp, vertical = 0.5.dp)
                    .clip(bubbleShape)
                    .background(bgColor)
                    .border(if (classicUi) 0.5.dp else 0.65.dp, borderColor, bubbleShape)
                    .clickable(enabled = onCitationClick != null) { onCitationClick?.invoke(num) },
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = num.toString(),
                    style = TextStyle(
                        fontSize = if (classicUi) 9.sp else 9.5.sp,
                        lineHeight = if (classicUi) 9.sp else 9.5.sp,
                        fontWeight = if (classicUi) FontWeight.Medium else FontWeight.SemiBold,
                        fontFamily = FontFamily.Monospace,
                        textAlign = TextAlign.Center,
                        platformStyle = PlatformTextStyle(includeFontPadding = false),
                        lineHeightStyle = LineHeightStyle(
                            alignment = LineHeightStyle.Alignment.Center,
                            trim = LineHeightStyle.Trim.Both,
                        ),
                    ),
                    color = textColor,
                    maxLines = 1,
                )
            }
        }
    }
    return map
}

private fun appendTextWithNestedCitationsToSpanned(
    sb: SpannableStringBuilder,
    text: String,
    styleSpans: () -> List<Any>,
    validCitationCount: Int,
    bgArgb: Int,
    borderArgb: Int,
    textArgb: Int,
    density: Float,
    classicUi: Boolean = false,
) {
    if (!text.contains("[citation:")) {
        val start = sb.length
        sb.append(text)
        for (span in styleSpans()) sb.setSpan(span, start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        return
    }
    var cursor = 0
    for (m in CITATION_TAG_REGEX.findAll(text)) {
        if (m.range.first > cursor) {
            val segStart = sb.length
            sb.append(text, cursor, m.range.first)
            for (span in styleSpans()) sb.setSpan(span, segStart, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
        val num = m.groupValues[1].toIntOrNull() ?: 0
        if (validCitationCount > 0 && num in 1..validCitationCount) {
            val cStart = sb.length
            sb.append("\uFFFC")
            sb.setSpan(CitationBubbleSpan(num, bgArgb, borderArgb, textArgb, density, sharpBottomLeft = classicUi), cStart, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
        cursor = m.range.last + 1
    }
    if (cursor < text.length) {
        val segStart = sb.length
        sb.append(text, cursor, text.length)
        for (span in styleSpans()) sb.setSpan(span, segStart, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
    }
}

private fun applySafeInlineStyleSpan(
    target: SpannableStringBuilder,
    start: Int,
    end: Int,
    tag: String,
    palette: NuwaPalette,
) {
    if (start >= end) return
    when (tag) {
        "u", "ins" -> target.setSpan(UnderlineSpan(), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        "b", "strong" -> target.setSpan(StyleSpan(Typeface.BOLD), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        "i", "em" -> target.setSpan(StyleSpan(Typeface.ITALIC), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        "s", "del" -> target.setSpan(StrikethroughSpan(), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        "mark" -> target.setSpan(BackgroundColorSpan(palette.toggleActiveFill.toArgb()), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        "sup" -> {
            target.setSpan(SuperscriptSpan(), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            target.setSpan(RelativeSizeSpan(0.75f), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
        "sub" -> {
            target.setSpan(SubscriptSpan(), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            target.setSpan(RelativeSizeSpan(0.75f), start, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }
    }
}

private fun safeInlineStyle(tag: String, palette: NuwaPalette): SpanStyle = when (tag) {
    "u", "ins" -> SpanStyle(textDecoration = TextDecoration.Underline)
    "b", "strong" -> SpanStyle(fontWeight = FontWeight.Bold)
    "i", "em" -> SpanStyle(fontStyle = FontStyle.Italic)
    "s", "del" -> SpanStyle(textDecoration = TextDecoration.LineThrough)
    "mark" -> SpanStyle(background = palette.toggleActiveFill)
    "sup" -> SpanStyle(fontSize = 0.75.em, baselineShift = BaselineShift.Superscript)
    "sub" -> SpanStyle(fontSize = 0.75.em, baselineShift = BaselineShift.Subscript)
    else -> SpanStyle()
}

private fun buildInlineSpanned(
    raw: String,
    palette: NuwaPalette,
    textColor: Color,
    isBoldBase: Boolean,
    validCitationCount: Int = 0,
    density: Float = 2.5f,
    classicUi: Boolean = false,
): SpannableStringBuilder {
    val sb = SpannableStringBuilder()
    val inlineCodeBg = palette.inlineCodeFill.toArgb()
    val brandArgb = palette.brandText.toArgb()
    val citeBg = citationBubbleBgColor(palette, classicUi).toArgb()
    val citeBorder = citationBubbleBorderColor(palette, classicUi).toArgb()
    val citeText = citationBubbleTextColor(palette, classicUi).toArgb()
    for (part in parseInlineParts(raw)) {
        val start = sb.length
        when (part) {
            is InlinePart.Plain -> sb.append(part.text)
            is InlinePart.Citation -> {
                if (validCitationCount > 0 && part.index in 1..validCitationCount) {
                    sb.append("\uFFFC")
                    sb.setSpan(CitationBubbleSpan(part.index, citeBg, citeBorder, citeText, density, sharpBottomLeft = classicUi), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                }
            }
            is InlinePart.Code -> {
                sb.append("\u2009").append(part.text).append("\u2009")
                sb.setSpan(TypefaceSpan("monospace"), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                sb.setSpan(BackgroundColorSpan(inlineCodeBg), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                sb.setSpan(RelativeSizeSpan(0.90f), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            }
            is InlinePart.Math -> {
                sb.append(LatexFormatter.toReadableMath(part.formula))
                sb.setSpan(TypefaceSpan("serif"), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                sb.setSpan(StyleSpan(Typeface.ITALIC), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            }
            is InlinePart.Styled -> {
                sb.append(part.text)
                applySafeInlineStyleSpan(sb, start, sb.length, part.tag, palette)
            }
            is InlinePart.BoldItalic -> appendTextWithNestedCitationsToSpanned(
                sb, part.text, { listOf(StyleSpan(Typeface.BOLD_ITALIC)) }, validCitationCount, citeBg, citeBorder, citeText, density, classicUi,
            )
            is InlinePart.Bold -> appendTextWithNestedCitationsToSpanned(
                sb, part.text, { listOf(StyleSpan(Typeface.BOLD)) }, validCitationCount, citeBg, citeBorder, citeText, density, classicUi,
            )
            is InlinePart.Italic -> appendTextWithNestedCitationsToSpanned(
                sb, part.text, { listOf(StyleSpan(Typeface.ITALIC)) }, validCitationCount, citeBg, citeBorder, citeText, density, classicUi,
            )
            is InlinePart.Strike -> appendTextWithNestedCitationsToSpanned(
                sb, part.text, { listOf(StrikethroughSpan()) }, validCitationCount, citeBg, citeBorder, citeText, density, classicUi,
            )
            is InlinePart.Link -> {
                sb.append(part.label)
                val safeUrl = MarkdownDelimiters.sanitizeSafeUrl(part.url)
                if (safeUrl != null && sb.length > start) {
                    sb.setSpan(SafeMarkdownUrlSpan(safeUrl, brandArgb), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                } else if (sb.length > start) {
                    sb.setSpan(ForegroundColorSpan(brandArgb), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                    sb.setSpan(UnderlineSpan(), start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                }
            }
        }
    }
    if (isBoldBase && sb.isNotEmpty()) {
        sb.setSpan(StyleSpan(Typeface.BOLD), 0, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
    }
    return sb
}

private fun AnnotatedString.Builder.appendStyledWithNestedCitations(
    text: String,
    style: SpanStyle,
    validCitationCount: Int,
    citationSet: LinkedHashSet<Int>,
) {
    if (!text.contains("[citation:")) {
        val start = length
        append(text)
        addStyle(style, start, length)
        return
    }
    var cursor = 0
    for (m in CITATION_TAG_REGEX.findAll(text)) {
        if (m.range.first > cursor) {
            val segStart = length
            append(text.substring(cursor, m.range.first))
            addStyle(style, segStart, length)
        }
        val num = m.groupValues[1].toIntOrNull() ?: 0
        if (validCitationCount > 0 && num in 1..validCitationCount) {
            citationSet.add(num)
            appendInlineContent("cite_$num", "[$num]")
        }
        cursor = m.range.last + 1
    }
    if (cursor < text.length) {
        val segStart = length
        append(text.substring(cursor))
        addStyle(style, segStart, length)
    }
}

/** Resolve off-screen blocks only on request. Visible pieces use their exact on-screen text. */
internal fun NuwaMdBlock.selectionPieces(
    blockIndex: Int,
    destination: MutableMap<MessagePiece, String>,
    palette: NuwaPalette,
    classicText: Boolean,
    citations: Int,
) {
    val piece = MessagePiece(blockIndex)
    if (this !is NuwaMdBlock.Table && piece in destination) return
    fun render(raw: String) = if (classicText) {
        buildInlineSpanned(raw, palette, palette.labelPrimary, false, citations).toString()
    } else {
        buildInlineAnnotatedWithCitations(raw, palette, false, citations).annotated.text
    }
    destination[piece] = when (this) {
        is NuwaMdBlock.Paragraph -> render(text)
        is NuwaMdBlock.Heading -> render(text)
        is NuwaMdBlock.Blockquote -> render(text)
        is NuwaMdBlock.ListItem -> render(text)
        is NuwaMdBlock.Code -> code
        is NuwaMdBlock.MathBlock -> LatexFormatter.extractColorboxCard(formula)?.body
            ?: LatexFormatter.toReadableMath(formula)
        is NuwaMdBlock.Table -> {
            (listOf(headers) + rows).forEachIndexed { row, columns ->
                columns.forEachIndexed { column, raw ->
                    destination.getOrPut(MessagePiece(blockIndex, row, column)) { render(raw) }
                }
            }
            return
        }
        NuwaMdBlock.Divider -> return
    }
}

private fun buildInlineAnnotatedWithCitations(
    raw: String,
    palette: NuwaPalette,
    isBoldBase: Boolean,
    validCitationCount: Int,
    useCache: Boolean = true,
): AnnotatedWithCitations {
    val hasCitationTag = raw.contains("[citation:")
    val cacheKey = if (useCache && !hasCitationTag && raw.length <= 4096) "${palette.isDark}|$isBoldBase|$raw" else null
    if (cacheKey != null) {
        inlineAnnotatedCache.get(cacheKey)?.let { return AnnotatedWithCitations(it, emptyList()) }
    }
    val citationSet = LinkedHashSet<Int>()
    val built = buildAnnotatedString {
        for (part in parseInlineParts(raw)) {
            val start = length
            when (part) {
                is InlinePart.Plain -> append(part.text)
                is InlinePart.Citation -> {
                    if (validCitationCount > 0 && part.index in 1..validCitationCount) {
                        citationSet.add(part.index)
                        appendInlineContent("cite_${part.index}", "[${part.index}]")
                    }
                }
                is InlinePart.Code -> {
                    append("\u2009${part.text}\u2009")
                    addStyle(
                        SpanStyle(
                            fontFamily = FontFamily.Monospace,
                            background = palette.inlineCodeFill,
                            fontSize = 0.90.em,
                        ),
                        start,
                        length,
                    )
                }
                is InlinePart.Math -> {
                    append(LatexFormatter.toReadableMath(part.formula))
                    addStyle(SpanStyle(fontFamily = FontFamily.Serif, fontStyle = FontStyle.Italic), start, length)
                }
                is InlinePart.Styled -> {
                    append(part.text)
                    addStyle(safeInlineStyle(part.tag, palette), start, length)
                }
                is InlinePart.BoldItalic -> appendStyledWithNestedCitations(
                    part.text,
                    SpanStyle(fontFamily = NuwaSystemThemeFonts.boldItalic, fontWeight = FontWeight.Bold, fontStyle = FontStyle.Italic),
                    validCitationCount,
                    citationSet,
                )
                is InlinePart.Bold -> appendStyledWithNestedCitations(
                    part.text,
                    SpanStyle(fontFamily = NuwaSystemThemeFonts.bold, fontWeight = FontWeight.Bold),
                    validCitationCount,
                    citationSet,
                )
                is InlinePart.Italic -> appendStyledWithNestedCitations(
                    part.text,
                    SpanStyle(fontFamily = NuwaSystemThemeFonts.italic, fontStyle = FontStyle.Italic),
                    validCitationCount,
                    citationSet,
                )
                is InlinePart.Strike -> appendStyledWithNestedCitations(
                    part.text,
                    SpanStyle(textDecoration = TextDecoration.LineThrough),
                    validCitationCount,
                    citationSet,
                )
                is InlinePart.Link -> {
                    append(part.label)
                    val linkStyle = SpanStyle(color = palette.brandText, textDecoration = TextDecoration.Underline)
                    val safeUrl = MarkdownDelimiters.sanitizeSafeUrl(part.url)
                    if (safeUrl != null && length > start) {
                        addLink(
                            LinkAnnotation.Url(
                                url = safeUrl,
                                styles = TextLinkStyles(style = linkStyle),
                            ),
                            start,
                            length,
                        )
                    } else if (length > start) {
                        addStyle(linkStyle, start, length)
                    }
                }
            }
        }
        if (isBoldBase && length > 0) {
            addStyle(SpanStyle(fontFamily = NuwaSystemThemeFonts.bold, fontWeight = FontWeight.Bold), 0, length)
        }
    }
    if (cacheKey != null) {
        inlineAnnotatedCache.put(cacheKey, built)
    }
    return AnnotatedWithCitations(built, citationSet.toList())
}
