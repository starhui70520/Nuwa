package com.rankchord.nuwa.nativeapp.model

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import org.junit.Assert.*
import org.junit.Test

/**
 * 角色对话原位重新生成（`beginCharacterRetry` / `resolveCharacterRetry`）非破坏性回退单元测试。
 *
 * - **模块职责**：验证角色私聊/群聊对上一条回复发起重试时，未完成前（`PENDING` / `STREAMING` / `STOPPED`）持久化落盘与冷重启解码始终无损恢复原有效回复；且仅当新回复真正正常结束（`DONE` + `end_turn` + 非空白 + 非兜底模板块）时才原子替换原回复。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [ChatSession.beginCharacterRetry]、[ChatSession.resolveCharacterRetry] 与 [ChatDatabase.encodeSession]/[ChatDatabase.decodeSession]。
 * - **核心约束**：遇到用户中止、报错、空白文本、拒答（`refusal`）、输出截断（`max_tokens`）、暂停（`pause_turn`）、超出上下文窗口（`model_context_window_exceeded`）或固定模板占位块（`isTemplate = true`）时，`resolveCharacterRetry` 必须原样保留旧回复及原消息 ID。
 */
class CharacterRetryTest {
    private val question = ChatMessage(id = "q", role = "user", content = "颜色")
    private val old = ChatMessage(id = "a", role = "assistant", content = "蓝色", usage = MessageTokenUsage(inputTokens = 123))
    private val original = ChatSession(messages = listOf(question, old)).normalizedTree()
    private val started = original.beginCharacterRetry(
        original.messages.last(), ChatMessage(role = "assistant", status = ReplyStatus.PENDING),
    )

    /** 构造给定状态、正文及结束原因的重试中会话快照。 */
    private fun answer(status: ReplyStatus, text: String = "半句", stop: String? = null) =
        started.copy(messages = listOf(started.messages.first(), started.messages.last().copy(
            status = status, content = text, stopReason = stop,
        )))

    /** 验证在重试等待中、流式生成中或中途停止检查点落盘后，若发生进程重启冷读取，磁盘解码自动还原为重试前的原始完整回复且不残留 `retryOriginal`。 */
    @Test fun coldReadDuringRetryAndCheckpointRetainsOriginal() {
        for (snapshot in listOf(started, answer(ReplyStatus.STREAMING), answer(ReplyStatus.STOPPED))) {
            val disk = ChatDatabase.decodeSession(ChatDatabase.encodeSession(snapshot), strict = true)
            assertEquals(original.visibleMessages(), disk.visibleMessages())
            assertNull(disk.retryOriginal)
        }
    }

    /** 验证所有异常终止、截断、拒答、空白与模板块重试均安全回退至原回复；唯独正常完结（`DONE` + `"end_turn"`）的非空新回复原位继承原消息 ID 完成替换。 */
    @Test fun onlyCompletedNonemptyRetryReplacesOriginal() {
        for (interrupted in listOf(answer(ReplyStatus.STOPPED), answer(ReplyStatus.ERROR),
            answer(ReplyStatus.DONE, "  "), answer(ReplyStatus.DONE, stop = "refusal"),
            answer(ReplyStatus.DONE, stop = "max_tokens"), answer(ReplyStatus.DONE),
            answer(ReplyStatus.DONE, stop = "pause_turn"),
            answer(ReplyStatus.DONE, stop = "model_context_window_exceeded"))) {
            assertEquals(original, interrupted.resolveCharacterRetry())
        }
        val finished = answer(ReplyStatus.DONE, "红色", "end_turn")
        val template = finished.messages.last().copy(blocks = listOf(ReplyBlock.Text("固定模板", isTemplate = true)))
        assertEquals(original, finished.copy(messages = listOf(finished.messages.first(), template)).resolveCharacterRetry())
        val resolved = finished.resolveCharacterRetry()
        assertEquals(listOf("q", "a"), resolved.visibleMessages().map { it.id })
        assertEquals("红色", resolved.messages.last().content)
        assertEquals(2, resolved.messages.size)
        assertNull(resolved.retryOriginal)
    }
}
