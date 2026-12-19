package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/**
 * 模块职责：角色单聊与多角色导演合成回合的局部模型参数降级、真实开场白注入与角色专属私有对话历史切片策略。
 * 调用链与依赖：被角色对话执行器、群聊导演合成流程及 [CastTurnRunner] / [DirectorPlan] 调用；依赖 [ContextCompaction]。
 * 核心约束与容错边界：
 * 1. 零全局状态污染：[settings] 仅针对当前角色子调用返回临时 `copy`（关闭深度思考与联网搜索，并将官方 `api.deepseek.com` 上的 `deepseek-reasoner` 自动降级为 `deepseek-chat`），绝不篡改用户持久化的全局设置。
 * 2. 真实展示开场白保真（[withOpening] / [openingGreeting]）：首轮（尚无历史用户轮次）把会话根节点上真实展示的已完成角色开场白注入当前提问；
 *    第 2 轮起由 `ContextCompaction.contextRounds` 将同一开场白一次性挂载到第 1 轮历史 `user` 上，随上下文投影/压缩自然收束，绝不再每轮重复顶在最新提问上方。
 * 3. 角色视角隔离（[actorHistory]）：仅从当前可见、未压缩且已完成的轮次中提取属于该角色自身的最近最多 2 次真实演绎问答（单条限 2000 字符），严禁混入其他角色的后台对话。
 */
internal object CharacterTurnPolicy {
    /** 单轮导演规划允许执行的最大角色调用次数。 */
    const val MAX_CALLS = 3

    /** 为子角色直接演绎调用生成禁用思考与搜索的回合局部 [AppSettings] 副本。 */
    fun settings(settings: AppSettings, direct: Boolean): AppSettings {
        if (!direct) return settings
        return settings.copy(
            thinkingEnabled = false,
            searchEnabled = false,
            apiModel = if (isReasonerAlias(settings)) "deepseek-chat" else settings.apiModel,
        )
    }

    private fun isReasonerAlias(settings: AppSettings): Boolean {
        if (settings.effectiveProtocol != ApiProtocol.OPENAI ||
            !settings.apiModel.trim().equals("deepseek-reasoner", ignoreCase = true)
        ) return false
        val endpoint = settings.effectiveBaseUrl.toHttpUrlOrNull() ?: return false
        return endpoint.isHttps && endpoint.port == 443 && endpoint.host == "api.deepseek.com"
    }

    /** 选择导演第二阶段正文合成所使用的非推理模型名称。 */
    fun synthesisModel(settings: AppSettings): String =
        if (isReasonerAlias(settings)) "deepseek-chat" else settings.effectiveModel(thinking = false)

    /** 提取会话根节点上有效展示的已完成角色开场白；用户首句、子分支、未完成、拒答或模板消息返回 `null`。 */
    fun openingGreeting(message: ChatMessage?): String? {
        val first = message ?: return null
        if (first.parentId != null || first.role != "assistant" || first.status != ReplyStatus.DONE ||
            first.stopReason == "refusal" || first.hasTemplateBlock
        ) return null
        return first.fullTextContent.ifBlank { first.content }.trim().takeIf { it.isNotEmpty() }
    }

    /** 生成开场白提示的统一引用格式，供首轮注入与第 1 轮历史挂载复用。 */
    fun openingContextPrefix(opening: String): String = "【本会话中角色已经说过的开场白】\n$opening"

    /**
     * 仅在本轮尚无历史用户轮次（真正首轮）时，将根节点真实展示的角色开场白前置拼接到当前提问背景 [context]；
     * 第 2 轮起历史轮次已由 `contextRounds` 携带开场白，绝不再重复注入。
     */
    fun withOpening(history: List<ChatMessage>, context: String): String {
        if (history.any { it.role == "user" }) return context
        val opening = openingGreeting(history.firstOrNull()) ?: return context
        val quote = openingContextPrefix(opening)
        return if (context.isBlank()) quote else "$quote\n\n$context"
    }

    /** 提取指定角色 [actor] 在当前未压缩活跃分支中最近最多 2 次成功调用的局部私有历史消息对。 */
    fun actorHistory(
        sessionId: String, actor: String, history: List<ChatMessage>, compactions: List<CompactionSpan>?,
        calls: Map<String, List<CharacterInvocationRecord>>,
    ): List<ChatMessage> {
        if (calls.isEmpty()) return emptyList()
        val rounds = ContextCompaction.contextRounds(history)
        val spans = ContextCompaction.resolveActiveCompactions(rounds, compactions)
        val selected = mutableListOf<CharacterInvocationRecord>()
        for (i in rounds.indices.reversed()) {
            val reply = rounds[i].reply
            if (reply.status != ReplyStatus.DONE || spans.any { i in it.startRoundIndex..it.endRoundIndex }) continue
            for (record in calls[reply.id].orEmpty().sortedByDescending { it.seqOrder }) {
                if (record.sessionId != sessionId || record.characterId != actor ||
                    record.assistantMessageId != reply.id || record.status != CharacterCallStatus.DONE ||
                    record.promptToCharacter.isBlank() || record.characterReply.isBlank()
                ) continue
                selected += record
                if (selected.size == 2) break
            }
            if (selected.size == 2) break
        }
        return selected.asReversed().flatMap { record ->
            listOf(
                ChatMessage(role = "user", content = record.promptToCharacter.take(2_000), status = ReplyStatus.DONE),
                ChatMessage(role = "assistant", content = record.characterReply.take(2_000), status = ReplyStatus.DONE),
            )
        }
    }
}
