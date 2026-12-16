package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession

/** The caller must consume this synchronously inside [HistoryFileReader.withFile]. Readers never escape their scope. */
internal class HistoryImportSource(
    val count: Int,
    val note: String? = null,
    internal val images: ImportImages? = null,
    private val read: ((ChatSession) -> Unit) -> Unit,
) {
    fun forEachSession(accept: (ChatSession) -> Unit) = read(accept)

    companion object {
        fun of(sessions: List<ChatSession>, note: String? = null) =
            HistoryImportSource(sessions.size, note) { accept -> sessions.forEach(accept) }
    }
}
