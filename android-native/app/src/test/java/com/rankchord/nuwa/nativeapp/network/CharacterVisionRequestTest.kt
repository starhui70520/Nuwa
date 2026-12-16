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

/** Synthetic marker bytes exercise transport only. No real image, external request or saved file. */
class CharacterVisionRequestTest {
    private val jpeg = byteArrayOf(-1, -40, -1, -32, 0, 2, -1, -39)
    private val data = Base64.getEncoder().encodeToString(jpeg)

    private fun settings(protocol: ApiProtocol, host: String = "offline.invalid") = AppSettings(
        authMode = AuthMode.API_KEY,
        apiProtocol = protocol, apiBaseUrl = "https://$host", apiModel = "fixture-model", apiKey = "fixture",
    )

    private fun client(handler: (Interceptor.Chain) -> Response) = AiStreamClient(null) {
        OkHttpClient.Builder().addInterceptor { handler(it) }.build()
    }

    private fun Request.respond(payload: String, code: Int = 200, media: String = "text/event-stream") =
        Response.Builder().request(this).protocol(Protocol.HTTP_1_1).code(code).message("fixture")
            .header("Content-Type", media).body(payload.toResponseBody()).build()

    private fun Request.json() = JSONObject(Buffer().also { body!!.writeTo(it) }.readUtf8())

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

    private fun account() = settings(ApiProtocol.OPENAI).copy(
        authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "fixture-account",
    )

    private fun managed() = settings(ApiProtocol.ANTHROPIC).copy(
        authMode = AuthMode.RANKAI_FREE, rcUser = RankChordAccountUser("fixture"),
        rcAccessToken = "fixture-session", rcRankaiApiKey = "fixture-key",
    )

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

    @Test fun sseStatusDoesNotTriggerHttpRejectionRetriesOrSplits() {
        for (status in listOf(413, 429, 502)) {
            val err = assertThrows(AiStreamException::class.java) {
                val source = "event: error\ndata: $status Gateway\n\n"
                AiStreamClient().parseAnthropicSse(source.byteInputStream(), false) {}
            }
            assertEquals(0, err.httpStatus)
            assertEquals(status, err.gatewayStatus)
            assertFalse(CompactionResponse().shouldRetry(err, 0))
            assertFalse(CompactionResponse.isSizeError(err))
        }
    }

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
