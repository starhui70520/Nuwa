package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment

/** Reconcile only unambiguous local bindings. An older archive must not undo local edits. */
internal object ArchiveSupplement {
    private val localDigest = Regex("""^([a-f0-9]{64}|[a-f0-9]{24})(?:[._]|$)""")
    private fun FileAttachment.digest() = localFileName?.let { localDigest.find(it)?.groupValues?.get(1) }

    fun conflicts(
        local: ChatSession, incoming: ChatSession,
        localKeys: Map<String, String>, incomingKeys: Map<String, String>,
    ): Boolean {
        if (incoming.messages.none { it.files.isNotEmpty() }) return false
        val candidates = local.messages.filter { it.files.isNotEmpty() }.groupBy { localKeys[it.id] }
        return incoming.messages.any { node ->
            if (node.files.isEmpty()) return@any false
            val same = candidates[incomingKeys[node.id]] ?: return@any false
            same.none { retained ->
                retained.files.size == node.files.size && node.files.indices.all { i ->
                    val a = node.files[i].digest()
                    val b = retained.files[i].digest()
                    a == null || b == null || a.startsWith(b) || b.startsWith(a)
                }
            }
        }
    }

    fun restore(
        local: ChatSession, incoming: ChatSession,
        localKeys: Map<String, String>, incomingKeys: Map<String, String>,
    ): ChatSession {
        if (incoming.compactions.isNullOrEmpty() &&
            incoming.messages.none { it.files.any { file -> file.localFileName != null } }
        ) return local
        val byPath = local.messages.groupBy { localKeys[it.id] }
        val remap = mutableMapOf<String, String>()
        val fixed = mutableMapOf<String, List<FileAttachment>>()
        for (message in incoming.messages) {
            val matches = byPath[incomingKeys[message.id]] ?: continue
            val old = matches.singleOrNull() ?: matches.singleOrNull { it.id == message.id } ?: continue
            remap[message.id] = old.id
            if (message.files.isEmpty() || message.files.size != old.files.size) continue
            val files = old.files.mapIndexed { index, file ->
                val other = message.files[index]
                if (file.localFileName == null && other.localFileName != null && file.id == other.id &&
                    file.name == other.name && file.size == other.size && file.isImage == other.isImage
                ) file.copy(
                    localFileName = other.localFileName,
                    mimeType = other.mimeType,
                    excludeFromMemory = file.excludeFromMemory || other.excludeFromMemory,
                ) else file
            }
            if (files != old.files) fixed[old.id] = files
        }
        val enriched = if (fixed.isEmpty()) local else local.copy(
            messages = local.messages.map { msg -> fixed[msg.id]?.let { msg.copy(files = it) } ?: msg },
        )
        return ArchiveMemoryMetadata.merge(enriched, incoming, remap)
    }
}
