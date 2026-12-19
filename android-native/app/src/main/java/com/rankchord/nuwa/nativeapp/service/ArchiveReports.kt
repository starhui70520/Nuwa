package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome

/**
 * 模块职责：对话归档导入、导出与增量树合并的结果汇报模型与用户可读导入异常定义。
 * 调用链与依赖：作为 [DeepSeekArchiveCodec]、[ArchiveTreeMerge]、[ArchiveOutput] 与上层仓储/ViewModel 之间的公共返回契约。
 * 核心约束与容错边界：[ArchiveImportUserException] 分离面向用户的友好中文提示 [ArchiveImportUserException.userMessage] 与脱敏诊断摘要 [ArchiveImportUserException.technicalDetail]。
 */
data class MergeSessionsResult(
    val mergedSessions: List<ChatSession>,
    val changedIds: Set<String>,
    val outcome: SessionImportOutcome,
)

/**
 * 本地归档导入详细统计结果。
 *
 * @property sessions 成功解析出的对话列表。
 * @property skippedSessions 因局部 JSON 损坏或结构异常而跳过的会话数。
 * @property skippedAttachments 因文件损坏、截断或读取越界而跳过的内嵌附件数。
 * @property recoveredFromTruncatedZip 是否触发了截断 ZIP 或截断 JSON 抢救路径。
 */
data class ArchiveImportReport(
    val sessions: List<ChatSession>,
    val skippedSessions: Int = 0,
    val skippedAttachments: Int = 0,
    val recoveredFromTruncatedZip: Boolean = false,
)

/**
 * 归档导出完成统计摘要，用于导出后 UI 汇报及 [ArchiveOutput.verify] 条目数一致性核验。
 */
data class ArchiveExportSummary(
    val exportedSessions: Int = 0,
    val skippedSessions: Int = 0,
    val exportedAttachments: Int = 0,
    val skippedAttachments: Int = 0,
)

/**
 * 导入归档格式不支持、文件为空、为过期网页报错页或损坏不可恢复时抛出的结构化业务异常。
 */
class ArchiveImportUserException(
    val userMessage: String,
    val technicalDetail: String? = null,
    cause: Throwable? = null,
) : IllegalStateException(userMessage, cause)
