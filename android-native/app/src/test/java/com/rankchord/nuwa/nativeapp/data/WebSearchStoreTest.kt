package com.rankchord.nuwa.nativeapp.data

import android.content.SharedPreferences
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.service.WebSearchAccess
import com.rankchord.nuwa.nativeapp.service.WebSearchException
import com.rankchord.nuwa.nativeapp.service.WebSearchProblem
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.BRAVE
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.CUSTOM
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.DEEPSEEK
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.NATIVE
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider.TAVILY
import org.junit.Assert.*
import org.junit.Test
import java.lang.reflect.Proxy

class WebSearchStoreTest {
    private val file = PreferenceFile()
    private val secrets = mutableMapOf<String, String>()
    private val endpoint = "https://search.example.test/api"
    private var encryptionAvailable = true
    private var unlocks = 0

    // Opaque receipts for JVM tests. The device test exercises the real Android Keystore.
    private fun reopen() = WebSearchStore(
        file.prefs,
        encrypt = { plain ->
            if (!encryptionAvailable) null else ("receipt-" + secrets.size).also { secrets[it] = plain }
        },
        decrypt = { value ->
            unlocks++
            (secrets[value] ?: value) to (value !in secrets)
        },
    )

    @Test fun changedEndpointKeyOrReselectionCannotRedirectAnAlreadyPreparedQuestion() {
        val store = reopen()
        store.save(CUSTOM, endpoint, "test-1")
        val prepared = store.selection.value
        assertEquals(endpoint, store.accessFor(prepared).endpoint)
        store.save(CUSTOM, "$endpoint/other", "test-2")
        assertEquals(WebSearchProblem.CHANGED,
            assertThrows(WebSearchException::class.java) { store.accessFor(prepared) }.problem)
        val second = store.selection.value
        store.select(NATIVE)
        store.select(CUSTOM)
        assertThrows(WebSearchException::class.java) { store.accessFor(second) }
        val third = store.selection.value
        store.save(CUSTOM, "$endpoint/other", "test-3")
        assertThrows(WebSearchException::class.java) { store.accessFor(third) }
        assertEquals("test-3", store.accessFor(store.selection.value).key)
    }

    @Test fun selectionPersistsButOpeningAnUnconfiguredChoiceDoesNotActivateIt() {
        val store = reopen()
        assertEquals(NATIVE, store.selected.value)
        assertTrue(store.isConfigured(NATIVE))
        assertFalse(store.isConfigured(TAVILY))
        assertEquals(NATIVE, WebSearchProvider.fromId("unknown"))
        store.requestSetup(TAVILY)
        assertEquals(TAVILY, store.takeSetup())
        assertEquals(NATIVE, store.takeSetup())
        assertThrows(WebSearchException::class.java) { store.select(TAVILY) }
        store.save(DEEPSEEK, "", "key-ds")
        assertTrue(store.isConfigured(DEEPSEEK))
        assertEquals(0, unlocks)
        assertEquals(DEEPSEEK, reopen().selected.value)
        store.select(NATIVE)
        assertEquals(NATIVE, reopen().selected.value)
        assertEquals("key-ds", reopen().access(DEEPSEEK).key)
    }

    @Test fun recordsAreBoundToEachProviderAndKeysDoNotTravelToOtherAddresses() {
        val store = reopen()
        store.save(DEEPSEEK, "", "key-ds")
        store.save(TAVILY, "", "key-tv")
        store.save(BRAVE, "", "key-br")
        store.save(CUSTOM, endpoint, "key-custom")
        assertEquals(CUSTOM, store.selected.value)
        val stored = file.data.values.joinToString()
        for (text in listOf("key-ds", "key-tv", "key-br", "key-custom", endpoint)) assertFalse(text in stored)
        store.save(TAVILY, "", " ")
        assertEquals("key-tv", store.access(TAVILY).key)
        assertEquals("key-ds", store.access(DEEPSEEK).key)
        assertEquals("key-br", store.access(BRAVE).key)
        store.save(CUSTOM, endpoint, "")
        assertEquals("key-custom", store.access(CUSTOM).key)
        assertTrue(store.setup(CUSTOM).hasKey)
        store.save(CUSTOM, "$endpoint/other", "")
        assertEquals("", store.access(CUSTOM).key)
        assertFalse(store.setup(CUSTOM).hasKey)
        store.save(CUSTOM, endpoint, "key-new")
        store.save(CUSTOM, "https://other.example.test/api", "")
        assertEquals("", store.access(CUSTOM).key)
    }

    @Test fun foreignOrUnreadableRecordsNeverActAsAnonymousOrOtherProviders() {
        val store = reopen()
        store.save(DEEPSEEK, "", "key-ds")
        store.save(BRAVE, "", "key-br")
        file.data["search.access.deepseek"] = file.data.getValue("search.access.brave")
        assertEquals(
            WebSearchProblem.UNREADABLE,
            assertThrows(WebSearchException::class.java) { store.access(DEEPSEEK) }.problem,
        )
        file.data["search.access.custom"] = """{"provider":"custom","endpoint":"$endpoint","key":"plaintext"}"""
        assertThrows(WebSearchException::class.java) { store.access(CUSTOM) }
        assertThrows(WebSearchException::class.java) { store.save(CUSTOM, endpoint, "") }
        store.forget(CUSTOM)
        assertFalse(store.isConfigured(CUSTOM))
        store.save(DEEPSEEK, "", "replacement")
        assertEquals("replacement", store.access(DEEPSEEK).key)
    }

    @Test fun blankKeysHeaderInjectionAndAmbiguousOrInsecureEndpointsAreRejected() {
        for (key in listOf("", "   ", "a b", "a\nb", "a\r\nInjected: value", "a".repeat(4097))) {
            assertThrows(WebSearchException::class.java) { WebSearchAccess(TAVILY, "", key) }
        }
        for (url in listOf(
            "http://search.example.test", "https:///example.test", "https:search.example.test",
            "https://user@search.example.test/", "https://@search.example.test/", "https://host/path#section",
            "https://search.example.test\\@other.test/", "https://search.example.test/\tfoo", "file:///test",
        )) {
            val error = assertThrows(WebSearchException::class.java) { WebSearchAccess(CUSTOM, url, "") }
            assertEquals(WebSearchProblem.INVALID_ENDPOINT, error.problem)
        }
        assertThrows(WebSearchException::class.java) { WebSearchAccess(BRAVE, endpoint, "key") }
    }

    @Test fun failureToEncryptOrCommitRestoresSelectionAndOnlyTheTouchedValues() {
        val store = reopen()
        store.save(DEEPSEEK, "", "key-ds")
        val snapshot = file.data.toMap()
        encryptionAvailable = false
        assertThrows(WebSearchException::class.java) { store.save(BRAVE, "", "key-br") }
        assertEquals(snapshot, file.data)
        encryptionAvailable = true
        file.failNext = true
        assertThrows(WebSearchException::class.java) { store.save(BRAVE, "", "key-br") }
        assertEquals(snapshot, file.data)
        assertEquals(DEEPSEEK, store.selected.value)
        file.failNext = true
        assertFalse(store.clearAll())
        assertEquals(snapshot, file.data)
        assertEquals("key-ds", store.access(DEEPSEEK).key)
    }

    @Test fun accountUpdatesAndSearchDeletionDoNotEraseOrMirrorEachOthersCredentials() {
        val general = PreferenceFile()
        val account = AccountPreferences(general.prefs, file.prefs) { "opaque-chat-credential" }
        val store = reopen()
        store.save(DEEPSEEK, "", "key-ds")
        store.save(TAVILY, "", "key-tv")
        val settings = AppSettings(authMode = AuthMode.API_KEY, apiKey = "chat-key")
        assertTrue(account.save(settings, general.prefs.edit(), emptySet()))
        assertEquals("key-tv", store.access(TAVILY).key)
        assertEquals("key-ds", store.access(DEEPSEEK).key)
        val next = general.prefs.edit()
        assertTrue(account.save(settings.copy(apiModel = "updated-model"), next, emptySet()))
        next.apply()
        assertFalse(general.data.keys.any { it.startsWith("search.") })
        val accountOnly = file.data.filterKeys { !it.startsWith("search.") }
        assertEquals("opaque-chat-credential", accountOnly["nuwa_api_key"])
        store.forget(DEEPSEEK)
        assertEquals(TAVILY, store.selected.value)
        assertFalse(store.isConfigured(DEEPSEEK))
        store.forget(TAVILY)
        assertEquals(NATIVE, store.selected.value)
        store.save(CUSTOM, endpoint, "key-custom")
        assertTrue(store.clearAll())
        assertEquals(NATIVE, reopen().selected.value)
        assertEquals(accountOnly, file.data)
    }

    /** commit() deliberately changes the in-memory view even when the simulated disk write fails. */
    private class PreferenceFile {
        val data = mutableMapOf<String, Any>()
        var failNext = false
        val prefs = proxy<SharedPreferences> { _, method, args ->
            when (method) {
                "getString" -> data[args[0] as String] as? String ?: args[1]
                "getAll" -> data.toMap()
                "contains" -> (args[0] as String) in data
                "edit" -> editor()
                else -> error("Unexpected preferences call $method")
            }
        }

        private fun editor(): SharedPreferences.Editor {
            val changes = mutableMapOf<String, Any?>()
            return proxy { subject, method, args ->
                when {
                    method.startsWith("put") -> subject.also { changes[args[0] as String] = args[1] }
                    method == "remove" -> subject.also { changes[args[0] as String] = null }
                    method == "commit" || method == "apply" -> {
                        changes.forEach { (key, value) -> if (value == null) data.remove(key) else data[key] = value }
                        (!failNext).also { failNext = false }
                    }
                    else -> error("Unexpected preferences edit $method")
                }
            }
        }

        private inline fun <reified T> proxy(crossinline call: (Any, String, Array<out Any?>) -> Any?): T =
            Proxy.newProxyInstance(T::class.java.classLoader, arrayOf(T::class.java)) { subject, method, args ->
                call(subject, method.name, args.orEmpty())
            } as T
    }
}
