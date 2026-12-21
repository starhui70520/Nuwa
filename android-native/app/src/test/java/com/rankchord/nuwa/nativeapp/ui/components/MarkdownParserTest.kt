package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 原生 Markdown 解析器、LaTeX 格式化、引用气泡与 Favicon ICO 解码综合测试套件（`MarkdownParserTest`）。
 *
 * - 模块职责：验证 `splitMarkdownSegments`（CRLF/未闭合围栏/`~~~`/四反引号嵌套）、`parseInlineParts`（粗斜体/行内代码/删除线/链接/`[citation:N]`）、
 *   `parseMarkdownBlocks`（标题/引用/列表/表格/公式）、`LatexFormatter`（可读数学符号与 `\colorbox` 状态卡片）、`splitStreamingMarkdownPrefix`、
 *   LRU 内存修剪、`ReplyPresentation.convertInlineNumericCitations`，以及 Windows `.ico` 32bpp DIB 像素解码。
 * - 调用链与依赖：覆盖 `NativeMarkdownView`、`ReplyPresentation`、`FaviconSource` 与 `FaviconIco` 核心渲染前置逻辑。
 * - 核心约束：
 *   1. 流式输入中尚未闭合的围栏代码块或 `$$` 公式块在 `splitStreamingMarkdownPrefix` 中必须整体留在活跃尾部，严禁在内部空行处被错误切断。
 *   2. `[citation:N]` 仅在非代码区间转换为 `InlinePart.Citation(N)`，裸 `[3]` 或反引号内的 `` `[citation:4]` `` 绝不误转；`convertInlineNumericCitations` 必须避开代码块、Markdown 链接文本与数组下标 `a[2]`。
 *   3. `.ico` 32bpp 未压缩 BGRA 位图按自底向上扫描线准确还原为 `0xAARRGGBB` 像素数组。
 */
class MarkdownParserTest {

    /**
     * 验证 `splitMarkdownSegments` 正确归一化 CRLF 换行并切分已闭合与流式未闭合的围栏代码块。
     */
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

    /**
     * 验证 `parseInlineParts` 对粗体、斜体、粗斜体、行内代码、删除线与超链接的组合解析顺序与结构。
     */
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
    fun parseInlineParts_supportsSafeStyleTags_andKeepsUnsafeTagsLiteral() {
        val parts = parseInlineParts("<u>下划线</u> <mark>重点</mark> <sup>2</sup> <strong>粗体</strong> <script>alert(1)</script>")
        assertTrue(parts.contains(InlinePart.Styled("u", "下划线")))
        assertTrue(parts.contains(InlinePart.Styled("mark", "重点")))
        assertTrue(parts.contains(InlinePart.Styled("sup", "2")))
        assertTrue(parts.contains(InlinePart.Styled("strong", "粗体")))
        assertTrue(parts.any { it is InlinePart.Plain && it.text.contains("<script>alert(1)</script>") })
    }

    @Test
    fun parseMarkdownBlocks_recognizesMermaidFence_withoutTreatingItAsPlainParagraph() {
        val blocks = parseMarkdownBlocks("""
            ```mermaid
            flowchart TD
              A[输入] --> B{解析}
              B --> C[输出]
            ```
        """.trimIndent())
        assertEquals(1, blocks.size)
        assertEquals(NuwaMdBlock.Code("mermaid", "flowchart TD\n  A[输入] --> B{解析}\n  B --> C[输出]"), blocks.single())
    }

    /**
     * 验证二级标题、引用块、无序/有序列表、GFM 表格、多行数学公式块的解析，以及 `LatexFormatter.toReadableMath` 希腊字母与运算符美化。
     */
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

        val nested = LatexFormatter.toReadableMath("""\frac{P(B \mid A)}{P(A)} + \sqrt{x^2}""")
        assertTrue(nested.contains("P(B ∣ A)"))
        assertTrue(nested.contains(" / "))
        assertTrue(nested.contains("√"))
        assertTrue(nested.contains("ˣ²") || nested.contains("x²"))

        val display = LatexFormatter.toReadableMath("""\int_0^1 x^2 \mathrm{d}x = \frac{1}{3}, \sum_{i=1}^{n} i = \frac{n(n+1)}{2}""")
        assertTrue(display.contains("∫₀¹"))
        assertTrue(display.contains("∑ᵢ₌₁ⁿ"))
        assertTrue(display.contains("(1) / (3)"))
    }

    /**
     * 验证波浪号围栏（`~~~`）、四反引号包裹三反引号嵌套代码块，以及 `LatexFormatter.extractColorboxCard` 彩色状态卡片提取。
     */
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

    /**
     * 验证流式增量前缀切分不会破坏内部含空行的未闭合代码块或未闭合 `$$` 数学公式块。
     */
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

    /**
     * 验证 `parseMarkdownBlocksCached` 在常规与激进两档 `trimMarkdownMemoryCaches` 内存回收前后保持解析结果完全一致。
     */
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

    /**
     * 验证行内 `[citation:N]` 解析为引用气泡组件，而普通方括号 `[3]` 与行内代码中的 `[citation:4]` 保持原义。
     */
    @Test
    fun parseInlineParts_preservesCitationBubblesWithoutBracketFallback() {
        val line = "今日天气晴朗[citation:1][citation:2]，参考[3]和`[citation:4]`"
        assertEquals(
            listOf(
                InlinePart.Plain("今日天气晴朗"),
                InlinePart.Citation(1),
                InlinePart.Citation(2),
                InlinePart.Plain("，参考[3]和"),
                InlinePart.Code("[citation:4]"),
            ),
            parseInlineParts(line),
        )
        val blocks = parseMarkdownBlocks("搜索结论[citation:1]")
        assertEquals(listOf(NuwaMdBlock.Paragraph("搜索结论[citation:1]")), blocks)
    }

    /**
     * 验证 `ReplyPresentation.convertInlineNumericCitations` 将正文中合法的角标 `[1] [2]` 转为 `[citation:N]`（并在纯文本复制版中剔除），且不误伤代码、超链接与数组索引。
     */
    @Test
    fun replyPresentation_convertsBareNumericCitationsAndStripsCopyAnswer() {
        val raw = "最新数据显示增长 12% [1] [2]，代码 `arr[1]` 与链接 [1](https://example.com) 不受影响，数组 a[2] 也不变。"
        val (md, plain) = com.rankchord.nuwa.nativeapp.model.ReplyPresentation.convertInlineNumericCitations(raw, 3)
        assertEquals(
            "最新数据显示增长 12%[citation:1][citation:2]，代码 `arr[1]` 与链接 [1](https://example.com) 不受影响，数组 a[2] 也不变。",
            md,
        )
        assertEquals(
            "最新数据显示增长 12%，代码 `arr[1]` 与链接 [1](https://example.com) 不受影响，数组 a[2] 也不变。",
            plain,
        )
    }

    /**
     * 验证协议相对图标 URL（`//cdn...`）与子域名站点的 Favicon 候选回退链，以及合成 1x1 32bpp Windows `.ico` 容器的 BGRA -> ARGB 像素解码。
     */
    @Test
    fun faviconHelper_buildsFallbackCandidatesAndDecodesIcoPayloads() {
        val urls = buildFaviconCandidateUrls("//cdn.example.com/icon.png", "https://news.example.com/article/1")
        assertEquals(
            listOf(
                "https://cdn.example.com/icon.png",
                "https://news.example.com/favicon.ico",
                "https://www.example.com/favicon.ico",
                "https://example.com/favicon.ico",
                "https://news.example.com/favicon.png",
            ),
            urls,
        )
        val urlsNoSiteIcon = buildFaviconCandidateUrls(null, "https://www.zhihu.com/question/1")
        assertEquals(
            listOf(
                "https://www.zhihu.com/favicon.ico",
                "https://zhihu.com/favicon.ico",
                "https://www.zhihu.com/favicon.png",
            ),
            urlsNoSiteIcon,
        )

        // Synthetic 1x1 32bpp DIB inside a valid Windows .ico container (BGRA = 0x11, 0x22, 0x33, 0xFF)
        val dibSize = 40 + 4 + 4 // BITMAPINFOHEADER (40) + 1x1 XOR pixel (4) + 1x1 AND mask padded to 4 bytes
        val ico = ByteArray(6 + 16 + dibSize)
        // ICONDIR: reserved=0, type=1, count=1
        ico[2] = 1; ico[4] = 1
        // ICONDIRENTRY: 1x1, 32bpp, size=dibSize, offset=22
        ico[6] = 1; ico[7] = 1
        ico[12] = 32
        ico[14] = (dibSize and 0xFF).toByte()
        ico[18] = 22
        // BITMAPINFOHEADER at offset 22: size=40, width=1, height=2 (XOR+AND), planes=1, bpp=32, compression=0
        ico[22] = 40
        ico[26] = 1
        ico[30] = 2
        ico[34] = 1
        ico[36] = 32
        // Pixel at offset 62: B=0x11, G=0x22, R=0x33, A=0xFF
        ico[62] = 0x11; ico[63] = 0x22; ico[64] = 0x33; ico[65] = 0xFF.toByte()

        val entry = selectBestIcoEntry(ico)
        assertTrue(entry != null)
        assertEquals(false, entry!!.isPng)
        val decoded = decodeIcoDibToArgb(ico, entry)
        assertTrue(decoded != null)
        assertEquals(1, decoded!!.first)
        assertEquals(1, decoded.second)
        assertEquals(0xFF332211.toInt(), decoded.third[0])
    }

    /**
     * 验证页面 URL 含有未转义中文、空格、竖线与方括号时仍能安全提取域名生成干净的 Favicon 候选列表。
     */
    @Test
    fun buildFaviconCandidateUrls_handlesUnescapedChineseAndSpacesInPageUrl() {
        val urls = buildFaviconCandidateUrls(
            siteIcon = null,
            pageUrl = "https://baike.baidu.com/item/人工智能 2026?q=测试|a[1]",
        )
        assertTrue(urls.contains("https://baike.baidu.com/favicon.ico"))
        assertTrue(urls.contains("https://www.baidu.com/favicon.ico"))
        assertTrue(urls.all { "favicon.im" !in it && "2026" !in it })
    }
}
