package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException

/**
 * 多角色群像创作子智能体调度执行器（`CastTurnRunner`）单元测试。
 *
 * - 模块职责：验证 `CastTurnRunner` 按 `DirectorPlan` 顺序调度角色发言、流式节流快照发布、先持久化再发布 `DONE` 终态、
 *   传输错误部分文本保留与敏感信息脱敏、存储故障熔断、演员阵容并发变更检测以及取消栅栏。
 * - 调用链与依赖：由 `ChatViewModel` 在群像企划（`CREATION_SESSION`）导演规划完成后启动，协调角色对话调用与 `KnowledgeDatabase` 调用记录落库。
 * - 核心约束：
 *   1. 任何角色记录在以 `DONE` 状态发布给 UI 之前，必须已经先通过 `persist` 持久化落库；节流窗口（50ms）内的流式快照不可变。
 *   2. 单个角色网络异常时保留最新部分回复并继续后续角色，最终汇总抛出 `CastFailure.INCOMPLETE`；但数据库写入失败（`CastFailure.STORAGE`）或演员阵容发生替换/移除（`CastFailure.CHANGED`）时必须立即中止并禁止进入导演正文合成阶段。
 *   3. 任何网络或存储异常原始消息均不得泄露至 UI 发布快照中；显式取消或代次过期（`CancellationException`）不得产生伪造的错误调用记录。
 */
class CastTurnRunnerTest {
    private val a = CharacterCard(id = "a", name = "Ada", persona = "A")
    private val b = CharacterCard(id = "b", name = "Bob", persona = "B")
    private var cast = listOf(a, b)
    private val plan = DirectorPlan("", cast.map { ParsedCharacterCall(it.name, "source", "question") to it.id }, 0)
    private val saved = mutableListOf<CharacterInvocationRecord>()
    private val published = mutableListOf<List<CharacterInvocationRecord>>()
    private var active = true
    private var now = 0L
    private val ok = CharacterDialogueOutcome("response", KnowledgeRetrievalResult(), 41L)

    /** 构造注入虚拟时钟、落库钩子与演员发言模拟函数的 `CastTurnRunner` 测试实例，并内置校验 `DONE` 状态先落库后发布的不变量。 */
    private fun runner(
        write: (CharacterInvocationRecord) -> Unit = { saved.add(it) },
        speak: (CharacterCard, (String) -> Unit) -> CharacterDialogueOutcome,
    ) = CastTurnRunner(
        "s", "answer", currentCast = { cast }, checkTurn = { if (!active) throw CancellationException() },
        publish = { rows ->
            for (item in rows) if (item.status == CharacterCallStatus.DONE) assertTrue(item in saved)
            published.add(rows)
        },
        persist = { write(it) }, dialogue = { actor, _, delta -> speak(actor, delta) }, clock = { now },
    )

    /**
     * 验证流式增量遵循时钟节流发布不可变快照，且 `DONE` 终态严格在 `persist` 提交之后才对外发布，按序保存 `seqOrder`。
     */
    @Test fun terminalComesAfterCommitAndPartialSnapshotsAreImmutable() = runBlocking {
        val result = runner { actor, delta ->
            delta("first")
            now += 5
            delta("hidden")
            now += 45
            delta("last")
            ok.copy(replyText = actor.name)
        }.run(plan)
        assertEquals(cast.map { it to it.name }, result)
        assertEquals(listOf("", "first", "last", "Ada"), published.take(4).map { it.first().characterReply })
        assertEquals(listOf(0, 1), saved.map { it.seqOrder })
        assertTrue(saved.all { it.sessionId == "s" && it.assistantMessageId == "answer" })
        assertEquals(saved, published.last())
    }

    /**
     * 验证首个演员传输层抛出 `IOException` 时保留其已收到的最新部分回复、继续执行后续演员并以 `CastFailure.INCOMPLETE` 结束，且绝不暴露底层敏感错误报文。
     */
    @Test fun transportExceptionPreservesLatestPartialAndNeverExposesRawError() = runBlocking {
        val error = runCatching {
            runner { actor, delta ->
                if (actor == a) {
                    delta("first")
                    delta("last")
                    throw IOException("sensitive response body")
                }
                ok
            }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.INCOMPLETE, (error as CastTurnException).reason)
        assertEquals("last", saved.first().characterReply)
        assertEquals(listOf(CharacterCallStatus.ERROR, CharacterCallStatus.DONE), saved.map { it.status })
        assertFalse(published.toString().contains("sensitive"))
    }

    /**
     * 验证持久化写入失败立即归类为 `CastFailure.STORAGE` 并在首个演员处熔断停止，不重试网络请求，也不泄露私有数据库路径。
     */
    @Test fun writeFailureNeverRetriesAsNetworkErrorAndStopsBeforeSecondActor() = runBlocking {
        var writes = 0
        var calls = 0
        val error = runCatching {
            runner(write = { writes++; throw IOException("private database path") }) { _, _ -> calls++; ok }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.STORAGE, (error as CastTurnException).reason)
        assertEquals(1, writes)
        assertEquals(1, calls)
        assertEquals(CharacterCallStatus.ERROR, published.last().single().status)
        assertFalse(published.toString().contains("private"))
    }

    /**
     * 验证等待模型响应期间若目标角色在企划阵容中被替换，拒绝向新角色写入旧响应并抛出 `CastFailure.CHANGED`。
     */
    @Test fun actorReplacedWhileAwaitingResponseCannotWriteIntoReplacement() = runBlocking {
        val error = runCatching {
            runner { _, _ -> cast = listOf(a.copy(id = "another"), b); ok }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.CHANGED, (error as CastTurnException).reason)
        assertTrue(saved.isEmpty())
    }

    /**
     * 验证即使所有角色发言均已落库，只要在最后一次写入期间先前发言角色被移出阵容，仍抛出 `CastFailure.CHANGED` 以阻止基于残缺阵容合成正文。
     */
    @Test fun earlierActorRemovedDuringLastWriteProhibitsSynthesis() = runBlocking {
        val error = runCatching {
            runner(write = { saved.add(it); if (it.characterId == "b") cast = listOf(b) }) { _, _ -> ok }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.CHANGED, (error as CastTurnException).reason)
        assertEquals(2, saved.size)
    }

    /**
     * 验证显式协程取消或轮次代次失效（`active = false`）原样抛出 `CancellationException`，不落库错误记录且不发布迟到增量。
     */
    @Test fun staleGenerationAndExplicitCancellationNeverCreateFailedCalls() = runBlocking {
        val cancelled = runCatching { runner { _, _ -> throw CancellationException() }.run(plan) }.exceptionOrNull()
        assertTrue(cancelled is CancellationException)
        val late = runCatching { runner { _, partial -> active = false; partial("late"); ok }.run(plan) }.exceptionOrNull()
        assertTrue(late is CancellationException)
        assertTrue(saved.isEmpty())
        assertTrue(published.all { it.single().characterReply.isEmpty() })
    }

    /**
     * 验证在首个演员落库提交瞬间发生取消时，不会对外发布 `DONE` 快照，也不会启动下一个演员的请求。
     */
    @Test fun cancellationDuringCommitDoesNotPublishDoneOrStartNextActor() = runBlocking {
        val error = runCatching {
            runner(write = { saved.add(it); active = false }) { _, _ -> ok }.run(plan)
        }.exceptionOrNull()
        assertTrue(error is CancellationException)
        assertEquals(1, saved.size)
        assertEquals(1, published.size)
        assertEquals(CharacterCallStatus.STREAMING, published.single().single().status)
    }
}
