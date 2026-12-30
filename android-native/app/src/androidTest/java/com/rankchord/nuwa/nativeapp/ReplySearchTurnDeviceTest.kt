package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.os.SystemClock
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.HistoryCleanup
import com.rankchord.nuwa.nativeapp.data.HistoryStorage
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.WebSearchClient
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/** End to end through the production chat store, Keystore, HTTP encoding, SSE and SQLite.
 * Both clients terminate at application interceptors. No socket, paid quota or user account. */
@RunWith(AndroidJUnit4::class)
class ReplySearchTurnDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application
    private val sid = UUID.randomUUID().toString()
    private val keeper = CharacterCard(name = "Keeper", persona = "persona_private_194")
    private val modelBodies = CopyOnWriteArrayList<String>()
    private val queries = CopyOnWriteArrayList<String>()
    private val rejectedRoutes = CopyOnWriteArrayList<Pair<AuthMode, String>>()
    private lateinit var vm: ChatViewModel

    private fun await(label: String, condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 20_000
        while (!condition()) {
            check(SystemClock.elapsedRealtime() < deadline) { "Timed out at $label" }
            SystemClock.sleep(40)
        }
    }

    private val modelHttp = OkHttpClient.Builder().addInterceptor { chain ->
        val req = chain.request()
        val body = Buffer().also { req.body!!.writeTo(it) }.readUtf8()
        val unavailable = when {
            req.header("Authorization") == "Bearer offline-rank-194" -> AuthMode.RANKAI_FREE
            req.header("x-dsh-auth-token") == "offline-account-194" -> AuthMode.DEEPSEEK_ACCOUNT
            else -> null
        }
        if (unavailable != null) {
            rejectedRoutes += unavailable to body
            return@addInterceptor Response.Builder().request(req).code(503).protocol(Protocol.HTTP_1_1)
                .message("unavailable").body("""{"error":{"message":"busy"}}""".toResponseBody()).build()
        }
        if (req.url.host != "chat.invalid" || req.header("Authorization") != "Bearer offline-chat-194")
            throw java.io.IOException("wrong chat route")
        modelBodies.add(body)
        val finish = if (modelBodies.size == 1) "length" else "stop"
        val frames = """data: {"choices":[{"delta":{"content":"The south gate opens at nine. [1]"},"finish_reason":"$finish"}]}

data: [DONE]

"""
        Response.Builder().request(req).code(200).protocol(Protocol.HTTP_1_1).message("fixture")
            .header("Content-Type", "text/event-stream").body(frames.toResponseBody()).build()
    }.build()

    private val searchHttp = OkHttpClient.Builder().addInterceptor { chain ->
        val req = chain.request()
        val body = Buffer().also { req.body!!.writeTo(it) }.readUtf8()
        if (req.url.toString() != "https://search.invalid/find" ||
            req.header("Authorization") != "Bearer offline-search-194") throw java.io.IOException("wrong search route")
        val request = JSONObject(body)
        if (request.length() != 2 || request.optInt("max_results") != 5) throw java.io.IOException("unintended metadata")
        val q = request.getString("query")
        queries.add(q)
        if (q == "stop me") {
            while (!chain.call().isCanceled()) SystemClock.sleep(20)
            throw java.io.IOException("stopped")
        }
        val data = """{"results":[{"url":"https://example.org/south","title":"Gate schedule","snippet":"ref_private_419"}]}"""
        Response.Builder().request(req).code(if (q == "deny") 429 else 200).protocol(Protocol.HTTP_1_1)
            .message("fixture").header("Content-Type", "application/json").body(data.toResponseBody()).build()
    }.build()

    private fun launch(models: ViewModelStore, role: Boolean, fallback: Boolean) {
        val store = HistoryStorage.get(app)
        val chat = ChatSession(id = sid, title = "Storage fixture").appendBranch(null, listOf(
            ChatMessage(id = "q", role = "user", content = "history_private_109"),
            ChatMessage(id = "a", role = "assistant", content = "wrong_name_197", stopReason = "stop"),
        ))
        runBlocking {
            store.persistence.runSerializedMutation {
                store.db.saveSession(chat, updateSearchIndex = false)
                if (role) {
                    store.knowledgeDb.upsertCharacter(keeper)
                    store.knowledgeDb.saveSessionBinding(SessionCreationBinding(
                        sid, SessionRoleMode.CHARACTER_CHAT, characterId = keeper.id))
                }
            }
        }
        val factory = object : ViewModelProvider.Factory {
            @Suppress("UNCHECKED_CAST")
            override fun <T : ViewModel> create(modelClass: Class<T>): T = ChatViewModel(app,
                chatClient = AiStreamClient(store.attachments) { modelHttp },
                searchClient = WebSearchClient({ vm.webSearchStore.access(it) }, searchHttp)) as T
        }
        runner.runOnMainSync { vm = ViewModelProvider(models, factory)[ChatViewModel::class.java] }
        await("history") { vm.uiState.value.historyLoaded }
        vm.webSearchStore.save(WebSearchProvider.CUSTOM, "https://search.invalid/find", "offline-search-194")
        runner.runOnMainSync {
            vm.updateSettings { it.copy(
                authMode = AuthMode.API_KEY, apiKey = "offline-chat-194",
                autoUseOtherQuotas = fallback,
                rcUser = if (fallback) RankChordAccountUser("offline-194") else null,
                rcAccessToken = if (fallback) "offline-session-194" else "",
                rcRankaiApiKey = if (fallback) "offline-rank-194" else "",
                dshToken = if (fallback) "offline-account-194" else "",
                apiProtocol = ApiProtocol.OPENAI, apiBaseUrl = "https://chat.invalid/v1", apiModel = "demo",
                searchEnabled = true, thinkingEnabled = false, autoGenerateTitle = false, includeTimeContext = false,
            ) }
            vm.selectSession(sid)
        }
        await("ready") { vm.uiState.value.activeTimeline?.messages?.lastOrNull()?.id == "a" &&
            vm.uiState.value.settings.hasActiveCredential && (!role || vm.isCharacterSession(sid)) }
    }

    private fun send(text: String) {
        val previous = vm.uiState.value.activeSession!!.messages.size
        runner.runOnMainSync { vm.updateComposerText(text); vm.sendCurrentDraft() }
        await("message accepted") { vm.uiState.value.activeSession!!.messages.size == previous + 2 }
        if (text != "stop me") await("reply complete") { !vm.uiState.value.isGenerating }
    }

    private fun exercise(role: Boolean, fallback: Boolean = false) {
        val offline = app.packageName == "com.rankchord.nuwa.scalelab" &&
            app.checkSelfPermission(android.Manifest.permission.INTERNET) == android.content.pm.PackageManager.PERMISSION_DENIED
        assumeTrue(offline || !fallback && app.packageName == "com.rankchord.nuwa.replylab")
        val store = HistoryStorage.get(app)
        val prefs = SettingsPrefs(app)
        val previous = prefs.load()
        check(!previous.hasActiveCredential && !previous.isRankChordSignedIn &&
            previous.dshToken.isEmpty() && previous.apiKey.isEmpty())
        val models = ViewModelStore()
        fun latest() = vm.uiState.value.activeSession!!.visibleMessages().last()
        try {
            launch(models, role, fallback)
            runner.runOnMainSync {
                assertNull(vm.searchGrant.value)
                // Even a previously-on built-in switch must not activate the separate service.
                vm.toggleSearch()
                assertNotNull(vm.searchGrant.value)
                val draft = checkNotNull(vm.beginReplyEdit(sid, latest()))
                assertTrue(vm.saveReplyEdit(draft, "right_name_278"))
                assertTrue(vm.saveFixedMemory(sid, "pin_private_731"))
            }
            assertTrue(modelBodies.isEmpty() && queries.isEmpty())
            await("correction on disk") { store.db.loadSession(sid)?.visibleMessages()?.lastOrNull()?.replyEdit?.original == "wrong_name_197" }
            send("  south gate hours  ")
            assertEquals(listOf("south gate hours"), queries.toList())
            assertEquals(ReplyStatus.DONE, latest().status)
            assertEquals(1, modelBodies.size)
            val request = modelBodies.single()
            if (fallback) {
                assertEquals(listOf(AuthMode.RANKAI_FREE, AuthMode.DEEPSEEK_ACCOUNT), rejectedRoutes.map { it.first })
                for ((_, body) in rejectedRoutes) {
                    assertEquals(1, Regex("ref_private_419").findAll(body).count())
                    assertTrue("right_name_278" in body)
                    assertFalse("wrong_name_197" in body || "offline-search-194" in body || JSONObject(body).has("tools"))
                }
                assertEquals(AuthMode.RANKAI_FREE, vm.uiState.value.settings.authMode)
                assertNull(latest().billingSource)
            }
            for (part in listOf("history_private_109", "right_name_278", "pin_private_731", "ref_private_419"))
                assertTrue("model missing $part", part in request)
            if (role) assertTrue(request.contains("persona_private_194"))
            assertFalse(request.contains("wrong_name_197") || request.contains("offline-search-194") ||
                request.contains("search.invalid") || JSONObject(request).has("tools"))
            assertEquals("https://example.org/south", latest().allSearchResults.single().url)
            assertTrue(ReplyPresentation.build(latest()).answer.contains("[citation:1]"))
            val successful = latest().id
            await("source on disk") {
                store.db.loadSession(sid)?.visibleMessages()?.lastOrNull()?.allSearchResults?.size == 1
            }

            assertTrue(latest().canContinueReply)
            runner.runOnMainSync { vm.continueReply(successful) }
            await("continue without another lookup") { !vm.uiState.value.isGenerating && modelBodies.size == 2 }
            assertEquals(listOf("south gate hours"), queries.toList())
            assertEquals(successful, latest().id)
            assertEquals(1, latest().allSearchResults.size)
            assertEquals(1, Regex("ref_private_419").findAll(modelBodies.last()).count())
            val rejectedCount = rejectedRoutes.size

            send("deny")
            assertEquals(ReplyStatus.ERROR, latest().status)
            assertEquals(rejectedCount, rejectedRoutes.size)
            assertFalse(latest().errorMessage.isNullOrBlank())
            assertEquals(2, modelBodies.size)
            runner.runOnMainSync { vm.toggleSearch(); vm.regenerateReply(latest().id) }
            await("offline retry") { !vm.uiState.value.isGenerating && modelBodies.size == 3 }
            assertEquals(ReplyStatus.DONE, latest().status)
            assertFalse(modelBodies.last().contains("ref_private_419"))
            assertEquals(listOf("south gate hours", "deny"), queries.toList())

            runner.runOnMainSync { vm.toggleSearch() }
            send("stop me")
            await("searching") { queries.lastOrNull() == "stop me" }
            runner.runOnMainSync { vm.stopGenerating() }
            await("stop propagated") { searchHttp.dispatcher.runningCallsCount() == 0 }
            assertEquals(ReplyStatus.STOPPED, latest().status)
            assertEquals(3, modelBodies.size)
            assertTrue(vm.uiState.value.activeSession!!.messages.any { it.id == successful })
            // Changing only the URL cannot transfer a chat's existing grant to that server.
            val oldGrant = vm.searchGrant.value
            assertTrue(vm.hasSearchGrant(vm.webSearchStore.selection.value, oldGrant))
            vm.webSearchStore.save(WebSearchProvider.CUSTOM, "https://different.invalid/find", "")
            assertFalse(vm.hasSearchGrant(vm.webSearchStore.selection.value, oldGrant))
            runner.runOnMainSync { vm.newChat() }
            assertNull(vm.searchGrant.value)
        } finally {
            if (::vm.isInitialized) {
                runner.runOnMainSync { vm.stopGenerating(); models.clear() }
                vm.webSearchStore.clearAll()
            }
            prefs.save(previous, sync = true, clear = AuthMode.entries.toSet())
            runBlocking {
                store.persistence.runSerializedMutation {
                    store.db.deleteSession(sid)
                    store.persistence.markDeleted(setOf(sid))
                    HistoryCleanup.recover(store.db, store.knowledgeDb, store.attachments, store.searchIndex)
                    if (role) store.knowledgeDb.deleteCharacter(keeper.id)
                }
            }
        }
    }

    @Test fun ordinary() = exercise(false)
    @Test fun character() = exercise(true)
    @Test fun ordinarySearchSurvivesTwoQuotaSwitches() = exercise(false, fallback = true)
    @Test fun characterSearchSurvivesTwoQuotaSwitches() = exercise(true, fallback = true)
}
