package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.RankChordApiException
import com.rankchord.nuwa.nativeapp.network.StreamNotSent
import com.rankchord.nuwa.nativeapp.network.TurnTransport
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

internal class ManagedKeyUnavailable : IllegalStateException("暂时无法获取个人账户授权，请稍后重试")

/** A rejection at the HTTP boundary is distinct from an error frame in an accepted stream. */
internal fun isQuotaUnavailable(error: Throwable): Boolean = when (error) {
    is StreamNotSent, is ManagedKeyUnavailable -> true
    is RankChordApiException -> error.code in setOf("network_offline", "network_timeout", "network_connect", "network_io") ||
        unavailableStatus(error.httpStatus)
    is AiStreamException -> error.gatewayStatus == null && !error.sizeRejected && when (error.kind) {
        AiFailureKind.ModelUnavailable -> error.httpStatus in 400..599
        AiFailureKind.Generic -> error.quotaRejected || unavailableStatus(error.httpStatus)
        else -> false
    }
    else -> false
}

private fun unavailableStatus(status: Int) =
    status == 401 || status == 402 || status == 404 || status == 408 || status == 429 || status in 500..599

internal class ChatQuotaAttempt(
    val settings: AppSettings,
    val backup: Boolean,
    val hasNext: Boolean,
) {
    private var committed = false

    /** Usage, tool calls and hidden reasoning count, even if the user has seen no text.
     * A completed first stage also pins all subsequent director/actor work to this channel. */
    suspend fun <T> firstStream(transport: TurnTransport, collect: suspend () -> T): T {
        try {
            return collect().also { committed = true }
        } finally {
            if (transport.hasReceivedEvent) committed = true
        }
    }

    fun canAdvance(error: Throwable): Boolean = hasNext && !committed && isQuotaUnavailable(error)
}

/** Try each configured route at most once. Never write the backup into account preferences. */
internal suspend fun <T> withChatQuotas(
    snapshot: AppSettings,
    onSwitch: (String) -> Unit,
    send: suspend (ChatQuotaAttempt) -> T,
): T {
    val order = snapshot.chatQuotaOrder()
    if (order.isEmpty()) throw AiStreamException("请先登录账号或配置 API Key")
    val en = snapshot.locale == AppLocale.EN_US
    for ((index, mode) in order.withIndex()) {
        currentCoroutineContext().ensureActive()
        val candidate = if (mode == snapshot.authMode) snapshot else snapshot.copy(
            authMode = mode, cachedBalance = null, sponsoredSummaryScope = "", characterExtractionScope = "",
        )
        val attempt = ChatQuotaAttempt(candidate, backup = index != 0, hasNext = index < order.lastIndex)
        if (attempt.backup) {
            val target = if (mode == AuthMode.DEEPSEEK_ACCOUNT) {
                if (en) "DeepSeek account" else "DeepSeek 账号"
            } else "API"
            onSwitch(if (en) "Trying $target for this reply." else "本轮尝试使用 $target")
        }
        try {
            return send(attempt)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            if (!attempt.canAdvance(e)) throw e
        }
    }
    error("No active chat route")
}
