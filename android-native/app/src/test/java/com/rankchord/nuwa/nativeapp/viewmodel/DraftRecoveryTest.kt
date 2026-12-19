package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import org.junit.Assert.*
import org.junit.Test

/**
 * 发送失败草稿安全回填（`DraftRecovery`）与企划演员阵容解析（`CreationStudioUiState.castFor`）单元测试。
 *
 * - 模块职责：验证 `DraftRecovery.recover` 与 `shouldRestore` 在附件类发送失败时有条件恢复输入框文字与最新 `serverId` 附件，
 *   以及 `CreationStudioUiState.castFor` 对显式空名单与已删除角色 ID 名单的严格区分。
 * - 调用链与依赖：被 `ChatViewModel` 在首轮发送遭遇附件失效/不支持图片时调用以恢复用户待发草稿，并在群像企划构建导演提示词时筛选参演角色。
 * - 核心约束：
 *   1. 仅当原会话输入框当前完全空闲（无新输入文字、无附件、无挂起文件读取）时才允许回填草稿，同时继承刚上传获得的最新 `serverId` 并标记 `sharedWithHistory = true`（防止用户移除草稿芯片时误删历史消息引用的物理文件）。
 *   2. 仅当前轮次附件引发的可操作拒绝（`MissingCurrentAttachments`、命中当前轮次坐标的 `UnsupportedImage`、命中当前轮次新 `serverId` 的 `InvalidatedFiles`）才触发恢复；历史轮次损坏图片或普通断流绝不覆盖输入框。
 *   3. 企划 `characterIds` 显式为空列表时允许调用全角色库，但若原本配置了角色 ID 列表而对应角色均已被删除，则必须返回空阵容而非回退到全角色库。
 */
class DraftRecoveryTest {
    private val original = FileAttachment(id = "picture", serverId = "old", name = "image.png",
        size = 128, isImage = true, mimeType = "image/png", localFileName = "keep.png")
    private val submitted = ComposerDraftState("带图", listOf(DraftAttachment(original.id, original)))
    private val question = ChatMessage(role = "user", content = submitted.text,
        files = listOf(original.copy(serverId = "new")))

    /**
     * 验证仅在当前输入框为空且无异步读取时才恢复已提交草稿（携带更新后的 `serverId` 与 `sharedWithHistory = true`），绝不冲掉用户正在输入的下一条草稿。
     */
    @Test fun onlyEmptyOriginalSessionCanRecoverWithNewFileIds() {
        val draft = DraftRecovery.recover(submitted, ComposerDraftState(), question)!!
        assertEquals(submitted.text, draft.text)
        assertEquals("new", draft.attachments.single().file.serverId)
        assertTrue(draft.attachments.single().sharedWithHistory)
        for (busy in listOf(ComposerDraftState("下一条"), submitted, ComposerDraftState(pendingReads = 1))) {
            assertNull(DraftRecovery.recover(submitted, busy, question))
        }
        assertNull(DraftRecovery.recover(null, ComposerDraftState(), question))
        assertNull(DraftRecovery.recover(submitted, ComposerDraftState(), question.copy(files = emptyList())))
    }

    /**
     * 验证 `DraftRecovery.shouldRestore` 精确比对 `RequestAttachments` 坐标与文件 ID，仅恢复当前提问轮次的附件故障，忽略历史轮次附件错误与网络中断。
     */
    @Test fun historicalOrAmbiguousFailureCannotOverwriteTheComposer() {
        val wire = RequestAttachments(mapOf(
            (2 to 1) to RequestAttachments.Part(original, current = false, reference = true),
            (7 to 2) to RequestAttachments.Part(question.files.single(), current = true, reference = true),
        ), 0, 0)
        assertTrue(DraftRecovery.shouldRestore(AiFailureKind.MissingCurrentAttachments, null))
        assertTrue(DraftRecovery.shouldRestore(AiFailureKind.UnsupportedImage(7, 2), wire))
        assertTrue(DraftRecovery.shouldRestore(AiFailureKind.InvalidatedFiles(setOf("new")), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.InvalidatedFiles(setOf("old")), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.UnsupportedImage(2, 1), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.UnsupportedImage(8, 9), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.InterruptedStream, wire))
    }

    /**
     * 验证开放企划（初始空 `characterIds`）可使用全部角色，而成员全部被删的指定名单企划返回空列表且部分删除时仅保留存活成员。
     */
    @Test fun onlyAnExplicitlyEmptyRosterAllowsTheEntireLibrary() {
        val actor = CharacterCard(id = "c", name = "角色", persona = "设定")
        val studio = CreationStudioUiState(characters = listOf(actor))
        assertEquals(listOf(actor), studio.castFor(CreationGroup(name = "开放")))
        assertTrue(studio.castFor(CreationGroup(name = "丢失", characterIds = listOf("deleted"))).isEmpty())
        assertEquals(listOf(actor), studio.castFor(CreationGroup(name = "名单", characterIds = listOf("c", "deleted"))))
    }
}
