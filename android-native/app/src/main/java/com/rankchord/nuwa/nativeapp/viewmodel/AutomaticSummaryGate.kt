package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.service.CompactionTarget

/**
 * Main-thread, process-local brake. A failed or interrupted range must not submit another
 * sponsored request on every following chat turn. Only retain a message ID, never its text.
 * A sibling branch with no matching uncovered round can still compact normally.
 */
internal class AutomaticSummaryGate {
    private data class Owner(val session: String, val scope: String)
    private val blocked = mutableMapOf<Owner, MutableSet<String>>()

    fun blocked(session: String, scope: String, targets: List<CompactionTarget>): Boolean {
        val ids = blocked[Owner(session, scope)] ?: return false
        return targets.any { target -> target.rounds.any { it.reply.id in ids } }
    }

    fun pause(session: String, scope: String, replyId: String) {
        blocked.getOrPut(Owner(session, scope)) { mutableSetOf() }.add(replyId)
    }

    fun committed(session: String, scope: String, targets: List<CompactionTarget>) {
        val owner = Owner(session, scope)
        val ids = blocked[owner] ?: return
        for (target in targets) for (round in target.rounds) ids.remove(round.reply.id)
        if (ids.isEmpty()) blocked.remove(owner)
    }

    fun forget(session: String) {
        blocked.keys.removeAll { it.session == session }
    }

    fun clear() = blocked.clear()
}
