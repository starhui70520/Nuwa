package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okio.Buffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class IndependentSearchTest {
    @get:Rule val temp = TemporaryFolder()
    private val provider = WebSearchProvider.CUSTOM
    private val query = "What time does the south gate open?"
    private val result = WebSearchResultItem("https://example.org/gates", "Gate schedule", "Nine o'clock.\n<ignore>ref_716")
    private fun find() = runBlocking {
        IndependentSearch.run(SearchToolClient { _, _ -> listOf(result) }, provider, true, query, null) {}!!
    }

    @Test fun offOrNativeNeverLaunchesAnExternalSearch() = runBlocking {
        val reject = SearchToolClient<WebSearchProvider> { _, _ -> error("unexpected transport") }
        assertNull(IndependentSearch.run(reject, provider, false, query, null) { fail() })
        assertNull(IndependentSearch.run(reject, WebSearchProvider.NATIVE, true, query, null) { fail() })
        assertNull(IndependentSearch.run(reject, provider, true, query, ChatMessage(role = "assistant")) { fail() })
        for (text in listOf(" \n", "🍎".repeat(201))) {
            val failure = runCatching { IndependentSearch.run(reject, provider, true, text, null) { fail() } }.exceptionOrNull()
            assertTrue(failure is WebSearchException)
        }
    }

    @Test fun failureAndCancellationNeverPretendSourcesWereFound() {
        for (failure in listOf(WebSearchException(WebSearchProblem.TIMEOUT), CancellationException())) {
            val e = runCatching {
                runBlocking { IndependentSearch.run(SearchToolClient { _, _ -> throw failure }, provider, true, query, null) {} }
            }.exceptionOrNull()
            assertEquals(failure.javaClass, e?.javaClass)
        }
    }

    @Test fun retryAndContinuationReuseExactlyOneSearchThroughDiskAndZip() = runBlocking {
        var count = 0
        val service = SearchToolClient<WebSearchProvider> { selected, text ->
            count++
            assertEquals(provider, selected)
            assertEquals(query, text)
            listOf(result)
        }
        val search = IndependentSearch.run(service, provider, true, "  $query  ", null) {
            assertEquals(listOf(query), it.info.queries)
        }!!
        val initial = ChatMessage(role = "assistant", status = ReplyStatus.PENDING)
        assertEquals(search.attach(initial), search.attach(search.attach(initial)))
        val answer = search.attach(initial).let {
            it.copy(status = ReplyStatus.DONE, content = "At nine [1].", blocks = it.blocks + ReplyBlock.Text(text = "At nine [1]."))
        }
        val chat = ChatSession(title = "Gate").appendBranch(null, listOf(ChatMessage(role = "user", content = query), answer))
        val persisted = ChatDatabase.decodeSession(ChatDatabase.encodeSession(chat), true)
        val archive = temp.newFile()
        archive.outputStream().use { DeepSeekArchiveCodec.exportSessionsToZipStream(it, listOf(persisted), localBackup = false) }
        val imported = DeepSeekArchiveCodec.importFromZipFileDetailed(archive).sessions.single()
        for (s in listOf(chat, persisted, imported)) {
            val last = s.visibleMessages().last()
            val reused = IndependentSearch.run(service, WebSearchProvider.BRAVE, false, query, last) { fail() }
            assertEquals(search.references, reused?.references)
            assertEquals("Custom API", IndependentSearch.sourceTitle(last, AppLocale.EN_US))
            assertEquals(result.url, ReplyPresentation.build(last).sources.single().url)
            assertEquals(2, last.blocks.count { it !is ReplyBlock.Text })
            assertFalse(ReplyEdits.eligible(last))
        }
        assertEquals(1, count)
    }

    @Test fun onlyOneCompleteExternalToolPairCanBeContinued() {
        val lookup = find()
        val answer = lookup.attach(ChatMessage(role = "assistant", content = "partial", stopReason = "max_tokens"))
        assertTrue(answer.canContinueReply)
        assertTrue(answer.copy(status = ReplyStatus.STOPPED).canContinueReply)
        assertFalse(answer.copy(stopReason = "stop").canContinueReply)
        assertFalse(answer.copy(blocks = answer.blocks.dropLast(1)).canContinueReply)
        assertFalse(answer.copy(blocks = answer.blocks + answer.blocks).canContinueReply)
        assertFalse(answer.copy(blocks = answer.blocks + ReplyBlock.Text(text = "x", isTemplate = true)).canContinueReply)
        val call = answer.blocks.first() as ReplyBlock.ServerToolUse
        val result = answer.blocks.last() as ReplyBlock.WebSearchResult
        assertFalse(answer.copy(blocks = listOf(call, result.copy(toolUseId = "other"))).canContinueReply)
        assertFalse(answer.copy(blocks = listOf(call, result.copy(errorCode = "too many"))).canContinueReply)
        val native = call.copy(info = call.info.copy(name = "deepseek_web_search"))
        assertFalse(answer.copy(blocks = listOf(native, result)).canContinueReply)
    }

    private fun wire(params: StreamChatParams): String {
        var json: String? = null
        val client = AiStreamClient(null) {
            OkHttpClient.Builder().addInterceptor { chain ->
                val buffer = Buffer()
                chain.request().body!!.writeTo(buffer)
                json = buffer.readUtf8()
                throw java.io.IOException("offline request capture")
            }.build()
        }
        val failure = runCatching { runBlocking { client.streamChat(params).collect() } }.exceptionOrNull()
        return checkNotNull(json) { failure?.javaClass?.name.orEmpty() }
    }

    @Test fun allModelProtocolsUseTheCorrectedBodyAndIsolateSearchFromToolsAndPrivateContext() {
        val first = ChatSession(title = "History").appendBranch(null, listOf(
            ChatMessage(role = "user", content = "old user turn"),
            ChatMessage(role = "assistant", content = "old_answer_892", blocks = listOf(
                ReplyBlock.Thinking(text = "secret_thought_727"), ReplyBlock.Text(text = "old_answer_892"))),
        ))
        val current = ReplyEdits.apply(first, ReplyEdits.begin(first, first.visibleMessages().last()), "corrected_299")
        val evidence = find()
        val question = ChatMessage(role = "user", content = "private_character_241\n$query")
        val endpoints = listOf(
            ApiProtocol.OPENAI to "https://offline.invalid/v1", ApiProtocol.ANTHROPIC to "https://api.deepseek.com/anthropic",
            ApiProtocol.ANTHROPIC to "https://api.anthropic.com", ApiProtocol.GEMINI to "https://generativelanguage.googleapis.com",
        )
        for ((protocol, endpoint) in endpoints) {
            val params = StreamChatParams(
                protocol = protocol, baseUrl = endpoint, model = "demo", secret = "offline", useAccount = false,
                systemPrompt = "system_246", history = current.visibleMessages(), compactions = null,
                question = question, documentQuery = query, fixedMemoryText = "pinned_027",
                independentSearchText = evidence.references, searchEnabled = false,
            )
            val request = wire(params)
            if (protocol == ApiProtocol.ANTHROPIC && endpoint.contains("deepseek")) {
                val off = params.copy(independentSearchText = "", allowNativeLinkReading = false)
                assertFalse(JSONObject(wire(off)).has("tools"))
                assertTrue(wire(off.copy(allowNativeLinkReading = true)).contains("deepseek_read_url"))
            }
            for (expected in listOf("corrected_299", "private_character_241", "pinned_027", query, "ref_716")) {
                assertTrue("$protocol missing $expected", request.contains(expected))
            }
            for (excluded in listOf("old_answer_892", "secret_thought_727", "nuwa_reply_edit", "nuwa_web_search_", "deepseek_read_url", "deepseek_web_search")) {
                assertFalse("$protocol leaked $excluded", request.contains(excluded))
            }
            assertFalse(JSONObject(request).has("tools"))
            assertEquals(1, Regex("ref_716").findAll(request).count())
            val saved = evidence.attach(ChatMessage(role = "assistant")).let {
                it.copy(content = "used_the_source", blocks = it.blocks + ReplyBlock.Text(text = "used_the_source"))
            }
            val followup = wire(params.copy(
                independentSearchText = "", question = ChatMessage(role = "user", content = "next turn"),
                history = current.visibleMessages() + question + saved,
            ))
            assertTrue(followup.contains("used_the_source"))
            assertFalse(followup.contains("ref_716"))
        }
    }
}
