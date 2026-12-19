package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession

/**
 * 模块职责：向会话持久化事务暴露单趟同步迭代能力的流式历史导入源句柄。
 * 调用链与依赖：由 [HistoryFileReader]、[HistoryJsonStream]、[SharedHistoryReader] 构造并传入持久化合并回调；关联可选的 [ImportImages] 附件暂存事务。
 * 核心约束与容错边界：调用方必须在 [HistoryFileReader.withFile] 作用域闭包内同步调用 [forEachSession] 消费完毕，严禁将本实例逃逸保存至作用域外部（底层 `ZipFile` 与临时 SQLite 库将在退出时关闭）。
 */
internal class HistoryImportSource(
    initialCount: Int,
    initialNote: String? = null,
    internal val images: ImportImages? = null,
    private val read: (HistoryImportSource, (ChatSession) -> Unit) -> Unit,
) {
    constructor(
        count: Int,
        note: String? = null,
        images: ImportImages? = null,
        read: ((ChatSession) -> Unit) -> Unit,
    ) : this(count, note, images, { _, accept -> read(accept) })

    private val baseCount = initialCount
    private val baseNote = initialNote

    /** 流式消费期间因单条记录结构损坏（`IllegalArgumentException` / `JSONException`）被安全跳过的会话条数。 */
    var skippedSessions: Int = 0
        private set

    /** 当前有效可提交的会话总数（自动扣减流式回放中跳过的单条结构损坏记录）。 */
    val count: Int
        get() = (baseCount - skippedSessions).coerceAtLeast(0)

    /** 汇总首趟预检提示与流式跳过损坏记录数的用户可读导入说明。 */
    val note: String?
        get() = listOfNotNull(
            baseNote?.takeIf { it.isNotBlank() },
            if (skippedSessions > 0) "跳过 $skippedSessions 条损坏对话" else null,
        ).joinToString("，").ifEmpty { null }

    /** 记录在流式读取过程中跳过了一条结构损坏的单会话记录。 */
    internal fun recordSkippedSession() {
        skippedSessions += 1
    }

    /** 派生附带前置恢复提示 [prefixNote] 且透传底层跳过计数的包装导入源。 */
    internal fun withPrependedNote(prefixNote: String, overrideImages: ImportImages? = images): HistoryImportSource {
        val mergedBaseNote = listOfNotNull(prefixNote.takeIf { it.isNotBlank() }, baseNote?.takeIf { it.isNotBlank() })
            .joinToString("，")
            .ifEmpty { null }
        return HistoryImportSource(baseCount, mergedBaseNote, overrideImages) { wrapper, accept ->
            forEachSession(accept)
            repeat(skippedSessions) { wrapper.recordSkippedSession() }
        }
    }

    /** 顺序流式遍历每一条待合并导入的 [ChatSession]。 */
    fun forEachSession(accept: (ChatSession) -> Unit) {
        skippedSessions = 0
        read(this, accept)
    }

    companion object {
        /** 将已在内存中的小批量 [sessions] 列表包装为统一 [HistoryImportSource]。 */
        fun of(sessions: List<ChatSession>, note: String? = null) =
            HistoryImportSource(sessions.size, note) { accept -> sessions.forEach(accept) }
    }
}
