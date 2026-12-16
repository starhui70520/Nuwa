package com.rankchord.nuwa.nativeapp.viewmodel

import androidx.compose.runtime.Immutable
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.DraftAttachment
import com.rankchord.nuwa.nativeapp.model.DraftAttachmentStatus
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.RequestAttachments

@Immutable
data class ComposerDraftState(
    val text: String = "",
    val attachments: List<DraftAttachment> = emptyList(),
    val pendingReads: Int = 0,
) {
    fun canSend(isGenerating: Boolean, importingHistory: Boolean): Boolean =
        !isGenerating &&
            !importingHistory && pendingReads == 0 &&
            attachments.all { it.status == DraftAttachmentStatus.READY } &&
            (text.trim().isNotEmpty() || attachments.any { it.status == DraftAttachmentStatus.READY })
}

/** Restore only an unambiguous attachment failure. Never overwrite newly typed text or another conversation. */
internal object DraftRecovery {
    fun shouldRestore(kind: AiFailureKind, wire: RequestAttachments?): Boolean =
        kind == AiFailureKind.MissingCurrentAttachments || wire?.rejectsCurrentFile(kind) == true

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
