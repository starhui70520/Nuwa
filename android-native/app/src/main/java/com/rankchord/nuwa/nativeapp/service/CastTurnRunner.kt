package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** These messages are chosen locally. Never expose an actor's raw HTTP or database exception. */
internal enum class CastFailure(val zh: String, val en: String) {
    CHANGED("项目角色已变更，请检查后重试", "The cast changed. Check the project before retrying."),
    INCOMPLETE("部分角色未正常完成，本轮未合成，请重试", "Some characters did not finish. Synthesis was skipped."),
    STORAGE("未能保存角色回复，已停止合成。请检查可用空间后重试", "Could not save the character reply. Check available storage and retry."),
}

internal class CastTurnException(val reason: CastFailure) : Exception(reason.name)

/** Runs a validated plan serially. A published DONE always has a corresponding stored record.
 * A cancelled or failed turn can never authorize a second, billable synthesis. */
internal class CastTurnRunner(
    private val sessionId: String,
    private val assistantId: String,
    private val currentCast: () -> List<CharacterCard>,
    private val checkTurn: () -> Unit,
    private val publish: (List<CharacterInvocationRecord>) -> Unit,
    private val persist: suspend (CharacterInvocationRecord) -> Unit,
    private val dialogue: suspend (CharacterCard, ParsedCharacterCall, (String) -> Unit) -> CharacterDialogueOutcome,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private fun resolve(call: ParsedCharacterCall, expectedId: String): CharacterCard {
        return CharacterCreationService.matchCharacterInCast(call.characterName, currentCast())
            ?.takeIf { it.id == expectedId } ?: throw CastTurnException(CastFailure.CHANGED)
    }

    private suspend fun checkActive() {
        currentCoroutineContext().ensureActive()
        checkTurn()
    }

    suspend fun run(plan: DirectorPlan): List<Pair<CharacterCard, String>> {
        require(plan.calls.size in 1..CharacterTurnPolicy.MAX_CALLS)
        val completed = ArrayList<Pair<CharacterCard, String>>(plan.calls.size)
        val records = ArrayList<CharacterInvocationRecord>(plan.calls.size)
        for ((index, resolved) in plan.calls.withIndex()) {
            checkActive()
            val (call, expectedId) = resolved
            val actor = resolve(call, expectedId)
            val start = CharacterInvocationRecord(
                sessionId = sessionId, assistantMessageId = assistantId,
                characterId = actor.id, characterName = actor.name,
                avatarPreset = actor.avatarPreset, avatarUri = actor.avatarUri,
                injectedKnowledge = call.injectedKnowledge, promptToCharacter = call.promptToCharacter,
                seqOrder = index,
            )
            records.add(start)
            publish(records.toList())
            var lastUpdate: Long? = null
            var partial = ""
            val result = try {
                dialogue(actor, call) { text ->
                    checkTurn()
                    partial = text
                    val now = clock()
                    if (lastUpdate?.let { now - it >= 40L } != false) {
                        lastUpdate = now
                        records[index] = start.copy(characterReply = text)
                        publish(records.toList())
                    }
                }.takeIf { it.replyText.isNotBlank() }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
            checkActive()
            resolve(call, expectedId)
            val terminal = if (result != null) {
                start.copy(
                    characterReply = result.replyText,
                    recalledMemoriesUsed = result.retrieval.pinnedMemories.size + result.retrieval.recalledMemories.size,
                    triggeredLoreTitles = result.retrieval.allMatchedLoreTitles,
                    status = CharacterCallStatus.DONE,
                    elapsedMs = result.elapsedMs,
                )
            } else {
                start.copy(characterReply = partial, status = CharacterCallStatus.ERROR)
            }
            // The writer has its own failure boundary. Never re-save as a network error.
            try {
                persist(terminal)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                checkActive()
                records[index] = terminal.copy(status = CharacterCallStatus.ERROR)
                publish(records.toList())
                throw CastTurnException(CastFailure.STORAGE)
            }
            checkActive()
            records[index] = terminal
            publish(records.toList())
            if (result != null) completed.add(actor to result.replyText)
        }
        checkActive()
        if (completed.size != plan.calls.size) throw CastTurnException(CastFailure.INCOMPLETE)
        // Membership can also change while a different actor is speaking or the writer suspends.
        for ((call, id) in plan.calls) resolve(call, id)
        return completed
    }
}
