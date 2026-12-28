package com.rankchord.nuwa.nativeapp.ui.components

import android.icu.text.BreakIterator
import android.widget.TextView
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.magnifier
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.asComposePath
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.*
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import kotlin.math.roundToInt

internal val LocalMessageSelection = staticCompositionLocalOf<MessageSelection?> { null }
internal data class MessageBody(val key: String, val block: Int, val longPress: Boolean)
private val LocalMessageBody = compositionLocalOf<MessageBody?> { null }

/** Only message text participates. Avatars, action buttons and neighbouring bubbles never do. */
@Composable
internal fun MessageTextBody(
    key: String,
    block: Int = 0,
    longPress: Boolean = true,
    content: @Composable () -> Unit,
) {
    CompositionLocalProvider(LocalMessageBody provides MessageBody(key, block, longPress), content = content)
}

internal data class SelectionPlacement(val first: Rect?, val last: Rect?, val visible: Rect)

internal data class InlineRange(val document: SelectionDocument, val range: TextRange) {
    val all get() = range.min == 0 && range.max == document.text.length
}

@Stable
internal class MessageSelection(val selectionLabel: String, private val onStart: () -> Unit) {
    private val nodes = mutableSetOf<SelectionNode>()
    var completeDocument: ((String, MutableMap<MessagePiece, String>) -> Unit)? = null
    var hapticEnabled = true
    var active by mutableStateOf<InlineRange?>(null)
        private set
    val isActive by derivedStateOf { active != null }
    var dragging by mutableStateOf(false)
        private set
    var finger by mutableStateOf(Offset.Unspecified)
        private set
    // Keep the pointer for edge-scroll pressure while hit-testing the last unobscured line.
    var dragBounds: Rect? = null
    fun textPoint(point: Offset): Offset {
        val area = dragBounds ?: return point
        return Offset(point.x.coerceIn(area.left, area.right), point.y.coerceIn(area.top, area.bottom))
    }

    private var fixed = 0
    private var geometry by mutableIntStateOf(0)
    private var graphemes: BreakIterator? = null
    private var initial: TextRange? = null

    fun attach(node: SelectionNode) {
        nodes.add(node)
        moved(node)
    }

    fun detach(node: SelectionNode) {
        nodes.remove(node)
        moved(node)
    }

    fun moved(node: SelectionNode) {
        if (active?.document?.key == node.body.key) geometry++
    }

    private fun document(key: String): SelectionDocument? {
        val parts = mutableMapOf<MessagePiece, String>()
        for (node in nodes) if (node.body.key == key) parts[node.piece] = node.text
        completeDocument?.invoke(key, parts)
        return SelectionDocument(key, parts).takeIf { it.text.isNotBlank() }
    }

    fun selectAll(key: String) {
        val doc = active?.document?.takeIf { it.key == key } ?: document(key) ?: return
        start(doc, TextRange(0, doc.text.length))
    }

    fun selectWord(node: SelectionNode, point: Offset) {
        val doc = document(node.body.key) ?: return
        val base = doc.bounds(node.piece)?.start ?: return
        val i = node.characterAt(point)
        val words = BreakIterator.getWordInstance().apply { setText(node.text) }
        val from = words.preceding(i + 1).coerceAtLeast(0)
        val to = words.following(i).takeIf { it > from } ?: (i + 1)
        start(doc, TextRange(base + from, base + to))
        initial = active?.range
    }

    private fun start(doc: SelectionDocument, range: TextRange) {
        onStart()
        finishDrag()
        active = InlineRange(doc, range)
        graphemes = BreakIterator.getCharacterInstance().apply { setText(doc.text) }
    }

    fun dismiss() {
        finishDrag()
        active = null
        graphemes = null
    }

    fun finishDrag() {
        dragging = false
        finger = Offset.Unspecified
        initial = null
    }

    fun beginDrag(start: Boolean) {
        val range = active?.range ?: return
        fixed = if (start) range.max else range.min
        dragging = true
    }

    fun dragTo(point: Offset) {
        val current = active ?: return
        val doc = current.document
        val hit = textPoint(point)
        val target = nodes.asSequence()
            .filter { it.body.key == doc.key && it.visible && doc.bounds(it.piece) != null }
            .minByOrNull { it.distanceSquared(hit) } ?: return
        val part = doc.bounds(target.piece) ?: return
        var pos = part.start + target.offset(hit - target.origin).coerceIn(0, part.length)
        initial?.let {
            if (pos in it.min..it.max) {
                active = current.copy(range = it)
                return
            }
            fixed = if (pos < it.min) it.max else it.min
        }
        dragging = true
        finger = point
        if (pos == fixed) return
        graphemes?.let { chars ->
            if (!chars.isBoundary(pos)) pos = if (pos < fixed) chars.preceding(pos) else chars.following(pos)
        }
        if (pos !in 0..doc.text.length) return
        active = current.copy(range = TextRange(minOf(fixed, pos), maxOf(fixed, pos)))
    }

    fun placement(current: InlineRange, viewport: Rect): SelectionPlacement {
        // Layout changes only invalidate this overlay during an active selection.
        geometry
        var first: Rect? = null
        var last: Rect? = null
        var visible = Rect.Zero
        for (node in nodes) {
            if (node.body.key != current.document.key || !node.visible) continue
            val part = current.document.bounds(node.piece) ?: continue
            val selected = current.document.intersection(node.piece, current.range) ?: continue
            val clip = viewport.intersect(node.bounds)
            if (clip.isEmpty) continue
            val begin = node.caret(selected.start)?.translate(node.origin) ?: continue
            val end = node.caret(selected.end, ending = true)?.translate(node.origin) ?: continue
            fun shown(box: Rect) = box.center.y in clip.top..clip.bottom && box.left in (clip.left - 2)..(clip.right + 2)
            if (current.range.min == part.start + selected.start && shown(begin)) first = begin
            if (current.range.max == part.start + selected.end && shown(end)) last = end
            val singleLine = begin.top == end.top
            val region = Rect(
                if (singleLine) minOf(begin.left, end.left) else clip.left, begin.top,
                if (singleLine) maxOf(begin.right, end.right) else clip.right, end.bottom,
            ).intersect(clip)
            if (region.isEmpty) continue
            visible = if (visible.isEmpty) region else Rect(
                minOf(visible.left, region.left), minOf(visible.top, region.top),
                maxOf(visible.right, region.right), maxOf(visible.bottom, region.bottom),
            )
        }
        return SelectionPlacement(first, last, visible)
    }
}

/** Uses the actual laid out text, including the theme-font TextView path. Nothing is reflowed. */
internal class SelectionNode(
    val owner: MessageSelection,
    val body: MessageBody,
    val piece: MessagePiece,
    val text: String,
) {
    var layout: TextLayoutResult? = null
    var view: TextView? = null
    var coordinates: LayoutCoordinates? = null
    val origin get() = coordinates?.takeIf { it.isAttached }?.positionInRoot() ?: Offset.Zero
    val bounds get() = coordinates?.takeIf { it.isAttached }?.boundsInRoot() ?: Rect.Zero
    val visible get() = !bounds.isEmpty && (layout != null || view?.layout != null)
    private val inset get() = view?.let {
        Offset((it.totalPaddingLeft - it.scrollX).toFloat(), (it.totalPaddingTop - it.scrollY).toFloat())
    } ?: Offset.Zero

    fun distanceSquared(point: Offset): Float {
        val b = bounds
        return (point - Offset(point.x.coerceIn(b.left, b.right), point.y.coerceIn(b.top, b.bottom))).getDistanceSquared()
    }

    fun offset(p: Offset): Int {
        layout?.let { return it.getOffsetForPosition(p) }
        val android = view?.layout ?: return 0
        val point = p - inset
        return android.getOffsetForHorizontal(android.getLineForVertical(point.y.toInt()), point.x)
    }

    // Hit a glyph, not the insertion point after its right half.
    fun characterAt(point: Offset): Int {
        val nearest = offset(point).coerceIn(0, text.length)
        if (nearest > 0) {
            val before = caret(nearest - 1)
            val after = caret(nearest, ending = true)
            if (before != null && after != null &&
                point.x in minOf(before.left, after.left)..maxOf(before.left, after.left) &&
                point.y in before.top..before.bottom) return nearest - 1
        }
        return nearest.coerceAtMost(text.lastIndex)
    }

    fun caret(position: Int, ending: Boolean = false): Rect? {
        if (position !in 0..text.length) return null
        // At a soft wrap the end handle belongs to the previous line.
        val edge = if (ending && position > 0) position - 1 else position
        layout?.let {
            val line = it.getLineForOffset(edge)
            if (edge == position || line == it.getLineForOffset(position)) return it.getCursorRect(position)
            val x = if (it.getParagraphDirection(edge) == androidx.compose.ui.text.style.ResolvedTextDirection.Rtl)
                it.getLineLeft(line) else it.getLineRight(line)
            return Rect(x, it.getLineTop(line), x, it.getLineBottom(line))
        }
        val android = view?.layout ?: return null
        if (position > android.text.length) return null
        val line = android.getLineForOffset(edge)
        val x = when {
            line == android.getLineForOffset(position) -> android.getPrimaryHorizontal(position)
            android.getParagraphDirection(line) < 0 -> android.getLineLeft(line)
            else -> android.getLineRight(line)
        }
        return Rect(x, android.getLineTop(line).toFloat(), x, android.getLineBottom(line).toFloat()).translate(inset)
    }

    fun path(): Path? {
        val selection = owner.active ?: return null
        if (selection.document.key != body.key) return null
        val range = selection.document.intersection(piece, selection.range) ?: return null
        if (range.max > text.length) return null
        layout?.let { return it.getPathForRange(range.min, range.max) }
        val textLayout = view?.layout ?: return null
        if (range.max > textLayout.text.length) return null
        val path = android.graphics.Path()
        textLayout.getSelectionPath(range.min, range.max, path)
        path.offset(inset.x, inset.y)
        return path.asComposePath()
    }
}

@Composable
internal fun rememberSelectionNode(text: CharSequence, row: Int = 0, column: Int = 0): SelectionNode? {
    val body = LocalMessageBody.current ?: return null
    val owner = LocalMessageSelection.current ?: return null
    if (text.isEmpty()) return null
    val node = remember(owner, body, row, column, text) {
        SelectionNode(owner, body, MessagePiece(body.block, row, column), text.toString())
    }
    DisposableEffect(node) {
        owner.attach(node)
        onDispose { owner.detach(node) }
    }
    return node
}

@Composable
internal fun Modifier.messageSelection(node: SelectionNode?): Modifier {
    if (node == null) return this
    val palette = LocalNuwaPalette.current
    val highlight = palette.brand.copy(alpha = if (palette.isDark) 0.38f else 0.26f)
    val haptics = LocalHapticFeedback.current
    val decorated = onGloballyPositioned {
        node.coordinates = it
        node.owner.moved(node)
    }.drawWithContent {
        drawContent()
        node.path()?.let { drawPath(it, highlight) }
    }
    if (!node.body.longPress) return decorated
    return decorated.semantics {
        // TalkBack can invoke the same action without having to hit a specific glyph.
        onLongClick(label = node.owner.selectionLabel) {
            node.owner.selectAll(node.body.key)
            node.owner.isActive
        }
    }.pointerInput(node) {
        detectDragGesturesAfterLongPress(
            onDragStart = { p ->
                if (node.owner.hapticEnabled) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                node.owner.selectWord(node, p)
            },
            onDrag = { change, _ ->
                change.consume()
                node.owner.dragTo(node.origin + change.position)
            },
            onDragEnd = { node.owner.finishDrag() },
            onDragCancel = { node.owner.finishDrag() },
        )
    }
}

internal fun Modifier.dismissMessageSelectionOnTap(state: MessageSelection): Modifier = pointerInput(state) {
    awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
        val previous = state.active ?: return@awaitEachGesture
        while (true) {
            val event = awaitPointerEvent(PointerEventPass.Final)
            val change = event.changes.firstOrNull { it.id == down.id } ?: break
            if ((change.position - down.position).getDistance() > viewConfiguration.touchSlop) break
            if (!change.pressed) {
                if (state.active === previous && change.uptimeMillis - down.uptimeMillis < viewConfiguration.longPressTimeoutMillis) {
                    state.dismiss()
                }
                break
            }
        }
    }
}

@Composable
internal fun MessageSelectionOverlay(
    state: MessageSelection,
    locale: AppLocale,
    list: LazyListState,
    top: Dp,
    bottom: Dp,
    extraActions: @Composable (String) -> Unit,
    rowIndex: (InlineRange) -> Int?,
) {
    val selection = state.active ?: return
    BackHandler { state.dismiss() }
    val context = LocalContext.current
    val density = LocalDensity.current
    val palette = LocalNuwaPalette.current
    var area by remember { mutableStateOf(Rect.Zero) }
    Box(Modifier.fillMaxSize().onGloballyPositioned { area = it.boundsInRoot() }) {
        if (area.isEmpty) return@Box
        val edge = with(density) { 6.dp.toPx() }
        val safe = with(density) {
            Rect(area.left, area.top + top.toPx() - edge, area.right, area.bottom - bottom.toPx() + edge)
        }
        if (safe.isEmpty) return@Box
        val inset = with(density) { minOf(19.dp.toPx(), safe.height / 4f) }
        DisposableEffect(state, safe, inset) {
            state.dragBounds = Rect(safe.left, safe.top + inset, safe.right, safe.bottom - inset)
            onDispose { state.dragBounds = null }
        }
        val (first, last, visible) = state.placement(selection, safe)
        // Rotating a handset can move a bubble underneath the input bar or out of the lazy window.
        // Re-anchor only when the selected text has left the viewport, never on normal scrolling.
        LaunchedEffect(area.width, area.height, selection.document) {
            withFrameNanos { }
            if (state.dragging || list.isScrollInProgress || !state.placement(selection, safe).visible.isEmpty) {
                return@LaunchedEffect
            }
            val index = rowIndex(selection) ?: return@LaunchedEffect
            if (index in 0 until list.layoutInfo.totalItemsCount) {
                list.scrollToItem(index, -(safe.height * 0.24f).roundToInt())
            }
        }
        LaunchedEffect(visible.isEmpty, list.isScrollInProgress, state.dragging, selection.document, area) {
            if (visible.isEmpty && !list.isScrollInProgress && !state.dragging) {
                kotlinx.coroutines.delay(240)
                if (state.active === selection && state.placement(selection, safe).visible.isEmpty) state.dismiss()
            }
        }
        val threshold = with(density) { minOf(34.dp.toPx(), safe.height / 5f) }
        LaunchedEffect(state.dragging, safe, list) {
            if (!state.dragging) return@LaunchedEffect
            var lastFrame = withFrameNanos { it }
            while (state.dragging) {
                val frame = withFrameNanos { it }
                val elapsed = ((frame - lastFrame) / 1_000_000_000f).coerceIn(0f, 0.04f)
                lastFrame = frame
                val point = state.finger
                if (point == Offset.Unspecified) continue
                val current = state.active ?: break
                if (point.y in safe.top + threshold..safe.bottom - threshold) continue
                val ends = state.placement(current, safe)
                val pressure = when {
                    point.y < safe.top + threshold && (current.range.min > 0 || ends.first == null) ->
                        (point.y - safe.top - threshold) / threshold
                    point.y > safe.bottom - threshold && (current.range.max < current.document.text.length || ends.last == null) ->
                        (point.y - safe.bottom + threshold) / threshold
                    else -> 0f
                }
                if (pressure != 0f) {
                    val speed = pressure.coerceIn(-1f, 1f) * 480f * density.density
                    if (list.dispatchRawDelta(speed * elapsed) != 0f) state.dragTo(point)
                }
            }
        }
        if (state.dragging) {
            Box(Modifier.fillMaxSize().magnifier(sourceCenter = {
                if (state.finger == Offset.Unspecified) Offset.Unspecified else state.textPoint(state.finger) - area.topLeft
            }))
        }
        val stemGap = with(density) { 18.dp.toPx() }
        if (!visible.isEmpty && !state.dragging && !list.isScrollInProgress) {
            var size by remember { mutableStateOf(IntSize.Zero) }
            val mid = when {
                first != null && last != null -> (first.center.x + last.center.x) / 2f
                else -> (first ?: last)?.center?.x ?: safe.center.x
            }
            val preferred = (mid - size.width / 2f).coerceIn(safe.left + edge, maxOf(safe.left + edge, safe.right - size.width - edge))
            val above = (first?.top ?: safe.top) - size.height - stemGap
            val below = (last?.bottom ?: safe.bottom) + stemGap
            val fitsAbove = above >= safe.top
            val fitsBelow = below + size.height <= safe.bottom
            val x = when {
                fitsAbove || fitsBelow -> preferred
                visible.right + size.width + 2 * edge <= safe.right -> visible.right + edge
                visible.left - size.width - 2 * edge >= safe.left -> visible.left - size.width - edge
                else -> preferred
            }
            val y = when {
                fitsAbove -> above
                fitsBelow -> below
                first != null && first.top < safe.center.y -> safe.bottom - size.height
                else -> safe.top
            }.coerceAtLeast(safe.top)
            Row(
                modifier = Modifier
                    .offset { IntOffset((x - area.left).roundToInt(), (y - area.top).roundToInt()) }
                    .onSizeChanged { size = it }
                    .background(palette.cardBg, RoundedCornerShape(16.dp))
                    .nuwaGlassSurface(palette, RoundedCornerShape(16.dp), elevation = 5.dp)
                    .horizontalScroll(rememberScrollState())
                    .padding(horizontal = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    L10n.t("copy", locale), color = palette.brandText, fontWeight = FontWeight.Medium,
                    fontSize = 14.sp, maxLines = 1,
                    modifier = Modifier.clickable(role = Role.Button) {
                        val value = selection.document.copy(selection.range)
                        if (value.isNotEmpty()) copyToClipboard(context, value)
                        state.dismiss()
                    }.padding(horizontal = 14.dp, vertical = 12.dp),
                )
                if (!selection.all) {
                    Text(
                        L10n.t("selectTextAll", locale), color = palette.labelPrimary, fontSize = 14.sp,
                        maxLines = 1, modifier = Modifier.clickable(role = Role.Button) {
                            state.selectAll(selection.document.key)
                        }.padding(horizontal = 12.dp, vertical = 12.dp),
                    )
                }
                extraActions(selection.document.key)
                Box(Modifier.size(40.dp).clickable(role = Role.Button) { state.dismiss() }, contentAlignment = Alignment.Center) {
                    Icon(Icons.Rounded.Close, contentDescription = L10n.t("selectTextClear", locale),
                        tint = palette.labelSecondary, modifier = Modifier.size(17.dp))
                }
            }
        }
        SelectionHandle(first, true, area, state, palette.brand, locale)
        SelectionHandle(last, false, area, state, palette.brand, locale)
    }
}

@Composable
private fun SelectionHandle(
    cursor: Rect?,
    start: Boolean,
    area: Rect,
    state: MessageSelection,
    color: Color,
    locale: AppLocale,
) {
    // Never remove the touched node while auto-scrolling or crossing the other handle.
    var coordinates by remember { mutableStateOf<LayoutCoordinates?>(null) }
    val latest by rememberUpdatedState(cursor)
    val label = if (locale == AppLocale.EN_US) {
        if (start) "Selection start" else "Selection end"
    } else if (start) "选区起点" else "选区终点"
    val height = with(LocalDensity.current) { (cursor?.height ?: 0f).toDp() }
    Canvas(
        Modifier
            .offset {
                if (cursor == null) return@offset IntOffset(-2000, -2000)
                val dotY = if (start) cursor.top - 5.dp.toPx() else cursor.bottom + 5.dp.toPx()
                IntOffset(
                    (cursor.left - area.left - 18.dp.toPx()).roundToInt(),
                    (dotY - area.top - 18.dp.toPx()).roundToInt(),
                )
            }
            .size(36.dp)
            .onGloballyPositioned { coordinates = it }
            .semantics { if (cursor != null) contentDescription = label }
            .pointerInput(state, start) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    val origin = coordinates?.takeIf { it.isAttached }?.localToRoot(down.position)
                        ?: return@awaitEachGesture
                    val center = latest?.center ?: return@awaitEachGesture
                    down.consume()
                    var moving = false
                    try {
                        while (true) {
                            val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                            val absolute = coordinates?.takeIf { it.isAttached }?.localToRoot(change.position) ?: break
                            if (!moving && (absolute - origin).getDistance() > viewConfiguration.touchSlop / 2) {
                                state.beginDrag(start)
                                moving = true
                            }
                            if (moving) state.dragTo(center + (absolute - origin))
                            change.consume()
                            if (!change.pressed) break
                        }
                    } finally {
                        state.finishDrag()
                    }
                }
            },
    ) {
        if (cursor == null) return@Canvas
        val direction = if (start) 1f else -1f
        drawLine(color, center, center + Offset(0f, direction * (height.toPx() + 5.dp.toPx())), 1.8.dp.toPx())
        drawCircle(color, radius = 5.2.dp.toPx())
    }
}
