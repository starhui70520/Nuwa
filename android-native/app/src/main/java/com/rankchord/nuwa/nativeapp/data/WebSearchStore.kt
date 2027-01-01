package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import android.content.SharedPreferences
import com.rankchord.nuwa.nativeapp.service.WebSearchAccess
import com.rankchord.nuwa.nativeapp.service.WebSearchException
import com.rankchord.nuwa.nativeapp.service.WebSearchProblem
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicReference

// UI can inspect an endpoint and whether a key is stored, never the original key.
internal class WebSearchSetup(val endpoint: String = "", val hasKey: Boolean = false)

/**
 * The app already excludes nuwa_native_secrets_v2 from Android backup and device transfer.
 * Only search.* fields are ours. Each encrypted record binds one provider, address and key.
 * Read and write credentials on the IO dispatcher. A selection or existence check needs no decryption.
 */
class WebSearchStore internal constructor(
    private val vault: SharedPreferences,
    private val encrypt: (String) -> String? = NuwaSecretVault::encrypt,
    private val decrypt: (String) -> Pair<String, Boolean> = NuwaSecretVault::decrypt,
) {
    constructor(context: Context) : this(
        context.applicationContext.getSharedPreferences("nuwa_native_secrets_v2", Context.MODE_PRIVATE),
    )

    private val current = MutableStateFlow(WebSearchProvider.fromId(vault.getString(SELECTION, null)))
    val selected: StateFlow<WebSearchProvider> = current.asStateFlow()
    // Identity changes even when a user edits the URL/key of the already selected provider.
    // The token contains no secret and cannot authorize a different destination.
    internal class Selection(val provider: WebSearchProvider)
    private val active = MutableStateFlow(Selection(current.value))
    internal val selection = active.asStateFlow()

    private val requestedSetup = AtomicReference<WebSearchProvider?>()

    internal fun requestSetup(provider: WebSearchProvider?) = requestedSetup.set(provider)
    internal fun takeSetup(): WebSearchProvider = requestedSetup.getAndSet(null) ?: selected.value

    fun isConfigured(provider: WebSearchProvider): Boolean =
        !provider.isIndependent || !vault.getString(provider.field, null).isNullOrBlank()

    internal fun setup(provider: WebSearchProvider): WebSearchSetup {
        if (!provider.isIndependent || !isConfigured(provider)) return WebSearchSetup()
        val access = access(provider)
        return WebSearchSetup(access.endpoint, access.key.isNotEmpty())
    }

    @Synchronized
    internal fun accessFor(request: Selection): WebSearchAccess {
        if (request !== active.value) throw WebSearchException(WebSearchProblem.CHANGED)
        return access(request.provider)
    }

    internal fun access(provider: WebSearchProvider): WebSearchAccess {
        if (!provider.isIndependent) throw WebSearchException(WebSearchProblem.SETUP)
        val encrypted = vault.getString(provider.field, null) ?: throw WebSearchException(WebSearchProblem.SETUP)
        return try {
            val (plain, legacy) = decrypt(encrypted)
            // Search has never supported plaintext credentials, including legacy chat credentials.
            if (legacy) throw WebSearchException(WebSearchProblem.UNREADABLE)
            val record = JSONObject(plain)
            if (record.opt("provider") != provider.id) {
                throw WebSearchException(WebSearchProblem.UNREADABLE)
            }
            WebSearchAccess(provider, record.get("endpoint") as String, record.get("key") as String)
        } catch (_: Exception) {
            throw WebSearchException(WebSearchProblem.UNREADABLE)
        }
    }

    /** Blank means keep the saved key only when both the provider and the exact address match. */
    @Synchronized
    internal fun save(provider: WebSearchProvider, endpoint: String, apiKey: String) {
        if (!provider.isIndependent) return select(provider)
        val target = if (provider == WebSearchProvider.CUSTOM) endpoint.trim() else ""
        var key = apiKey.trim()
        if (key.isEmpty() && isConfigured(provider)) {
            val previous = access(provider)
            if (previous.endpoint == target) key = previous.key
        }
        val checked = WebSearchAccess(provider, target, key)
        val record = JSONObject()
            .put("provider", provider.id)
            .put("endpoint", checked.endpoint)
            .put("key", checked.key)
        val encoded = encrypt(record.toString())?.takeIf { it.isNotBlank() }
            ?: throw WebSearchException(WebSearchProblem.STORAGE)
        commit(mapOf(provider.field to encoded, SELECTION to provider.id))
    }

    @Synchronized
    internal fun select(provider: WebSearchProvider) {
        if (provider.isIndependent) access(provider)
        commit(mapOf(SELECTION to provider.id))
    }

    @Synchronized
    internal fun forget(provider: WebSearchProvider) {
        if (!provider.isIndependent) return
        val updates = mutableMapOf<String, String?>(provider.field to null)
        if (provider == current.value) updates[SELECTION] = null
        commit(updates)
    }

    @Synchronized
    fun clearAll(): Boolean {
        requestedSetup.set(null)
        val fields = WebSearchProvider.entries.filter { it.isIndependent }.map { it.field } + SELECTION
        return try {
            commit(fields.associateWith { null })
            true
        } catch (_: WebSearchException) {
            false
        }
    }

    private fun commit(updates: Map<String, String?>) {
        fun edit(values: Map<String, String?>): SharedPreferences.Editor = vault.edit().apply {
            values.forEach { (name, value) -> if (value == null) remove(name) else putString(name, value) }
        }
        val previous = updates.keys.associateWith { vault.getString(it, null) }
        if (!runCatching { edit(updates).commit() }.getOrDefault(false)) {
            // A failed Android commit may already have replaced entries in the process-local cache.
            edit(previous).apply()
            throw WebSearchException(WebSearchProblem.STORAGE)
        }
        if (SELECTION in updates) {
            val selected = WebSearchProvider.fromId(updates[SELECTION])
            active.value = Selection(selected)
            current.value = selected
        }
    }

    private val WebSearchProvider.field: String get() = "search.access.$id"

    private companion object {
        const val SELECTION = "search.provider"
    }
}
