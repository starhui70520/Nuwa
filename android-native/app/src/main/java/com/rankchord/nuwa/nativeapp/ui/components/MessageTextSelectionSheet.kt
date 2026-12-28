package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.runtime.staticCompositionLocalOf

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
