package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import org.junit.Assert.*
import org.junit.Test

/**
 * 生成轮次完整性守卫（`GeneratedTurnGuard`）与导演计划强校验测试套件（`GeneratedTurnGuardTest`）。
 *
 * - 模块职责：验证 `GeneratedTurnGuard` 拦截截断/模板/拒绝/中断响应驱动下游子请求、Anthropic 停止原因防覆盖、
 *   流中断前已收到的 `<call_character>` 指令禁止执行、`DirectorPlan.parse` / `validatedDirectorCalls` 对重名歧义与残缺标签的拦截，以及记忆提取输入过滤。
 * - 调用链与依赖：在 `ChatViewModel` 触发群像子智能体调用及后台自动角色记忆提取前作为强一致性前置门禁。
 * - 核心约束：
 *   1. 仅收到唯一合法完成停止原因（如 `end_turn` / `stop`）且不含系统模板占位块（`isTemplate = true`）的完整回复才可通过 `requireComplete`，先收到 `max_tokens` 再收到 `end_turn` 绝不能洗白为完成。
 *   2. 流中途报错或未发出完成帧时，即便已完整拼出 `<call_character>` XML 标签也严禁触发角色调用（`requests == 0`）。
 *   3. 演员别称在阵容中存在前缀/重名歧义、调用标签未闭合、缺少角色名/提示词、或引用未入组角色时必须报错拒绝；单轮最多执行前 3 个合法调用并记录 `omitted`；记忆提取仅消费配对且正常完成的问答轮次。
 */
class GeneratedTurnGuardTest {
    private val call = """<call_character name="青"><prompt>出发</prompt></call_character>"""

    /**
     * 验证无停止原因、`max_tokens`、`refusal`、`tool_use`、`pause_turn`、`unknown`（即使后续追加 `end_turn`）以及系统模板文本块均无法通过 `requireComplete`。
     */
    @Test fun templateTruncatedAndMixedStopsCannotDriveDependentRequests() {
        for (reason in listOf(null, "max_tokens", "refusal", "tool_use", "pause_turn", "unknown")) {
            val guard = GeneratedTurnGuard()
            if (reason != null) {
                guard.accept(StreamEvent.Meta(reason))
                guard.accept(StreamEvent.Meta("end_turn"))
            }
            assertTrue(runCatching { guard.requireComplete(call) }.isFailure)
        }
        val guard = GeneratedTurnGuard()
        guard.accept(StreamEvent.BlockStart(0, ReplyBlock.Text("正文", isTemplate = true)))
        guard.accept(StreamEvent.Meta("end_turn"))
        assertTrue(runCatching { guard.requireComplete("正文") }.isFailure)
    }

    /**
     * 验证 Anthropic SSE 解码器不会用默认结束标记覆盖早先明确收到的 `pause_turn` 非终结停止原因。
     */
    @Test fun explicitAnthropicCompletionIsRequiredAndNeverOverwritesAnEarlierStop() {
        val client = AiStreamClient()
        fun reasons(sse: String): List<String?> {
            val events = mutableListOf<StreamEvent>()
            client.parseAnthropicSse((sse + "data: [DONE]\n\n").byteInputStream(), false) { events += it }
            return events.filterIsInstance<StreamEvent.Meta>().map { it.stopReason }
        }
        assertEquals(listOf("end_turn"), reasons(""))
        val paused = """data: {"type":"message_delta","delta":{"stop_reason":"pause_turn"}}""" + "\n\n"
        assertEquals(listOf("pause_turn"), reasons(paused))
    }

    /**
     * 验证流在输出完整 `<call_character>` 标签后遭遇错误帧或缺少 `[DONE]` 结束帧时，下游角色调用执行次数严格为 0。
     */
    @Test fun callTagBeforeStreamFailureCannotBeExecuted() {
        val body = """data: {"choices":[{"delta":{"content":"<call_character name=\"青\"><prompt>出发</prompt></call_character>"}}]}""" + "\n\n"
        val failure = """data: {"error":{"message":"interrupted"}}""" + "\n\n"
        fun executionCount(sse: String): Int {
            val guard = GeneratedTurnGuard()
            val raw = StringBuilder()
            var requests = 0
            runCatching {
                AiStreamClient().parseOpenAISse(sse.byteInputStream()) { event ->
                    guard.accept(event)
                    if (event is StreamEvent.TextDelta) raw.append(event.text)
                    if (event is StreamEvent.BlockStart && event.block is ReplyBlock.Text) raw.append(event.block.text)
                }
                guard.requireComplete(raw)
                requests += CharacterCreationService.validatedDirectorCalls(raw.toString()).second.size
            }
            return requests
        }
        assertEquals(0, executionCount(body + failure + "data: [DONE]\n\n"))
        assertEquals(0, executionCount(body))
        assertEquals(1, executionCount(body + "data: [DONE]\n\n"))
    }

    /**
     * 验证重名别称歧义返回 `null`、残缺或空属性 `<call_character>` 校验失败、`DirectorPlan.parse` 限制单轮最多 3 次调用并拦截未入组角色，同时支持含单引号的角色名（如 `O'Connor`）。
     */
    @Test fun ambiguousCastAndInvalidPlanDoNotInvokeAnArbitraryCharacter() {
        val actor = CharacterCard(id = "a", name = "青", persona = "设定", aliases = listOf("小青"))
        val cast = listOf(actor, actor.copy(id = "b", name = "青峰"))
        assertNull(CharacterCreationService.matchCharacterInCast("小青", cast))
        assertNull(CharacterCreationService.matchCharacterInCast("青云", cast))
        assertEquals(actor, CharacterCreationService.matchCharacterInCast("青", cast))
        for (raw in listOf(call + "<call_character", call + "</call_character>", call.repeat(3) + "<call_character",
            call.replace("出发", ""), call.replace("青", ""))) {
            assertTrue(runCatching { CharacterCreationService.validatedDirectorCalls(raw) }.isFailure)
        }
        assertEquals(2, CharacterCreationService.validatedDirectorCalls(call + call).second.size)
        val plan = DirectorPlan.parse(call.repeat(4), cast)
        assertEquals(3, plan.calls.size)
        assertEquals(1, plan.omitted)
        assertTrue(runCatching { DirectorPlan.parse(call.repeat(3) + call.replace("青", "未入组"), cast) }.isFailure)
        val other = actor.copy(name = "O'Connor")
        assertEquals(other.id, DirectorPlan.parse(call.replace("青", other.name), listOf(other)).calls.single().second)
    }

    /**
     * 验证 `GeneratedTurnGuard.dialogue` 为记忆提取筛选对话历史时，剔除孤立开场白/尾提问以及 `ERROR`、`STOPPED`、`refusal`、`max_tokens` 等非完整轮次。
     */
    @Test fun memoryOnlyConsumesPairedCompletedAnswers() {
        fun turn(key: String, status: ReplyStatus = ReplyStatus.DONE, reason: String? = null) = listOf(
            ChatMessage(role = "user", content = "问$key"),
            ChatMessage(role = "assistant", content = "答$key", status = status, stopReason = reason),
        )
        val messages = listOf(ChatMessage(role = "assistant", content = "开场")) +
            turn("a") + turn("b", ReplyStatus.ERROR) + turn("c", ReplyStatus.STOPPED) +
            turn("d", reason = "refusal") + turn("e", reason = "max_tokens") + turn("f", reason = "end_turn") +
            ChatMessage(role = "user", content = "孤立")
        assertEquals(listOf("问a", "答a", "问f", "答f"), GeneratedTurnGuard.dialogue(messages).map { it.content })
    }
}
