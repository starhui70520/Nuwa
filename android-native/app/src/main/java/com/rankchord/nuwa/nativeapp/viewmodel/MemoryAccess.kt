package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.security.MessageDigest

/** Grants are local and specific to the model, provider and account selected when granted.
 * We never copy a URL (possibly containing query credentials), token or user id into preferences.
 */
internal object MemoryAccess {
    fun scope(settings: AppSettings): String {
        val owner = when (settings.authMode) {
            AuthMode.RANKAI_FREE -> settings.rcUser?.id.orEmpty()
            AuthMode.DEEPSEEK_ACCOUNT -> settings.dshToken
            AuthMode.API_KEY -> settings.apiKey
            AuthMode.UNSELECTED -> ""
        }
        val route = listOf(
            "nuwa-memory-1", settings.authMode.name, settings.effectiveProtocol.name,
            settings.effectiveBaseUrl, settings.effectiveModel(thinking = false), owner,
        ).joinToString("") { "${it.length}:$it" }
        return MessageDigest.getInstance("SHA-256").digest(route.toByteArray()).joinToString("") {
            (it.toInt() and 255).toString(16).padStart(2, '0')
        }
    }

    fun allowsSummary(settings: AppSettings): Boolean = settings.isUsingRankAIFree ||
        (settings.hasActiveCredential && settings.sponsoredSummaryScope == scope(settings))

    fun allowsExtraction(settings: AppSettings): Boolean =
        settings.hasActiveCredential && settings.characterExtractionScope == scope(settings)

    fun setSummary(settings: AppSettings, enabled: Boolean) =
        settings.copy(sponsoredSummaryScope = if (enabled && settings.hasActiveCredential) scope(settings) else "")

    fun setExtraction(settings: AppSettings, enabled: Boolean) =
        settings.copy(characterExtractionScope = if (enabled && settings.hasActiveCredential) scope(settings) else "")
}

/** A one-shot decision lives in memory only and cannot apply to the next conversation. */
internal class MemoryApproval {
    enum class Operation { SUMMARY, EXTRACTION }
    class Request(val operation: Operation, val sessionId: String?, val scope: String, val run: () -> Unit)

    private val waiting = MutableStateFlow<Request?>(null)
    val pending = waiting.asStateFlow()

    fun request(operation: Operation, sessionId: String?, settings: AppSettings, run: () -> Unit) {
        waiting.compareAndSet(null, Request(operation, sessionId, MemoryAccess.scope(settings), run))
    }

    fun respond(request: Request, approved: Boolean, activeId: String?, settings: AppSettings) {
        if (waiting.compareAndSet(request, null) && approved &&
            activeId == request.sessionId && MemoryAccess.scope(settings) == request.scope
        ) request.run()
    }

    fun reset() { waiting.value = null }
}

/** Main-dispatcher ownership of loaded conversations that outlive drawer navigation.
 * A summary and a character extraction can finish in either order. A stale completion
 * must never release a newer job's snapshot, even if the id is reused after deletion.
 */
internal class BackgroundSessions {
    private class Entry(var session: ChatSession) {
        val owners = mutableSetOf<Any>()
    }

    private val entries = mutableMapOf<String, Entry>()

    fun pin(session: ChatSession): () -> Unit {
        require(session.hasLoadedMessages)
        val id = session.id
        val entry = entries.getOrPut(id) { Entry(session) }
        val token = Any()
        entry.session = session
        entry.owners.add(token)
        return {
            if (entry.owners.remove(token) && entry.owners.isEmpty() && entries[id] === entry) {
                entries.remove(id)
            }
        }
    }

    operator fun get(id: String): ChatSession? = entries[id]?.session
    fun update(session: ChatSession) {
        if (session.hasLoadedMessages) entries[session.id]?.session = session
    }
    fun forget(id: String) { entries.remove(id) }
    fun clear() = entries.clear()
}
