package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.service.AttachmentStore

/** UI-thread reservations cover selection, before a URI has become a real attachment. */
internal class DraftReads {
    class Ticket(val key: String, val slots: Int)
    private val active = mutableSetOf<Ticket>()

    fun pending(key: String) = active.sumOf { if (it.key == key) it.slots else 0 }

    fun reserve(key: String, existing: Int, count: Int): Ticket? {
        if (count !in 1..(AttachmentStore.MAX_COUNT - existing - pending(key))) return null
        return Ticket(key, count).also { active.add(it) }
    }

    fun activeKeys(): Set<String> = active.mapTo(hashSetOf()) { it.key }

    fun isCurrent(ticket: Ticket) = ticket in active
    fun finish(ticket: Ticket) { active.remove(ticket) }
    fun clear(key: String? = null) { active.removeAll { key == null || it.key == key } }

    companion object {
        fun key(sessionId: String?, binding: SessionCreationBinding?): String {
            if (sessionId != null) return sessionId
            if (binding == null) return "__new__"
            val group = binding.groupId.orEmpty()
            return "__new__/${binding.mode.key}/${group.length}/$group/${binding.characterId.orEmpty()}"
        }
    }
}
