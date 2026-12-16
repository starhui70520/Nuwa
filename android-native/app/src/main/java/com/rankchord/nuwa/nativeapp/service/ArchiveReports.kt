package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome

data class MergeSessionsResult(
    val mergedSessions: List<ChatSession>,
    val changedIds: Set<String>,
    val outcome: SessionImportOutcome,
)

data class ArchiveImportReport(
    val sessions: List<ChatSession>,
    val skippedSessions: Int = 0,
    val skippedAttachments: Int = 0,
    val recoveredFromTruncatedZip: Boolean = false,
)

data class ArchiveExportSummary(
    val exportedSessions: Int = 0,
    val skippedSessions: Int = 0,
    val exportedAttachments: Int = 0,
    val skippedAttachments: Int = 0,
)

class ArchiveImportUserException(
    val userMessage: String,
    val technicalDetail: String? = null,
    cause: Throwable? = null,
) : IllegalStateException(userMessage, cause)
