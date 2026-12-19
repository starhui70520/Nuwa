package com.rankchord.nuwa.nativeapp.viewmodel

import androidx.compose.runtime.Immutable
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.DraftAttachment
import com.rankchord.nuwa.nativeapp.model.DraftAttachmentStatus
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.RequestAttachments

/**
 * 模块职责：输入框草稿不可变 UI 状态定义与发送失败后的安全草稿回滚策略（Composer Draft State & Safe Attachment Failure Recovery）。
 *
 * 状态流与事件调用链：
 * - 上游状态源：[ChatViewModel.composerDraft] 独立高频 `StateFlow`，由 `ChatComposer` 订阅渲染。
 * - 下游回滚调用：[ChatViewModel.launchStreamReply] 与 `executeCreationDirectorTurn` 在首包到达前遭遇当前附件被拒时调用 [DraftRecovery]。
 *
 * UI线程与重组性能约束：
 * - [ComposerDraftState] 标注 `@Immutable` 并通过独立 `StateFlow` 发布，确保用户每次按键仅重组底部输入栏，绝不触发消息时间线列表重组。
 * - 回滚时将 `sharedWithHistory` 置为 `true`，因为该轮用户提问已写入会话历史树，后续若用户从草稿移除该附件，不得误删服务端已关联的历史文件。
 */
@Immutable
data class ComposerDraftState(
    val text: String = "",
    val attachments: List<DraftAttachment> = emptyList(),
    val pendingReads: Int = 0,
) {
    /** 判断当前草稿是否满足立即发送条件：无生成/导入冲突、无后台读取中文件、所有附件均已就绪且文本或附件至少有一项非空。 */
    fun canSend(isGenerating: Boolean, importingHistory: Boolean): Boolean =
        !isGenerating &&
            !importingHistory && pendingReads == 0 &&
            attachments.all { it.status == DraftAttachmentStatus.READY } &&
            (text.trim().isNotEmpty() || attachments.any { it.status == DraftAttachmentStatus.READY })
}

/**
 * 附件发送失败后的无损草稿恢复器。
 * 核心约束：仅在明确属于当前轮附件缺失或被服务端拒绝时才恢复，且绝不覆盖用户在此期间新输入的任何文字或新添加的附件。
 */
internal object DraftRecovery {
    /** 判断流式请求失败原因是否明确归因于当前轮提交的附件不可用或被渠道拒绝。 */
    fun shouldRestore(kind: AiFailureKind, wire: RequestAttachments?): Boolean =
        kind == AiFailureKind.MissingCurrentAttachments || wire?.rejectsCurrentFile(kind) == true

    /**
     * 在当前会话草稿仍为空闲空白状态且附件 ID 列表严格一致时，将已提交草稿与最新上传文件元数据合并恢复。
     * 若用户已开始输入新内容或正在读取新附件，则返回 `null` 放弃回滚以保护用户新输入。
     */
    fun recover(
        submitted: ComposerDraftState?, current: ComposerDraftState, question: ChatMessage,
    ): ComposerDraftState? {
        if (submitted == null || submitted.attachments.isEmpty()) return null
        if (current.text.isNotEmpty() || current.attachments.isNotEmpty() || current.pendingReads != 0) return null
        if (question.files.map { it.id } != submitted.attachments.map { it.file.id }) return null
        return submitted.copy(pendingReads = 0, attachments = submitted.attachments.zip(question.files) { source, file ->
            source.copy(file = file, sharedWithHistory = true, status = DraftAttachmentStatus.READY, errorMessage = null)
        })
    }
}
