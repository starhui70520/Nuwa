package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow

/**
 * One transport per ordinary or director turn. A retry recreates only the rejected stage, never
 * the previous plan or the actors. Refreshed file IDs remain available to synthesis.
 */
internal class TurnTransport(
    client: AiStreamClient,
    initial: StreamChatParams,
    private val refresh: suspend (String, Set<FileAttachment>, Int) -> Pair<List<ChatMessage>, ChatMessage>?,
    private val onLongContext: suspend () -> Unit,
    private val onOmittedImage: () -> Unit,
    private val stream: (StreamChatParams) -> Flow<StreamEvent> = client::streamChat,
) {
    private val fallback = RequestFallbacks(client, initial.omitExtendedFor1M)
    private val scope = initial.scope()
    private var history = initial.history
    private var question = initial.question
    /** Events include non-text tool and usage frames, which can already mean paid work. */
    var hasReceivedEvent: Boolean = false
        private set
    var lastAttachments: RequestAttachments? = null
        private set

    private fun StreamChatParams.scope() = FileReferenceScope.providerScope(protocol, baseUrl, secret, useAccount)

    suspend fun collect(params: StreamChatParams, accept: (StreamEvent) -> Unit): RequestAttachments? {
        check(params.scope() == scope && params.question.id == question.id) { "当前请求已切换，请重新发送" }
        repeat(RequestFallbacks.MAX_ATTEMPTS) { attempt ->
            currentCoroutineContext().ensureActive()
            var received = false
            lastAttachments = null
            val request = fallback.applyTo(params.copy(
                history = history,
                question = question.copy(content = params.question.content),
                onAttachmentsBuilt = {
                    lastAttachments = it
                    params.onAttachmentsBuilt?.invoke(it)
                },
            ))
            try {
                stream(request).collect { event ->
                    // A tool call or usage event may already incur cost, even before visible text.
                    received = true
                    hasReceivedEvent = true
                    accept(event)
                }
                return lastAttachments
            } catch (error: AiStreamException) {
                if (attempt + 1 == RequestFallbacks.MAX_ATTEMPTS || !fallback.advance(
                        error.kind, received, params.baseUrl, params.model, scope, lastAttachments,
                        refresh = { expired, count ->
                            val refreshed = refresh(scope, expired, count)
                            if (refreshed == null || !fullyRefreshed(expired, refreshed.first, refreshed.second)) {
                                false
                            } else {
                                history = refreshed.first
                                question = refreshed.second
                                true
                            }
                        },
                        onLongContext = onLongContext,
                        onOmittedImage = onOmittedImage,
                    )
                ) throw error
            }
        }
        error("请求协商次数已达上限")
    }

    // A partial upload may be worth saving locally. It is not permission to post the
    // unchanged/rejected reference again, or to switch branches during recovery.
    private fun fullyRefreshed(
        expired: Set<FileAttachment>, nextHistory: List<ChatMessage>, nextQuestion: ChatMessage,
    ): Boolean {
        if (question.id != nextQuestion.id || history.size != nextHistory.size) return false
        val revoked = expired.mapTo(HashSet()) { it.serverId }
        val remaining = expired.toMutableSet()

        fun verify(old: ChatMessage, next: ChatMessage): Boolean {
            if (old.id != next.id || old.files.size != next.files.size) return false
            for ((index, file) in old.files.withIndex()) {
                if (file !in expired) continue
                val replacement = next.files[index]
                if (replacement.serverId in revoked || !replacement.canReferenceFrom(scope) ||
                    replacement.copy(serverId = file.serverId, serverIdScope = file.serverIdScope) != file
                ) return false
                remaining.remove(file)
            }
            return true
        }

        return verify(question, nextQuestion) && history.indices.all { verify(history[it], nextHistory[it]) } &&
            remaining.isEmpty()
    }
}
