package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import kotlinx.coroutines.Dispatchers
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
            sponsoredByteLimitExclusive = target.byteLimitExclusive,
        )
        aiClient.streamChat(params).collect { response.accept(it) }
        response
    }
}
