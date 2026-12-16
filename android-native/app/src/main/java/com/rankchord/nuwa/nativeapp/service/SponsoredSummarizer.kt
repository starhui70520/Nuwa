package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** Platform-funded summaries have a fixed destination, independent of the user's chat route. */
internal class SponsoredSummarizer(
    private val aiClient: AiStreamClient,
    private val attachmentStore: AttachmentStore,
) {
    suspend fun generate(target: CompactionTarget): CompactionResponse = withContext(Dispatchers.IO) {
        val scene = target.scene
        val systemPrompt = ContextCompaction.compactionSystemPrompt(scene)
        val userPrompt = ContextCompaction.buildCompactionUserPrompt(scene, target) { f ->
            attachmentStore.readTextForCompaction(f, ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE)
        }
        val q = ChatMessage(role = "user", content = userPrompt)
        for (attempt in 0 until 3) {
            val response = CompactionResponse()
            try {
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
                )
                aiClient.streamChat(params).collect { response.accept(it) }
                return@withContext response
            } catch (e: AiStreamException) {
                // A gateway timeout or partial stream may have already consumed a paid request.
                if (!response.shouldRetry(e, attempt)) throw e
                delay(if (attempt == 0) 2500L else 5000L)
            }
        }
        error("整理重试次数已用尽")
    }
}
