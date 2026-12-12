package com.rankchord.nuwa.nativeapp.perf

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.OpenAISearchMode
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.LegacyWebViewCodec
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocksCached
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.EOFException
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLException

/**
 * Targeted single-feature performance stress benchmarks for v0.3.1 bug fixes:
 * 1. OpenAI/RankAI SSE multi-tool search & deep-reasoning parsing throughput & zero-loop fallback
 * 2. 1,000-round novel session 32K token check (inspectContextStats + estimateTextTokens)
 * 3. Always-expand thinking: ReplyPresentation + Markdown block parsing under 500 heavy thinking rounds
 * 4. Legacy OpenAI migration & friendly network error mapping throughput
 */
class BugfixStressPerfTest {

    private fun percentileMs(sortedNanos: List<Long>, p: Double): Double {
        if (sortedNanos.isEmpty()) return 0.0
        val idx = ((sortedNanos.size - 1) * p).toInt().coerceIn(0, sortedNanos.lastIndex)
        return sortedNanos[idx] / 1_000_000.0
    }

    @Test
    fun stress_openAISseSearchAndReasoning_120kFrames_throughputAndZeroDrop() {
        val client = AiStreamClient()
        // Build a heavy single SSE stream: 8 index-keyed server_tool_event pairs + 25 multi-chunk search_results
        // + 400 reasoning_content deltas + 800 content deltas (~1,242 SSE frames per stream)
        val ssePayload = buildString(128 * 1024) {
            for (t in 0 until 8) {
                append("""data: {"choices":[{"server_tool_event":{"type":"call_started","call":{"index":$t,"type":"deepseek_web_search","action":{"type":"search","queries":["影视剧本分场模板第${t}章","权谋伏笔结构"]}}}}]}""")
                append("\n\n")
                append("""data: {"choices":[{"server_tool_event":{"type":"call_completed","call":{"index":$t,"type":"deepseek_web_search","sources":[{"url":"https://site$t.example.com/a","title":"模板${t}A","snippet":"详细结构分析"},{"url":"https://site$t.example.com/b","title":"模板${t}B","snippet":"人物弧光拆解"}]}}}]}""")
                append("\n\n")
            }
            for (r in 0 until 400) {
                append("""data: {"choices":[{"delta":{"reasoning_content":"第${r}步推演：结合前文伏笔与影视三幕结构，先铺陈长安雨夜的压抑气氛。"}}]}""")
                append("\n\n")
            }
            for (c in 0 until 800) {
                append("""data: {"choices":[{"delta":{"content":"青石板路上的雨水顺着檐角滑落，沈言指尖轻敲茶盏，第${c}句正文流畅推进。"}}]}""")
                append("\n\n")
            }
            append("""data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":34500,"completion_tokens":4200,"prompt_cache_hit_tokens":28000}}""")
            append("\n\n")
            append("data: [DONE]\n\n")
        }.toByteArray(Charsets.UTF_8)

        // Warm up JIT
        repeat(5) {
            client.parseOpenAISse(ByteArrayInputStream(ssePayload)) { }
        }

        val streams = 100 // ~121,800 SSE frames total
        val durations = ArrayList<Long>(streams)
        var totalEvents = 0L
        var totalToolPairs = 0L
        val tAll0 = System.nanoTime()
        repeat(streams) {
            var toolUses = 0
            var toolResults = 0
            var resultUrls = 0
            val t0 = System.nanoTime()
            client.parseOpenAISse(ByteArrayInputStream(ssePayload)) { ev ->
                totalEvents += 1
                if (ev is StreamEvent.BlockStart) {
                    when (val b = ev.block) {
                        is ReplyBlock.ServerToolUse -> toolUses += 1
                        is ReplyBlock.WebSearchResult -> {
                            toolResults += 1
                            resultUrls += b.items.size
                        }
                        else -> Unit
                    }
                }
            }
            durations.add(System.nanoTime() - t0)
            assertEquals("All 8 tool uses must emit", 8, toolUses)
            assertEquals("All 8 call_completed results must pair", 8, toolResults)
            assertEquals("All 16 search URLs must survive", 16, resultUrls)
            totalToolPairs += toolResults
        }
        val totalMs = (System.nanoTime() - tAll0) / 1_000_000.0
        durations.sort()
        val p50 = percentileMs(durations, 0.50)
        val p95 = percentileMs(durations, 0.95)
        val p99 = percentileMs(durations, 0.99)
        val framesPerSec = (streams * 1218.0) / (totalMs / 1000.0)

        println(
            "[PERF][Fix#2 OpenAI SSE] streams=$streams frames=${streams * 1218} events=$totalEvents " +
                "toolPairs=$totalToolPairs total=${"%.1f".format(totalMs)}ms " +
                "p50=${"%.2f".format(p50)}ms p95=${"%.2f".format(p95)}ms p99=${"%.2f".format(p99)}ms " +
                "throughput=${"%.0f".format(framesPerSec)} frames/s"
        )
        assertTrue("SSE parse p99 must stay under 60ms on JVM (was ${p99}ms)", p99 < 60.0)

        // Stress fallback state machine 20,000x across all host categories (must never ping-pong!)
        val hosts = listOf(
            "https://api.deepseek.com",
            "https://api.rankai.rankchord.com/v1",
            "https://api.openai.com/v1",
            "https://third-party-relay.example.com/v1",
        )
        val fbT0 = System.nanoTime()
        repeat(5_000) {
            for (h in hosts) {
                var mode = client.openAISearchModeFor(h, "deepseek-v4.1-flash")
                val tried = HashSet<OpenAISearchMode>()
                var hops = 0
                while (mode != OpenAISearchMode.NONE) {
                    tried.add(mode)
                    mode = client.nextOpenAISearchFallback(h, mode, tried)
                    hops += 1
                    assertTrue("Fallback exceeded 2 hops for $h!", hops <= 2)
                }
            }
        }
        val fbMs = (System.nanoTime() - fbT0) / 1_000_000.0
        println("[PERF][Fix#2 Fallback] 20,000 fallback chains completed in ${"%.2f".format(fbMs)}ms (max 2 hops, 0 loops)")
        assertTrue("20k fallback chains must finish under 1000ms (was ${fbMs}ms)", fbMs < 1000.0)
    }

    @Test
    fun stress_32kContextAndQuestionTokenCheck_1000RoundNovel() {
        // 1,000 rounds = 2,000 messages (~600k chars total novel history)
        val novelPara = "长安秋雨连绵三日，朱雀大街青石湿滑。沈言立于飞檐之下，袖中玄铁令微凉，远方更鼓三响，暗流涌动。"
        val messages = ArrayList<ChatMessage>(2000)
        for (i in 0 until 1000) {
            messages.add(
                ChatMessage(
                    id = "u-$i",
                    role = "user",
                    content = "请续写第${i + 1}章，注意呼应前文玄铁令伏笔并加快节奏。",
                    status = ReplyStatus.DONE,
                )
            )
            messages.add(
                ChatMessage(
                    id = "a-$i",
                    role = "assistant",
                    content = novelPara.repeat(10),
                    status = ReplyStatus.DONE,
                )
            )
        }
        val bigQuestion = "请先联网搜索几部古装权谋剧的转折模板，然后继续写第1001章：\n" + novelPara.repeat(20)

        // Warm up
        repeat(5) {
            ContextCompaction.inspectContextStats(messages, null, null)
            ContextCompaction.estimateTextTokens(bigQuestion)
        }

        val iterations = 200
        val durations = ArrayList<Long>(iterations)
        var lastTokens = 0
        repeat(iterations) {
            val t0 = System.nanoTime()
            val stats = ContextCompaction.inspectContextStats(messages, null, null)
            lastTokens = stats.effectiveTokens + ContextCompaction.estimateTextTokens(bigQuestion)
            durations.add(System.nanoTime() - t0)
        }
        durations.sort()
        val p50 = percentileMs(durations, 0.50)
        val p95 = percentileMs(durations, 0.95)
        val p99 = percentileMs(durations, 0.99)
        println(
            "[PERF][Fix#1 32K Token Check] rounds=1000 effectiveTokens=$lastTokens " +
                "iters=$iterations p50=${"%.2f".format(p50)}ms p95=${"%.2f".format(p95)}ms p99=${"%.2f".format(p99)}ms"
        )
        assertTrue("1,000-round novel must exceed 28K threshold", lastTokens >= ContextCompaction.AUTO_COMPACT_TOKEN_THRESHOLD)
        assertTrue("Pre-send 32K check p99 must stay under 15ms (was ${p99}ms)", p99 < 15.0)
    }

    @Test
    fun stress_alwaysExpandThinking_500HeavyThoughtsAndMarkdownCache() {
        val thoughtParagraph = "首先分析人物动机与上一章伏笔的衔接关系：主角此时尚未察觉幕后黑手就是礼部侍郎，但书信上的落款印泥已经暴露端倪。需要用三层递进节奏推进冲突，避免平铺直叙。"
        val heavyThought = (1..40).joinToString("\n\n") { idx -> "**思路节点 $idx**：$thoughtParagraph" } // ~4,200 chars each
        val searchItems = (1..12).map { i ->
            WebSearchResultItem(
                url = "https://ref$i.example.com/script-$i",
                title = "权谋剧结构拆解 #$i",
                snippet = "三幕式悬疑节奏与反转节点设计指南",
                siteName = "剧作资料库",
            )
        }
        val messages = (0 until 200).map { i ->
            ChatMessage(
                id = "asst-think-$i",
                role = "assistant",
                content = "第${i + 1}章正文展开。\n\n" + thoughtParagraph.repeat(8),
                thinkingEnabled = true,
                searchEnabled = true,
                status = ReplyStatus.DONE,
                blocks = listOf(
                    ReplyBlock.Thinking(text = "$heavyThought\n\n（第 $i 轮专属推理落点）", elapsedSeconds = 8.4),
                    ReplyBlock.ServerToolUse(info = ServerToolUseInfo("t-$i", "deepseek_web_search", "search", "search", listOf("权谋剧模板"))),
                    ReplyBlock.WebSearchResult(toolUseId = "t-$i", kind = "search", items = searchItems),
                    ReplyBlock.Text(text = "第${i + 1}章正文展开。\n\n" + thoughtParagraph.repeat(8)),
                ),
            )
        }

        // Phase 1: Cold build of ReplyPresentation + Markdown block parsing (simulating first scroll with alwaysExpandThinking=true)
        val coldBuildNanos = ArrayList<Long>(messages.size)
        val coldMdNanos = ArrayList<Long>(messages.size)
        for (m in messages) {
            val t0 = System.nanoTime()
            val pres = ReplyPresentation.build(m)
            coldBuildNanos.add(System.nanoTime() - t0)

            val thoughtText = pres.steps.filterIsInstance<com.rankchord.nuwa.nativeapp.model.ReplyStep.Thought>().first().text
            val t1 = System.nanoTime()
            val blocks = parseMarkdownBlocksCached(thoughtText)
            coldMdNanos.add(System.nanoTime() - t1)
            assertTrue("Expanded thought must parse into >30 markdown blocks", blocks.size > 30)
        }

        // Phase 2: Warm scroll recycle over the newest 40 expanded thoughts (simulating rapid up/down flinging)
        val warmMdNanos = ArrayList<Long>(400)
        val recent40 = messages.takeLast(40)
        repeat(10) {
            for (m in recent40) {
                val pres = ReplyPresentation.build(m)
                val thoughtText = pres.steps.filterIsInstance<com.rankchord.nuwa.nativeapp.model.ReplyStep.Thought>().first().text
                val t0 = System.nanoTime()
                parseMarkdownBlocksCached(thoughtText)
                warmMdNanos.add(System.nanoTime() - t0)
            }
        }

        coldBuildNanos.sort()
        coldMdNanos.sort()
        warmMdNanos.sort()
        println(
            "[PERF][Fix#6 AlwaysExpandThinking] 200x 4.2K-char thoughts | " +
                "ReplyPresentation p50=${"%.2f".format(percentileMs(coldBuildNanos, 0.5))}ms p99=${"%.2f".format(percentileMs(coldBuildNanos, 0.99))}ms | " +
                "ColdMdParse p50=${"%.2f".format(percentileMs(coldMdNanos, 0.5))}ms p99=${"%.2f".format(percentileMs(coldMdNanos, 0.99))}ms | " +
                "WarmRecycleCache(40x10) p50=${"%.4f".format(percentileMs(warmMdNanos, 0.5))}ms p99=${"%.4f".format(percentileMs(warmMdNanos, 0.99))}ms"
        )
        assertTrue("Cold Markdown parse p99 for 4.2K thought must be < 15ms", percentileMs(coldMdNanos, 0.99) < 15.0)
        assertTrue("Warm recycle LRU cache p99 must be < 0.5ms", percentileMs(warmMdNanos, 0.99) < 0.5)
    }

    @Test
    fun stress_legacyOpenAIMigrationAndNetworkErrorMapping_2000Iterations() {
        val legacyLs = mapOf(
            "chat-demo:auth-mode" to "api-key",
            "chat-demo:api-key" to "sk-deepseek-key",
            "chat-demo:thinking" to "true",
            "chat-demo:search" to "true",
        )
        val exceptions = listOf(
            UnknownHostException("Unable to resolve host api.deepseek.com"),
            SocketTimeoutException("Read timed out"),
            ConnectException("Failed to connect to /1.2.3.4:443"),
            SSLException("Handshake failed"),
            EOFException("unexpected end of stream"),
        )
        val t0 = System.nanoTime()
        repeat(2_000) { idx ->
            val (merged, _) = LegacyWebViewCodec.mergeLegacySettings(AppSettings(), legacyLs)
            assertEquals(ApiProtocol.OPENAI, merged.apiProtocol)
            assertEquals("deepseek-chat", merged.apiModel)
            assertEquals("deepseek-reasoner", merged.effectiveModel(thinking = true))
            val msg = AiStreamClient.friendlyNetworkErrorMessage(exceptions[idx % exceptions.size], AppLocale.ZH_CN)
            assertTrue(msg.isNotBlank())
        }
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0
        println("[PERF][Fix#4&#5 Migration+NetErr] 2,000 iterations completed in ${"%.2f".format(elapsedMs)}ms")
        assertTrue("2,000 migration + error mappings must complete under 1000ms (was ${elapsedMs}ms)", elapsedMs < 1000.0)
    }

    @Test
    fun stress_resolveThinkingDisplayMode_allStatesAnd100kEvaluations() {
        val doneMsg = ChatMessage(
            id = "mode-done",
            role = "assistant",
            content = "正文",
            thinkingEnabled = true,
            status = ReplyStatus.DONE,
            blocks = listOf(ReplyBlock.Thinking(text = "深度思考内容", elapsedSeconds = 5.0), ReplyBlock.Text(text = "正文")),
        )
        val liveMsg = ChatMessage(
            id = "mode-live",
            role = "assistant",
            content = "",
            thinkingEnabled = true,
            status = ReplyStatus.STREAMING,
            blocks = listOf(ReplyBlock.Thinking(text = "正在推理...")),
        )
        val donePres = ReplyPresentation.build(doneMsg)
        val livePres = ReplyPresentation.build(liveMsg)

        // Default OFF behavior: live -> PREVIEW, done -> COLLAPSED
        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.PREVIEW,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(livePres, null, alwaysExpandThinking = false),
        )
        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.COLLAPSED,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(donePres, null, alwaysExpandThinking = false),
        )
        // alwaysExpandThinking ON: both live and done -> EXPANDED
        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.EXPANDED,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(livePres, null, alwaysExpandThinking = true),
        )
        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.EXPANDED,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(donePres, null, alwaysExpandThinking = true),
        )
        // Explicit user override still wins even when alwaysExpandThinking = true
        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.COLLAPSED,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(
                donePres,
                com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.COLLAPSED,
                alwaysExpandThinking = true,
            ),
        )

        val t0 = System.nanoTime()
        var expandedCount = 0
        repeat(100_000) { i ->
            val m = com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(
                presentation = if ((i and 1) == 0) donePres else livePres,
                modeOverride = null,
                alwaysExpandThinking = (i and 2) != 0,
            )
            if (m == com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.EXPANDED) expandedCount++
        }
        val ms = (System.nanoTime() - t0) / 1_000_000.0
        assertEquals(50_000, expandedCount)
        println("[PERF][Fix#6 ModeResolve] 100,000 evaluations completed in ${"%.2f".format(ms)}ms")
        assertTrue("100k mode evaluations must complete under 200ms (was ${ms}ms)", ms < 200.0)
    }

    @Test
    fun stress_markdownParagraphSpacingAndHtmlBreaks_throughputAndCorrectness() {
        val sample = """
            ## 第二十章：雨夜回声

            第一段正文内容，描述雨夜街道与灯光细节。

            第二段正文内容，与第一段之间必须有明显空行间距。
            <br>
            第三段通过独立 `<br>` 行分隔，且行内代码 `<br/>` 保持原样不转义，但正文里的换行标签<br>和<BR />必须转为换行。

            #### 关键线索
            - 第一条线索
            - 第二条线索

            ```html
            <div><br/></div>
            ```
        """.trimIndent()

        val blocks = com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocks(sample)
        // Verify standalone <br> split paragraph 2 and 3 into distinct Paragraph blocks
        val paraBlocks = blocks.filterIsInstance<com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Paragraph>()
        assertEquals(3, paraBlocks.size)

        // Verify inline <br> becomes '\n' outside backticks, while `<br>` / `<br/>` inside inline code stay verbatim
        val inlineParts = com.rankchord.nuwa.nativeapp.ui.components.parseInlineParts(paraBlocks[2].text)
        val codeTexts = inlineParts.filterIsInstance<com.rankchord.nuwa.nativeapp.ui.components.InlinePart.Code>().map { it.text }
        assertTrue("Inline code `<br>` must remain verbatim", codeTexts.contains("<br>"))
        assertTrue("Inline code `<br/>` must remain verbatim", codeTexts.contains("<br/>"))
        val plainJoined = inlineParts.filterIsInstance<com.rankchord.nuwa.nativeapp.ui.components.InlinePart.Plain>().joinToString("") { it.text }
        assertTrue("Inline <br> and <BR /> outside code must become newline", plainJoined.count { it == '\n' } >= 2)
        assertFalse("Raw <br> tag must not leak into plain text", plainJoined.contains("<br", ignoreCase = true))

        // Verify fenced HTML code block preserved <br/> verbatim
        val codeBlock = blocks.filterIsInstance<com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Code>().first()
        assertEquals("<div><br/></div>", codeBlock.code)

        // Verify canonical DeepSeek-authentic spacing semantics
        val p = paraBlocks[0]
        val h2 = blocks.filterIsInstance<com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Heading>().first { it.level == 2 }
        val h4 = blocks.filterIsInstance<com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Heading>().first { it.level == 4 }
        val li = blocks.filterIsInstance<com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.ListItem>().first()
        assertEquals(0f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(p, null, muted = false), 0.01f)
        assertEquals(15f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(p, p, muted = false), 0.01f)
        assertEquals(24f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(h2, p, muted = false), 0.01f)
        assertEquals(16f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(h4, p, muted = false), 0.01f)
        assertEquals(8f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(li, h4, muted = false), 0.01f)
        assertEquals(6f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(li, li, muted = false), 0.01f)
        assertEquals(12f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(p, p, muted = true), 0.01f)
        assertEquals(4f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(li, li, muted = true), 0.01f)

        // Targeted stress: 2,000 multi-paragraph chapters (with <br> & code) + 50,000 block-gap calculations
        val parseDurations = ArrayList<Long>(2_000)
        repeat(2_000) {
            val t0 = System.nanoTime()
            val parsed = com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocks(sample)
            for (b in parsed) {
                if (b is com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Paragraph) {
                    com.rankchord.nuwa.nativeapp.ui.components.parseInlineParts(b.text)
                }
            }
            parseDurations.add(System.nanoTime() - t0)
        }
        parseDurations.sort()
        val gapT0 = System.nanoTime()
        var gapSum = 0f
        repeat(50_000) { idx ->
            val cur = blocks[idx % blocks.size]
            val prev = if (idx % blocks.size == 0) null else blocks[(idx % blocks.size) - 1]
            gapSum += com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(cur, prev, muted = (idx and 1) == 1)
        }
        val gapMs = (System.nanoTime() - gapT0) / 1_000_000.0
        val parseP50 = percentileMs(parseDurations, 0.50)
        val parseP99 = percentileMs(parseDurations, 0.99)
        println(
            "[PERF][Fix#7 ParaSpacing+<br>] 2,000 chapters parse+inline: p50=${"%.3f".format(parseP50)}ms " +
                "p99=${"%.3f".format(parseP99)}ms | 50,000 gap lookups=${"%.2f".format(gapMs)}ms (sum=$gapSum)"
        )
        assertTrue("Chapter parse+inline p99 must stay under 5ms (was ${parseP99}ms)", parseP99 < 5.0)
        assertTrue("50k gap lookups must stay under 100ms (was ${gapMs}ms)", gapMs < 100.0)
    }

    @Test
    fun stress_classicUiMode_paletteAndModeAndSpacing_100kEvaluations() {
        // 1. Verify UiStyle round-trip parsing & AppSettings defaults
        assertEquals(UiStyle.MODERN, UiStyle.fromKey(null))
        assertEquals(UiStyle.MODERN, UiStyle.fromKey("modern"))
        assertEquals(UiStyle.CLASSIC, UiStyle.fromKey("classic"))
        assertEquals(UiStyle.MODERN, UiStyle.fromKey("unknown"))
        assertFalse(AppSettings().isClassicUi)
        assertTrue(AppSettings(uiStyle = UiStyle.CLASSIC).isClassicUi)

        // 2. Verify exact v0.1.39 WebView palette tokens (`chat-demo/src/app/theme.css`)
        val classicDark = com.rankchord.nuwa.nativeapp.ui.theme.resolveNuwaPalette(darkTheme = true, uiStyle = UiStyle.CLASSIC)
        val modernDark = com.rankchord.nuwa.nativeapp.ui.theme.resolveNuwaPalette(darkTheme = true, uiStyle = UiStyle.MODERN)
        val classicLight = com.rankchord.nuwa.nativeapp.ui.theme.resolveNuwaPalette(darkTheme = false, uiStyle = UiStyle.CLASSIC)
        assertEquals(0xFF151517.toInt(), classicDark.chatBackground.value.shr(32).toInt())
        assertEquals(0xFF1B1B1C.toInt(), classicDark.sidebarFill.value.shr(32).toInt())
        assertEquals(0xFF353638.toInt(), classicDark.sidebarActive.value.shr(32).toInt())
        assertEquals(0xFFFFFFFF.toInt(), classicDark.sidebarActiveText.value.shr(32).toInt())
        assertEquals(0xFF43454A.toInt(), classicDark.labelDimmed.value.shr(32).toInt())
        assertTrue("Classic dark background must match v0.1.39 #151517", classicDark.chatBackground != modernDark.chatBackground)
        assertEquals(0xFF3964FE.toInt(), classicLight.brand.value.shr(32).toInt())
        assertEquals(0xFFEDF3FE.toInt(), classicLight.bubbleFill.value.shr(32).toInt())
        assertEquals(0xFFF9FAFB.toInt(), classicLight.codeBlockFill.value.shr(32).toInt())
        assertEquals(0xFFF9FAFB.toInt(), classicLight.codeBannerFill.value.shr(32).toInt())
        assertEquals(0xFFE1E5EE.toInt(), classicLight.labelDimmed.value.shr(32).toInt())
        assertEquals(0f, classicLight.toggleActiveBorder.alpha, 0.001f)
        assertEquals(0f, classicDark.toggleActiveBorder.alpha, 0.001f)

        // 2b. Verify all 53 v0.1.39 SVG vector icons parse cleanly with zero malformed path nodes
        val icons = com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons.allForVerification()
        assertTrue("Must cover full v0.1.39 icon set", icons.size >= 50)
        for (vec in icons) {
            assertTrue("Icon ${vec.name} must have positive width", vec.viewportWidth > 0f)
            assertTrue("Icon ${vec.name} must have positive height", vec.viewportHeight > 0f)
            assertTrue("Icon ${vec.name} must have vector children", vec.root.size > 0)
        }

        // 3. Verify Classic UI defaults thinking display to EXPANDED (while still honoring explicit user collapse)
        val doneMsg = ChatMessage(
            id = "classic-done",
            role = "assistant",
            content = "最终正文输出",
            status = ReplyStatus.DONE,
            blocks = listOf(ReplyBlock.Thinking(text = "思考过程..."), ReplyBlock.Text(text = "最终正文输出")),
        )
        val liveMsg = ChatMessage(
            id = "classic-live",
            role = "assistant",
            content = "",
            status = ReplyStatus.STREAMING,
            blocks = listOf(ReplyBlock.Thinking(text = "正在推理...")),
        )
        val donePres = ReplyPresentation.build(doneMsg)
        val livePres = ReplyPresentation.build(liveMsg)

        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.EXPANDED,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(
                presentation = livePres,
                modeOverride = null,
                alwaysExpandThinking = false,
                classicUi = true,
            ),
        )
        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.EXPANDED,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(
                presentation = donePres,
                modeOverride = null,
                alwaysExpandThinking = false,
                classicUi = true,
            ),
        )
        assertEquals(
            com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.COLLAPSED,
            com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(
                presentation = donePres,
                modeOverride = com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.COLLAPSED,
                alwaysExpandThinking = false,
                classicUi = true,
            ),
        )

        // 4. Verify Classic UI relaxed v0.1.39 paragraph / heading / divider gaps vs Modern
        val p = com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Paragraph("段落")
        val h2 = com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Heading(2, "章节")
        val hr = com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Divider
        assertEquals(16f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(p, p, muted = false, classicUi = true), 0.01f)
        assertEquals(32f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(h2, p, muted = false, classicUi = true), 0.01f)
        assertEquals(20f, com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(hr, p, muted = false, classicUi = true), 0.01f)

        // 5. Stress benchmark: 100,000 palette + thinking mode + spacing evaluations (zero allocations)
        val t0 = System.nanoTime()
        var acc = 0f
        repeat(100_000) { i ->
            val style = if ((i and 1) == 0) UiStyle.MODERN else UiStyle.CLASSIC
            val dark = (i and 2) != 0
            val palette = com.rankchord.nuwa.nativeapp.ui.theme.resolveNuwaPalette(darkTheme = dark, uiStyle = style)
            val mode = com.rankchord.nuwa.nativeapp.ui.components.resolveThinkingDisplayMode(
                presentation = if ((i and 4) != 0) livePres else donePres,
                modeOverride = null,
                alwaysExpandThinking = false,
                classicUi = style == UiStyle.CLASSIC,
            )
            val gap = com.rankchord.nuwa.nativeapp.ui.components.markdownBlockTopGapDp(
                block = if ((i and 8) == 0) p else h2,
                previous = p,
                muted = false,
                classicUi = style == UiStyle.CLASSIC,
            )
            acc += gap + (if (mode == com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode.EXPANDED) 1f else 0f) + palette.chatBackground.alpha
        }
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0
        println("[PERF][ClassicUI Mode] 100,000 palette+mode+gap evaluations completed in ${"%.2f".format(elapsedMs)}ms (acc=$acc)")
        assertTrue("100k Classic UI style evaluations must stay under 250ms (was ${elapsedMs}ms)", elapsedMs < 250.0)
    }

    /**
     * Targeted single-feature performance stress test for Modern <-> Classic UI style switching:
     * 1. Prewarming all 54 ClassicWebViewIcons SVG vectors is idempotent and O(1) on repeat calls.
     * 2. Prewarming 60 heavy messages (thinking + answer Markdown ASTs) makes subsequent main-thread
     *    recomposition lookups hit 100% cache (< 1ms total across all 60 messages!).
     */
    @Test
    fun stress_uiStyleSwitchPrewarm_iconAnd60MsgThinkingCache() {
        // 1. Prewarm ClassicWebViewIcons (simulating Dispatchers.Default step)
        val tIconCold = System.nanoTime()
        com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons.prewarm()
        val iconColdMs = (System.nanoTime() - tIconCold) / 1_000_000.0

        val tIconWarm = System.nanoTime()
        repeat(1_000) {
            com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons.prewarm()
        }
        val iconWarmMs = (System.nanoTime() - tIconWarm) / 1_000_000.0
        assertTrue("1,000 repeated prewarm() calls must be O(1) no-op < 5ms (was ${iconWarmMs}ms)", iconWarmMs < 5.0)

        // 2. Simulate switching Modern -> Classic with a 60-message heavy reasoning window open
        val heavyMessages = (0 until 60).map { idx ->
            val thought = (1..12).joinToString("\n\n") { step ->
                "**推理步骤 $idx-$step**：梳理人物动线、场景光影与伏笔回收，确保情绪递进自然且不跑偏。"
            }
            val answer = "### 第 ${idx + 1} 场分镜\n\n夜色渐深，主角翻开旧日记本，逐字核对时间线。\n\n- 镜头一：中景推镜\n- 镜头二：特写停顿"
            ChatMessage(
                id = "switch-msg-$idx",
                role = "assistant",
                content = answer,
                thinkingEnabled = true,
                status = ReplyStatus.DONE,
                blocks = listOf(
                    ReplyBlock.Thinking(text = thought, elapsedSeconds = 4.2),
                    ReplyBlock.Text(text = answer),
                ),
            )
        }

        // Background prewarm pass (Dispatchers.Default)
        val tBg0 = System.nanoTime()
        val presentations = heavyMessages.map { ReplyPresentation.build(it) }
        for (pres in presentations) {
            if (pres.answer.isNotEmpty()) parseMarkdownBlocksCached(pres.answer)
            for (step in pres.steps) {
                if (step is com.rankchord.nuwa.nativeapp.model.ReplyStep.Thought) {
                    parseMarkdownBlocksCached(step.text)
                }
            }
        }
        val bgPrewarmMs = (System.nanoTime() - tBg0) / 1_000_000.0

        // Main-thread recomposition pass (20 consecutive Modern <-> Classic toggles)
        val mainFrameNanos = ArrayList<Long>(20)
        repeat(20) {
            val tMain0 = System.nanoTime()
            for (pres in presentations) {
                if (pres.answer.isNotEmpty()) parseMarkdownBlocksCached(pres.answer)
                for (step in pres.steps) {
                    if (step is com.rankchord.nuwa.nativeapp.model.ReplyStep.Thought) {
                        parseMarkdownBlocksCached(step.text)
                    }
                }
            }
            mainFrameNanos.add(System.nanoTime() - tMain0)
        }
        mainFrameNanos.sort()
        val mainP50 = percentileMs(mainFrameNanos, 0.5)
        val mainP99 = percentileMs(mainFrameNanos, 0.99)
        println(
            "[PERF][UiStyleSwitch] iconCold=${"%.2f".format(iconColdMs)}ms iconWarm1k=${"%.3f".format(iconWarmMs)}ms | " +
                "bgPrewarm60Msgs=${"%.2f".format(bgPrewarmMs)}ms | " +
                "mainThreadRecompose20x p50=${"%.3f".format(mainP50)}ms p99=${"%.3f".format(mainP99)}ms"
        )
        assertTrue("Main-thread 60-msg cached switch lookup p99 must be < 5ms (was ${mainP99}ms)", mainP99 < 5.0)
    }
}
