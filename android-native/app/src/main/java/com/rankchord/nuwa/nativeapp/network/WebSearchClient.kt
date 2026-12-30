package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.data.WebSearchStore
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.SearchToolClient
import com.rankchord.nuwa.nativeapp.service.WEB_SEARCH_MAX_QUERY_LENGTH
import com.rankchord.nuwa.nativeapp.service.WEB_SEARCH_MAX_RESULTS
import com.rankchord.nuwa.nativeapp.service.WebSearchAccess
import com.rankchord.nuwa.nativeapp.service.WebSearchException
import com.rankchord.nuwa.nativeapp.service.WebSearchProblem
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.json.JSONObject
import java.io.IOException
import java.io.InterruptedIOException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

private const val TIMEOUT_MS = 15_000L
internal const val WEB_SEARCH_RESPONSE_LIMIT = 1_048_576L

/** Separate from the chat transport: no shared account headers, cookies, interceptors or fallback. */
class WebSearchClient internal constructor(
    private val access: (WebSearchProvider) -> WebSearchAccess,
    private val calls: Call.Factory,
) : SearchToolClient<WebSearchProvider> {
    constructor(store: WebSearchStore) : this(store::access, searchHttpClient)
    internal constructor(store: WebSearchStore, target: WebSearchStore.Selection) :
        this({ store.accessFor(target) }, searchHttpClient)

    override suspend fun search(provider: WebSearchProvider, query: String): List<WebSearchResultItem> =
        withContext(Dispatchers.IO) {
            val text = query.trim()
            if (text.isEmpty()) throw WebSearchException(WebSearchProblem.EMPTY_QUERY)
            if (text.length > WEB_SEARCH_MAX_QUERY_LENGTH) throw WebSearchException(WebSearchProblem.LONG_QUERY)
            if (!provider.isIndependent) throw WebSearchException(WebSearchProblem.SETUP)
            val config = access(provider)
            if (config.provider != provider) throw WebSearchException(WebSearchProblem.SETUP)
            currentCoroutineContext().ensureActive()
            val raw = try {
                val call = calls.newCall(config.request(text))
                withTimeoutOrNull(TIMEOUT_MS) { call.readResponse() }
                    ?: throw WebSearchException(WebSearchProblem.TIMEOUT)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                // Request construction and enqueue can also fail before a callback runs.
                throw e.asSearchError()
            }
            currentCoroutineContext().ensureActive()
            parseSearchResults(provider, raw, config.key, config.endpoint)
        }

    private fun WebSearchAccess.request(text: String): Request {
        val builder = Request.Builder().header("Accept", "application/json")
        if (provider == WebSearchProvider.BRAVE) {
            val url = "https://api.search.brave.com/res/v1/web/search".toHttpUrl().newBuilder()
                .addQueryParameter("q", text)
                .addQueryParameter("count", WEB_SEARCH_MAX_RESULTS.toString())
                .addQueryParameter("text_decorations", "false")
                .build()
            return builder.url(url).header("X-Subscription-Token", key).get().build()
        }
        val body = JSONObject().put("query", text)
        when (provider) {
            WebSearchProvider.DEEPSEEK -> {
                builder.url("https://api.deepseek.com/v1/tools/search")
                body.put("count", WEB_SEARCH_MAX_RESULTS)
            }
            WebSearchProvider.TAVILY -> {
                builder.url("https://api.tavily.com/search")
                body.put("max_results", WEB_SEARCH_MAX_RESULTS).put("search_depth", "basic")
            }
            WebSearchProvider.CUSTOM -> {
                builder.url(endpoint)
                body.put("max_results", WEB_SEARCH_MAX_RESULTS)
            }
            else -> throw WebSearchException(WebSearchProblem.SETUP)
        }
        if (key.isNotEmpty()) builder.header("Authorization", "Bearer $key")
        return builder.post(body.toString().toRequestBody("application/json".toMediaType())).build()
    }

    // Keep the cancellation handler active through body reads, including a stalled or compressed stream.
    private suspend fun Call.readResponse(): String = suspendCancellableCoroutine { continuation ->
        continuation.invokeOnCancellation { cancel() }
        enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                continuation.resumeWithException(e.asSearchError())
            }

            override fun onResponse(call: Call, response: Response) {
                try {
                    val text = response.use {
                        if (!it.isSuccessful) throw statusError(it.code)
                        val body = it.body ?: throw WebSearchException(WebSearchProblem.INVALID_RESPONSE)
                        val source = body.source()
                        if (body.contentLength() > WEB_SEARCH_RESPONSE_LIMIT || source.request(WEB_SEARCH_RESPONSE_LIMIT + 1)) {
                            throw WebSearchException(WebSearchProblem.TOO_LARGE)
                        }
                        source.buffer.readUtf8()
                    }
                    continuation.resume(text)
                } catch (e: Exception) {
                    continuation.resumeWithException(e.asSearchError())
                }
            }
        })
    }
}

private fun Exception.asSearchError(): WebSearchException = when (this) {
    is WebSearchException -> this
    is InterruptedIOException -> WebSearchException(WebSearchProblem.TIMEOUT)
    else -> WebSearchException(WebSearchProblem.NETWORK)
}

private fun statusError(code: Int) = WebSearchException(
    when (code) {
        in 300..399 -> WebSearchProblem.REDIRECT
        401, 403 -> WebSearchProblem.AUTH
        402, 429 -> WebSearchProblem.QUOTA
        408, 504 -> WebSearchProblem.TIMEOUT
        else -> WebSearchProblem.SERVICE
    },
)

internal val searchHttpClient: OkHttpClient by lazy {
    OkHttpClient.Builder()
        .followRedirects(false)
        .followSslRedirects(false)
        .retryOnConnectionFailure(false)
        .callTimeout(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        .writeTimeout(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        // Reject HTTP errors before OkHttp can follow up on e.g. 503 + Retry-After: 0.
        .addNetworkInterceptor { chain ->
            val response = chain.proceed(chain.request())
            if (!response.isSuccessful) {
                response.close()
                throw statusError(response.code)
            }
            response
        }
        .build()
}
