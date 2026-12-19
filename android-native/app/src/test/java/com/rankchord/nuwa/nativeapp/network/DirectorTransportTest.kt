package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/**
 * 导演/群聊多阶段回合传输管道（[TurnTransport] & [RequestFallbacks]）能力协商、历史图片剔除与文件续期单元测试。
 *
 * - **模块职责**：验证导演模式多阶段请求（`planning` 规划阶段 -> 角色演出 -> `synthesis` 汇总阶段）共享同一 [TurnTransport] 时的协议协商与安全不变量：
 *   1. 后续阶段（如 `synthesis`）触发 `Input32kLimit` 等参数协商降级时仅重发当前阶段，绝不重复执行前序已完成的角色演出或规划调用；
 *   2. 仅当请求线上确实编码了对应可选特性且尚未收到任何输出/用量事件时才允许降级重试；一旦产生任何 `StreamEvent`（含 `Usage`/`Meta`/`TextDelta`）或遇到模糊网关超时（504），严禁自动重发；
 *   3. 服务端 `file_id` 过期续期（`InvalidatedFiles`）在跨阶段间传递新 ID 并保留各阶段独立动态提示词，拒绝部分续期或伪造交换；
 *   4. `UnsupportedImage(msgIdx, partIdx)` 仅允许剔除精确定位到的历史轮次图片，严禁静默丢弃用户本轮新发的附件图片；托管赞助请求（`sponsoredByteLimitExclusive`）禁止协商重试并严格限制编码字节体积。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [TurnTransport]、[RequestFallbacks]、[RequestAttachments] 与 [StreamChatParams]。
 * - **核心约束**：每一种降级策略最多推进一次，杜绝无效空转或死循环重发。
 */
class DirectorTransportTest {
    private val client = AiStreamClient()
    private val params = StreamChatParams(
        protocol = ApiProtocol.OPENAI, baseUrl = "https://unit.invalid/v1", secret = "fixture",
        useAccount = false, model = "planning", systemPrompt = "", history = emptyList(), compactions = null,
        question = ChatMessage(role = "user", content = "planning question"),
    )

    /** 抛出携带指定 [AiFailureKind] 的合成流异常以模拟特定协议拒绝。 */
    private fun rejected(kind: AiFailureKind): Nothing = throw AiStreamException("fixture", kind = kind)

    /** 验证第二阶段 `synthesis` 因 1M 扩展头被拒触发 `Input32kLimit` 时仅就地协商重发一次 `synthesis`，不重跑前序 `planning` 与角色计数。 */
    @Test fun synthesisNegotiatesOnceWithoutRepeatingPlanningOrActorWork() = runBlocking {
        val sent = mutableListOf<Pair<String, Boolean>>()
        var persisted = 0
        var actors = 0
        val pipe = TurnTransport(client, params, { _, _, _ -> error("unexpected") }, { persisted++ }, {}) { p ->
            flow {
                sent += p.model to p.omitExtendedFor1M
                p.onAttachmentsBuilt?.invoke(RequestAttachments(emptyMap(), 0, 0,
                    options = RequestAttachments.Options(extended = !p.omitExtendedFor1M)))
                if (p.model == "synthesis" && !p.omitExtendedFor1M) rejected(AiFailureKind.Input32kLimit)
                emit(StreamEvent.TextDelta(0, "ok"))
            }
        }
        pipe.collect(params) { actors++ }
        pipe.collect(params.copy(model = "synthesis")) {}
        assertEquals(1, actors)
        assertEquals(1, persisted)
        assertEquals(listOf("planning" to false, "synthesis" to false, "synthesis" to true), sent)
    }

    /** 验证当线上请求实际并未开启扩展上下文、思考、联网搜索、文件块或历史多图时，收到对应拒绝错误不会触发毫无意义的重复 POST。 */
    @Test fun absentWireFeaturesCannotTriggerTheSamePostAgain() = runBlocking {
        for (failure in listOf(
            AiFailureKind.Input32kLimit, AiFailureKind.OpenAIThinkingRejected,
            AiFailureKind.OpenAISearchRejected, AiFailureKind.OpenAIFileBlockRejected,
            AiFailureKind.TooManyImages(1),
        )) {
            var attempts = 0
            val pipe = TurnTransport(client, params, { _, _, _ -> null }, { fail() }, { fail() }) { p ->
                flow {
                    attempts++
                    p.onAttachmentsBuilt?.invoke(RequestAttachments(emptyMap(), 0, 0))
                    rejected(failure)
                }
            }
            assertTrue(runCatching { pipe.collect(params) {} }.exceptionOrNull() is AiStreamException)
            assertEquals(1, attempts)
            assertFalse(pipe.hasReceivedEvent)
        }
    }

    /** 验证本轮用户消息中的图片被服务端报 `UnsupportedImage` 时不静默删图重发，且一旦已收到 `Usage` 等流事件，`hasReceivedEvent` 必须忠实保持为 `true`。 */
    @Test fun firstStageRejectsAnUnsentImageButAnActorOrUsageEventIsNeverUnsent() = runBlocking {
        val image = FileAttachment(name = "today.jpg", size = 2L, isImage = true, mimeType = "image/jpeg")
        val first = params.copy(question = params.question.copy(files = listOf(image)))
        for (received in listOf(false, true)) {
            val pipe = TurnTransport(client, first, { _, _, _ -> null }, {}, {}) { p ->
                flow {
                    p.onAttachmentsBuilt?.invoke(RequestAttachments(mapOf(
                        (1 to 0) to RequestAttachments.Part(image, true, false),
                    ), 0, 0))
                    if (received) emit(StreamEvent.Usage(10, null))
                    rejected(AiFailureKind.UnsupportedImage(1, 0))
                }
            }
            val error = runCatching { pipe.collect(first) {} }.exceptionOrNull() as AiStreamException
            assertEquals(received, pipe.hasReceivedEvent)
            assertTrue(pipe.lastAttachments!!.rejectsCurrentFile(error.kind))
        }
    }

    /** 验证只要流中已产出任一事件（`Usage`/`DisablePrefix`/`Meta`/`TextDelta`/`CitationDelta`）或遇到网关 504 错误，均严格禁止重试（`sent == 1`）。 */
    @Test fun noRetryAfterOutputOrForAmbiguousGatewayFailures() = runBlocking {
        for (event in listOf(null, StreamEvent.Usage(10, null), StreamEvent.DisablePrefix,
            StreamEvent.Meta(title = "started"), StreamEvent.TextDelta(0, "a"),
            StreamEvent.CitationDelta(0, com.rankchord.nuwa.nativeapp.model.TextCitation("https://unit.invalid")))) {
            var sent = 0
            val pipe = TurnTransport(client, params, { _, _, _ -> null }, {}, {}) {
                flow {
                    sent++
                    if (event != null) {
                        emit(event)
                        rejected(AiFailureKind.Input32kLimit)
                    }
                    throw AiStreamException("timeout", 504)
                }
            }
            val failure = runCatching { pipe.collect(params) {} }.exceptionOrNull()
            assertTrue(failure is AiStreamException)
            assertEquals(1, sent)
        }
    }

    /** 验证服务端文件过期续期成功后，重试本阶段与后续 `synthesis` 阶段均自动携带新 `serverId` 且保持各阶段自身的提示词正文，切换密钥域则立即拒绝复用。 */
    @Test fun expirationPreservesDynamicPromptAndNewFileIdAcrossStages() = runBlocking {
        val scope = AiStreamClient.providerScope(params.protocol, params.baseUrl, params.secret, false)
        val file = FileAttachment(serverId = "old", serverIdScope = scope, name = "f.txt", size = 12L,
            isImage = false, mimeType = "text/plain")
        val initial = params.copy(question = params.question.copy(files = listOf(file)))
        val seen = mutableListOf<Pair<String, String?>>()
        val pipe = TurnTransport(client, initial, { requestedScope, expired, attempt ->
            assertEquals(scope, requestedScope)
            assertEquals(setOf(file), expired)
            assertEquals(1, attempt)
            emptyList<ChatMessage>() to initial.question.copy(content = "original", files = listOf(file.copy(serverId = "new")))
        }, {}, {}) { p ->
            flow {
                val sent = p.question.files.single()
                seen += p.question.content to sent.serverId
                if (sent.serverId == "old") {
                    p.onAttachmentsBuilt?.invoke(RequestAttachments(
                        mapOf((1 to 0) to RequestAttachments.Part(sent, current = true, reference = true)), 0, 0,
                    ))
                    rejected(AiFailureKind.InvalidatedFiles(setOf("old")))
                }
                emit(StreamEvent.TextDelta(0, "ok"))
            }
        }
        pipe.collect(initial) {}
        pipe.collect(initial.copy(question = initial.question.copy(content = "synthesis"))) {}
        assertEquals(listOf("planning question" to "old", "planning question" to "new", "synthesis" to "new"), seen)
        assertTrue(runCatching { pipe.collect(initial.copy(secret = "other")) {} }.isFailure)
        assertEquals(3, seen.size)
    }

    /** 验证 `RequestFallbacks` 拒绝剔除本轮图片或不存在的坐标，仅精确剔除报错坐标对应的那张历史图片，并正确收敛 `TooManyImages` 上限。 */
    @Test fun onlyTheIdentifiedHistoricalImageCanBeOmitted() = runBlocking {
        val photo = FileAttachment(name = "img.jpg", size = 123L, isImage = true, mimeType = "image/jpeg")
        val parts = RequestAttachments(mapOf(
            (5 to 1) to RequestAttachments.Part(photo, false, false, RequestAttachments.HistoryImage("turn", false, 0, photo.id)),
            (8 to 1) to RequestAttachments.Part(photo.copy(id = "now"), true, false),
        ), 0, 0)
        val state = RequestFallbacks(client, false)
        suspend fun advance(failure: AiFailureKind) = state.advance(failure, false, params.baseUrl, params.model,
            "scope", parts, { _, _ -> false }, {}, {})
        assertFalse(advance(AiFailureKind.UnsupportedImage(8, 1)))
        assertFalse(advance(AiFailureKind.UnsupportedImage(5, 2)))
        assertTrue(advance(AiFailureKind.UnsupportedImage(5, 1)))
        assertFalse(advance(AiFailureKind.UnsupportedImage(5, 1)))
        assertTrue(state.applyTo(params).allowedHistoryImages!!.isEmpty())
        assertFalse(advance(AiFailureKind.TooManyImages(2)))
        assertFalse(advance(AiFailureKind.TooManyImages(0)))
        assertTrue(parts.rejectsCurrentFile(AiFailureKind.TooManyImages(0)))
        assertTrue(advance(AiFailureKind.TooManyImages(1)))
        assertFalse(advance(AiFailureKind.TooManyImages(1)))
        assertEquals(1, state.applyTo(params).imageCap)
    }

    /** 验证多文件同时失效时，若续期回调仅更新部分文件、互换旧失效 ID 或返回空白 ID，均立即中止报错而不重发请求。 */
    @Test fun partialRenewalOrSwappedRevokedReferencesCannotReplayThePost() = runBlocking {
        val scope = AiStreamClient.providerScope(params.protocol, params.baseUrl, params.secret, false)
        val files = listOf("A", "B").map {
            FileAttachment(serverId = it, serverIdScope = scope, name = "$it.txt", size = 12L,
                isImage = false, mimeType = "text/plain")
        }
        val initial = params.copy(question = params.question.copy(files = files))
        for (ids in listOf(listOf("new", "B"), listOf("B", "A"), listOf("new", ""))) {
            var calls = 0
            val pipe = TurnTransport(client, initial, { _, _, _ ->
                emptyList<ChatMessage>() to initial.question.copy(files = files.mapIndexed { i, f ->
                    f.copy(serverId = ids[i])
                })
            }, {}, {}) { p ->
                flow {
                    calls++
                    p.onAttachmentsBuilt?.invoke(RequestAttachments(files.mapIndexed { i, f ->
                        (1 to i) to RequestAttachments.Part(f, current = true, reference = true)
                    }.toMap(), 0, 0))
                    rejected(AiFailureKind.InvalidatedFiles(setOf("A", "B")))
                }
            }
            assertTrue(runCatching { pipe.collect(initial) {} }.exceptionOrNull() is AiStreamException)
            assertEquals(1, calls)
        }
    }

    /** 验证受 `sponsoredByteLimitExclusive` 约束的托管赞助请求禁止 `stream_options` 降级重发，并严格校验请求字节数落在 `1 until limit` 范围内。 */
    @Test fun sponsoredRequestsDoNotNegotiateAndMeasureTheEncodedPayload() {
        val bounded = params.copy(sponsoredByteLimitExclusive = 513L)
        val error = "unsupported stream_options"
        assertTrue(params.mayRetryWithoutUsage(true, 400, error))
        assertFalse(bounded.mayRetryWithoutUsage(true, 400, error))
        bounded.checkWireSize(512)
        for (bytes in listOf(-1L, 0L, 513L, 514L)) {
            assertTrue(runCatching { bounded.checkWireSize(bytes) }.isFailure)
        }
    }
}
