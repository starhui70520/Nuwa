package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 归档增量合入/补全路径同步附件 `excludeFromMemory` 标记（FL-27）纯 JVM 回归测试。
 *
 * - 模块职责：验证重导跨设备归档时，用户在另一设备手动排除记忆的污染文档标记即使本地已有同 ID 原件也会被同步。
 * - 核心约束：`ArchiveTreeMerge.extend` 增量扩展已保留旧消息、`ArchiveSupplement.restore` 仅含标记变更的补全路径均按
 *   `local.excludeFromMemory || incoming.excludeFromMemory` 合并，绝不静默复活被排除文档，也不反向清除本地既有排除标记。
 */
class ArchiveAttachmentFlagMergeTest {
    private fun attachment(excluded: Boolean, localFileName: String? = "sample-f1") = FileAttachment(
        id = "f-rule", name = "设定.txt", size = 33, isImage = false,
        mimeType = "text/plain", localFileName = localFileName, excludeFromMemory = excluded,
    )

    private fun session(rounds: Int, file: FileAttachment) = ChatSession(
        id = "s-flag", title = "样本",
        messages = buildList {
            for (i in 1..rounds) {
                add(ChatMessage(id = "q$i", role = "user", content = "第${i}轮提问", files = if (i == 1) listOf(file) else emptyList()))
                add(ChatMessage(id = "a$i", role = "assistant", content = "第${i}轮回答"))
            }
        },
    ).normalizedTree()

    private fun merge(incoming: ChatSession, local: ChatSession) = ArchiveTreeMerge.mergeSessionBatch(
        incoming = listOf(incoming), existing = listOf(local), previousBranch = { null }, loadExisting = { it },
    )

    /** 补全路径（同轮次、仅标记变更）：本地已有同 ID 原件且 incoming 也带文件名时，旧短路曾整段跳过导致排除标记丢失。 */
    @Test
    fun restorePathSyncsExcludeFlagEvenWhenLocalFileAlreadyExists() {
        val local = session(2, attachment(excluded = false))
        val incoming = session(2, attachment(excluded = true))
        val merged = merge(incoming, local)
        assertEquals(1, merged.outcome.updatedCount)
        val restoredFirst = merged.mergedSessions.single().messages.first()
        assertTrue("重导归档的 excludeFromMemory=true 必须覆盖本地 false", restoredFirst.files.single().excludeFromMemory)
        assertEquals("sample-f1", restoredFirst.files.single().localFileName)
        // 本地已排除、归档未排除时不得反向复活
        val kept = merge(session(2, attachment(excluded = false)), session(2, attachment(excluded = true)))
        assertTrue(kept.mergedSessions.single().messages.first().files.single().excludeFromMemory)
        // 无标记变更的相同归档保持幂等跳过
        val noop = merge(session(2, attachment(excluded = true)), session(2, attachment(excluded = true)))
        assertEquals(0, noop.outcome.updatedCount)
        assertEquals(1, noop.outcome.skippedCount)
    }

    /** 增量扩展路径（本地是导入树前缀）：已保留旧消息的附件同样同步 excludeFromMemory，不因本地原件已存在而漏合并。 */
    @Test
    fun incrementalTreeExtensionSyncsExcludeFlagOnRetainedMessages() {
        val local = session(1, attachment(excluded = false))
        val incoming = session(2, attachment(excluded = true))
        val merged = merge(incoming, local)
        assertEquals(0, merged.outcome.branchedCount)
        assertEquals(1, merged.outcome.updatedCount)
        val messages = merged.mergedSessions.single().messages
        assertEquals(4, messages.size)
        // 旧消息保留本地 UUID，但附件排除标记按逻辑或同步为 true
        assertEquals("q1", messages.first().id)
        assertTrue("增量扩展保留的旧消息必须同步 excludeFromMemory", messages.first().files.single().excludeFromMemory)
        assertEquals("sample-f1", messages.first().files.single().localFileName)
        // 追加的新消息正常进入扩展树
        assertEquals("q2", messages[2].id)
        assertEquals("a2", messages[3].id)
        // 本地已排除而归档未排除时保持 true
        val kept = merge(session(2, attachment(excluded = false)), session(1, attachment(excluded = true)))
        assertTrue(kept.mergedSessions.single().messages.first().files.single().excludeFromMemory)
        // 两侧均未排除时保持 false，避免误伤正常附件
        val plain = merge(session(2, attachment(excluded = false)), session(1, attachment(excluded = false)))
        assertFalse(plain.mergedSessions.single().messages.first().files.single().excludeFromMemory)
    }
}
