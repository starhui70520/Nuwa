package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/** A stream can repeat cumulative fields and send input and output in different frames. */
internal class RequestUsage(session: ChatSession?, private val previous: MessageTokenUsage? = null) {
    private val version = contextVersion(session)

    companion object {
        fun contextVersion(session: ChatSession?): Long = maxOf(
            session?.compactionsUpdatedAt ?: 0L,
            session?.compactions?.maxOfOrNull { it.updatedAt } ?: 0L,
        )
    }
    private var input: Int? = null
    private var output: Int? = null
    private var cached: Int? = null

    fun accept(event: StreamEvent.Usage): MessageTokenUsage {
        input = event.inputTokens?.takeIf { it >= 0 } ?: input
        output = event.outputTokens?.takeIf { it >= 0 } ?: output
        cached = event.cachedInputTokens?.takeIf { it >= 0 } ?: cached
        return snapshot()
    }

    fun snapshot(): MessageTokenUsage = MessageTokenUsage(
        inputTokens = sum(previous?.inputTokens, input),
        outputTokens = sum(previous?.outputTokens, output),
        cachedInputTokens = sum(previous?.cachedInputTokens, cached),
        contextInputTokens = input,
        contextVersion = version,
    )

    private fun sum(a: Int?, b: Int?): Int? = when {
        a == null -> b
        b == null -> a
        else -> (a.toLong() + b).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
    }
}
