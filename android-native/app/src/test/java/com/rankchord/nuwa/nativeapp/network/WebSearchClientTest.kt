package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.service.WebSearchAccess
import com.rankchord.nuwa.nativeapp.service.WebSearchException
import com.rankchord.nuwa.nativeapp.service.WebSearchProblem
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.BRAVE
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.CUSTOM
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.DEEPSEEK
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.NATIVE
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.TAVILY
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.net.SocketTimeoutException

/** Local interceptors and a pending fake Call. No external request or paid API is used. */
class WebSearchClientTest {
    private val query = "甲🌿 +&? / test"
    private val token = "private-search-token"
    private val endpoint = "https://search.example.test/v2/find?region=cn"
    private val match = """{"url":"https://example.test/result","title":"Found","summary":"DS","snippet":"fallback","content":"TV","description":"BR"}"""
    private val response = """{"results":[$match]}"""

    private fun offline(
        key: String = token,
        send: (Request) -> Response,
    ) = WebSearchClient(
        { provider -> WebSearchAccess(provider, if (provider == CUSTOM) endpoint else "", key) },
        searchHttpClient.newBuilder().addInterceptor { send(it.request()) }.build(),
    )

    private fun Request.reply(code: Int = 200, body: ResponseBody = response.toResponseBody()): Response =
        Response.Builder().request(this).protocol(Protocol.HTTP_1_1).code(code)
            .message("sensitive $token").body(body).build()

    private fun Request.json() = JSONObject(Buffer().also { body!!.writeTo(it) }.readUtf8())

    @Test fun postProvidersOnlySendTheAuthorizedFieldsAndReadTheirOwnResults() = runBlocking {
        for ((provider, url, snippet) in listOf(
            Triple(DEEPSEEK, "https://api.deepseek.com/v1/tools/search", "DS"),
            Triple(TAVILY, "https://api.tavily.com/search", "TV"),
            Triple(CUSTOM, endpoint, "fallback"),
        )) {
            val sent = mutableListOf<Request>()
            val results = offline { sent += it; it.reply() }.search(provider, " \n$query\t")
            assertEquals(snippet, results.single().snippet)
            assertEquals("example.test", results.single().siteName)
            val request = sent.single()
            assertEquals(url, request.url.toString())
            assertEquals("POST", request.method)
            assertEquals("Bearer $token", request.header("Authorization"))
            assertNull(request.header("X-Subscription-Token"))
            assertNull(request.header("Cookie"))
            val body = request.json()
            assertEquals(query, body.getString("query"))
            assertEquals(5, body.getInt(if (provider == DEEPSEEK) "count" else "max_results"))
            assertEquals(if (provider == TAVILY) 3 else 2, body.length())
            if (provider == TAVILY) assertEquals("basic", body.getString("search_depth"))
            assertFalse(body.toString().contains(token))
        }
    }

    @Test fun braveEncodesTheWholeQueryOnceAndUsesOnlyItsOwnHeader() = runBlocking {
        val sent = mutableListOf<Request>()
        val result = offline {
            sent += it
            it.reply(body = """{"web":$response}""".toResponseBody())
        }.search(BRAVE, query)
        val request = sent.single()
        assertEquals("GET", request.method)
        assertEquals("api.search.brave.com", request.url.host)
        assertEquals("/res/v1/web/search", request.url.encodedPath)
        assertEquals(query, request.url.queryParameter("q"))
        assertEquals("5", request.url.queryParameter("count"))
        assertEquals("false", request.url.queryParameter("text_decorations"))
        assertEquals(3, request.url.querySize)
        assertNull(request.body)
        assertEquals(token, request.header("X-Subscription-Token"))
        assertNull(request.header("Authorization"))
        assertFalse(request.url.toString().contains(token))
        assertEquals("BR", result.single().snippet)
    }

    @Test fun anonymousCustomEndpointOmitsAuthorizationAndAcceptsBraveShape() = runBlocking {
        val sent = mutableListOf<Request>()
        val result = offline(key = "") {
            sent += it
            it.reply(body = """{"web":{"results":[{"url":"https://example.test","description":"summary"}]}}""".toResponseBody())
        }.search(CUSTOM, query)
        assertNull(sent.single().header("Authorization"))
        assertEquals("summary", result.single().snippet)
    }

    @Test fun queryBudgetAndNativeSelectionAreCheckedBeforeOpeningCredentials() = runBlocking {
        var unlocked = 0
        val client = WebSearchClient({ unlocked++; error("unexpected access") }, searchHttpClient)
        for ((provider, text, problem) in listOf(
            Triple(DEEPSEEK, "\n\t ", WebSearchProblem.EMPTY_QUERY),
            Triple(DEEPSEEK, "🌿".repeat(200) + "1", WebSearchProblem.LONG_QUERY),
            Triple(NATIVE, "question", WebSearchProblem.SETUP),
        )) {
            val failure = runCatching { client.search(provider, text) }.exceptionOrNull() as WebSearchException
            assertEquals(problem, failure.problem)
        }
        assertEquals(0, unlocked)
        val sent = mutableListOf<Request>()
        offline { sent += it; it.reply() }.search(TAVILY, " \n" + "🌿".repeat(200) + "\t")
        assertEquals("🌿".repeat(200), sent.single().json().getString("query"))
    }

    @Test fun disabledRedirectsAndRetriesAndErrorsNeverExposeCredentialsOrUpstreamText() = runBlocking {
        assertFalse(searchHttpClient.followRedirects)
        assertFalse(searchHttpClient.followSslRedirects)
        assertFalse(searchHttpClient.retryOnConnectionFailure)
        assertEquals(15_000, searchHttpClient.callTimeoutMillis)
        for ((status, problem) in mapOf(
            302 to WebSearchProblem.REDIRECT,
            401 to WebSearchProblem.AUTH,
            429 to WebSearchProblem.QUOTA,
            503 to WebSearchProblem.SERVICE,
            504 to WebSearchProblem.TIMEOUT,
            200 to WebSearchProblem.INVALID_RESPONSE,
        )) {
            var sent = 0
            val client = offline {
                sent++
                it.reply(status, "$token $endpoint $query".toResponseBody())
            }
            val error = runCatching { client.search(CUSTOM, query) }.exceptionOrNull() as WebSearchException
            assertEquals(1, sent)
            assertEquals(problem, error.problem)
            assertSafe(error)
        }
        for (failure in listOf(IOException(token), SocketTimeoutException(token))) {
            val client = offline { throw failure }
            val error = runCatching { client.search(BRAVE, query) }.exceptionOrNull() as WebSearchException
            assertEquals(
                if (failure is SocketTimeoutException) WebSearchProblem.TIMEOUT else WebSearchProblem.NETWORK,
                error.problem,
            )
            assertSafe(error)
        }
    }

    private fun assertSafe(error: WebSearchException) {
        assertNull(error.cause)
        val exposed = error.toString() + AppLocale.entries.joinToString { error.userMessage(it) }
        for (sensitive in listOf(token, endpoint, query)) assertFalse(exposed.contains(sensitive))
    }

    @Test fun synchronousDispatchFailuresCannotLeakKeyOrAddress() = runBlocking {
        val client = WebSearchClient(
            { WebSearchAccess(it, endpoint, token) },
            Call.Factory { throw IllegalArgumentException("$token $endpoint $query") },
        )
        val error = runCatching { client.search(CUSTOM, query) }.exceptionOrNull() as WebSearchException
        assertEquals(WebSearchProblem.NETWORK, error.problem)
        assertSafe(error)
    }

    @Test fun networkGuardRejectsRetryableStatusesBeforeFollowUps() {
        // Run the production network guard around a synthetic response without opening a socket.
        val guard = searchHttpClient.networkInterceptors.single()
        for (status in listOf(302, 408, 421, 503)) {
            val client = searchHttpClient.newBuilder().addInterceptor(guard).addInterceptor {
                it.request().reply(status).newBuilder()
                    .header("Retry-After", "0")
                    .header("Location", "https://untrusted.example.test/")
                    .build()
            }.build()
            val request = Request.Builder().url(endpoint).build()
            val error = assertThrows(WebSearchException::class.java) { client.newCall(request).execute().close() }
            assertSafe(error)
        }
    }

    @Test fun oversizedResponsesAreRejectedEvenWithUnknownOrIncorrectLength() = runBlocking {
        val bytes = ByteArray((WEB_SEARCH_RESPONSE_LIMIT + 1).toInt()) { 0x20 }
        for (advertised in listOf(-1L, 12L, bytes.size.toLong())) {
            val body = object : ResponseBody() {
                private val data = Buffer().write(bytes)
                override fun contentType() = null
                override fun contentLength() = advertised
                override fun source() = data
            }
            val client = offline { it.reply(body = body) }
            val error = runCatching { client.search(CUSTOM, query) }.exceptionOrNull() as WebSearchException
            assertEquals(WebSearchProblem.TOO_LARGE, error.problem)
        }
    }

    @Test fun cancellationStopsTheInFlightCallWithoutRetryOrFallback() = runBlocking {
        val pending = CompletableDeferred<Call>()
        val factory = Call.Factory { request ->
            object : Call by searchHttpClient.newCall(request) {
                override fun enqueue(responseCallback: Callback) {
                    pending.complete(this)
                }
            }
        }
        val client = WebSearchClient({ WebSearchAccess(it, "", token) }, factory)
        withTimeout(5_000) {
            val operation = launch { client.search(DEEPSEEK, query) }
            val call = pending.await()
            operation.cancelAndJoin()
            assertTrue(operation.isCancelled)
            assertTrue(call.isCanceled())
        }
    }

    @Test fun resultsFilterUnsafeUrlsDuplicateSourcesAndEchoedKeysAndRespectUnicodeBudgets() {
        val rows = JSONArray()
        fun add(url: String, title: String = "title", snippet: String = "snippet") {
            rows.put(JSONObject().put("url", url).put("title", title).put("snippet", snippet))
        }
        listOf(
            "file:///etc/test", "javascript:alert(1)", "https:bad", "https:///bad",
            "https://me:secret@example.test/a", "https://example.test/\nmalformed",
            "https://example.test/" + "a".repeat(2048), "https://example.test/\u202Egpj.exe",
            "https://example.test/malformed\uD83C",
        ).forEach { add(it) }
        add("https://example.test/$token")
        add("https://example.test/debug", "echo: $token")
        add("https://example.test/debug2", snippet = token)
        val address = "https://private.search.test/find?custom=value"
        add("https://example.test/config", snippet = "detected URL $address")
        add(address, title = "accidental endpoint echo")
        add("https://Example.test:443/a#hello", "A".repeat(159) + "🌿", "B".repeat(599) + "🌿")
        add("https://example.test/a#duplicate")
        add("http://example.test/second", " ", "  one\n\u0000   two  ")
        repeat(8) { add("https://example.test/$it") }
        val result = parseSearchResults(CUSTOM, JSONObject().put("results", rows).toString(), token, address)
        assertEquals(5, result.size)
        assertEquals("https://Example.test:443/a#hello", result[0].url)
        assertEquals("A".repeat(159), result[0].title)
        assertEquals("B".repeat(599), result[0].snippet)
        assertEquals("example.test", result[1].title)
        assertEquals("one two", result[1].snippet)
        assertEquals("https://example.test/2", result.last().url)
        assertFalse(result.toString().contains(token))
        assertFalse(result.toString().contains(address))
    }

    @Test fun noResultsAndUnsupportedResponseShapesDoNotInventSources() {
        for ((raw, problem) in listOf(
            """{"results":[]}""" to WebSearchProblem.NO_RESULTS,
            """{"results":[null,{"url":"data:text/html,foo"}]}""" to WebSearchProblem.NO_RESULTS,
            """{"results":"not an array"}""" to WebSearchProblem.INVALID_RESPONSE,
            """{"error":{"message":"$token"}}""" to WebSearchProblem.INVALID_RESPONSE,
        )) {
            val failure = assertThrows(WebSearchException::class.java) { parseSearchResults(CUSTOM, raw) }
            assertEquals(problem, failure.problem)
            assertSafe(failure)
        }
    }
}
