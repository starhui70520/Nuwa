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
    var accepted = 0
        private set
    var lastError: String? = null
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
                        while (queue.isNotEmpty()) {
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
        while (pending.isNotEmpty()) {
            currentCoroutineContext().ensureActive()
            val target = pending.removeFirst()
            val range = "${target.startRoundIndex + 1}-${target.endRoundIndex + 1}"
            try {
                val latest = guard.requireCurrent(current(), target)
                val previous = if (target.strippedPreviousSummaries) emptyList() else {
                    ContextCompaction.recentPreviousSummariesForMessages(visible, latest.compactions, target.startRoundIndex)
                        .ifEmpty { target.previousSummaries }
                }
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
                throw cancel
            } catch (error: StaleCompaction) {
                reject(target, range, error.message ?: "会话已变更")
                throw Halt()
            } catch (error: AiStreamException) {
                if (CompactionResponse.isSizeError(error)) {
                    val split = ContextCompaction.splitCompactionTarget(target)
                    if (split != null) {
                        record(false, "range=$range result=split status=${error.httpStatus}")
                        total++
                        report()
                        pending.addFirst(split.second)
                        pending.addFirst(split.first)
                        continue
                    }
                    if (!target.strippedPreviousSummaries && (target.previousSummaries.isNotEmpty() ||
                            current()?.compactions.orEmpty().isNotEmpty())) {
                        pending.addFirst(target.copy(previousSummaries = emptyList(), strippedPreviousSummaries = true))
                        continue
                    }
                }
                val status = error.httpStatus.takeIf { it in 100..599 }
                reject(target, range, status?.let { "HTTP $it" } ?: "接口未完成", status)
                if (status == 401 || status == 402 || status == 403) throw Halt()
            } catch (error: Exception) {
                reject(target, range, if (error is IllegalStateException) "摘要未通过校验，已保留原文" else "未完成整理")
            }
        }
    }

    private fun reject(target: CompactionTarget, range: String, reason: String, status: Int? = null) {
        done++
        lastError = reason
        report()
        record(true, "range=$range result=failed original=${target.originalTokensEstimate}" +
            (status?.let { " status=$it" } ?: ""))
    }
}
