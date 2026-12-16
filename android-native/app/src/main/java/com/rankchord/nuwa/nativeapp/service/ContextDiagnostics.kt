package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.network.RequestAttachments

/** An anonymous run links covered ranges to later requests that used this exact summary revision. */
internal class ContextDiagnostics {
    private data class Batch(val run: String, val revision: Long)
    private val recent = object : LinkedHashMap<String, Batch>(16, .75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Batch>?) = size > 64
    }

    @Synchronized
    fun noteBatch(session: ChatSession, run: String) {
        recent[session.id] = Batch(run, RequestUsage.contextVersion(session))
    }

    @Synchronized
    fun sessionIds(): Set<String> = recent.keys.toSet()

    @Synchronized
    fun forget(ids: Set<String>? = null) {
        if (ids == null) recent.clear() else ids.forEach { recent.remove(it) }
    }

    @Synchronized
    fun describe(
        session: ChatSession?, estimate: Int, usage: MessageTokenUsage?,
        wire: RequestAttachments, protocol: ApiProtocol, stage: String,
    ): String? {
        val batch = session?.let { recent[it.id] }?.takeIf { it.revision == RequestUsage.contextVersion(session) }
        if (batch == null && session?.compactions.isNullOrEmpty() && wire.omittedHistoryCount == 0 &&
            wire.duplicateHistoryCount == 0 && wire.inlineTextCount == 0 && wire.inlineBinaryCount == 0 && wire.referencedCount == 0
        ) return null
        return buildString {
            if (batch != null) append("run=${batch.run} ")
            append("stage=$stage historyText=$estimate measured=${usage?.measuredInput} ")
            append("refs=${wire.referencedCount} binary=${wire.inlineBinaryCount} text=${wire.inlineTextCount} ")
            append("omitted=${wire.omittedHistoryCount} duplicate=${wire.duplicateHistoryCount} protocol=${protocol.key}")
        }
    }
}
