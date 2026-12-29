package com.rankchord.nuwa.nativeapp.viewmodel

import androidx.compose.runtime.Immutable
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.RequestUsage
import com.rankchord.nuwa.nativeapp.service.ContextStats
import java.util.concurrent.atomic.AtomicLong

/**
 * 模块职责：当前活跃对话可见分支的时间线派生视图投影器与跨线程渲染预热器（Active Timeline Branch Projector & Renderer Prewarmer）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel] 在会话选中、消息追加、分支切换、压缩摘要变更、导入完成和界面重启时调用。
 * - 下游消费方：`ChatScreen`、`ChatTimelineRows`、`CharacterMessageRows` 直接订阅不可变 [ActiveTimeline] 渲染消息列表与上下文压缩分隔条。
 *
 * UI线程与重组性能约束：
 * - [ActiveTimeline] 标注 `@Immutable` 并携带全局原子单调递增的 `version`（`AtomicLong`），即使后台导入与主线程导航在不同调度器并发完成，
 *   唯一修订号也能保护 Compose UI 记忆缓存绝不发生 ABA 脏命中。
 * - 首屏加载或切换至经典 WebView 风格时，仅对末尾 `PREWARM_HISTORY_WINDOW`（60 条）可见消息预构建 [ReplyPresentation] 并预热线程安全的 Markdown AST / 图标缓存，
 *   严禁持有任何 `Activity` 或 `View` 引用杜绝内存泄漏。
 */

/** 当前活跃会话可见消息分支的完整预计算时间线快照。 */
@Immutable
data class ActiveTimeline(
    val sessionId: String,
    val version: Long,
    val messages: List<ChatMessage>,
    val versions: Map<String, MessageVersionInfo>,
    val contextStats: ContextStats,
    val compactionAfterMessage: Map<String, CompactionSpan>,
    val prebuiltPresentations: Map<String, ReplyPresentation> = emptyMap(),
)

/**
 * 线程安全的会话可见分支投影构建器。
 */
internal class TimelineProjection(
    private val warmMarkdown: (String) -> Unit = {},
    private val warmClassicIcons: () -> Unit = {},
) {
    private val revision = AtomicLong(1L)

    /**
     * 从会话消息树提取当前选中分支列表、分支版本映射、上下文 Token 统计与压缩区间锚点。
     * @param prewarmInitialWindow 为 `true` 时在后台线程提前构建最近 60 条助手回复的分块表示并预热正文 Markdown 解析缓存。
     */
    fun build(session: ChatSession, prewarmInitialWindow: Boolean = false): ActiveTimeline {
        val version = revision.incrementAndGet()
        val (messages, versions) = session.timelineBranch()
        val stats = ContextCompaction.inspectContextStats(
            messages, session.compactions, RequestUsage.contextVersion(session), fixedMemories = session.fixedMemories,
        )
        val afterMap = LinkedHashMap<String, CompactionSpan>()
        for (a in stats.activeCompactions) {
            afterMap.putIfAbsent(a.span.endMessageId, a.span)
        }
        val prebuilt = if (prewarmInitialWindow && messages.isNotEmpty()) {
            val startIdx = (messages.size - PREWARM_HISTORY_WINDOW).coerceAtLeast(0)
            val map = HashMap<String, ReplyPresentation>((messages.size - startIdx) * 2)
            for (i in startIdx until messages.size) {
                val m = messages[i]
                if (m.role != "user") {
                    val pres = ReplyPresentation.build(m)
                    map[m.id] = pres
                    if (pres.answer.isNotEmpty()) {
                        warmMarkdown(pres.answer)
                    }
                }
            }
            map
        } else {
            emptyMap()
        }
        return ActiveTimeline(
            sessionId = session.id,
            version = version,
            messages = messages,
            versions = versions,
            contextStats = stats,
            compactionAfterMessage = afterMap,
            prebuiltPresentations = prebuilt,
        )
    }

    /** 在后台预热启动时所需的经典图标，以及重启界面后可见的最近 60 条消息。 */
    fun prepareStyle(target: UiStyle, snapshot: ActiveTimeline?) {
        if (target == UiStyle.CLASSIC) warmClassicIcons()
        if (snapshot == null) return
        val messages = snapshot.messages
        for (i in maxOf(0, messages.size - PREWARM_HISTORY_WINDOW) until messages.size) {
            val message = messages[i]
            if (message.role == "user") continue
            val reply = snapshot.prebuiltPresentations[message.id] ?: ReplyPresentation.build(message)
            if (reply.answer.isNotEmpty()) warmMarkdown(reply.answer)
            for (step in reply.steps) {
                val text = when (step) {
                    is ReplyStep.Thought -> step.text
                    is ReplyStep.Preamble -> step.text
                    else -> continue
                }
                if (text.isNotEmpty()) warmMarkdown(text)
            }
        }
    }

    private companion object {
        const val PREWARM_HISTORY_WINDOW = 60
    }
}
