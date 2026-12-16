package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

/** The owner dispatcher serializes validation, publication and accounting. Only the
 * injected model call switches to I/O. No worker or semaphore is allocated per range.
 */
internal class CompactionBatch(
    initial: ChatSession,
    private val visible: List<ChatMessage>,
    private val targets: List<CompactionTarget>,
    private val source: CompactionSource,
    purgeDisabled: Boolean,
    private val current: () -> ChatSession?,
    private val publish: (ChatSession) -> Unit,
    private val progress: (CompactionProgress) -> Unit,
    private val record: (warning: Boolean, message: String) -> Unit,
    private val generate: suspend (CompactionTarget) -> CompactionResponse,
) {
    private class Halt : RuntimeException()

    private val guard = CompactionGuard(initial, purgeDisabled)
    var total = targets.size
        private set
    var done = 0
        private set
    var firstRejectedReply: String? = null
        private set

    fun completeAndStored(stored: Boolean) = stored && !paused && accepted > 0 && accepted == total

    var accepted = 0
        private set
    var lastError: String? = null
        private set
    var paused = false
        private set
    val failed get() = done - accepted
    val skipped get() = total - done
    var inputCount = 0
        private set
    var outputCount = 0
        private set
    var input = 0L
        private set
    var output = 0L
        private set

    private fun report() = progress(CompactionProgress(done, total))

    suspend fun run() {
        report()
        try {
            coroutineScope {
                // Publish the opening context first, then share it across bounded workers.
                val queue = ArrayDeque(targets)
                if (targets.firstOrNull()?.startRoundIndex == 0) process(queue.removeFirst())
                val workers = if (targets.size <= 3) 1 else ContextCompaction.BATCH_COMPACT_CONCURRENCY
                repeat(minOf(workers, queue.size)) {
                    launch {
                        while (!paused && queue.isNotEmpty()) {
                            currentCoroutineContext().ensureActive()
                            process(queue.removeFirst())
                        }
                    }
                }
            }
        } catch (_: Halt) {
            // A stale owner or invalid credential cancels all outstanding siblings.
            currentCoroutineContext().ensureActive()
        }
    }

    private suspend fun process(initial: CompactionTarget) {
        val pending = ArrayDeque(listOf(initial))
        while (!paused && pending.isNotEmpty()) {
            currentCoroutineContext().ensureActive()
            val target = pending.removeFirst()
            val range = "${target.startRoundIndex + 1}-${target.endRoundIndex + 1}"
            var suppliedPrevious = false
            try {
                val latest = guard.requireCurrent(current(), target)
                val previous = if (target.strippedPreviousSummaries) emptyList() else {
                    ContextCompaction.recentPreviousSummariesForMessages(visible, latest.compactions, target.startRoundIndex)
                        .ifEmpty { target.previousSummaries }
                }
                suppliedPrevious = previous.isNotEmpty()
                val request = target.copy(previousSummaries = previous)
                val response = generate(request)
                currentCoroutineContext().ensureActive()
                response.inputTokens?.let { inputCount++; input += it }
                response.outputTokens?.let { outputCount++; output += it }
                val span = response.asSpan(request, source, NuwaDefaults.RANKAI_MODEL)
                val next = guard.merge(current(), request, span)
                publish(next)
                accepted++
                done++
                report()
                record(false, "range=$range result=accepted original=${span.originalTokensEstimate} " +
                    "summary=${span.summaryTokensEstimate} input=${response.inputTokens} output=${response.outputTokens}")
            } catch (cancel: CancellationException) {
                if (firstRejectedReply == null) firstRejectedReply = target.rounds.first().reply.id
                throw cancel
            } catch (error: StaleCompaction) {
                reject(target, range, error.message ?: "会话已变更")
                throw Halt()
            } catch (error: AiStreamException) {
                if (!paused && CompactionResponse.isSizeError(error)) {
                    // A child may acquire new file excerpts or preceding summaries. Check the actual
                    // encoded request against its rejected parent before allowing any network I/O.
                    val bounded = target.copy(byteLimitExclusive = minOf(
                        target.byteLimitExclusive, error.rejectedBytes ?: Long.MAX_VALUE,
                    ))
                    val split = ContextCompaction.splitCompactionTarget(bounded)
                    if (split != null) {
                        record(false, "range=$range result=split status=${error.httpStatus}")
                        total++
                        report()
                        pending.addFirst(split.second)
                        pending.addFirst(split.first)
                        continue
                    }
                    if (!target.strippedPreviousSummaries && suppliedPrevious) {
                        pending.addFirst(bounded.copy(previousSummaries = emptyList(), strippedPreviousSummaries = true))
                        continue
                    }
                }
                // Let already dispatched peers finish and validate. Never start the next paid
                // range after a quota rejection, a transport failure or an ambiguous gateway result.
                val status = error.httpStatus.takeIf { it in 100..599 } ?: error.gatewayStatus
                if (CompactionResponse.shouldPause(error)) pause(status?.let { "HTTP $it" } ?: "接口未完成")
                reject(target, range, status?.let { "HTTP $it" } ?: "接口未完成", status)
                if (status == 401 || status == 402 || status == 403) throw Halt()
            } catch (error: Exception) {
                if (error is java.io.IOException) pause("网络中断")
                reject(target, range, if (error is IllegalStateException) "摘要未通过校验，已保留原文" else "未完成整理")
            }
        }
    }

    private fun pause(reason: String) {
        if (!paused) lastError = reason
        paused = true
    }

    private fun reject(target: CompactionTarget, range: String, reason: String, status: Int? = null) {
        done++
        if (firstRejectedReply == null) firstRejectedReply = target.rounds.first().reply.id
        if (!paused) lastError = reason
        report()
        record(true, "range=$range result=failed original=${target.originalTokensEstimate}" +
            (status?.let { " status=$it" } ?: ""))
    }
}
