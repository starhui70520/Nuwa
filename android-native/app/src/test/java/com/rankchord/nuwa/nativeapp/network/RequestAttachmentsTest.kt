package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.net.SocketException
import java.util.concurrent.atomic.AtomicInteger

/**
 * 请求附件序列化追踪（[RequestAttachments]）、坐标映射、压缩跨度文档去重与并发连接取消隔离单元测试。
 *
 * - **模块职责**：拦截真实请求序列化管道（不建物理 Socket），全面校验：
 *   1. `AiStreamClient` 的底层 `OkHttpClient` 惰性初始化（首次 `collect` 时仅构建一次）；
 *   2. 当前轮次任何附件缺失 `serverId`、`serverIdScope` 不匹配、超出 `imageCap`、或同一文件在同一轮重复挂载但漏编一次时，均在落网前抛出 `MissingCurrentAttachments`；
 *   3. 注入 `system`/`latest_reminder` 首行及过滤无效历史图片后，`(messageIndex, partIndex)` 线上坐标与真实 JSON 数组下标严格对齐，单次图片报错剔除仅移除该次出现而不把更早被截断的旧图重新填回；
 *   4. 包含多个坐标或超长填充的歧义 HTTP 400/422 错误绝不盲猜首个坐标；
 *   5. 上下文压缩跨度（`CompactionSpan`）携带的历史富文档遵守体积上限（`MAX_CARRIED_RICH_DOC_BYTES`）、`excludeFromMemory` 标记及与未压缩尾部的精确去重；
 *   6. 终止信号前的损坏 SSE JSON 帧抛 `InterruptedStream`、请求体已开始写出后断连绝不重发、多协程并发收集取消互不干扰。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [AiStreamClient]、[RequestAttachments]、[RequestFallbacks]、[classifyHttpError] 与 [ContextCompaction]。
 * - **核心约束**：用户当前轮附件具有全有或全无语义，严禁在部分附件不可用时静默漏发附件继续请求模型。
 */
class RequestAttachmentsTest {
    private val base = "https://offline.invalid/v1"
    private val anthropicExtBase = "https://offline.invalid/anthropic/v1"
    private val token = "synthetic"
    /** 返回指定协议对应的离线测试网关地址（Anthropic 默认验证 DeepSeek `/anthropic/v1` 文件引用模式）。 */
    private fun endpoint(protocol: ApiProtocol = ApiProtocol.OPENAI) =
        if (protocol == ApiProtocol.ANTHROPIC) anthropicExtBase else base
    /** 计算指定协议在离线测试网关下的服务端文件作用域标识。 */
    private fun scope(protocol: ApiProtocol = ApiProtocol.OPENAI) =
        AiStreamClient.providerScope(protocol, endpoint(protocol), token, false)
    /** 构造带指定协议有效 `serverIdScope` 的图片或 PDF [FileAttachment] 夹具。 */
    private fun file(id: String, image: Boolean = true, protocol: ApiProtocol = ApiProtocol.OPENAI) =
        FileAttachment(id, "file-$id", scope(protocol), if (image) "same.jpg" else "same.pdf", 512,
            image, if (image) "image/jpeg" else "application/pdf")

    /** 构造默认使用 `DEEPSEEK_FLAT` 文件风格的基准流式聊天参数。 */
    private fun params(protocol: ApiProtocol = ApiProtocol.OPENAI, files: List<FileAttachment> = emptyList()) =
        StreamChatParams(protocol, endpoint(protocol), token, false, "offline", "fixed", emptyList(), null,
            ChatMessage(role = "user", content = "本轮", files = files),
            openAIFileStyleOverride = OpenAIFileStyle.DEEPSEEK_FLAT)

    /** 构造注入自定义 OkHttp 拦截器的测试 [AiStreamClient]。 */
    private fun client(interceptor: Interceptor): AiStreamClient = AiStreamClient(null) {
        OkHttpClient.Builder().addInterceptor(interceptor).build()
    }

    /** 验证创建 `Flow` 时不提前构建 `OkHttpClient`，并发多次 `collect()` 时底层客户端工厂仅初始化一次而每次收集独立发起请求。 */
    @Test fun streamClientIsCreatedOnceOnFirstCollection() = runBlocking {
        val builds = AtomicInteger()
        val calls = AtomicInteger()
        val api = AiStreamClient(null) {
            builds.incrementAndGet()
            OkHttpClient.Builder().addInterceptor {
                calls.incrementAndGet()
                throw IllegalStateException("offline")
            }.build()
        }
        val stream = api.streamChat(params())
        assertEquals(0, builds.get())
        val collectors = List(2) {
            launch {
                val failure = runCatching { stream.collect() }.exceptionOrNull()
                assertEquals("offline", failure?.message)
            }
        }
        collectors.forEach { it.join() }
        assertEquals(1, builds.get())
        assertEquals(2, calls.get())
    }

    /** 封装单次离线请求捕获到的请求体 JSON、附件追踪快照与最终抛出的异常。 */
    private data class Capture(val body: JSONObject?, val trace: RequestAttachments?, val error: Throwable?)
    /** 运行流式请求序列化并由拦截器捕获线上 JSON 与 [RequestAttachments] 追踪对象。 */
    private fun capture(p: StreamChatParams): Capture {
        var body: JSONObject? = null
        var trace: RequestAttachments? = null
        val offline = client { chain ->
            val sink = Buffer()
            chain.request().body!!.writeTo(sink)
            body = JSONObject(sink.readUtf8())
            throw IllegalStateException("captured")
        }
        val result = runCatching {
            runBlocking { offline.streamChat(p.copy(onAttachmentsBuilt = { trace = it })).collect() }
        }
        return Capture(body, trace, result.exceptionOrNull())
    }

    /** 验证三大协议在本轮附件缺少 `serverId`、跨作用域、超图片配额或强制内联不支持 PDF 时，均在进入网络传输前中止并报 `MissingCurrentAttachments`。 */
    @Test fun incompleteCurrentTurnNeverReachesTransport() {
        for (protocol in ApiProtocol.entries) {
            val a = file("a", protocol = protocol)
            val b = file("b", protocol = protocol)
            for (p in listOf(
                params(protocol, listOf(a, b.copy(serverId = null))),
                params(protocol, listOf(a, b.copy(serverIdScope = "other"))),
                params(protocol, listOf(a, b)).copy(imageCap = 1),
                params(protocol, listOf(a.copy(serverIdScope = null))),
            )) {
                val result = capture(p)
                assertNull(result.body)
                assertNull(result.trace)
                assertEquals(AiFailureKind.MissingCurrentAttachments, (result.error as? AiStreamException)?.kind)
            }
        }
        assertNull(capture(params(files = listOf(file("pdf", false))).copy(openAIForceInlineFallback = true)).body)
        assertFalse(AiStreamClient.isServerIdUsable("file", null, "openai:https://deepseek.com.invalid:123", true))
        assertFalse(AiStreamClient.isServerIdUsable("inline:local-1", "anthropic:https://offline.invalid:123", "anthropic:https://offline.invalid:123", false))
        assertTrue(AiStreamClient.isServerIdUsable("file", null, "dsh:https://api.deepseek.com:123", false))
        val proxyUnbacked = capture(params(ApiProtocol.ANTHROPIC, listOf(file("proxy-img", protocol = ApiProtocol.ANTHROPIC)))
            .copy(baseUrl = base))
        assertNull(proxyUnbacked.body)
        assertEquals(AiFailureKind.MissingCurrentAttachments, (proxyUnbacked.error as? AiStreamException)?.kind)
    }

    /** 验证本轮同一附件重复出现两次时，两次出现均须成功编码进请求体后方可发布 `RequestAttachments` 追踪结果。 */
    @Test fun repeatedCurrentFilesMustEachBePresentBeforePublishingTheTrace() {
        val document = file("repeated", image = false)
        val published = mutableListOf<RequestAttachments>()
        val request = params(files = listOf(document, document)).copy(onAttachmentsBuilt = { published.add(it) })
        val incomplete = request.attachmentTrace()
        incomplete.inlineText(document, current = true)
        val error = assertThrows(AiStreamException::class.java) { incomplete.finish(JSONArray()) }
        assertEquals(AiFailureKind.MissingCurrentAttachments, error.kind)
        assertTrue(published.isEmpty())

        val complete = request.attachmentTrace()
        complete.inlineText(document, current = true)
        val part = complete.bind(JSONObject(), document, current = true, reference = true)
        val messages = JSONArray().put(JSONObject().put("content", JSONArray().put(part)))
        val trace = complete.finish(messages)
        assertSame(trace, published.single())
        assertEquals(1, trace.inlineTextCount)
        assertEquals(1, trace.referencedCount)
    }

    /** 验证插入 `system`/`latest_reminder` 首行、过滤未允许历史图片及附加 `prefixReply` 后，追踪器记录的历史图片坐标与实际线上 `messages` 下标精确吻合。 */
    @Test fun historicalCoordinatesMatchActualPartsAfterFilteringAndSystemOrReminderRows() {
        for ((protocol, style) in listOf(
            ApiProtocol.OPENAI to OpenAIFileStyle.DEEPSEEK_FLAT,
            ApiProtocol.OPENAI to OpenAIFileStyle.OPENAI_NESTED,
            ApiProtocol.ANTHROPIC to OpenAIFileStyle.UNKNOWN,
        )) {
            val image = file("good", protocol = protocol)
            val doc = file("doc", false, protocol)
            val current = file("today", protocol = protocol)
            val skipped = file("skip", protocol = protocol)
            val history = listOf(
                ChatMessage(role = "user", content = "old", files = listOf(skipped, doc, image)),
                ChatMessage(role = "assistant", content = "answer", latestReminder = "旧时间"),
            )
            val result = capture(params(protocol, listOf(current)).copy(
                history = history, latestReminder = "新时间", openAIFileStyleOverride = style,
                allowedHistoryImages = setOf(RequestAttachments.HistoryImage(history.first().id, false, 2, image.id)),
                prefixReply = ChatMessage(role = "assistant", content = "partial", status = ReplyStatus.STOPPED),
            ))
            val rows = checkNotNull(result.body) { result.error.toString() }.getJSONArray("messages")
            val trace = result.trace!!
            assertEquals(if (protocol == ApiProtocol.OPENAI) "system" else "latest_reminder",
                rows.getJSONObject(0).getString("role"))
            val blocks = rows.getJSONObject(1).getJSONArray("content")
            assertTrue(blocks.getJSONObject(0).toString().contains("file-doc"))
            assertTrue(blocks.getJSONObject(1).toString().contains("file-good"))
            assertFalse(rows.toString().contains("file-skip"))
            assertTrue(rows.toString().contains("file-today"))
            assertNull(trace.historicalImage(1, 0))
            assertEquals("good", trace.historicalImage(1, 1))
            assertNull(trace.historicalImage(1, 2))
            assertNull(trace.historicalImage(0, 0))
            assertNull(trace.historicalImage(if (protocol == ApiProtocol.OPENAI) 3 else 4, 0))
            assertEquals(1, trace.omittedHistoryCount)
            assertEquals(3, trace.referencedCount)
            assertEquals(setOf(image), trace.expiredFiles(setOf("file-good", "file-skip", "file-elsewhere"), scope(protocol)))
            assertTrue(trace.expiredFiles(emptySet(), scope(protocol)).isEmpty())
            assertTrue(trace.expiredFiles(setOf("file-good"), "other").isEmpty())
        }
    }

    /** 验证 `trace.options` 仅反映本次请求真正在 JSON 线上编码的特性开关（如携带文档时 Anthropic 自动关闭 1M `extended` 标记）。 */
    @Test fun retriesOnlySeeParametersActuallyEncodedOnTheWire() {
        val plain = capture(params()).trace!!.options
        assertFalse(plain.thinking || plain.extended)
        assertEquals(OpenAISearchMode.NONE, plain.search)
        val active = capture(params().copy(
            searchEnabled = true,
            openAISearchModeOverride = OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS,
            openAIIncludeThinkingOverride = true,
        )).trace!!.options
        assertTrue(active.thinking)
        assertEquals(OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS, active.search)
        val anthropic = params(ApiProtocol.ANTHROPIC)
        assertTrue(capture(anthropic).trace!!.options.extended)
        assertFalse(capture(anthropic.copy(omitExtendedFor1M = true)).trace!!.options.extended)
        val doc = file("guide", false, ApiProtocol.ANTHROPIC)
        assertFalse(capture(params(ApiProtocol.ANTHROPIC, listOf(doc))).trace!!.options.extended)
    }

    /** 验证当某张历史图片报错 `UnsupportedImage` 被剔除重发时，仅移除该指定历史轮次的出现，绝不把更早已被 `imageCap` 截断淘汰的老图重新补入上下文。 */
    @Test fun rejectionRemovesJustThatOccurrenceWithoutRefillingOlderHistory() {
        for (protocol in listOf(ApiProtocol.OPENAI, ApiProtocol.ANTHROPIC)) {
            val photo = file("repeat", protocol = protocol)
            val older = file("never", protocol = protocol)
            val rows = listOf(older, photo, photo).flatMapIndexed { i, image ->
                listOf(
                    ChatMessage(id = "q$i", role = "user", content = "q$i", files = listOf(image)),
                    ChatMessage(id = "a$i", role = "assistant", content = "a$i"),
                )
            }
            val before = params(protocol, listOf(photo)).copy(history = rows, imageCap = 3)
            val first = capture(before)
            val trace = checkNotNull(first.trace)
            val position = if (protocol == ApiProtocol.OPENAI) 3 else 2
            assertEquals("q1", trace.rejectedSource(position, 0)?.ownerId)
            assertEquals(3, trace.imageCount)
            val fallback = RequestFallbacks(AiStreamClient(), false)
            runBlocking {
                assertTrue(fallback.advance(AiFailureKind.UnsupportedImage(position, 0), false, endpoint(protocol), "offline",
                    scope(protocol), trace, { _, _ -> false }, {}, {}))
            }
            val second = capture(fallback.applyTo(before))
            assertEquals(2, second.trace!!.imageCount)
            assertEquals(1, second.trace.currentImages)
            assertEquals(setOf("q2"), second.trace.includedHistory().map { it.ownerId }.toSet())
            assertFalse(second.body.toString().contains("file-never"))
            assertEquals(3, capture(before).trace!!.imageCount)
        }
    }

    /** 验证包含两个不同报错坐标、超长填充（>64KB）或非参数拒绝状态码（429/504）的错误报文一律归类为 `Generic`，绝不误删第一张图片。 */
    @Test fun ambiguousFailureNeverPointsAtTheFirstOfTwoCoordinates() {
        val one = "messages.2.content.0: invalid image"
        for (code in listOf(400, 422)) {
            val longError = one + " ".repeat(8500) + "messages.8.content.0: invalid image"
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, longError, ApiProtocol.OPENAI).kind)
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, one + "a".repeat(65536), ApiProtocol.OPENAI).kind)
            assertEquals(AiFailureKind.UnsupportedImage(2, 0), classifyHttpError(code, one, ApiProtocol.OPENAI).kind)
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, "messages.1.content.1: unrelated / $one", ApiProtocol.OPENAI).kind)
        }
        for (code in listOf(429, 504)) {
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, one, ApiProtocol.OPENAI).kind)
        }
    }

    /** 验证被压缩进 `CompactionSpan` 的历史文档严格遵循体积预算、`excludeFromMemory` 以及仅当尾部近期轮次真实成功投递同源有效引用时才执行去重。 */
    @Test fun compressedFilesRespectKnownSizeAndOnlyDeduplicateAgainstDeliveredTail() {
        val archived = file("past", false)
        val tail = file("tail", false)
        val history = (1..20).flatMap { i ->
            listOf(ChatMessage(id = "u$i", role = "user", content = "question $i"),
                ChatMessage(id = "a$i", role = "assistant", content = "answer $i"))
        }
        val target = ContextCompaction.selectBatchCompactionTargets(history, null, false).single()
        val spans = listOf(CompactionSpan(id = "s", startMessageId = target.rounds.first().question.id,
            endMessageId = target.rounds.last().reply.id, title = target.title, summary = "synthetic",
            coveredRounds = target.rounds.size, originalTokensEstimate = target.originalTokensEstimate,
            summaryTokensEstimate = 3, updatedAt = 200, createdAt = 200))
        fun request(doc: FileAttachment, recent: FileAttachment?) = params().copy(
            compactions = spans, history = history.map {
                when (it.id) {
                    "u5" -> it.copy(files = listOf(doc))
                    "u19" -> it.copy(files = listOfNotNull(recent))
                    else -> it
                }
            })
        fun sent(doc: FileAttachment, recent: FileAttachment? = null) =
            capture(request(doc, recent)).trace!!.referencedCount
        val dedup = capture(request(archived, archived.copy(id = "copy"))).trace!!
        assertEquals(1, dedup.referencedCount)
        assertEquals(0, dedup.omittedHistoryCount)
        assertEquals(1, dedup.duplicateHistoryCount)
        assertEquals(0, sent(archived.copy(excludeFromMemory = true)))
        assertEquals(1, sent(archived.copy(excludeFromMemory = true), archived))
        assertEquals(2, sent(archived, tail))
        assertEquals(2, sent(archived, tail.copy(id = archived.id)))
        assertEquals(1, sent(archived, archived.copy(serverIdScope = "expired")))
        assertEquals(0, sent(archived.copy(size = ContextCompaction.MAX_CARRIED_RICH_DOC_BYTES + 1)))
        val unknown = archived.copy(size = 0)
        assertEquals(0, sent(unknown))
        fun projected(bytes: Long) = ContextCompaction.projectContextItems(request(unknown, null).history, spans) { bytes }
            .filterIsInstance<ProjectedContextItem.Compaction>().single().carriedFiles
        assertEquals(listOf(unknown), projected(1024))
        assertTrue(projected(ContextCompaction.MAX_CARRIED_RICH_DOC_BYTES + 1).isEmpty())
    }

    /** 验证在 `[DONE]` 终止符之前出现半截损坏 JSON 帧时，OpenAI / Anthropic / Gemini 三大解码器均抛出 `InterruptedStream` 拒绝提交残缺回复。 */
    @Test fun damagedFrameBeforeTerminalDoesNotCommitPartialResponse() {
        val api = AiStreamClient()
        val raw = "data: ping\n\ndata: {\"broken\":\n\ndata: [DONE]\n\n"
        val failures = listOf(
            runCatching { api.parseOpenAISse(raw.byteInputStream()) {} },
            runCatching { api.parseAnthropicSse(raw.byteInputStream(), false) {} },
            runCatching { api.parseGeminiSse(raw.byteInputStream()) {} },
        )
        failures.forEach { assertEquals(AiFailureKind.InterruptedStream, (it.exceptionOrNull() as? AiStreamException)?.kind) }
    }

    /** 验证 `SocketException` 仅在请求体尚未写出前允许自动重试一次（`calls == 2`）；一旦请求体已写出到缓冲区则绝不重复提交（`calls == 1`）。 */
    @Test fun socketLossOnlyRetriesWhenBodyWasNotStarted() {
        for (wrote in listOf(true, false)) {
            val calls = AtomicInteger()
            val api = client { chain ->
                calls.incrementAndGet()
                if (wrote) chain.request().body!!.writeTo(Buffer())
                throw SocketException("Connection reset")
            }
            val err = runCatching { runBlocking { api.streamChat(params()).collect() } }.exceptionOrNull()
            assertTrue(err is SocketException)
            assertEquals(if (wrote) 1 else 2, calls.get())
        }
    }

    /** 验证两个并发流式收集协程各自绑定独立的底层 OkHttp `Call`，取消其中一个协程仅中断其自身连接而不影响另一路活跃流。 */
    @Test fun cancellingOneCollectorCancelsOnlyItsOwnTransport() = runBlocking {
        val calls = List(2) { CompletableDeferred<okhttp3.Call>() }
        val counter = AtomicInteger()
        val api = client { chain ->
            val call = chain.call()
            calls[counter.getAndIncrement()].complete(call)
            val until = System.nanoTime() + 5_000_000_000L
            while (!call.isCanceled() && System.nanoTime() < until) Thread.sleep(5)
            throw IOException("Cancelled")
        }
        withTimeout(4_000L) {
            val first = launch { api.streamChat(params()).collect() }
            val one = calls[0].await()
            val second = launch { api.streamChat(params()).collect() }
            val two = calls[1].await()
            first.cancelAndJoin()
            delay(10)
            assertTrue(one.isCanceled())
            assertFalse(two.isCanceled())
            second.cancelAndJoin()
            assertTrue(two.isCanceled())
            assertEquals(2, counter.get())
        }
    }

    @Test fun targetArchiveRestoresOnlyTheRequestedOriginalEvenWhenRolePrefixMentionsAnotherRound() {
        for (proto in listOf(ApiProtocol.OPENAI, ApiProtocol.ANTHROPIC)) {
            val history = (1..20).flatMap { i ->
                val docs = if (i in 1..6) listOf(file("doc$i", false, proto)) else emptyList()
                listOf(ChatMessage(id = "q$i", role = "user", content = "资料", files = docs),
                    ChatMessage(id = "r$i", role = "assistant", content = "收到了"))
            }
            val span = CompactionSpan(startMessageId="q1", endMessageId="r12", title="memory", summary="synthetic",
                coveredRounds=12, originalTokensEstimate=300, summaryTokensEstimate=3)
            val prompt = "请只看第一轮的 same.pdf，禁止根据同名的第二轮资料猜测。"
            val p = params(proto).copy(history=history,compactions=listOf(span),documentQuery=prompt,
                question=ChatMessage(role="user",content="角色知识提到第五轮的文件\n\n$prompt"))
            val result = capture(p)
            val wire = result.body?.toString().orEmpty()
            assertTrue("$proto " + result.error,wire.contains("file-doc1"))
            assertTrue("原对话第1轮" in wire)
            assertFalse((2..6).any { "file-doc$it" in wire })
            assertEquals(1,result.trace?.referencedCount)
            val stale = history.map { m ->
                if (m.id!="q1") m else m.copy(files=m.files.map { it.copy(serverIdScope="different") })
            }
            val blocked = capture(p.copy(history=stale))
            assertNull(blocked.body)
            assertEquals(AiFailureKind.MissingCurrentAttachments, (blocked.error as? AiStreamException)?.kind)
        }
    }

    @Test fun explicitHistoricalDocumentMustNotBeAdvertisedAsFullySentAfterClipping() {
        val f = file("selected",false)
        val trace = RequestAttachments.Builder(emptyList(), null, null)
        val row = com.rankchord.nuwa.nativeapp.service.ContextRound(
            ChatMessage(role="user",content="历史文档",files=listOf(f)), ChatMessage(role="assistant",content="收到"))
        trace.historyFiles(ProjectedContextItem.Round(row,requestedDocument=true))
        val error = runCatching { trace.inlineText(f,false,complete=false) }.exceptionOrNull()
        assertEquals(AiFailureKind.MissingCurrentAttachments, (error as? AiStreamException)?.kind)
    }

    @Test fun threeResendsOfTwoImagesAndTwoDocsConsumeOneBundleOnTheWire() {
        for (protocol in listOf(ApiProtocol.OPENAI, ApiProtocol.ANTHROPIC)) {
            fun bundle(i: Int) = (0..3).map { j ->
                file("$i-$j", j < 2, protocol).copy(localFileName = (j + 1).toString().repeat(24) + "_$i.dat")
            }
            val history = (1..3).flatMap { n ->
                listOf(ChatMessage(id = "q$n", role = "user", content = "以后按这些规则继续", files = bundle(n)),
                    ChatMessage(id = "a$n", role = "assistant", content = "收到"))
            }
            val p = params(protocol).copy(history = history)
            val result = capture(p)
            val wire = checkNotNull(result.body).toString()
            assertEquals(4, result.trace!!.referencedCount)
            for (j in 0..3) {
                assertFalse(wire.contains("file-1-$j"))
                assertFalse(wire.contains("file-2-$j"))
                assertEquals(1, wire.split("file-3-$j").size - 1)
            }
            // A new, unrelated document must cost an extra slot. The existing current-only
            // safeguard still hides both old namesakes when the draft itself supplies same.pdf.
            val next = bundle(4)[2].copy(localFileName = "b".repeat(24) + "_new.pdf")
            val changed = capture(p.copy(question = p.question.copy(files = listOf(next.copy(name = "new.pdf")))))
            assertEquals(5, changed.trace!!.referencedCount)
            val namesake = capture(p.copy(question = p.question.copy(files = listOf(next))))
            assertEquals(3, namesake.trace!!.referencedCount)
            assertTrue(namesake.body.toString().contains("file-4-2"))
            assertFalse(namesake.body.toString().contains("file-3-2"))
            val same = bundle(4)[0]
            val current = capture(p.copy(question = p.question.copy(files = listOf(same, same))))
            assertEquals(5, current.trace!!.referencedCount)
            assertEquals(2, current.trace.currentImages)
        }
    }
}
