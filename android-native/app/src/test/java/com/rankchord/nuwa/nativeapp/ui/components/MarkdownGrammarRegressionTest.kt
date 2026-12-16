package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MarkdownGrammarRegressionTest {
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

    @Test fun headingLevelsOneThroughSixRequireASeparator() {
        for (level in 1..6) {
            val title = "#".repeat(level) + "\t标题"
            assertEquals(listOf(NuwaMdBlock.Heading(level, "标题")), parseMarkdownBlocks(title))
        }
        for (line in listOf("####### 七", "#####正文")) {
            assertEquals(listOf(NuwaMdBlock.Paragraph(line)), parseMarkdownBlocks(line))
        }
    }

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
