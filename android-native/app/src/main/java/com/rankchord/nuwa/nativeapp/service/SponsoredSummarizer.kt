package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * 模块职责：平台内置赞助通道（RankAI 固定端点）的上下文压缩摘要流式生成客户端。
 * 调用链与依赖：由后台/手动上下文整理流程构造并作为 `generate` 闭包注入 [CompactionBatch]；依赖 [ContextCompaction]、[AttachmentStore.readTextForCompaction] 与 [AiStreamClient]。
 * 核心约束与容错边界：
 * 1. 路由隔离：摘要请求固定发往 `NuwaDefaults.RANKAI_BASE_URL` / `RANKAI_MODEL`（禁用深度思考、联网搜索、自动标题与图片上传），完全独立于用户当前配置的聊天渠道或自定义密钥。
 * 2. 零盲目重试：网络掉线、限流或服务端拒绝时绝不在本层自动重发赞助 POST 请求；仅允许外层 [CompactionBatch] 在明确收到请求体体积超限错误时缩小 `byteLimitExclusive` 并二分拆块后重新调度。
 */
internal class SponsoredSummarizer(
    private val aiClient: AiStreamClient,
    private val attachmentStore: AttachmentStore,
    private val ruleTextCache: CompactionRuleTextCache? = null,
) {
    /** 在 IO 调度器上为目标轮次分块 [target] 组装提示词（含本地文本/DOCX 摘录）并流式收集 [CompactionResponse]。 */
    suspend fun generate(target: CompactionTarget): CompactionResponse = withContext(Dispatchers.IO) {
        val scene = target.scene
        val systemPrompt = ContextCompaction.compactionSystemPrompt(scene)
        val userPrompt = ContextCompaction.buildCompactionUserPrompt(scene, target) { f ->
            ruleTextCache?.readOrLoad(f, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
                ?: attachmentStore.readTextForCompaction(f, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
        }
        val q = ChatMessage(role = "user", content = userPrompt)
        // A rate limit, missing response or dropped stream never repeats the sponsored POST.
        // Only the batch coordinator may replace an oversized range with smaller inputs.
        val response = CompactionResponse()
        val params = StreamChatParams(
            protocol = ApiProtocol.OPENAI,
            baseUrl = NuwaDefaults.RANKAI_BASE_URL,
            secret = NuwaDefaults.RANKAI_FALLBACK_KEY,
            useAccount = false,
            model = NuwaDefaults.RANKAI_MODEL,
            systemPrompt = systemPrompt,
            history = emptyList(),
            compactions = null,
            question = q,
            thinkingEnabled = false,
            searchEnabled = false,
            wantsTitle = false,
            omitExtendedFor1M = true,
            imageCap = 0,
            // Keep rule ledgers stable across retries without changing normal chat sampling.
            samplingTemperature = 0.15,
            sponsoredByteLimitExclusive = target.byteLimitExclusive,
        )
        aiClient.streamChat(params).collect { response.accept(it) }
        response
    }
}
