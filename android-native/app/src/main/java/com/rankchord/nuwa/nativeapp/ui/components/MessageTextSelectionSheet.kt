package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale

/**
 * 模块职责：提供消息文本自由裁剪选择与按段组合复制半屏弹窗（[MessageTextSelectionSheet]）、纯算法选区切分器（[MessageTextSelectionHelper]）
 * 与跨端统一 16x16 文本取景框线框图标（[SelectTextOutlineIcon]）。
 *
 * 状态流与事件调用链：
 * - 上游由 `ChatScreen` 提供 [LocalOpenTextSelection]；用户消息行、助手底部操作栏与角色单聊长按菜单点击图标后打开本弹窗。
 * - 下游通过只读 [BasicTextField] 调起系统原生选区拖动手柄与放大镜（禁弹软键盘、禁改原文），并在多段文本下提供「按段选取」一键点选合并复制。
 *
 * UI线程与手感约束：
 * - `ModalBottomSheet` 显式设置 `sheetGesturesEnabled = false`，杜绝向下拖拽选区手柄时误触发抽屉下滑关闭；
 * - 聊天主列表始终维持 `selectable = false` 以保障 120fps 惯性滚动，将自由划词隔离于按需打开的专用弹层。
 */

/** 全局打开消息自由选择/裁剪复制弹层的回调透传槽（零额外参数透传，避免增加大 Composable DEX 寄存器开销）。 */
val LocalOpenTextSelection = staticCompositionLocalOf<((String) -> Unit)?> { null }

/** 全局触发指定会话「AI 生成标题」的回调透传槽（零额外参数透传至 SessionDrawer，避免增加 DEX 寄存器占用）。 */
val LocalRegenerateSessionTitle = staticCompositionLocalOf<((String) -> Unit)?> { null }

/** 按段裁剪拆分后的文本块集合与原始语义分隔符。 */
data class SelectableTextBlocks(
    val items: List<String>,
    val separator: String,
)

/** 消息选区裁剪与段落组合的纯函数工具集（UTF-16 代理对安全，全量可由 JVM 单元测试直接验证）。 */
object MessageTextSelectionHelper {
    private val BLANK_LINE_SPLIT = Regex("""\n[ \t]*\n+""")

    /**
     * 按 `[start, end)` 安全截取文本片段：
     * - 自动规整反向选区（`start > end`）与越界坐标；
     * - 若边界落在 UTF-16 代理对中间（如 Emoji 或扩展汉字），向外扩展包含完整码点避免截出乱码。
     */
    fun extractRange(source: String, start: Int, end: Int): String {
        if (source.isEmpty()) return ""
        var lo = minOf(start, end).coerceIn(0, source.length)
        var hi = maxOf(start, end).coerceIn(0, source.length)
        if (lo >= hi) return ""
        if (lo > 0 && Character.isLowSurrogate(source[lo]) && Character.isHighSurrogate(source[lo - 1])) {
            lo -= 1
        }
        if (hi < source.length && Character.isLowSurrogate(source[hi]) && Character.isHighSurrogate(source[hi - 1])) {
            hi += 1
        }
        return source.substring(lo, hi)
    }

    /** 计算文本的 Unicode 码点字数（单个 Emoji 记为 1 字而非 2 个 UTF-16 码元）。 */
    fun characterCount(text: String): Int {
        if (text.isEmpty()) return 0
        return text.codePointCount(0, text.length)
    }

    /**
     * 将消息拆分为可点选的段落/行列表：
     * - 优先按空行（`\n\n`）切分自然段；
     * - 若无空行但含多行非空内容（如列表、诗句、分条回答），退化为按单换行切分，保留 `\n` 分隔语义。
     */
    fun splitSelectableBlocks(source: String): SelectableTextBlocks {
        val normalized = source.replace("\r\n", "\n").replace('\r', '\n').trim()
        if (normalized.isEmpty()) return SelectableTextBlocks(emptyList(), "\n\n")
        val paragraphs = BLANK_LINE_SPLIT.split(normalized)
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        if (paragraphs.size >= 2) {
            return SelectableTextBlocks(paragraphs, "\n\n")
        }
        val lines = normalized.split('\n')
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        if (lines.size >= 2) {
            return SelectableTextBlocks(lines, "\n")
        }
        return SelectableTextBlocks(listOf(normalized), "\n\n")
    }

    /** 按原文出现顺序拼接用户勾选的段落索引，自动忽略越界下标。 */
    fun joinSelectedBlocks(blocks: SelectableTextBlocks, selectedIndices: Set<Int>): String {
        if (blocks.items.isEmpty() || selectedIndices.isEmpty()) return ""
        return selectedIndices
            .filter { it in blocks.items.indices }
            .sorted()
            .joinToString(blocks.separator) { blocks.items[it] }
    }
}

/** 16x16 归一化视口的文本裁剪/取景框线框图标（四端视觉 1:1 统一，线条粗细对齐 `CoinsOutlineIcon`）。 */
@Composable
fun SelectTextOutlineIcon(
    tint: Color,
    modifier: Modifier = Modifier.size(16.dp),
) {
    Canvas(modifier = modifier) {
        val sx = size.width / 16f
        val sy = size.height / 16f
        val stroke = Stroke(
            width = 1.35f * minOf(sx, sy),
            cap = StrokeCap.Round,
            join = StrokeJoin.Round,
        )

        // Four corner selection brackets
        val brackets = Path().apply {
            // Top-left
            moveTo(2.25f * sx, 5.25f * sy)
            lineTo(2.25f * sx, 3.25f * sy)
            quadraticTo(2.25f * sx, 2.25f * sy, 3.25f * sx, 2.25f * sy)
            lineTo(5.25f * sx, 2.25f * sy)
            // Top-right
            moveTo(10.75f * sx, 2.25f * sy)
            lineTo(12.75f * sx, 2.25f * sy)
            quadraticTo(13.75f * sx, 2.25f * sy, 13.75f * sx, 3.25f * sy)
            lineTo(13.75f * sx, 5.25f * sy)
            // Bottom-left
            moveTo(2.25f * sx, 10.75f * sy)
            lineTo(2.25f * sx, 12.75f * sy)
            quadraticTo(2.25f * sx, 13.75f * sy, 3.25f * sx, 13.75f * sy)
            lineTo(5.25f * sx, 13.75f * sy)
            // Bottom-right
            moveTo(10.75f * sx, 13.75f * sy)
            lineTo(12.75f * sx, 13.75f * sy)
            quadraticTo(13.75f * sx, 13.75f * sy, 13.75f * sx, 12.75f * sy)
            lineTo(13.75f * sx, 10.75f * sy)
        }
        drawPath(path = brackets, color = tint, style = stroke)

        // Three crisp text lines inside the selection frame
        drawLine(color = tint, start = Offset(5.0f * sx, 5.75f * sy), end = Offset(11.0f * sx, 5.75f * sy), strokeWidth = stroke.width, cap = StrokeCap.Round)
        drawLine(color = tint, start = Offset(5.0f * sx, 8.0f * sy), end = Offset(11.0f * sx, 8.0f * sy), strokeWidth = stroke.width, cap = StrokeCap.Round)
        drawLine(color = tint, start = Offset(5.0f * sx, 10.25f * sy), end = Offset(8.75f * sx, 10.25f * sy), strokeWidth = stroke.width, cap = StrokeCap.Round)
    }
}

private enum class TextSelectionTab {
    FREE,
    PARAGRAPHS,
}

/**
 * 消息裁剪复制底部弹层：支持原生拖动手柄精准框选（「自由选择」）与多段落一键点选合并（「按段选取」）。
 * 采用底部停靠全宽 Dialog 替代可拖拽 ModalBottomSheet，彻底消除向下拖拽选区手柄时误关闭抽屉的手势竞争。
 */
@Composable
fun MessageTextSelectionSheet(
    text: String,
    locale: AppLocale,
    onCopied: () -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val isEn = locale == AppLocale.EN_US
    val blocks = remember(text) { MessageTextSelectionHelper.splitSelectableBlocks(text) }
    val supportsParagraphs = blocks.items.size >= 2

    var activeTab by remember(text) { mutableStateOf(TextSelectionTab.FREE) }
    var fieldValue by remember(text) { mutableStateOf(TextFieldValue(text = text, selection = TextRange.Zero)) }
    var selectedBlocks by remember(text) { mutableStateOf(emptySet<Int>()) }

    LaunchedEffect(supportsParagraphs) {
        if (!supportsParagraphs && activeTab == TextSelectionTab.PARAGRAPHS) {
            activeTab = TextSelectionTab.FREE
        }
    }

    val selectedFreeText = remember(text, fieldValue.selection) {
        MessageTextSelectionHelper.extractRange(text, fieldValue.selection.start, fieldValue.selection.end)
    }
    val selectedBlockText = remember(blocks, selectedBlocks) {
        MessageTextSelectionHelper.joinSelectedBlocks(blocks, selectedBlocks)
    }
    val activeSelectedText = if (activeTab == TextSelectionTab.FREE) selectedFreeText else selectedBlockText
    val selectedCharCount = remember(activeSelectedText) {
        MessageTextSelectionHelper.characterCount(activeSelectedText)
    }
    val isAllFreeSelected = activeTab == TextSelectionTab.FREE &&
        text.isNotEmpty() &&
        selectedFreeText.length == text.length

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        NuwaProvideFontScale {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black.copy(alpha = if (palette.isDark) 0.56f else 0.36f))
                    .clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = onDismiss,
                    ),
                contentAlignment = Alignment.BottomCenter,
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .widthIn(max = 600.dp)
                        .fillMaxHeight(0.82f)
                        .clip(RoundedCornerShape(topStart = 22.dp, topEnd = 22.dp))
                        .background(palette.sheetBg)
                        .clickable(
                            interactionSource = remember { MutableInteractionSource() },
                            indication = null,
                            onClick = {},
                        )
                        .navigationBarsPadding()
                        .padding(horizontal = 18.dp)
                        .padding(top = 18.dp, bottom = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                SelectionSheetHeader(
                    locale = locale,
                    onDismiss = onDismiss,
                )

                if (supportsParagraphs) {
                    SelectionModeTabs(
                        activeTab = activeTab,
                        locale = locale,
                        onSelectTab = { activeTab = it },
                    )
                }

                val statusText = when {
                    activeTab == TextSelectionTab.FREE && selectedCharCount > 0 ->
                        if (isEn) "$selectedCharCount chars selected" else "已选 $selectedCharCount 字"
                    activeTab == TextSelectionTab.PARAGRAPHS && selectedBlocks.isNotEmpty() ->
                        if (isEn) {
                            "${selectedBlocks.size} selected · $selectedCharCount chars"
                        } else {
                            "已选 ${selectedBlocks.size} 段 · $selectedCharCount 字"
                        }
                    activeTab == TextSelectionTab.FREE -> L10n.t("selectTextHintFree", locale)
                    else -> L10n.t("selectTextHintParagraphs", locale)
                }
                Text(
                    text = statusText,
                    fontSize = 12.5.sp,
                    color = if (selectedCharCount > 0) palette.brandText else palette.labelTertiary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )

                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f)
                        .clip(RoundedCornerShape(16.dp))
                        .background(palette.cardBg)
                        .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp)),
                ) {
                    if (activeTab == TextSelectionTab.FREE) {
                        FreeSelectTextBody(
                            text = text,
                            fieldValue = fieldValue,
                            onSelectionChange = { next ->
                                fieldValue = next.copy(text = text)
                            },
                        )
                    } else {
                        ParagraphSelectBody(
                            items = blocks.items,
                            selectedIndices = selectedBlocks,
                            onToggleIndex = { idx ->
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                selectedBlocks = if (idx in selectedBlocks) {
                                    selectedBlocks - idx
                                } else {
                                    selectedBlocks + idx
                                }
                            },
                        )
                    }
                }

                SelectionSheetFooter(
                    locale = locale,
                    hasSelection = activeSelectedText.isNotEmpty(),
                    showClearSecondary = if (activeTab == TextSelectionTab.FREE) {
                        isAllFreeSelected
                    } else {
                        selectedBlocks.isNotEmpty()
                    },
                    selectedCharCount = selectedCharCount,
                    onSecondaryClick = {
                        if (activeTab == TextSelectionTab.FREE) {
                            fieldValue = if (isAllFreeSelected) {
                                TextFieldValue(text = text, selection = TextRange.Zero)
                            } else {
                                TextFieldValue(text = text, selection = TextRange(0, text.length))
                            }
                        } else {
                            selectedBlocks = if (selectedBlocks.isNotEmpty()) {
                                emptySet()
                            } else {
                                blocks.items.indices.toSet()
                            }
                        }
                    },
                    onPrimaryClick = {
                        val payload = activeSelectedText.ifEmpty { text }
                        copyToClipboard(context, payload)
                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        onCopied()
                        onDismiss()
                    },
                )
                }
            }
        }
    }
}

@Composable
private fun SelectionSheetHeader(
    locale: AppLocale,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            SelectTextOutlineIcon(
                tint = palette.labelPrimary,
                modifier = Modifier.size(18.dp),
            )
            Text(
                text = L10n.t("selectText", locale),
                fontSize = 16.sp,
                fontWeight = FontWeight.SemiBold,
                color = palette.labelPrimary,
            )
        }
        Box(
            modifier = Modifier
                .size(32.dp)
                .clip(CircleShape)
                .background(palette.controlFill)
                .clickable(role = Role.Button, onClick = onDismiss),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = Icons.Rounded.Close,
                contentDescription = L10n.t("close", locale),
                tint = palette.labelSecondary,
                modifier = Modifier.size(18.dp),
            )
        }
    }
}

@Composable
private fun SelectionModeTabs(
    activeTab: TextSelectionTab,
    locale: AppLocale,
    onSelectTab: (TextSelectionTab) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(palette.controlFill)
            .padding(3.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        listOf(
            TextSelectionTab.FREE to L10n.t("selectTextFree", locale),
            TextSelectionTab.PARAGRAPHS to L10n.t("selectTextParagraphs", locale),
        ).forEach { (tab, label) ->
            val selected = tab == activeTab
            Box(
                modifier = Modifier
                    .weight(1f)
                    .height(34.dp)
                    .clip(RoundedCornerShape(9.dp))
                    .background(if (selected) palette.sheetBg else Color.Transparent)
                    .then(
                        if (selected) Modifier.border(0.6.dp, palette.controlBorder, RoundedCornerShape(9.dp))
                        else Modifier
                    )
                    .clickable(role = Role.Tab) { onSelectTab(tab) },
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    fontSize = 13.5.sp,
                    fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                    color = if (selected) palette.labelPrimary else palette.labelSecondary,
                )
            }
        }
    }
}

@Composable
private fun FreeSelectTextBody(
    text: String,
    fieldValue: TextFieldValue,
    onSelectionChange: (TextFieldValue) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val scrollState = rememberScrollState()
    Box(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(scrollState)
            .padding(horizontal = 16.dp, vertical = 14.dp),
    ) {
        BasicTextField(
            value = fieldValue,
            onValueChange = onSelectionChange,
            readOnly = true,
            cursorBrush = SolidColor(Color.Transparent),
            textStyle = TextStyle(
                fontSize = 15.5.sp,
                lineHeight = 25.sp,
                color = palette.labelPrimary,
            ),
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@Composable
private fun ParagraphSelectBody(
    items: List<String>,
    selectedIndices: Set<Int>,
    onToggleIndex: (Int) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val selectedBg = palette.brand.copy(alpha = if (palette.isDark) 0.16f else 0.08f)
    val selectedBorder = palette.brand.copy(alpha = if (palette.isDark) 0.55f else 0.45f)

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        itemsIndexed(items = items, key = { index, _ -> index }) { index, paragraph ->
            val selected = index in selectedIndices
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(12.dp))
                    .background(if (selected) selectedBg else palette.sheetBg)
                    .border(
                        width = if (selected) 1.dp else 0.6.dp,
                        color = if (selected) selectedBorder else palette.controlBorder,
                        shape = RoundedCornerShape(12.dp),
                    )
                    .clickable(role = Role.Checkbox) { onToggleIndex(index) }
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalAlignment = Alignment.Top,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Box(
                    modifier = Modifier
                        .padding(top = 3.dp)
                        .size(18.dp)
                        .clip(CircleShape)
                        .background(if (selected) palette.brand else Color.Transparent)
                        .border(
                            width = 1.25.dp,
                            color = if (selected) palette.brand else palette.labelTertiary.copy(alpha = 0.55f),
                            shape = CircleShape,
                        ),
                    contentAlignment = Alignment.Center,
                ) {
                    if (selected) {
                        Icon(
                            imageVector = Icons.Rounded.Check,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(12.dp),
                        )
                    }
                }
                Text(
                    text = paragraph,
                    fontSize = 14.5.sp,
                    lineHeight = 22.5.sp,
                    color = palette.labelPrimary,
                    modifier = Modifier.weight(1f),
                )
            }
        }
    }
}

@Composable
private fun SelectionSheetFooter(
    locale: AppLocale,
    hasSelection: Boolean,
    showClearSecondary: Boolean,
    selectedCharCount: Int,
    onSecondaryClick: () -> Unit,
    onPrimaryClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val isEn = locale == AppLocale.EN_US
    val primaryLabel = if (hasSelection) {
        if (isEn) "${L10n.t("selectTextCopySelected", locale)} ($selectedCharCount)"
        else "${L10n.t("selectTextCopySelected", locale)}（$selectedCharCount 字）"
    } else {
        L10n.t("selectTextCopyAll", locale)
    }
    val secondaryLabel = if (showClearSecondary) {
        L10n.t("selectTextClear", locale)
    } else {
        L10n.t("selectTextAll", locale)
    }

    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .weight(0.9f)
                .height(44.dp)
                .clip(RoundedCornerShape(22.dp))
                .background(palette.controlFill)
                .border(0.75.dp, palette.controlBorder, RoundedCornerShape(22.dp))
                .clickable(role = Role.Button, onClick = onSecondaryClick),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = secondaryLabel,
                fontSize = 14.5.sp,
                fontWeight = FontWeight.Medium,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Box(
            modifier = Modifier
                .weight(1.4f)
                .height(44.dp)
                .clip(RoundedCornerShape(22.dp))
                .background(palette.brand)
                .clickable(role = Role.Button, onClick = onPrimaryClick),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = primaryLabel,
                fontSize = 14.5.sp,
                fontWeight = FontWeight.SemiBold,
                color = Color.White,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}
