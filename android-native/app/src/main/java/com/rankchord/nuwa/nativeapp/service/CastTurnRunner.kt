package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/**
 * 模块职责：多角色剧场/群聊模式下导演规划（[DirectorPlan]）的角色串行演绎执行器、UI 节流推流与持久化强一致性守卫。
 * 调用链与依赖：在导演阶段产出 [DirectorPlan] 后由群聊编排层调用 [CastTurnRunner.run]；下游依赖 [CharacterCreationService.matchCharacterInCast] 与 [CharacterTurnPolicy.MAX_CALLS]。
 * 核心约束与容错边界：
 * 1. 异常脱敏隔离：[CastFailure] 仅暴露受控双语文案，绝不将子角色模型调用的原始 HTTP 报错或 SQLite 异常直接泄露到最终合成阶段。
 * 2. 先落盘后发布 `DONE`：每名角色流式增量以 40ms 最小间隔节流推送 UI，但终态 `DONE` 必须先通过 `persist(terminal)` 落库成功才对外发布；若落库失败立即标记 `ERROR` 并抛出 [CastFailure.STORAGE] 阻断计费合成。
 * 3. 全程阵容一致性核验：在每名角色开演前、演毕后、落库后及全员汇总前四处重复核验项目角色列表未发生删改（ID 仍精确匹配 `expectedId`），一旦阵容变动或任一角色未正常完成，绝不发起第二阶段导演合成请求。
 */
internal enum class CastFailure(val zh: String, val en: String) {
    CHANGED("项目角色已变更，请检查后重试", "The cast changed. Check the project before retrying."),
    INCOMPLETE("部分角色未正常完成，本轮未合成，请重试", "Some characters did not finish. Synthesis was skipped."),
    STORAGE("未能保存角色回复，已停止合成。请检查可用空间后重试", "Could not save the character reply. Check available storage and retry."),
}

/** 角色演绎阶段因阵容变更、子角色回复缺失或存储失败而中止导演合成时抛出的受控异常。 */
internal class CastTurnException(val reason: CastFailure) : Exception(reason.name)

/**
 * 串行驱动单轮 [DirectorPlan] 中各角色独立对话演绎并保障 UI 状态与持久化记录严格同步的执行器。
 */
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

    /** 按序执行导演规划中的全部角色调用（最多 3 次），返回全部成功角色的 `(CharacterCard, replyText)` 列表供导演合成。 */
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
