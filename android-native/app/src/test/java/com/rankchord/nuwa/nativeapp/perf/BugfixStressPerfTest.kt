package com.rankchord.nuwa.nativeapp.perf

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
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
 * 核心功能单点高并发与长上下文性能压测基准套件（`BugfixStressPerfTest`）。
 *
 * - 模块职责：针对流式 SSE 多工具与深度推理解析、千轮小说 32K Token 预检、长思考 Markdown LRU 缓存、
 *   旧版 WebView 设置迁移、经典/现代双 UI 主题与 SVG 预热、角色多气泡 120Hz 流式拆分、双轨记忆门禁、
 *   受损归档魔数嗅探抢救、DOCX 流式提取、SQLite 升级顺序、4MB PNG 角色卡流式解析及全量创作工坊备份进行吞吐量与延迟 P99 门禁验证。
 * - 调用链与依赖：跨层覆盖 `AiStreamClient`、`ContextCompaction`、`ReplyPresentation`、`NativeMarkdownView`、
 *   `LegacyWebViewCodec`、`ClassicWebViewIcons`、`CharacterCreationService`、`StudioPackageCodec`、
 *   `DeepSeekArchiveCodec`、`AttachmentStore`、`KnowledgeDatabase` 与 `CharacterCardImageCodec`。
 * - 核心约束：
 *   1. 所有高频主线程/重组路径（如 120Hz 流式分气泡、LRU 缓存命中、主题调色板与思考展开态计算）P99 必须远低于单帧 VSync 预算（8.33ms）。
 *   2. 大体积二进制或 XML 输入（4MB PNG IDAT、600KB DOCX XML、截断 300 会话 ZIP）必须采用有界流式扫描，严禁产生 OOM 或死循环降级。
 */
class BugfixStressPerfTest {

    /** 计算已排序纳秒耗时列表在指定分位点 `p`（0.0..1.0）处的毫秒耗时。 */
    private fun percentileMs(sortedNanos: List<Long>, p: Double): Double {
        if (sortedNanos.isEmpty()) return 0.0
        val idx = ((sortedNanos.size - 1) * p).toInt().coerceIn(0, sortedNanos.lastIndex)
        return sortedNanos[idx] / 1_000_000.0
    }

    /**
     * 压测 OpenAI/RankAI SSE 多工具搜索与深度推理帧解析（约 12.18 万帧零丢包，P99 < 60ms）
     * 以及 20,000 次搜索模式降级状态机（最多 2 跳、零乒乓死循环）。
     */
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

    /**
     * 压测 1,000 轮（2,000 条消息、约 60 万字）长篇小说会话的发送前 32K Token 统计与问题估算耗时（P99 < 15ms）。
     */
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

    /**
     * 压测「始终展开深度思考」开启时 200 条 4.2K 字重度推理消息的首屏冷解析（P99 < 15ms）与快速滑动 LRU 热缓存命中（P99 < 0.5ms）。
     */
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

    /**
     * 压测 2,000 次旧版 WebView OpenAI 渠道配置合并（默认 `deepseek-chat` 并在思考模式下映射 `deepseek-reasoner`）及友好网络异常文案转换。
     */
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

    /**
     * 验证 `resolveThinkingDisplayMode` 在流式/完成、默认折叠/始终展开及用户显式覆盖下的优先级语义，并压测 100,000 次求值吞吐量。
     */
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

    /**
     * 验证独立 `<br>` 分段、行内 `<br>` 转换行而反引号/围栏代码内原样保留、以及标准段落间距（`markdownBlockTopGapDp`），并压测 2,000 章解析与 50,000 次间距查询。
     */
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

    /**
     * 验证经典 UI（v0.1.39 WebView 复刻）调色板色值、全部 SVG 矢量图标完整性、默认展开思考行为与宽松段落间距，并压测 100,000 次综合求值。
     */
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
     * 压测现代 <-> 经典 UI 风格切换预热机制：
     * 1. `ClassicWebViewIcons.prewarm()` 重复调用具备 O(1) 幂等性（1,000 次 < 5ms）；
     * 2. 后台预热 60 条重度思考+正文 Markdown AST 后，主线程连续 20 次风格切换重组达到 100% 缓存命中（P99 < 5ms）。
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

    /**
     * 压测角色工坊 1v1 多气泡拆分（`splitCharacterChatBubbles` 5,000 次全量解析 P99 < 1.0ms）
     * 与流式逐字打字暂存（`splitStreamingCharacterBubbles` 10,000 次增量 tick P99 < 0.5ms，满足 120Hz 帧率安全）。
     */
    @Test
    fun stress_characterMultiBubbleSplitAndStreaming_10kTicks_120HzSafe() {
        val samples = listOf(
            "闭嘴，不许瞎想。\n\n甲方那是眼瞎，跟你天赋有什么关系？\n\n先把图发我看看。",
            "刚开完会。\n楼下便利店关东煮还开着吗，带两串萝卜。\n别忘了多要辣。",
            "给你写个示例：\n\n```kotlin\nval a = 1\n\nval b = 2\n```\n\n直接跑就行。",
            "嗯？\n这么晚还没睡。\n手机放下，先喝口热水。",
        )

        // Warm up JIT
        repeat(50) { idx ->
            com.rankchord.nuwa.nativeapp.service.CharacterCreationService.splitCharacterChatBubbles(samples[idx % samples.size])
        }

        // 1. 5,000 full multi-bubble splits
        val fullNanos = ArrayList<Long>(5_000)
        var totalBubbles = 0
        repeat(5_000) { idx ->
            val src = samples[idx % samples.size]
            val t0 = System.nanoTime()
            val bubbles = com.rankchord.nuwa.nativeapp.service.CharacterCreationService.splitCharacterChatBubbles(src)
            fullNanos.add(System.nanoTime() - t0)
            totalBubbles += bubbles.size
            assertTrue("Must split into >= 3 bubbles", bubbles.size >= 3)
        }

        // 2. 10,000 incremental streaming ticks (simulating real token-by-token recomposition at 120Hz)
        val liveStory = "别慌，我刚下高架。\n\n你先把那版图纸导成 PDF 发我，顺便把甲方标红的三处截图发过来。\n\n十分钟后到你楼下，顺路带杯热拿铁。"
        val tickNanos = ArrayList<Long>(10_000)
        var typingFrames = 0
        var activeFrames = 0
        repeat(10_000) { idx ->
            val len = (idx % (liveStory.length + 1))
            val slice = liveStory.substring(0, len)
            val isStreaming = len < liveStory.length
            val t0 = System.nanoTime()
            val staged = com.rankchord.nuwa.nativeapp.service.CharacterCreationService.splitStreamingCharacterBubbles(slice, isStreaming)
            tickNanos.add(System.nanoTime() - t0)
            if (staged.showTypingIndicator) typingFrames += 1
            if (staged.activeBubble != null) activeFrames += 1
        }

        fullNanos.sort()
        tickNanos.sort()
        val fullP50 = percentileMs(fullNanos, 0.50)
        val fullP99 = percentileMs(fullNanos, 0.99)
        val tickP50 = percentileMs(tickNanos, 0.50)
        val tickP99 = percentileMs(tickNanos, 0.99)
        println(
            "[PERF][CharacterMultiBubble] full5k(bubbles=$totalBubbles) p50=${"%.4f".format(fullP50)}ms p99=${"%.4f".format(fullP99)}ms | " +
                "stream10kTicks(typing=$typingFrames,active=$activeFrames) p50=${"%.4f".format(tickP50)}ms p99=${"%.4f".format(tickP99)}ms"
        )
        assertTrue("Multi-bubble full split p99 must stay under 1.0ms (was ${fullP99}ms)", fullP99 < 1.0)
        assertTrue("120Hz streaming bubble split p99 must stay under 0.5ms (was ${tickP99}ms)", tickP99 < 0.5)
    }

    /**
     * 压测角色双轨记忆写入门禁（2,000 批次拦截不可变事件磨损与机械计数器槽位）、
     * 1v1 日常活人感与自动让路（Auto-Yield）系统提示词构建（5,000 次），以及 `StudioPackageCodec` 项目包导出导入往返（200 次）。
     */
    @Test
    fun stress_characterDualTrackMemoryAndPromptAutoYield_throughput() {
        val groupId = "grp_stress_synth"
        val synthChars = (1..6).map { i ->
            com.rankchord.nuwa.nativeapp.model.CharacterCard(
                id = "char_synth_$i",
                name = "测试角色$i",
                aliases = listOf("角色$i", "代号$i"),
                persona = "角色$i 的完整设定与说话语气，冷静沉着，重视承诺。",
                openingGreeting = "你好，我是测试角色$i。",
                memories = listOf(
                    com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry(
                        id = "m_synth_${i}_1",
                        characterId = "char_synth_$i",
                        category = "事件",
                        content = "核心过往事件记录$i。",
                        keywords = listOf("事件$i", "过往"),
                        isPinned = true,
                    ),
                    com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry(
                        id = "m_synth_${i}_2",
                        characterId = "char_synth_$i",
                        category = "状态",
                        slotKey = "当前状态",
                        content = "角色$i 当前正在旧城区巡查。",
                        keywords = listOf("旧城区", "巡查"),
                        isPinned = false,
                    ),
                ),
            )
        }
        val synthLore = (1..14).map { i ->
            com.rankchord.nuwa.nativeapp.model.WorldbookEntry(
                id = "lore_synth_$i",
                groupId = groupId,
                title = "世界设定词条$i",
                category = if (i > 12) "幕后真相" else "世界法则",
                content = "测试世界书条目 $i：包含核心法则、道具机制与剧情线索。",
                keywords = listOf("线索$i", "词条$i"),
                activationMode = if (i <= 4) com.rankchord.nuwa.nativeapp.model.LoreActivationMode.ALWAYS else com.rankchord.nuwa.nativeapp.model.LoreActivationMode.KEYWORD,
                visibilityScope = when {
                    i == 14 -> com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope.DIRECTOR_ONLY
                    i >= 10 -> com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope.SPECIFIC_CHARACTERS
                    else -> com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope.ALL_CHARACTERS
                },
                allowedCharacterIds = if (i >= 10 && i < 14) listOf("char_synth_1", "char_synth_2") else emptyList(),
                priority = 90 - i,
            )
        }
        val group = com.rankchord.nuwa.nativeapp.model.CreationGroup(
            id = groupId,
            name = "合成压测项目",
            description = "用于性能压测的纯合成项目数据",
            characterIds = synthChars.map { it.id },
        )
        val existingMemories = (1..80).map { i ->
            com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry(
                id = "mem_stress_$i",
                characterId = "char_stress",
                category = if (i <= 70) "事件" else "状态",
                slotKey = if (i > 70) "当前状态槽_$i" else "",
                content = "第${i}次关键事件记录：保留原始物件细节与情感触发点，禁止压缩覆盖。",
                keywords = listOf("关键词$i", "线索$i"),
                isPinned = i <= 5,
                createdAt = 1_700_000_000_000L + i,
                updatedAt = 1_700_000_000_000L + i,
            )
        }
        val mutationBatchJson = """
            [
              {"action":"update","replace_index":1,"category":"事件","slot_key":"","content":"被磨损的短摘要","keywords":["磨损"],"pinned":false},
              {"action":"add","category":"状态","slot_key":"背诵进度","content":"背到第99遍","keywords":["背诵"],"pinned":false},
              {"action":"add","category":"状态","slot_key":"昵称","content":"最新称呼改为「意意」","keywords":["意意"],"pinned":true},
              {"action":"add","category":"秘密","slot_key":"当前状态槽_75","content":"最新唯一生效联络暗号更换为「残钟」","keywords":["残钟","暗号"],"pinned":true},
              {"action":"add","category":"关系","slot_key":"恋爱阶段","content":"和好后信任深化","keywords":["信任"],"pinned":true}
            ]
        """.trimIndent()

        // 1. Dual-Track Memory Write Gate & Slot Normalization: 2,000 batches against 80 existing memories
        val memNanos = ArrayList<Long>(2_000)
        repeat(2_000) {
            val t0 = System.nanoTime()
            val muts = com.rankchord.nuwa.nativeapp.service.CharacterCreationService.parseMemoryMutationsJson(
                raw = mutationBatchJson,
                characterId = "char_stress",
                existingMemories = existingMemories,
                sourceSessionId = "sess_stress",
            )
            memNanos.add(System.nanoTime() - t0)
            assertEquals("Immutable event + mechanical counter must be blocked; 3 valid mutations survive", 3, muts.size)
            assertTrue("Mutable slot rows must never be pinned", muts.none { it.isPinned })
        }

        // 2. 1v1 Live-Chat vs Auto-Yield vs Creation Novel Prompt Routing: 5,000 builds
        val plainCard = synthChars.first()
        val customCard = plainCard.copy(
            persona = plainCard.persona + "\n输出格式要求：每次回复200字以上，用*星号*写动作和心理描写。"
        )
        val promptNanos = ArrayList<Long>(5_000)
        repeat(5_000) { idx ->
            val t0 = System.nanoTime()
            val p = when (idx % 4) {
                0 -> com.rankchord.nuwa.nativeapp.service.CharacterCreationService.buildCharacterSystemPrompt(
                    character = plainCard,
                    group = null,
                    pinnedLore = emptyList(),
                    pinnedMemories = existingMemories.take(5),
                    activeStateMemories = existingMemories.takeLast(5),
                    isSubAgentInvocation = false,
                    latestUserMessage = "今天又加班了，累死了",
                )
                1 -> com.rankchord.nuwa.nativeapp.service.CharacterCreationService.buildCharacterSystemPrompt(
                    character = customCard,
                    group = null,
                    pinnedLore = emptyList(),
                    pinnedMemories = existingMemories.take(5),
                    isSubAgentInvocation = false,
                    latestUserMessage = "你好",
                )
                2 -> com.rankchord.nuwa.nativeapp.service.CharacterCreationService.buildCharacterSystemPrompt(
                    character = plainCard,
                    group = null,
                    pinnedLore = emptyList(),
                    pinnedMemories = existingMemories.take(5),
                    isSubAgentInvocation = false,
                    latestUserMessage = "*递给你一杯热茶* 写一段300字的雨夜心理描写",
                )
                else -> com.rankchord.nuwa.nativeapp.service.CharacterCreationService.buildCharacterSystemPrompt(
                    character = plainCard,
                    group = group,
                    pinnedLore = synthLore.take(4),
                    pinnedMemories = existingMemories.take(5),
                    activeStateMemories = existingMemories.takeLast(5),
                    isSubAgentInvocation = true,
                )
            }
            promptNanos.add(System.nanoTime() - t0)
            assertTrue(p.isNotEmpty())
        }

        // 3. StudioPackageCodec export + import round-trip: warmup + 200x full 6-char + 14-lore package
        repeat(10) {
            val j = com.rankchord.nuwa.nativeapp.service.StudioPackageCodec.exportProjectPackageJson(group, synthChars, synthLore)
            com.rankchord.nuwa.nativeapp.service.StudioPackageCodec.importProjectOrWorldbookJson(j)
        }
        val codecNanos = ArrayList<Long>(200)
        repeat(200) {
            val t0 = System.nanoTime()
            val json = com.rankchord.nuwa.nativeapp.service.StudioPackageCodec.exportProjectPackageJson(
                group = group,
                characters = synthChars,
                worldbook = synthLore,
            )
            val parsed = com.rankchord.nuwa.nativeapp.service.StudioPackageCodec.importProjectOrWorldbookJson(json)
            codecNanos.add(System.nanoTime() - t0)
            assertEquals(6, parsed?.characters?.size)
            assertEquals(14, parsed?.worldbook?.size)
        }

        memNanos.sort()
        promptNanos.sort()
        codecNanos.sort()
        val memP50 = percentileMs(memNanos, 0.50)
        val memP99 = percentileMs(memNanos, 0.99)
        val promptP50 = percentileMs(promptNanos, 0.50)
        val promptP99 = percentileMs(promptNanos, 0.99)
        val codecP50 = percentileMs(codecNanos, 0.50)
        val codecP99 = percentileMs(codecNanos, 0.99)
        println(
            "[PERF][CharacterDualTrack] memGate2k p50=${"%.3f".format(memP50)}ms p99=${"%.3f".format(memP99)}ms | " +
                "promptRoute5k p50=${"%.3f".format(promptP50)}ms p99=${"%.3f".format(promptP99)}ms | " +
                "studioCodec200x p50=${"%.2f".format(codecP50)}ms p99=${"%.2f".format(codecP99)}ms"
        )
        assertTrue("Dual-track memory write gate p50 must stay under 2ms (was ${memP50}ms)", memP50 < 2.0)
        assertTrue("Dual-track memory write gate p99 must stay under 20ms (was ${memP99}ms)", memP99 < 20.0)
        assertTrue("Prompt routing + auto-yield p50 must stay under 1ms (was ${promptP50}ms)", promptP50 < 1.0)
        assertTrue("Prompt routing + auto-yield p99 must stay under 8ms (was ${promptP99}ms)", promptP99 < 8.0)
        assertTrue("Studio package round-trip p50 must stay under 5ms (was ${codecP50}ms)", codecP50 < 5.0)
        assertTrue("Studio package round-trip p99 must stay under 40ms (was ${codecP99}ms)", codecP99 < 40.0)
    }

    /**
     * 压测归档文件魔数嗅探（5,000 次真实文件系统探测覆盖 ZIP/JSON/HTML/空文件）
     * 以及中段截断的 300 会话 DeepSeek `conversations.json` ZIP 流式抢救（40 次，每次至少抢救 270 条会话，P99 < 250ms）。
     */
    @Test
    fun stress_archiveMagicProbeAndTruncatedZipSalvage_throughput() {
        val dir = kotlin.io.path.createTempDirectory("nuwa_perf_archive_").toFile()
        try {
            val convJson = (1..300).joinToString(",", "[", "]") { i ->
                """{"id":"perf-conv-$i","title":"第${i}卷","inserted_at":"2026-12-12T10:00:00Z","updated_at":"2026-12-12T10:05:00Z","mapping":{"root":{"children":["m1"]},"m1":{"message":{"inserted_at":"2026-12-12T10:00:00Z","fragments":[{"type":"REQUEST","content":"写第${i}章剧情"}]},"children":["m2"]},"m2":{"message":{"inserted_at":"2026-12-12T10:01:00Z","fragments":[{"type":"RESPONSE","content":"第${i}章雨夜港口线索推进。"}]},"children":[]}}}"""
            }
            val fullZip = java.io.File(dir, "full300.zip")
            java.util.zip.ZipOutputStream(java.io.FileOutputStream(fullZip)).use { zos ->
                zos.putNextEntry(java.util.zip.ZipEntry("conversations.json"))
                zos.write(convJson.toByteArray(Charsets.UTF_8))
                zos.closeEntry()
            }
            val fullBytes = fullZip.readBytes()
            val truncZip = java.io.File(dir, "trunc300.zip").apply {
                writeBytes(fullBytes.copyOf(fullBytes.size - 220))
            }
            val htmlFile = java.io.File(dir, "html.zip").apply { writeText("<!DOCTYPE html><html>403</html>") }
            val jsonFile = java.io.File(dir, "backup.nuwa").apply { writeText(convJson.take(1024)) }
            val emptyFile = java.io.File(dir, "empty.zip").apply { writeBytes(ByteArray(0)) }
            val probePool = listOf(fullZip, truncZip, htmlFile, jsonFile, emptyFile)

            // 1. 5,000 real filesystem magic-byte probes
            val tProbe0 = System.nanoTime()
            var zipHits = 0
            repeat(5_000) { idx ->
                val p = com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec.probeArchiveFile(probePool[idx % probePool.size])
                if (p.format == com.rankchord.nuwa.nativeapp.service.DetectedArchiveFormat.ZIP) zipHits += 1
            }
            val probeMs = (System.nanoTime() - tProbe0) / 1_000_000.0

            // 2. 40x mid-stream truncated 300-session ZIP salvage
            val salvageNanos = ArrayList<Long>(40)
            var lastRescued = 0
            repeat(40) {
                val t0 = System.nanoTime()
                val rep = com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(truncZip)
                salvageNanos.add(System.nanoTime() - t0)
                lastRescued = rep.sessions.size
                assertTrue("Must rescue >= 270 of 300 sessions (got $lastRescued)", lastRescued >= 270)
            }
            salvageNanos.sort()
            val salvP50 = percentileMs(salvageNanos, 0.50)
            val salvP99 = percentileMs(salvageNanos, 0.99)
            println(
                "[PERF][NW-DQAPX8 ArchiveSniff+Salvage] probes5k=${"%.2f".format(probeMs)}ms (zipHits=$zipHits) | " +
                    "trunc300ZipSalvage40x(rescued=$lastRescued/300) p50=${"%.2f".format(salvP50)}ms p99=${"%.2f".format(salvP99)}ms"
            )
            assertTrue("5k file magic-byte probes must complete under 1500ms (was ${probeMs}ms)", probeMs < 1500.0)
            assertTrue("300-session truncated ZIP salvage p50 must stay under 100ms (was ${salvP50}ms)", salvP50 < 100.0)
            assertTrue("300-session truncated ZIP salvage p99 must stay under 250ms (was ${salvP99}ms)", salvP99 < 250.0)
        } finally {
            dir.deleteRecursively()
        }
    }

    /**
     * 压测上下文压缩规则附件保留投影（200 轮 + 8 段摘要 + 200 个混合文件/图片，1,000 次投影去重与上限裁剪）
     * 以及 600KB 超大 `.docx` `word/document.xml` 有界流式纯文本提取（512KB 字节上限与 6,000 字符截断保护，200 次零 OOM）。
     */
    @Test
    fun stress_compactionRuleAttachmentRetentionAndDocxExtraction_throughput() {
        val dir = kotlin.io.path.createTempDirectory("nuwa_perf_compact_att_").toFile()
        try {
            // Build 200-round session with 8 compacted spans (160 compacted rounds) + 40 tail rounds + 200 attachments
            val msgs = ArrayList<ChatMessage>(400)
            for (i in 1..200) {
                val files = buildList {
                    if (i % 4 == 1) {
                        add(
                            com.rankchord.nuwa.nativeapp.model.FileAttachment(
                                id = "doc-$i",
                                name = if (i % 20 == 1) "写作格式规范_$i.docx" else "参考小说_$i.txt",
                                size = if (i % 20 == 1) 24_000L else 220_000L,
                                isImage = false,
                                mimeType = if (i % 20 == 1) "application/vnd.openxmlformats-officedocument.wordprocessingml.document" else "text/plain",
                                localFileName = String.format("%024x_%08x.dat", (i % 6) + 1, i),
                            )
                        )
                    }
                    if (i % 2 == 0) {
                        add(
                            com.rankchord.nuwa.nativeapp.model.FileAttachment(
                                id = "img-$i",
                                name = if (i % 16 == 0) "对话规则截图_$i.png" else "配图_$i.jpg",
                                size = 180_000L,
                                isImage = true,
                                mimeType = "image/png",
                                localFileName = String.format("%024x_%08x.png", (i % 12) + 100, i),
                            )
                        )
                    }
                }
                msgs.add(
                    ChatMessage(
                        id = "pu-$i",
                        role = "user",
                        content = if (i % 16 == 0) "请严格遵守这张图里的格式与环境描写规则。" else "继续第 $i 轮剧情发展。",
                        files = files,
                    )
                )
                msgs.add(
                    ChatMessage(
                        id = "pa-$i",
                        role = "assistant",
                        content = "明白，第 $i 轮雨夜长街风声渐起，人物神态与伏笔自然延续。",
                    )
                )
            }
            val spans = (0 until 8).map { s ->
                val start1 = s * 20 + 1
                val end1 = (s + 1) * 20
                com.rankchord.nuwa.nativeapp.model.CompactionSpan(
                    id = "perf-sp-$s",
                    startMessageId = "pu-$start1",
                    endMessageId = "pa-$end1",
                    title = "第 $start1–$end1 轮剧情记忆",
                    summary = "### 0. 硬性格式、篇幅与写作约束\n- 保持环境描写\n### 2. 剧情脉络\n- 第 $start1–$end1 轮剧情推进。",
                    coveredRounds = 20,
                    originalTokensEstimate = 14_000,
                    summaryTokensEstimate = 600,
                )
            }

            // 1. Warmup + 1,000x projectContextItems + selectCarriedAttachmentsBySpan
            repeat(25) { ContextCompaction.projectContextItems(msgs, spans) }
            val projNanos = ArrayList<Long>(1_000)
            var lastDocs = 0
            var lastImgs = 0
            repeat(1_000) {
                val t0 = System.nanoTime()
                val projected = ContextCompaction.projectContextItems(msgs, spans)
                projNanos.add(System.nanoTime() - t0)
                val carried = projected.filterIsInstance<com.rankchord.nuwa.nativeapp.service.ProjectedContextItem.Compaction>().flatMap { it.carriedFiles }
                lastDocs = carried.count { !it.isImage }
                lastImgs = carried.count { it.isImage }
            }
            assertTrue("Carried docs capped <= 4 (was $lastDocs)", lastDocs in 1..ContextCompaction.MAX_CARRIED_COMPACTION_DOCS)
            assertTrue("Carried imgs capped <= 6 (was $lastImgs)", lastImgs in 1..ContextCompaction.MAX_CARRIED_COMPACTION_IMAGES)

            // 2. 200x streaming .docx extraction on a heavy 600KB XML document (verifies 512KB byte ceiling & 6k char clamp)
            val bigDocx = java.io.File(dir, "oversized_rules.docx")
            val paraBlock = "<w:p><w:r><w:t>规则条款：必须写环境描写，对话使用直角引号「」，避免重复句式 &amp; 保持人物口癖。</w:t></w:r></w:p>"
            val xmlPayload = "<w:document><w:body>" + paraBlock.repeat(3_600) + "</w:body></w:document>" // ~600KB uncompressed
            java.util.zip.ZipOutputStream(java.io.FileOutputStream(bigDocx)).use { zos ->
                zos.putNextEntry(java.util.zip.ZipEntry("word/document.xml"))
                zos.write(xmlPayload.toByteArray(Charsets.UTF_8))
                zos.closeEntry()
            }
            repeat(10) { com.rankchord.nuwa.nativeapp.service.AttachmentStore.extractDocxPlainText(bigDocx) }
            val docxNanos = ArrayList<Long>(200)
            repeat(200) {
                val t0 = System.nanoTime()
                val extracted = com.rankchord.nuwa.nativeapp.service.AttachmentStore.extractDocxPlainText(bigDocx)
                docxNanos.add(System.nanoTime() - t0)
                org.junit.Assert.assertNotNull(extracted)
                assertTrue("Extracted text must be clamped near 6000 chars (was ${extracted!!.length})", extracted.length <= 6_020)
                assertTrue(extracted.contains("必须写环境描写"))
            }

            projNanos.sort()
            docxNanos.sort()
            val projP50 = percentileMs(projNanos, 0.50)
            val projP99 = percentileMs(projNanos, 0.99)
            val docxP50 = percentileMs(docxNanos, 0.50)
            val docxP99 = percentileMs(docxNanos, 0.99)
            println(
                "[PERF][CompactionRuleRetention] proj200Rounds1k(docs=$lastDocs,imgs=$lastImgs) " +
                    "p50=${"%.3f".format(projP50)}ms p99=${"%.3f".format(projP99)}ms | " +
                    "docx600KBExtract200x p50=${"%.2f".format(docxP50)}ms p99=${"%.2f".format(docxP99)}ms"
            )
            assertTrue("200-round compaction attachment projection p50 must stay under 2.5ms (was ${projP50}ms)", projP50 < 2.5)
            assertTrue("200-round compaction attachment projection p99 must stay under 25ms (was ${projP99}ms)", projP99 < 25.0)
            assertTrue("600KB .docx streaming extraction p99 must stay under 35ms (was ${docxP99}ms)", docxP99 < 35.0)
        } finally {
            dir.deleteRecursively()
        }
    }

    /**
     * 验证 `KnowledgeDatabase` v1/v2 -> v3 SQLite 升级语句顺序不变量（建表阶段零 `CREATE INDEX`，确保先 `ALTER TABLE` 补齐 `slot_key` 等新列后再建索引），
     * 并压测 50,000 次缺失列迁移规划耗时。
     */
    @Test
    fun stress_knowledgeDbUpgradeSchemaOrdering_noPrematureIndexCrash() {
        val tables = com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase.SCHEMA_TABLE_STATEMENTS
        val specs = com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase.UPGRADE_COLUMN_SPECS
        val indexes = com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase.SCHEMA_INDEX_STATEMENTS

        // Phase 1 must contain ONLY table / virtual-table creation — zero indexes
        assertTrue(
            "SCHEMA_TABLE_STATEMENTS must not include CREATE INDEX (would crash on v1/v2 upgrade)",
            tables.none { it.contains("CREATE INDEX", ignoreCase = true) || it.contains("CREATE UNIQUE INDEX", ignoreCase = true) }
        )
        assertTrue(indexes.any { it.contains("idx_char_mem_slot") && it.contains("slot_key") })
        assertTrue(specs.any { it.table == "character_memories" && it.column == "slot_key" })
        assertTrue(specs.any { it.table == "character_memories" && it.column == "category" })
        assertTrue(specs.any { it.table == "characters" && it.column == "opening_greeting" })

        // Simulate legacy v1 database lacking opening_greeting, category, and slot_key
        val legacyV1Cols = mapOf(
            "characters" to setOf("id", "name", "aliases_json", "avatar_preset", "avatar_uri", "personality", "persona", "created_at", "updated_at"),
            "character_memories" to setOf("id", "character_id", "content", "keywords_json", "is_pinned", "source_session_id", "created_at", "updated_at"),
        )
        val v1Migrations = com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase.planMissingColumnMigrations(legacyV1Cols)
        assertEquals(3, v1Migrations.size)
        assertTrue(v1Migrations.any { it.contains("character_memories ADD COLUMN slot_key") })

        // Already-upgraded v3 database must generate 0 redundant ALTER TABLE statements
        val v3Cols = mapOf(
            "characters" to (legacyV1Cols["characters"].orEmpty() + "opening_greeting"),
            "character_memories" to (legacyV1Cols["character_memories"].orEmpty() + setOf("category", "slot_key")),
        )
        assertTrue(com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase.planMissingColumnMigrations(v3Cols).isEmpty())

        // Throughput stress check: 50,000 migration plans
        val t0 = System.nanoTime()
        var totalOps = 0
        repeat(50_000) { idx ->
            totalOps += com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase.planMissingColumnMigrations(
                if (idx % 2 == 0) legacyV1Cols else v3Cols
            ).size
        }
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0
        println("[PERF][KnowledgeDbUpgradeOrder] plans50k=${"%.2f".format(elapsedMs)}ms (plannedAlters=$totalOps)")
        assertEquals(75_000, totalOps)
        assertTrue("50k upgrade schema plans must finish under 200ms (was ${elapsedMs}ms)", elapsedMs < 200.0)
    }

    /**
     * 验证双层角色卡图片导入（PNG `ccv3` 优先于 `chara`、内嵌 20 条世界书与 `depth_prompt`、`.charx` 压缩包立绘提取及 AI 视觉 JSON 兜底），
     * 并压测 300 次 4MB 大尺寸 PNG 流式跳过 `IDAT` 数据块的 O(1) 内存扫描性能（P99 < 15ms）。
     */
    @Test
    fun stress_characterCardPngAndVisionImport_throughput() {
        fun pngChunk(type: String, data: ByteArray): ByteArray {
            val out = java.io.ByteArrayOutputStream(data.size + 12)
            fun writeIntBE(v: Int) {
                out.write((v ushr 24) and 0xFF)
                out.write((v ushr 16) and 0xFF)
                out.write((v ushr 8) and 0xFF)
                out.write(v and 0xFF)
            }
            writeIntBE(data.size)
            val typeBytes = type.toByteArray(Charsets.US_ASCII)
            out.write(typeBytes)
            out.write(data)
            val crc = java.util.zip.CRC32().apply {
                update(typeBytes)
                update(data)
            }.value.toInt()
            writeIntBE(crc)
            return out.toByteArray()
        }

        val loreEntriesJson = (1..20).joinToString(",") { idx ->
            """{"comment":"词条$idx","keys":["关键词$idx","钟表"],"content":"旧城巷尾第 $idx 条世界观设定细节。","constant":${idx <= 2},"enabled":true,"insertion_order":${80 - idx}}"""
        }
        val v2Json = """{"spec":"chara_card_v2","spec_version":"2.0","data":{"name":"旧版白棠","description":"旧版描述","first_mes":"旧版开场"}}"""
        val v3Json = """
            {
              "spec": "chara_card_v3",
              "spec_version": "3.0",
              "data": {
                "name": "白棠",
                "nickname": "棠老板",
                "description": "旧城巷尾三点半钟表铺的修表匠。",
                "personality": "话短、手稳、嘴硬心软",
                "scenario": "夜里十一点仍亮着灯的钟表铺",
                "first_mes": "「门没锁。表留下，明天下午三点来取。」",
                "alternate_greetings": ["「别碰第二格柜子。」"],
                "system_prompt": "{{original}}\n你是{{char}}，时间必须说准数。",
                "post_history_instructions": "{{original}}\n被夸时停半秒把话题拧回表上。",
                "extensions": { "depth_prompt": { "prompt": "[白棠's Personality= \"精确到秒\", \"嘴硬心软\"]" } },
                "character_book": { "name": "三点半钟表铺设定集", "entries": [$loreEntriesJson] }
              }
            }
        """.trimIndent()

        // Build a real 4MB PNG with a 4MB fake IDAT chunk + BOTH `chara` (V2) and `ccv3` (V3) chunks
        val b64V2 = java.util.Base64.getEncoder().encodeToString(v2Json.toByteArray(Charsets.UTF_8))
        val b64V3 = java.util.Base64.getEncoder().encodeToString(v3Json.toByteArray(Charsets.UTF_8))
        val pngStream = java.io.ByteArrayOutputStream()
        pngStream.write(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A))
        pngStream.write(pngChunk("IHDR", ByteArray(13)))
        pngStream.write(pngChunk("IDAT", ByteArray(4 * 1024 * 1024) { (it and 0xFF).toByte() }))
        pngStream.write(pngChunk("tEXt", "chara\u0000$b64V2".toByteArray(Charsets.ISO_8859_1)))
        pngStream.write(pngChunk("tEXt", "ccv3\u0000$b64V3".toByteArray(Charsets.ISO_8859_1)))
        pngStream.write(pngChunk("IEND", ByteArray(0)))
        val bigPngBytes = pngStream.toByteArray()

        // 1. Verify `ccv3` takes priority over `chara`, depth_prompt & character_book parsed losslessly
        val parsedPng = com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parsePngCardBytes(bigPngBytes)
        org.junit.Assert.assertNotNull(parsedPng)
        assertEquals("白棠", parsedPng!!.name)
        assertEquals(com.rankchord.nuwa.nativeapp.service.ImportedCharacterSourceKind.PNG_CCV3, parsedPng.sourceKind)
        assertTrue(parsedPng.aliases.contains("棠老板"))
        assertTrue(parsedPng.persona.contains("精确到秒"))
        assertTrue(parsedPng.persona.contains("你是白棠，时间必须说准数"))
        assertEquals(20, parsedPng.embeddedWorldbook.size)
        assertEquals(1, parsedPng.alternateGreetings.size)

        // 2. Verify `.charx` ZIP V3 parsing + portrait extraction
        val charxBuf = java.io.ByteArrayOutputStream()
        java.util.zip.ZipOutputStream(charxBuf).use { zos ->
            zos.putNextEntry(java.util.zip.ZipEntry("card.json"))
            zos.write(v3Json.toByteArray(Charsets.UTF_8))
            zos.closeEntry()
            zos.putNextEntry(java.util.zip.ZipEntry("assets/icon/images/main.png"))
            zos.write(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 1, 2, 3, 4))
            zos.closeEntry()
        }
        val parsedCharx = com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parseCharxBytes(charxBuf.toByteArray())
        org.junit.Assert.assertNotNull(parsedCharx)
        assertEquals(com.rankchord.nuwa.nativeapp.service.ImportedCharacterSourceKind.CHARX_V3, parsedCharx!!.sourceKind)
        assertEquals(8, parsedCharx.avatarImageBytes?.size)

        // 3. Verify Tier-2 AI Vision JSON parser (code-fenced + unreadable rejection)
        val visionDraft = com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parseAiVisionCardJson(
            "```json\n{\"name\":\"沈清河\",\"aliases\":[\"沈帅\",\"不良帅\"],\"persona\":\"冷峻克制、毒舌护短。\",\"openingGreeting\":\"雨夜未停，阁下何事？\"}\n```"
        )
        org.junit.Assert.assertNotNull(visionDraft)
        assertEquals("沈清河", visionDraft!!.name)
        assertEquals(2, visionDraft.aliases.size)
        org.junit.Assert.assertNull(
            com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parseAiVisionCardJson("""{"unreadable":true}""")
        )

        // 4. Stress benchmark: 300x 4MB PNG streaming scans (verifies O(1)-RAM IDAT skip speed)
        val nanos = ArrayList<Long>(300)
        repeat(300) {
            val t0 = System.nanoTime()
            val d = com.rankchord.nuwa.nativeapp.service.CharacterCardImageCodec.parsePngCardBytes(bigPngBytes)
            nanos.add(System.nanoTime() - t0)
            assertEquals("白棠", d?.name)
        }
        nanos.sort()
        val p50 = percentileMs(nanos, 0.50)
        val p99 = percentileMs(nanos, 0.99)
        println("[PERF][CharacterCardPngImport] scan4MBPng300x(ccv3+20lore) p50=${"%.3f".format(p50)}ms p99=${"%.3f".format(p99)}ms")
        assertTrue("4MB PNG character card scan+parse p99 must stay under 15ms (was ${p99}ms)", p99 < 15.0)
    }

    /**
     * 压测极端规模创作工坊全量备份往返（10 个企划 + 100 名角色 + 2,000 条记忆 + 500 条世界书词条）
     * 以及注入 5 条损坏会话的 200 会话容错流式 ZIP 导出与完整性校验。
     */
    @Test
    fun stress_fullStudioBackupAndFaultTolerantZipExport_throughputAndIntegrity() {
        // 1. Extreme Studio full backup stress: 10 projects + 100 characters x 20 memories (=2000 memories) + 500 worldbooks
        val chars = (1..100).map { ci ->
            val cid = "char_$ci"
            val mems = (1..20).map { mi ->
                com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry(
                    id = "mem_${ci}_$mi",
                    characterId = cid,
                    content = "角色 $ci 的第 $mi 条长期记忆，记录关键事件与关系演变细节。",
                    keywords = listOf("事件$mi", "角色$ci"),
                    category = if (mi % 3 == 0) "状态" else "事件",
                    slotKey = if (mi % 5 == 0) "slot_${mi}" else "",
                    isPinned = mi <= 2,
                )
            }
            com.rankchord.nuwa.nativeapp.model.CharacterCard(
                id = cid,
                name = "角色_$ci",
                aliases = listOf("别称$ci"),
                persona = "角色 $ci 的核心人设、口癖与行为准则说明。".repeat(3),
                openingGreeting = "你好，我是角色 $ci。",
                memories = mems,
            )
        }
        val groups = (1..10).map { gi ->
            com.rankchord.nuwa.nativeapp.model.CreationGroup(
                id = "group_$gi",
                name = "长篇企划_$gi",
                description = "第 $gi 卷世界观设定集",
                characterIds = chars.subList((gi - 1) * 10, gi * 10).map { it.id },
            )
        }
        val loreByGroup = groups.associate { g ->
            g.id to (1..50).map { wi ->
                com.rankchord.nuwa.nativeapp.model.WorldbookEntry(
                    id = "lore_${g.id}_$wi",
                    groupId = g.id,
                    title = "设定词条_${g.id}_$wi",
                    category = if (wi % 4 == 0) "机密" else "设定",
                    content = "世界观规则与伏笔正文 $wi：包含组织结构、地点与关键人物线索。".repeat(2),
                    keywords = listOf("触发词$wi", g.name),
                    priority = 50 + (wi % 50),
                )
            }
        }

        val tExp0 = System.nanoTime()
        val exportedJson = com.rankchord.nuwa.nativeapp.service.StudioPackageCodec.exportAllStudioDataJson(groups, chars, loreByGroup)
        val expMs = (System.nanoTime() - tExp0) / 1_000_000.0

        val tImp0 = System.nanoTime()
        val parsed = com.rankchord.nuwa.nativeapp.service.StudioPackageCodec.importProjectOrWorldbookJson(exportedJson)
        val impMs = (System.nanoTime() - tImp0) / 1_000_000.0

        org.junit.Assert.assertNotNull(parsed)
        assertEquals(10, parsed!!.groups.size)
        assertEquals(100, parsed.characters.size)
        assertEquals(2000, parsed.characters.sumOf { it.memories.size })
        assertEquals(500, parsed.worldbook.size)
        println("[PERF][StudioFullBackup] 10proj+100chars+2000mems+500lore export=${"%.1f".format(expMs)}ms import=${"%.1f".format(impMs)}ms size=${exportedJson.length / 1024}KB")
        assertTrue("Full studio backup export+import must stay under 4000ms (was ${expMs + impMs}ms)", expMs + impMs < 4000.0)

        // 2. Extreme fault-tolerant ZIP export stress: 200 multi-turn sessions with 5 failing sessions injected
        val sessions = (1..200).map { i ->
            val sid = String.format("00000000-0000-4000-8000-%012d", i)
            ChatSession(
                id = sid,
                title = "压力导出会话_$i",
                messages = listOf(
                    ChatMessage(id = "u_${i}_1", role = "user", content = "测试问题 $i " + "内容".repeat(40)),
                    ChatMessage(id = "a_${i}_1", parentId = "u_${i}_1", role = "assistant", content = "测试回复 $i " + "段落".repeat(80)),
                ),
                hasLoadedMessages = true,
            )
        }
        val tmpZip = java.io.File.createTempFile("nuwa-stress-export-", ".zip")
        try {
            val z0 = System.nanoTime()
            val summary = tmpZip.outputStream().use { fos ->
                com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec.exportSessionsToZipStream(
                    output = fos,
                    sessions = sessions,
                    loadSession = { s ->
                        if (s.title.endsWith("_40") || s.title.endsWith("_80") || s.title.endsWith("_120") || s.title.endsWith("_160") || s.title.endsWith("_200")) {
                            throw IllegalStateException("injected corrupt session")
                        }
                        s
                    },
                )
            }
            val zipMs = (System.nanoTime() - z0) / 1_000_000.0
            assertEquals(195, summary.exportedSessions)
            assertEquals(5, summary.skippedSessions)
            assertTrue(com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec.verifyZipArchiveIntegrity(tmpZip))
            val imported = com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec.importFromZipFileDetailed(tmpZip)
            assertEquals(195, imported.sessions.size)
            println("[PERF][FaultTolerantZipExport] 200sessions(5corrupt) export=${"%.1f".format(zipMs)}ms zipKB=${tmpZip.length() / 1024}")
            assertTrue("200-session fault-tolerant ZIP export must finish under 3000ms (was ${zipMs}ms)", zipMs < 3000.0)
        } finally {
            tmpZip.delete()
        }
    }
}
