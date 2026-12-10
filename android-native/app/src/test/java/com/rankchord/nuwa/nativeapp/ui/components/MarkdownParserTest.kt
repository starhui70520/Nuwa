package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MarkdownParserTest {

    @Test
    fun splitMarkdownSegments_handlesCrlfAndClosedAndUnclosedFences() {
        val raw = "# 标题\r\n正文第一段\r\n```kotlin\r\nval x = 1\r\n```\r\n尾部说明"
        val segs = splitMarkdownSegments(raw)
        assertEquals(
            listOf(
                MdSegment.Prose("# 标题\n正文第一段"),
                MdSegment.CodeBlock("kotlin", "val x = 1"),
                MdSegment.Prose("尾部说明"),
            ),
            segs,
        )

        val streaming = "解释：\n```python\nprint(1)"
        assertEquals(
            listOf(
                MdSegment.Prose("解释："),
                MdSegment.CodeBlock("python", "print(1)"),
            ),
            splitMarkdownSegments(streaming),
        )
    }

    @Test
    fun parseInlineParts_supportsRichInlineFormats() {
        val line = "这是 **粗体**、*斜体*、***粗斜***、`code`、~~删除~~ 和 [Nuwa官网](https://rankchord.com)！"
        assertEquals(
            listOf(
                InlinePart.Plain("这是 "),
                InlinePart.Bold("粗体"),
                InlinePart.Plain("、"),
                InlinePart.Italic("斜体"),
                InlinePart.Plain("、"),
                InlinePart.BoldItalic("粗斜"),
                InlinePart.Plain("、"),
                InlinePart.Code("code"),
                InlinePart.Plain("、"),
                InlinePart.Strike("删除"),
                InlinePart.Plain(" 和 "),
                InlinePart.Link("Nuwa官网", "https://rankchord.com"),
                InlinePart.Plain("！"),
            ),
            parseInlineParts(line),
        )
    }

    @Test
    fun parseMarkdownBlocks_parsesTablesMathBlockquotesAndLists() {
        val md = """
            ## 小节标题
            > 引用说明
            - 条目一
            1. 有序一
            
            | 协议 | 模型 |
            | --- | --- |
            | OpenAI | deepseek-chat |
            
            $$
            E = mc^2
            $$
        """.trimIndent()
        val blocks = parseMarkdownBlocks(md)
        assertTrue(blocks.any { it is NuwaMdBlock.Heading && it.level == 2 })
        assertTrue(blocks.any { it is NuwaMdBlock.Blockquote })
        assertTrue(blocks.any { it is NuwaMdBlock.ListItem && it.marker == "•" })
        assertTrue(blocks.any { it is NuwaMdBlock.ListItem && it.marker == "1." })
        assertTrue(blocks.any { it is NuwaMdBlock.Table && it.headers == listOf("协议", "模型") && it.rows.size == 1 })
        assertTrue(blocks.any { it is NuwaMdBlock.MathBlock })

        val formatted = LatexFormatter.toReadableMath("""\frac{\alpha + \beta}{2} \le \infty""")
        assertTrue(formatted.contains("α"))
        assertTrue(formatted.contains("β"))
        assertTrue(formatted.contains("≤"))
        assertTrue(formatted.contains("∞"))
    }

    @Test
    fun splitMarkdownSegments_supportsTildeAndFourBacktickFencesAndColorboxLatex() {
        val tilde = "说明\n~~~ts\nconst block = ```inner```;\n~~~\n结束"
        val segs = splitMarkdownSegments(tilde)
        assertEquals(3, segs.size)
        assertEquals(MdSegment.CodeBlock("ts", "const block = ```inner```;"), segs[1])

        val quad = "````markdown\n```kotlin\nval a = 1\n```\n````"
        val quadSegs = splitMarkdownSegments(quad)
        assertEquals(1, quadSegs.size)
        assertTrue(quadSegs[0] is MdSegment.CodeBlock)

        val box = LatexFormatter.extractColorboxCard("""\colorbox{#E8F5E9}{\text{状态：正常}}""")
        assertTrue(box != null)
        assertEquals("状态：正常", box!!.body)
    }

    @Test
    fun splitStreamingMarkdownPrefix_splitsCompletedBlocksWithoutBreakingOpenCodeOrMath() {
        val simple = "第一段内容\n\n第二段内容\n\n正在流式打字的第三段"
        val (p1, t1) = splitStreamingMarkdownPrefix(simple)
        assertEquals("第一段内容\n\n第二段内容\n\n", p1)
        assertEquals("正在流式打字的第三段", t1)
        assertEquals(parseMarkdownBlocks(simple), parseMarkdownBlocks(p1) + parseMarkdownBlocks(t1))

        val openCode = "前文说明\n\n```kotlin\nfun demo() {\n\n    println(1)"
        val (p2, t2) = splitStreamingMarkdownPrefix(openCode)
        assertEquals("前文说明\n\n", p2)
        assertTrue(t2.startsWith("```kotlin"))
        assertEquals(parseMarkdownBlocks(openCode), parseMarkdownBlocks(p2) + parseMarkdownBlocks(t2))

        val openMath = "推导如下：\n\n$$\na = 1\n\nb = 2"
        val (p3, t3) = splitStreamingMarkdownPrefix(openMath)
        assertEquals("推导如下：\n\n", p3)
        assertTrue(t3.startsWith("$$"))
    }

    @Test
    fun parseMarkdownBlocksCached_andTrimMarkdownMemoryCaches_stayConsistentUnderPressure() {
        val chapter = "## 第十章 风起长安\n\n" + "青石长街雨落如织，**玄铁剑**在袖中微微作响。\n\n".repeat(40)
        val first = parseMarkdownBlocksCached(chapter)
        val second = parseMarkdownBlocksCached(chapter)
        assertEquals(first, second)
        assertTrue(first.size >= 40)

        trimMarkdownMemoryCaches(aggressive = false)
        assertEquals(first, parseMarkdownBlocksCached(chapter))

        trimMarkdownMemoryCaches(aggressive = true)
        assertEquals(first, parseMarkdownBlocksCached(chapter))
    }
}
