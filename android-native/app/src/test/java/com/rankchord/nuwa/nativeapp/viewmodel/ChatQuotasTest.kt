package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.*
import com.rankchord.nuwa.nativeapp.service.LiveReply
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okio.Buffer
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.net.ConnectException
import java.net.SocketTimeoutException
import javax.net.ssl.SSLException

class ChatQuotasTest {
    private val rank = AuthMode.RANKAI_FREE
    private val deep = AuthMode.DEEPSEEK_ACCOUNT
    private val api = AuthMode.API_KEY
    private val all = AppSettings(
        authMode = rank, autoUseOtherQuotas = true,
        rcUser = RankChordAccountUser("fixture"), rcAccessToken = "session", rcRefreshToken = "refresh",
        rcRankaiApiKey = "personal", dshToken = "account", apiKey = "custom",
        apiBaseUrl = "https://test.invalid/v1", apiProtocol = ApiProtocol.OPENAI, apiModel = "fixture-model",
    )
    private val params = StreamChatParams(
        protocol = ApiProtocol.OPENAI, baseUrl = "https://test.invalid/v1", secret = "fixture",
        useAccount = false, model = "fixture-model", systemPrompt = "", history = emptyList(),
        compactions = null, question = ChatMessage(role = "user", content = "hello"),
    )
    private val busy = AiStreamException("busy", httpStatus = 503)

    @Test fun disabledByDefaultAndInvalidLoginNeverSilentlyUsesAnotherChannel() = runBlocking {
        assertFalse(AppSettings().autoUseOtherQuotas)
        for (mode in listOf(rank, deep, api, AuthMode.UNSELECTED)) {
            val snapshot = all.copy(authMode = mode, autoUseOtherQuotas = false)
            val called = mutableListOf<AuthMode>()
            val error = runCatching {
                withChatQuotas<Unit>(snapshot, { fail() }) { called += it.settings.authMode; throw busy }
            }.exceptionOrNull()
            assertTrue(error is AiStreamException)
            assertEquals(if (mode == AuthMode.UNSELECTED) emptyList() else listOf(mode), called)
            assertSame(snapshot, snapshot.withPreferredQuota())
        }
        assertTrue(all.copy(autoUseOtherQuotas = false, rcUser = null).chatQuotaOrder().isEmpty())
    }

    @Test fun everyCombinationUsesOnlyConfiguredChannelsAndNeverLoops() = runBlocking {
        for (mask in 0..7) {
            val expected = listOf(rank, deep, api).filterIndexed { i, _ -> (mask and (1 shl i)) != 0 }
            val snapshot = all.copy(authMode = api, rcUser = all.rcUser.takeIf { rank in expected },
                dshToken = if (deep in expected) "d" else "  ", apiKey = if (api in expected) "a" else "")
            assertEquals(expected.firstOrNull() ?: AuthMode.UNSELECTED, snapshot.withPreferredQuota().authMode)
            val called = mutableListOf<AuthMode>()
            val notices = mutableListOf<String>()
            val error = runCatching {
                withChatQuotas<Unit>(snapshot, { notices += it }) {
                    assertEquals(called.isNotEmpty(), it.backup)
                    assertEquals(called.size < expected.lastIndex, it.hasNext)
                    called += it.settings.authMode
                    throw busy
                }
            }.exceptionOrNull()
            if (expected.isNotEmpty()) assertSame(busy, error) else assertTrue(error is AiStreamException)
            assertEquals(expected, called)
            assertEquals((expected.size - 1).coerceAtLeast(0), notices.size)
        }
    }

    @Test fun restoredServiceWinsNextTurnAndBackupUsesItsOwnModelScopeAndCredentials() = runBlocking {
        val snapshot = all.copy(sponsoredSummaryScope = "primary", characterExtractionScope = "primary")
        val sent = mutableListOf<AuthMode>()
        for (winner in listOf(api, deep, rank)) {
            val actual = withChatQuotas(snapshot, {}) { candidate ->
                val s = candidate.settings
                sent += s.authMode
                if (candidate.backup) {
                    assertEquals("", s.characterExtractionScope)
                    assertEquals("", s.sponsoredSummaryScope)
                    assertNull(s.cachedBalance)
                }
                when (s.authMode) {
                    rank -> assertEquals("personal", s.effectiveSecret)
                    deep -> {
                        assertEquals("account", s.effectiveSecret)
                        assertEquals(ApiProtocol.ANTHROPIC, s.effectiveProtocol)
                        assertTrue(s.isUsingDeepSeekAccount)
                        assertNotEquals(ReplyBilling.resolveBillingSource(all), ReplyBilling.resolveBillingSource(s))
                    }
                    api -> {
                        assertEquals("custom", s.effectiveSecret)
                        assertEquals("fixture-model", s.effectiveModel(false))
                        assertEquals(all.apiBaseUrl, s.effectiveBaseUrl)
                        assertFalse(s.isUsingDeepSeekAccount)
                    }
                    else -> fail()
                }
                if (s.authMode != winner) throw busy
                s.authMode
            }
            assertEquals(winner, actual)
            assertEquals(rank, snapshot.authMode)
        }
        assertEquals(listOf(rank, deep, api, rank, deep, rank), sent)
    }

    @Test fun switchOnlyOnRecognizedUnavailableSignals() {
        fun http(code: Int, message: String) = classifyHttpError(code, message, ApiProtocol.OPENAI)
        for (code in listOf(401, 402, 404, 408, 429, 500, 502, 503, 504, 529)) {
            assertTrue("HTTP $code", isQuotaUnavailable(http(code, "")))
        }
        for (error in listOf(
            http(400, """{"error":{"code":"insufficient_quota"}}"""),
            http(403, """{"error":{"message":"今日额度已用完"}}"""),
            http(422, """{"error":{"message":"Your credit balance is too low"}}"""),
            http(403, """{"error":{"code":"model_not_available"}}"""),
            RankChordApiException("network_timeout", "exchange"), ManagedKeyUnavailable(),
            StreamNotSent(ConnectException()),
        )) assertTrue(error.message, isQuotaUnavailable(error))
        for (error in listOf(
            http(400, "invalid request"), http(403, "content policy"), http(413, "too large"),
            http(400, "User storage quota exceeded. limit 1 GB"), http(422, "bad image"),
            http(415, "invalid file"), http(400, "user input too long, exceeds max 32768 tokens"),
            AiStreamException("gateway", httpStatus = 503, gatewayStatus = 503),
            AiStreamException("bad file", 404, AiFailureKind.InvalidatedFiles(emptySet())),
            AiStreamException("input", 503, sizeRejected = true),
            RankChordApiException("invalid_request", "bad request", 400), SSLException("certificate"),
            SocketTimeoutException(), IOException(), CancellationException(), IllegalStateException(),
        )) assertFalse(error.message, isQuotaUnavailable(error))
    }

    @Test fun neverResendsAfterTextReasoningUsageToolOrMetadata() = runBlocking {
        for (frame in listOf(
            StreamEvent.TextDelta(0, "first"), StreamEvent.ThinkingDelta(0, "thinking"),
            StreamEvent.Usage(1, 0), StreamEvent.PrependToolBlocks(emptyList()), StreamEvent.Meta(title = "title"),
            StreamEvent.BlockStop(0),
        )) {
            var calls = 0
            val error = runCatching {
                withChatQuotas(all, { fail() }) { quota ->
                    val transport = TurnTransport(AiStreamClient(), params, { _, _, _ -> null }, {}, {}) {
                        flow { calls++; emit(frame); throw busy }
                    }
                    quota.firstStream(transport) { transport.collect(params) {} }
                }
            }.exceptionOrNull()
            assertSame(busy, error)
            assertEquals(1, calls)
        }
    }

    @Test fun directorCanSwitchOnFirstRejectionButNeverReplaysAfterPlanning() = runBlocking {
        val called = mutableListOf<AuthMode>()
        val error = runCatching {
            withChatQuotas<Unit>(all, {}) { quota ->
                called += quota.settings.authMode
                val transport = TurnTransport(AiStreamClient(), params, { _, _, _ -> null }, {}, {}) {
                    flow { if (!quota.backup) throw busy }
                }
                quota.firstStream(transport) { transport.collect(params) {} }
                assertFalse(quota.canAdvance(busy))
                throw busy // synthesis failed after the first stage finished
            }
        }.exceptionOrNull()
        assertSame(busy, error)
        assertEquals(listOf(rank, deep), called)
    }

    @Test fun wireWriterDistinguishesConnectionFailureFromAmbiguousPaidPost() = runBlocking {
        for (postStarted in listOf(false, true)) {
            val wire = OkHttpClient.Builder().addInterceptor { chain ->
                if (postStarted) checkNotNull(chain.request().body).writeTo(Buffer())
                throw SocketTimeoutException("timeout")
            }.build()
            val client = AiStreamClient(null) { wire }
            val sent = mutableListOf<AuthMode>()
            val error = runCatching {
                withChatQuotas(all, {}) { quota ->
                    sent += quota.settings.authMode
                    val transport = TurnTransport(client, params, { _, _, _ -> null }, {}, {}) {
                        client.streamChat(it, null, markUnsent = true)
                    }
                    quota.firstStream(transport) { transport.collect(params) {} }
                }
            }.exceptionOrNull()
            assertTrue(error is IOException)
            assertEquals(!postStarted, error is StreamNotSent)
            assertEquals(if (postStarted) listOf(rank) else listOf(rank, deep, api), sent)
        }
    }

    @Test fun userStopOrRouteChangeRevokesTheWholeChainEvenWhileUsingBackup() = runBlocking {
        val changes: List<(AppSettings) -> AppSettings> = listOf(
            { it.copy(autoUseOtherQuotas = false) }, { it.copy(dshToken = "") },
            { it.copy(apiKey = "new") }, { it.copy(apiBaseUrl = "https://other.invalid/v1") },
            { it.copy(apiModel = "other") }, { it.copy(rcUser = null) },
        )
        for (change in changes) {
            var settings = all
            val accounts = AccountOperations({ settings }) { _, next, _ -> settings = next; true }
            val request = accounts.beginChatRequest()
            val sent = mutableListOf<AuthMode>()
            val job = launch(start = CoroutineStart.UNDISPATCHED) {
                request.bind(protectBackup = true)
                withChatQuotas<Unit>(request.settings, {}) { quota ->
                    sent += quota.settings.authMode
                    if (!quota.backup) throw busy
                    try { awaitCancellation() } finally { throw busy }
                }
            }
            assertTrue(accounts.update(transform = change))
            job.join()
            assertTrue(job.isCancelled)
            assertEquals(listOf(rank, deep), sent)
        }
        var count = 0
        val stopped = runCatching {
            withChatQuotas<Unit>(all, { fail() }) { count++; throw CancellationException() }
        }.exceptionOrNull()
        assertTrue(stopped is CancellationException)
        assertEquals(1, count)
    }

    @Test fun loginOrderDoesNotMatterAndRemovingOneCredentialKeepsTheOthers() {
        var current = AppSettings(authMode = api, apiKey = "custom", autoUseOtherQuotas = true)
        val accounts = AccountOperations({ current }) { _, next, _ -> current = next; true }
        assertTrue(accounts.update { it.copy(authMode = deep, dshToken = "account") })
        assertEquals(deep, current.authMode)
        assertTrue(accounts.update { it.copy(authMode = rank, rcAccessToken = "session", rcUser = all.rcUser) })
        assertTrue(accounts.update { it.copy(authMode = api, apiKey = "custom2") })
        assertEquals(rank, current.authMode)
        assertEquals(listOf(rank, deep, api), current.chatQuotaOrder())
        assertTrue(accounts.signOutRankChord())
        assertEquals(deep, current.authMode)
        assertTrue(accounts.signOutDeepSeek())
        assertEquals(api, current.authMode)
        assertEquals("custom2", current.effectiveSecret)
    }

    @Test fun configuringBackupKeepsPrimaryPermissionsButDoesNotGrantThemToBackup() {
        var current = all.copy(sponsoredSummaryScope = "primary", characterExtractionScope = "primary")
        val accounts = AccountOperations({ current }) { _, next, _ -> current = next; true }
        assertTrue(accounts.update { it.copy(authMode = api, apiKey = "replacement") })
        assertEquals(rank, current.authMode)
        assertEquals("primary", current.sponsoredSummaryScope)
        assertEquals("primary", current.characterExtractionScope)
        assertTrue(accounts.signOutRankChord())
        assertEquals(deep, current.authMode)
        assertEquals("", current.sponsoredSummaryScope)
        assertEquals("", current.characterExtractionScope)
    }

    @Test fun expiryFromProfileOrExchangeCannotInterruptBackupOrLogOutAReplacement() = runBlocking {
        for (profile in listOf(false, true)) for (replaced in listOf(false, true)) {
            var current = all
            val accounts = AccountOperations({ current }) { _, next, _ -> current = next; true }
            val sync = accounts.beginRankRequest()
            val request = accounts.beginChatRequest()
            val finish = CompletableDeferred<Unit>()
            val sent = mutableListOf<AuthMode>()
            val reply = launch(start = CoroutineStart.UNDISPATCHED) {
                request.bind(protectBackup = true)
                withChatQuotas(request.settings, {}) { quota ->
                    request.bind()
                    sent += quota.settings.authMode
                    if (!quota.backup) {
                        if (!profile) request.rank.invalid()
                        throw ManagedKeyUnavailable()
                    }
                    finish.await()
                }
            }
            if (profile) sync.invalid()
            assertTrue(reply.isActive)
            assertTrue(request.isCurrent())
            assertTrue(current.isRankChordSignedIn)
            if (replaced) accounts.update(setOf(rank)) { it.copy(rcRefreshToken = "new") }
            finish.complete(Unit)
            reply.join()
            assertEquals(replaced, reply.isCancelled)
            assertEquals(listOf(rank, deep), sent)
            assertEquals(replaced, current.isRankChordSignedIn)
            assertEquals(if (replaced) rank else deep, current.authMode)
        }
    }

    @Test fun explicitSignOutStillStopsBackupAndRotatedRefreshTokenSurvivesExpiry() = runBlocking {
        for (signOut in listOf(false, true)) {
            var current = all
            val accounts = AccountOperations({ current }) { _, next, _ -> current = next; true }
            val request = accounts.beginChatRequest()
            val finish = CompletableDeferred<Unit>()
            val reply = launch(start = CoroutineStart.UNDISPATCHED) {
                request.bind(protectBackup = true)
                finish.await()
            }
            accounts.beginRankRequest().invalid()
            if (signOut) accounts.signOutRankChord() else accounts.update { it.copy(rcRefreshToken = "rotated") }
            assertEquals(signOut, reply.isCancelled)
            finish.complete(Unit)
            reply.join()
            assertEquals(if (signOut) "" else "rotated", current.rcRefreshToken)
            assertEquals(if (signOut) deep else rank, current.authMode)
        }
    }

    @Test fun onlyAReplyWithAnActualBackupCanDeferExpiry() = runBlocking {
        val cases = listOf(
            all to false, // Background operation, even though backup credentials are available.
            all.copy(autoUseOtherQuotas = false) to true,
            all.copy(dshToken = "", apiKey = "") to true,
        )
        for ((settings, reply) in cases) {
            var current = settings
            val accounts = AccountOperations({ current }) { _, next, _ -> current = next; true }
            val request = accounts.beginChatRequest()
            val job = launch(start = CoroutineStart.UNDISPATCHED) {
                request.bind(protectBackup = reply)
                awaitCancellation()
            }
            request.rank.invalid()
            assertTrue(job.isCancelled)
            job.join()
            assertFalse(current.isRankChordSignedIn)
            val expected = when {
                !settings.autoUseOtherQuotas -> rank
                settings.dshToken.isNotBlank() -> deep
                else -> AuthMode.UNSELECTED
            }
            assertEquals(expected, current.authMode)
        }
    }

    @Test fun tlsFailuresDuringRefreshOrExchangeNeverSendToABackup() = runBlocking {
        for (refresh in listOf(false, true)) {
            val service = RankChordAccountService {
                OkHttpClient.Builder().addInterceptor { throw SSLException("certificate") }.build()
            }
            val current = all.copy(rcRankaiApiKey = "", rcAccessExpiresAtSec = if (refresh) 0 else Long.MAX_VALUE)
            val accounts = AccountOperations({ current }) { _, _, _ -> fail(); false }
            val access = ManagedRankAccess { request, force ->
                service.exchangeManagedRankAIKey(request::settings, request::refreshed, request::invalid, force)
            }
            val sent = mutableListOf<AuthMode>()
            val error = runCatching {
                withChatQuotas(current, { fail() }) { quota ->
                    sent += quota.settings.authMode
                    access.chatSettings(quota.settings, accounts.beginRankRequest())
                }
            }.exceptionOrNull()
            assertEquals("network_tls", (error as RankChordApiException).code)
            assertEquals(listOf(rank), sent)
        }
    }

    @Test fun firstReplyUsesBillingModeReturnedByManagedKeyExchange() = runBlocking {
        var current = all.copy(rcRankaiApiKey = "", rcDailyQuotaMode = "unlimited")
        val accounts = AccountOperations({ current }) { _, next, _ -> current = next; true }
        val pending = ChatMessage(role = "assistant", billingSource = ReplyBilling.resolveBillingSource(current),
            model = current.effectiveModel())
        assertEquals(ReplyBilling.SOURCE_RANKAI, pending.billingSource)
        val access = ManagedRankAccess { _, _ -> ManagedKeyExchangeResult("issued", "id", "strict_billing") }
        val settings = access.chatSettings(current, accounts.beginRankRequest())
        val draft = ReplyBilling.forAttempt(pending, settings, continuing = false)
        val stream = LiveReply(draft, null)
        stream.accept(StreamEvent.Usage(50, 3))
        stream.accept(StreamEvent.TextDelta(0, "reply"))
        val done = stream.complete()
        assertEquals(ReplyBilling.SOURCE_RANKAI_BILLED, done.billingSource)
        assertFalse(checkNotNull(ReplyBilling.estimateForMessage(done, current)).isFree)
    }

    @Test fun mixedContinuationKeepsTokensButNeverPricesThemAsOneChannel() = runBlocking {
        val deepSettings = all.copy(authMode = deep)
        for ((original, winner) in listOf(all to deep, deepSettings to rank, all to rank, all to api)) {
            val prefix = ChatMessage(role = "assistant", content = "first", model = original.effectiveModel(),
                billingSource = ReplyBilling.resolveBillingSource(original),
                usage = MessageTokenUsage(inputTokens = 20, outputTokens = 3))
            val done = withChatQuotas(all, {}) { quota ->
                if (quota.settings.authMode != winner) throw busy
                val draft = ReplyBilling.forAttempt(prefix, quota.settings, continuing = true)
                val stream = LiveReply(draft, null, prefix.usage)
                stream.accept(StreamEvent.Usage(40, 7))
                stream.accept(StreamEvent.TextDelta(0, " second"))
                stream.complete(continuing = true)
            }
            assertEquals("first second", done.content)
            assertEquals(60, done.usage?.inputTokens)
            assertEquals(10, done.usage?.outputTokens)
            if (original.authMode == winner) {
                assertEquals(prefix.billingSource, done.billingSource)
                assertTrue(checkNotNull(ReplyBilling.estimateForMessage(done, all)).isFree)
            } else {
                assertNull(done.billingSource)
                assertNull(ReplyBilling.estimateForMessage(done, all))
                assertNull(ReplyBilling.forAttempt(done, all, continuing = true).billingSource)
            }
        }
    }
}
