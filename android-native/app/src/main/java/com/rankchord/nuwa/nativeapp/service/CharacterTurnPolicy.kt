package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Turn-local choices. Never mutate the user's general conversation settings. */
internal object CharacterTurnPolicy {
    const val MAX_CALLS = 3

    fun settings(settings: AppSettings, direct: Boolean): AppSettings {
        if (!direct) return settings
        return settings.copy(
            thinkingEnabled = false,
            searchEnabled = false,
            apiModel = if (isReasonerAlias(settings)) "deepseek-chat" else settings.apiModel,
        )
    }

    private fun isReasonerAlias(settings: AppSettings): Boolean {
        if (settings.effectiveProtocol != ApiProtocol.OPENAI ||
            !settings.apiModel.trim().equals("deepseek-reasoner", ignoreCase = true)
        ) return false
        val endpoint = settings.effectiveBaseUrl.toHttpUrlOrNull() ?: return false
        return endpoint.isHttps && endpoint.port == 443 && endpoint.host == "api.deepseek.com"
    }

    fun synthesisModel(settings: AppSettings): String =
        if (isReasonerAlias(settings)) "deepseek-chat" else settings.effectiveModel(thinking = false)

    /** Use what was actually displayed, even when the character card has since changed. A
     * leading assistant-only greeting is never included in the projected question/reply pairs. */
    fun withOpening(history: List<ChatMessage>, context: String): String {
        val first = history.firstOrNull() ?: return context
        if (first.parentId != null || first.role != "assistant" || first.status != ReplyStatus.DONE ||
            first.stopReason == "refusal" || first.hasTemplateBlock
        ) return context
        val opening = first.fullTextContent.ifBlank { first.content }.trim()
        if (opening.isEmpty()) return context
        val quote = "【本会话中角色已经说过的开场白】\n$opening"
        return if (context.isBlank()) quote else "$quote\n\n$context"
    }

    /** Supply only this actor's dialogue from completed, visible, uncompressed turns. */
    fun actorHistory(
        sessionId: String, actor: String, history: List<ChatMessage>, compactions: List<CompactionSpan>?,
        calls: Map<String, List<CharacterInvocationRecord>>,
    ): List<ChatMessage> {
        if (calls.isEmpty()) return emptyList()
        val rounds = ContextCompaction.contextRounds(history)
        val spans = ContextCompaction.resolveActiveCompactions(rounds, compactions)
        val selected = mutableListOf<CharacterInvocationRecord>()
        for (i in rounds.indices.reversed()) {
            val reply = rounds[i].reply
            if (reply.status != ReplyStatus.DONE || spans.any { i in it.startRoundIndex..it.endRoundIndex }) continue
            for (record in calls[reply.id].orEmpty().sortedByDescending { it.seqOrder }) {
                if (record.sessionId != sessionId || record.characterId != actor ||
                    record.assistantMessageId != reply.id || record.status != CharacterCallStatus.DONE ||
                    record.promptToCharacter.isBlank() || record.characterReply.isBlank()
                ) continue
                selected += record
                if (selected.size == 2) break
            }
            if (selected.size == 2) break
        }
        return selected.asReversed().flatMap { record ->
            listOf(
                ChatMessage(role = "user", content = record.promptToCharacter.take(2_000), status = ReplyStatus.DONE),
                ChatMessage(role = "assistant", content = record.characterReply.take(2_000), status = ReplyStatus.DONE),
            )
        }
    }
}
