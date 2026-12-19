package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Markdown 语法边界与流式增量一致性回归测试套件（`MarkdownGrammarRegressionTest`）。
 *
 * - 模块职责：验证 `NativeMarkdownView` / `MarkdownDelimiters` 在同行与多行数学公式尾随正文、连续公式流式前缀切分、
 *   1~6 级标题空白分隔符硬性要求，以及嵌套/转义圆括号 Wiki 链接与句末中文标点分离上的语法准确性。
 * - 调用链与依赖：直接测试 `parseMarkdownBlocks`、`parseMarkdownBlocksCached`、`splitStreamingMarkdownPrefix` 与 `parseInlineParts`。
 * - 核心约束：
 *   1. `$$...$$` 与 `\[...\]` 闭合标记同一行紧跟的说明文字绝不能被吞没，必须归入紧随其后的 `Paragraph` 或继续开启下一段公式。
 *   2. `splitStreamingMarkdownPrefix` 切出的稳定前缀与尾部之和必须与整段静态 `parseMarkdownBlocks` 结果严格等价，未闭合跨定界符公式（如 `\[` 配 `$$`）不得提前切分。
 *   3. `#` 标题仅限 1..6 级且后方必须紧跟空白分隔符；行内超链接支持平衡括号与 `\( \)` 转义括号，同时不得吞入链接后的中文句号，未闭合或相对路径链接保持纯文本。
 */
class MarkdownGrammarRegressionTest {
    /**
     * 验证单行与多行 `$$` / `\[ \]` 数学块闭合符同一行尾随的加粗正文与下一行文本完整保留为后续段落，且缓存路径结果一致。
     */
    @Test fun sameLineAndMultilineMathKeepTheRemainingText() {
        val expected = listOf(
            NuwaMdBlock.MathBlock("E=mc^2"),
            NuwaMdBlock.Paragraph("后面**文字**\n下一行"),
        )
        for (line in listOf(
            "\$\$E=mc^2\$\$ 后面**文字**\n下一行",
            "\\[E=mc^2\\] 后面**文字**\n下一行",
            "\$\$\nE=mc^2\n\$\$ 后面**文字**\n下一行",
            "\\[\nE=mc^2\n\\] 后面**文字**\n下一行",
        )) {
            assertEquals(expected, parseMarkdownBlocks(line))
            assertEquals(expected, parseMarkdownBlocksCached(line))
        }
    }

    /**
     * 验证同一行连续出现多个公式加说明文本时，流式前缀拆分（`prefix + tail`）与全量解析生成的块序列完全一致，且不匹配的未闭合公式保持在流式尾部。
     */
    @Test fun suffixesCanStartAnotherFormulaAndStreamingMatchesTheFinalResult() {
        val raw = "\$\$a\$\$ \\[b\\] 说明\n\n尾段"
        val blocks = listOf(
            NuwaMdBlock.MathBlock("a"), NuwaMdBlock.MathBlock("b"),
            NuwaMdBlock.Paragraph("说明"), NuwaMdBlock.Paragraph("尾段"),
        )
        val (prefix, tail) = splitStreamingMarkdownPrefix(raw)
        assertEquals("尾段", tail)
        assertEquals(blocks, parseMarkdownBlocks(prefix) + parseMarkdownBlocks(tail))
        assertEquals(blocks, parseMarkdownBlocks(raw))
        val unfinished = "\\[x\n\$\$\n\n下一行"
        assertTrue(splitStreamingMarkdownPrefix(unfinished).first.isEmpty())
    }

    /**
     * 验证 H1~H6 标题支持制表符分隔，而 7 个 `#` 或 `#` 后紧贴文字无空白的行一律按普通段落解析。
     */
    @Test fun headingLevelsOneThroughSixRequireASeparator() {
        for (level in 1..6) {
            val title = "#".repeat(level) + "\t标题"
            assertEquals(listOf(NuwaMdBlock.Heading(level, "标题")), parseMarkdownBlocks(title))
        }
        for (line in listOf("####### 七", "#####正文")) {
            assertEquals(listOf(NuwaMdBlock.Paragraph(line)), parseMarkdownBlocks(line))
        }
    }

    /**
     * 验证含多层平衡圆括号或反斜杠转义圆括号的维基百科式 URL 能完整解析为链接并保留后方紧接的中文标点，而未闭合括号或相对路径保持原样纯文本。
     */
    @Test fun balancedAndEscapedLinkParenthesesKeepTrailingPunctuation() {
        val url = "https://example.invalid/wiki/Foo_(bar_(baz))"
        val escaped = url.replace("(", "\\(").replace(")", "\\)")
        for (target in listOf(url, escaped)) {
            assertEquals(
                listOf(InlinePart.Link("示例", url), InlinePart.Plain("。下一句")),
                parseInlineParts("[示例]($target)。下一句"),
            )
        }
        for (literal in listOf("[示例]($url", "[示例](relative/path)")) {
            assertEquals(listOf(InlinePart.Plain(literal)), parseInlineParts(literal))
        }
    }
}
