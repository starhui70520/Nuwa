package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.CompactionResponse
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.util.Base64
import java.util.concurrent.atomic.AtomicInteger

/**
 * 视觉识卡（[CharacterCreationService.extractCharacterCardFromImage]）多协议图片传输、凭据隔离与 SSE 错误脱敏单元测试。
 *
 * - **模块职责**：利用内存 OkHttp `Interceptor` 拦截真实请求序列化器（零外部网络连接），验证从图片提取角色卡在各渠道下的协议行为：
 *   1. Anthropic / OpenAI / Gemini 自定义 API Key 渠道仅发送单张内联 Base64 JPEG，不调用 `/files` 上传且不附带无关工具；
 *   2. DeepSeek 账号、RankAI 托管与 `api.deepseek.com` 渠道先通过 `/files` multipart 上传获取临时 `file_id` 再引用生成，不持久化图片也不内联 Base64；
 *   3. 缺失授权、空/超限/非 JPEG 字节在发包前即被拦截；上传被拒、返回非法 `file_id`、流中途截断（哪怕局部 JSON 可解析）、上传期协程取消以及各类 Anthropic SSE `event: error` 网关报错均安全中止且严禁在异常消息中回显服务端私密错误原文。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [CharacterCreationService.extractCharacterCardFromImage]、[AiStreamClient] 与 [CompactionResponse]。
 * - **核心约束**：流式回复未收到对应协议的正常终止帧前，即便已收到的文本恰好构成合法角色卡 JSON 也严禁提交（防止截断残卡入库）。
 */
class CharacterVisionRequestTest {
    private val jpeg = byteArrayOf(-1, -40, -1, -32, 0, 2, -1, -39)
    private val data = Base64.getEncoder().encodeToString(jpeg)

    /** 构造指定协议与测试主机名的 `API_KEY` 渠道配置夹具。 */
    private fun settings(protocol: ApiProtocol, host: String = "offline.invalid") = AppSettings(
        authMode = AuthMode.API_KEY,
        apiProtocol = protocol, apiBaseUrl = "https://$host", apiModel = "fixture-model", apiKey = "fixture",
    )

    /** 创建挂载自定义内存拦截器、无本地附件存储的离线 [AiStreamClient]。 */
    private fun client(handler: (Interceptor.Chain) -> Response) = AiStreamClient(null) {
        OkHttpClient.Builder().addInterceptor { handler(it) }.build()
    }

    /** 基于当前请求构造模拟 HTTP 响应。 */
    private fun Request.respond(payload: String, code: Int = 200, media: String = "text/event-stream") =
        Response.Builder().request(this).protocol(Protocol.HTTP_1_1).code(code).message("fixture")
            .header("Content-Type", media).body(payload.toResponseBody()).build()

    /** 读取请求体并反序列化为 [JSONObject] 以供断言。 */
    private fun Request.json() = JSONObject(Buffer().also { body!!.writeTo(it) }.readUtf8())

    /** 按目标协议（Anthropic / OpenAI / Gemini）构造包含合法角色卡 JSON 与完整终止信号的模拟 SSE 响应。 */
    private fun Request.reply(protocol: ApiProtocol): Response {
        val card = JSONObject.quote("""{"name":"示例","persona":"测试"}""")
        val frame = when (protocol) {
            ApiProtocol.ANTHROPIC ->
                """data: {"type":"content_block_start","content_block":{"type":"text","text":$card}}""" +
                    "\n\ndata: {\"type\":\"message_stop\"}"
            ApiProtocol.OPENAI -> """data: {"choices":[{"delta":{"content":$card},"finish_reason":"stop"}]}"""
            ApiProtocol.GEMINI -> """data: {"candidates":[{"content":{"parts":[{"text":$card}]},"finishReason":"STOP"}]}"""
        }
        return respond("$frame\n\n")
    }

    /** 校验并提取不同协议请求 JSON 中最后一条用户消息的多模态内容块数组（首块为图，次块为提示词文本）。 */
    private fun JSONObject.parts(protocol: ApiProtocol): JSONArray {
        val gemini = protocol == ApiProtocol.GEMINI
        val messages = getJSONArray(if (gemini) "contents" else "messages")
        assertEquals(if (protocol == ApiProtocol.OPENAI) 2 else 1, messages.length())
        val message = messages.getJSONObject(messages.length() - 1)
        assertEquals("user", message.getString("role"))
        val parts = message.getJSONArray(if (gemini) "parts" else "content")
        assertEquals(2, parts.length())
        assertTrue(parts.getJSONObject(1).getString("text").isNotBlank())
        return parts
    }

    /** 验证官方与第三方 Anthropic 兼容端点均单次直发 Base64 内联 JPEG，携带 `x-api-key` 与 `anthropic-version`，不发 `anthropic-beta` 或 `file_id`。 */
    @Test fun officialAndCompatibleAnthropicOnlySendOneInlineJpeg() = runBlocking {
        for (host in listOf("api.anthropic.com", "offline.invalid")) {
            val calls = AtomicInteger()
            val model = settings(ApiProtocol.ANTHROPIC, host)
            val api = client { chain ->
                calls.incrementAndGet()
                val req = chain.request()
                assertEquals(host, req.url.host)
                assertTrue(req.url.encodedPath.endsWith("/v1/messages"))
                assertNull(req.header("anthropic-beta"))
                assertNotNull(req.header("anthropic-version"))
                assertTrue(req.header("x-api-key") == "fixture")
                assertNull(req.header("x-dsh-auth-token"))
                val body = req.json()
                assertFalse(body.has("tools") || body.has("safety_check"))
                assertEquals("fixture-model", body.getString("model"))
                val image = body.parts(ApiProtocol.ANTHROPIC).getJSONObject(0)
                assertEquals("image", image.getString("type"))
                val source = image.getJSONObject("source")
                assertEquals("base64", source.getString("type"))
                assertEquals("image/jpeg", source.getString("media_type"))
                assertTrue(source.getString("data") == data)
                assertFalse(source.has("file_id"))
                req.reply(ApiProtocol.ANTHROPIC)
            }
            assertEquals("示例", CharacterCreationService.extractCharacterCardFromImage(api, model, jpeg)?.name)
            assertEquals(1, calls.get())
        }
    }

    /** 验证非 DeepSeek 的 OpenAI（`image_url` Data URI）与 Gemini（`inlineData`）端点均单次直发内联图片且保持在用户所选网关路由上。 */
    @Test fun openAiAndGeminiIncludeOneInlineImageAndStayOnTheSelectedRoute() = runBlocking {
        for (protocol in listOf(ApiProtocol.OPENAI, ApiProtocol.GEMINI)) {
            val calls = AtomicInteger()
            val api = client { chain ->
                calls.incrementAndGet()
                val req = chain.request()
                assertEquals("offline.invalid", req.url.host)
                assertFalse(req.url.encodedPath.endsWith("/files"))
                val part = req.json().parts(protocol).getJSONObject(0)
                if (protocol == ApiProtocol.OPENAI) {
                    assertTrue(req.header("Authorization") == "Bearer fixture")
                    assertTrue(part.getJSONObject("image_url").getString("url") == "data:image/jpeg;base64,$data")
                } else {
                    assertTrue(req.header("x-goog-api-key") == "fixture")
                    val image = part.getJSONObject("inlineData")
                    assertEquals("image/jpeg", image.getString("mimeType"))
                    assertTrue(image.getString("data") == data)
                }
                req.reply(protocol)
            }
            assertEquals("示例", CharacterCreationService.extractCharacterCardFromImage(api, settings(protocol), jpeg)?.name)
            assertEquals(1, calls.get())
        }
    }

    /** 构造 DeepSeek 账号模式配置夹具。 */
    private fun account() = settings(ApiProtocol.OPENAI).copy(
        authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "fixture-account",
    )

    /** 构造 RankAI 托管渠道配置夹具。 */
    private fun managed() = settings(ApiProtocol.ANTHROPIC).copy(
        authMode = AuthMode.RANKAI_FREE, rcUser = RankChordAccountUser("fixture"),
        rcAccessToken = "fixture-session", rcRankaiApiKey = "fixture-key",
    )

    /** 验证 DeepSeek 账号、RankAI 及 `api.deepseek.com` 各协议均严格执行“先 `/files` 上传拿 `file_id`、后消息引用”两步流，且鉴权头彼此隔离。 */
    @Test fun deepSeekAndRankAiUseTheirOwnFileReferenceWithoutPersistingTheImage() = runBlocking {
        for (model in listOf(account(), managed(), settings(ApiProtocol.ANTHROPIC, "api.deepseek.com"),
            settings(ApiProtocol.OPENAI, "api.deepseek.com"))) {
            val calls = AtomicInteger()
            val api = client { chain ->
                val req = chain.request()
                assertTrue(model.effectiveBaseUrl.startsWith("https://" + req.url.host))
                when (model.authMode) {
                    AuthMode.UNSELECTED -> error("No request is allowed before choosing a channel")
                    AuthMode.DEEPSEEK_ACCOUNT -> {
                        assertTrue(req.header("x-dsh-auth-token") == "fixture-account")
                        assertNull(req.header("x-api-key"))
                        assertNull(req.header("Authorization"))
                    }
                    AuthMode.RANKAI_FREE -> assertTrue(req.header("Authorization") == "Bearer fixture-key")
                    AuthMode.API_KEY -> if (model.apiProtocol == ApiProtocol.OPENAI) {
                        assertTrue(req.header("Authorization") == "Bearer fixture")
                    } else assertTrue(req.header("x-api-key") == "fixture")
                }
                if (calls.incrementAndGet() == 1) {
                    assertTrue(req.url.encodedPath.endsWith("/files"))
                    val buffer = Buffer().also { req.body!!.writeTo(it) }
                    val multipart = buffer.readByteArray().toString(Charsets.ISO_8859_1)
                    assertTrue(multipart.contains("image/jpeg"))
                    assertTrue(multipart.contains(jpeg.toString(Charsets.ISO_8859_1)))
                    req.respond("""{"id":"file-ref"}""", media = "application/json")
                } else {
                    val body = req.json()
                    assertFalse(body.toString().contains(data))
                    val part = body.parts(model.effectiveProtocol).getJSONObject(0)
                    val source = if (model.effectiveProtocol == ApiProtocol.ANTHROPIC) part.getJSONObject("source") else part
                    assertEquals("file-ref", source.getString("file_id"))
                    req.reply(model.effectiveProtocol)
                }
            }
            assertEquals("示例", CharacterCreationService.extractCharacterCardFromImage(api, model, jpeg)?.name)
            assertEquals(2, calls.get())
        }
    }

    /** 验证各渠道凭据缺失以及图片超出 `MAX_VISION_JPEG_BYTES`、空数组、非 JPEG 魔数或尾标记残缺时，在发起任何网络请求前即同步拦截（`calls == 0`）。 */
    @Test fun invalidJpegAndMissingAuthorizationStopBeforeAnyRequest() {
        val calls = AtomicInteger()
        val api = client { calls.incrementAndGet(); error("unexpected request") }
        for (model in listOf(account().copy(dshToken = ""), managed().copy(rcRankaiApiKey = ""),
            managed().copy(rcUser = null), settings(ApiProtocol.GEMINI).copy(apiKey = ""))) {
            assertThrows(AiStreamException::class.java) {
                runBlocking { CharacterCreationService.extractCharacterCardFromImage(api, model, jpeg) }
            }
        }
        val tooLarge = ByteArray(CharacterCreationService.MAX_VISION_JPEG_BYTES + 1)
        for (bytes in listOf(tooLarge, byteArrayOf(), byteArrayOf(1, 2, 3, 4, 5), jpeg.copyOf(jpeg.size - 1))) {
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { CharacterCreationService.extractCharacterCardFromImage(api, account(), bytes) }
            }
        }
        assertEquals(0, calls.get())
    }

    /** 验证所有渠道收到 HTTP 400 图片不支持/上传拒绝时立即终止，绝不剥离图片降级重试纯文本，也不在异常文案中泄露服务端私密报文。 */
    @Test fun deniedUploadOrUnsupportedImageNeverRetriesAsTextOrEchoesTheResponse() {
        for (model in listOf(managed(), account(), settings(ApiProtocol.ANTHROPIC),
            settings(ApiProtocol.OPENAI), settings(ApiProtocol.GEMINI))) {
            val calls = AtomicInteger()
            val api = client { chain ->
                calls.incrementAndGet()
                chain.request().respond("""{"error":{"message":"image unsupported private-fixture"}}""", 400, "application/json")
            }
            val err = assertThrows(AiStreamException::class.java) {
                runBlocking { CharacterCreationService.extractCharacterCardFromImage(api, model, jpeg) }
            }
            assertTrue(err.message.orEmpty().contains("400"))
            assertFalse(err.message.orEmpty().contains("private-fixture"))
            assertEquals(1, calls.get())
        }
    }

    /** 验证 `/files` 上传接口返回缺省、`null`、对象、空白 ID 或非法 JSON 时立即抛错，不会带着无效引用继续请求生成接口。 */
    @Test fun invalidUploadReferenceStopsBeforeMessageGeneration() {
        for (payload in listOf("{}", """{"id":null}""", """{"id":{}}""", """{"id":" "}""", "invalid")) {
            val calls = AtomicInteger()
            val api = client { chain ->
                calls.incrementAndGet()
                chain.request().respond(payload, media = "application/json")
            }
            assertThrows(AiStreamException::class.java) {
                runBlocking { CharacterCreationService.extractCharacterCardFromImage(api, account(), jpeg) }
            }
            assertEquals(1, calls.get())
        }
    }

    /** 验证 SSE 流内嵌 `event: error` 网关状态码（413/429/502）记入 `gatewayStatus`（`httpStatus == 0`），使压缩器暂停而非误判为请求体超限拆分。 */
    @Test fun sseStatusDoesNotTriggerHttpRejectionRetriesOrSplits() {
        for (status in listOf(413, 429, 502)) {
            val err = assertThrows(AiStreamException::class.java) {
                val source = "event: error\ndata: $status Gateway\n\n"
                AiStreamClient().parseAnthropicSse(source.byteInputStream(), false) {}
            }
            assertEquals(0, err.httpStatus)
            assertEquals(status, err.gatewayStatus)
            assertTrue(CompactionResponse.shouldPause(err))
            assertFalse(CompactionResponse.isSizeError(err))
        }
    }

    /** 验证缺少 `message_stop` 终止帧的截断流即使已输出完整的 JSON 对象文本也必须抛出不完整流异常，拒绝提交残缺识卡结果。 */
    @Test fun interruptedVisionDoesNotCommitEvenIfThePartialJsonParses() {
        val api = client { chain ->
            val partialCard = JSONObject.quote("""{"name":"不可提交"}""")
            chain.request().respond("""data: {"type":"content_block_start","content_block":{"type":"text","text":$partialCard}}""")
        }
        val err = assertThrows(AiStreamException::class.java) {
            runBlocking { CharacterCreationService.extractCharacterCardFromImage(api, settings(ApiProtocol.ANTHROPIC), jpeg) }
        }
        assertTrue(err.message.orEmpty().contains("完整"))
    }

    /** 验证在第一步 `/files` 上传途中取消协程会立即联动取消底层 OkHttp `Call`，且绝不继续触发第二步模型推理请求。 */
    @Test fun cancellationDuringUploadPreventsTheModelRequest() = runBlocking {
        val active = CompletableDeferred<Call>()
        val calls = AtomicInteger()
        val api = client { chain ->
            calls.incrementAndGet()
            val call = chain.call()
            active.complete(call)
            val deadline = System.nanoTime() + 5_000_000_000L
            while (!call.isCanceled() && System.nanoTime() < deadline) Thread.sleep(5)
            throw IOException("cancelled")
        }
        withTimeout(4_000) {
            val task = launch { CharacterCreationService.extractCharacterCardFromImage(api, account(), jpeg) }
            val upload = active.await()
            task.cancelAndJoin()
            assertTrue(upload.isCanceled())
            assertEquals(1, calls.get())
        }
    }

    /** 验证空错误事件、伪装 `[DONE]` 的错误事件及尾随 `[DONE]` 的畸形 JSON 错误事件均抛出通用异常、不发射 `Meta` 完成帧且不泄露原文。 */
    @Test fun terminalMarkerAndEmptyOrMalformedAnthropicErrorsNeverCompleteAReply() {
        val api = AiStreamClient()
        for (payload in listOf("event: error", "event: error\ndata:\n\n", "event: error\ndata: [DONE]\n\n",
            "event: error\ndata: {private-fixture\n\ndata: [DONE]\n\n")) {
            val events = mutableListOf<StreamEvent>()
            val err = assertThrows(AiStreamException::class.java) {
                api.parseAnthropicSse(payload.byteInputStream(), false) { events.add(it) }
            }
            assertFalse(events.any { it is StreamEvent.Meta })
            assertFalse(err.message.orEmpty().contains("private-fixture"))
            assertEquals(AiFailureKind.Generic, err.kind)
        }
    }

    /** 验证 CRLF 分隔且未正常换行的 `HTTP/1.1 502` SSE 错误流能正确提取 502 状态码并过滤后续代理私有负载文本。 */
    @Test fun gatewayStatusSurvivesAnUnterminatedErrorWithoutLeakingProxyDetails() {
        val api = client { chain ->
            chain.request().respond("event: error\r\ndata: HTTP/1.1 502 Gateway\r\ndata: private-fixture")
        }
        val err = assertThrows(AiStreamException::class.java) {
            runBlocking { CharacterCreationService.extractCharacterCardFromImage(api, settings(ApiProtocol.ANTHROPIC), jpeg) }
        }
        assertEquals(502, err.httpStatus)
        assertTrue(err.message.orEmpty().contains("502"))
        assertFalse(err.message.orEmpty().contains("private-fixture"))
    }
}
