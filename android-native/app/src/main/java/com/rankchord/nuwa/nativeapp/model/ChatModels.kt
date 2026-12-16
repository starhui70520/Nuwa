package com.rankchord.nuwa.nativeapp.model

import androidx.compose.runtime.Immutable
import java.util.UUID
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

enum class AppLocale(val key: String, val label: String) {
    ZH_CN("zh-CN", "简体中文"),
    EN_US("en-US", "English");

    companion object {
        fun fromKey(key: String?): AppLocale = entries.firstOrNull { it.key == key } ?: ZH_CN
    }
}

enum class ThemeMode(val key: String, val zhLabel: String, val enLabel: String) {
    SYSTEM("system", "跟随系统", "System"),
    LIGHT("light", "浅色", "Light"),
    DARK("dark", "深色", "Dark");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): ThemeMode = entries.firstOrNull { it.key == key } ?: SYSTEM
    }
}

enum class UiStyle(val key: String, val zhLabel: String, val enLabel: String) {
    MODERN("modern", "最新版", "Latest"),
    CLASSIC("classic", "经典旧版 (v0.1)", "Classic (v0.1)");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): UiStyle = entries.firstOrNull { it.key == key } ?: MODERN
    }
}

enum class VisualEffectMode(val key: String) {
    AUTO("auto"),
    SMOOTH("smooth"),
    VISUAL("visual");

    fun displayNameKey(): String = when (this) {
        AUTO -> "visualModeAuto"
        SMOOTH -> "visualModeSmooth"
        VISUAL -> "visualModeVisual"
    }

    companion object {
        fun fromKey(key: String?): VisualEffectMode = entries.firstOrNull { it.key == key } ?: AUTO
    }
}

enum class NuwaVisualTier {
    SMOOTH,
    VISUAL,
}

enum class AuthMode(val key: String) {
    DEEPSEEK_ACCOUNT("deepseek-account"),
    RANKAI_FREE("rankai-free"),
    API_KEY("api-key"),
    UNSELECTED("unselected");

    companion object {
        /** Keep an explicit choice even when locked. Infer a pre-selector profile only if unique. */
        fun restore(raw: String?, rank: Boolean, deepSeek: Boolean, custom: Boolean): AuthMode {
            if (raw != null) return entries.firstOrNull { it.key == raw } ?: UNSELECTED
            val candidates = listOfNotNull(
                RANKAI_FREE.takeIf { rank }, DEEPSEEK_ACCOUNT.takeIf { deepSeek }, API_KEY.takeIf { custom },
            )
            return if (candidates.isEmpty()) API_KEY else candidates.singleOrNull() ?: UNSELECTED
        }
    }
}

enum class ApiProtocol(val key: String, val zhLabel: String, val enLabel: String) {
    OPENAI("openai", "OpenAI 兼容", "OpenAI Compatible"),
    ANTHROPIC("anthropic", "Anthropic 兼容", "Anthropic Compatible"),
    GEMINI("gemini", "Google Gemini", "Google Gemini");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): ApiProtocol = entries.firstOrNull { it.key == key } ?: ANTHROPIC
    }
}

enum class SpeechEngine(val key: String, val zhLabel: String, val enLabel: String) {
    AUTO("auto", "自动", "Auto"),
    NATIVE("native", "设备原生", "Device Native"),
    CLOUD("cloud", "云端", "Cloud");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): SpeechEngine = entries.firstOrNull { it.key == key } ?: AUTO
    }
}

enum class TtsVoice(val key: String, val zhLabel: String, val enLabel: String) {
    STELLA("stella", "海星（女声）", "Stella (Female)"),
    TIDE("tide", "暗潮（男声）", "Tide (Male)");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): TtsVoice = entries.firstOrNull { it.key == key } ?: STELLA
    }
}

enum class ReplyStatus(val key: String) {
    PENDING("pending"),
    STREAMING("streaming"),
    DONE("done"),
    STOPPED("stopped"),
    ERROR("error");

    val isLive: Boolean get() = this == PENDING || this == STREAMING

    companion object {
        fun fromKey(key: String?): ReplyStatus = entries.firstOrNull { it.key == key } ?: DONE
    }
}

enum class CompactionSource(val key: String) {
    AUTO("auto"),
    MANUAL("manual");

    companion object {
        fun fromKey(key: String?): CompactionSource = entries.firstOrNull { it.key == key } ?: MANUAL
    }
}

data class ProviderPreset(
    val id: String,
    val label: String,
    val protocol: ApiProtocol,
    val baseUrl: String,
    val model: String,
) {
    companion object {
        val presets: List<ProviderPreset> = listOf(
            ProviderPreset("deepseek", "DeepSeek 官方 (Anthropic)", ApiProtocol.ANTHROPIC, "https://api.deepseek.com", "deepseek-flash"),
            ProviderPreset("deepseek-openai", "DeepSeek (OpenAI 兼容)", ApiProtocol.OPENAI, "https://api.deepseek.com", "deepseek-chat"),
            ProviderPreset("openai", "OpenAI 兼容中转", ApiProtocol.OPENAI, "https://api.openai.com/v1", "gpt-4o-mini"),
            ProviderPreset("anthropic", "Anthropic 官方", ApiProtocol.ANTHROPIC, "https://api.anthropic.com", "claude-sonnet-4-20250514"),
            ProviderPreset("gemini", "Google Gemini 官方", ApiProtocol.GEMINI, "https://generativelanguage.googleapis.com", "gemini-flash-latest"),
        )
    }
}

object NuwaDefaults {
    const val DEEPSEEK_ORIGIN = "https://api.deepseek.com"
    const val RANKAI_ORIGIN = "https://api.rankai.rankchord.com"
    const val RANKAI_BASE_URL = "https://api.rankai.rankchord.com/v1"
    const val RANKAI_MODEL = "deepseek-v4.1-flash"
    const val RANKAI_FALLBACK_KEY = "chd_cm6J1GxDVbfPvFKycJGi74TtbJbsmrpXi_HSpF3p1lc"
    const val DEFAULT_ANTHROPIC_MODEL = "deepseek-flash"
    const val DEFAULT_OPENAI_BASE_URL = "https://api.deepseek.com/v1"
    const val DEFAULT_OPENAI_MODEL = "deepseek-chat"
    const val DEFAULT_GEMINI_BASE_URL = "https://generativelanguage.googleapis.com"
    const val DEFAULT_GEMINI_MODEL = "gemini-flash-latest"
    const val DEFAULT_SYSTEM_PROMPT = "该助手为DeepSeek，由深度求索公司创造。"
    const val ACCOUNT_CENTER_URL = "https://account.rankchord.com"
    const val RANKAI_CONSOLE_URL = "https://rankai.rankchord.com"
    const val DEEPSEEK_TOP_UP_URL = "https://platform.deepseek.com/top_up"
    const val DEEPSEEK_API_KEYS_URL = "https://platform.deepseek.com/api_keys"
    const val API_DOCS_URL = "https://api-docs.deepseek.com/zh-cn/"
    const val PRIVACY_POLICY_URL = "https://rankchord.com/nuwa/privacy"
    const val TERMS_URL = "https://account.rankchord.com/terms"
    const val ACCOUNT_PRIVACY_URL = "https://account.rankchord.com/privacy"
    const val ICP_NUMBER = "粤ICP备2026010599号-2A"
    const val ICP_URL = "https://beian.miit.gov.cn/"
    const val QQ_GROUP_NUMBER = "4502059"
    const val QQ_GROUP_DEEP_LINK = "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=4502059&card_type=group&source=qrcode"
    val FONT_SIZE_OPTIONS = listOf(12f, 14f, 16f, 18f, 20f, 22f)
}

@Immutable
data class UserLocation(
    val region: String,
    val province: String? = null,
    val city: String? = null,
)

@Immutable
data class TextCitation(
    val url: String,
    val title: String? = null,
    val citedText: String? = null,
)

@Immutable
data class WebSearchResultItem(
    val url: String,
    val title: String,
    val snippet: String? = null,
    val siteName: String? = null,
    val siteIcon: String? = null,
    val pageAge: String? = null,
)

@Immutable
data class WebFetchResultInfo(
    val url: String? = null,
    val title: String? = null,
    val publishedAt: String? = null,
    val errorCode: String? = null,
    val documentText: String? = null,
)

@Immutable
data class ServerToolUseInfo(
    val id: String,
    val name: String,
    val kind: String, // search | deep_search | read_link | image_search | deep_image_search
    val action: String, // search | open_page | read_link | find_in_page
    val queries: List<String> = emptyList(),
    val url: String? = null,
    val pattern: String? = null,
)

@Immutable
sealed class ReplyBlock {
    abstract val id: String

    @Immutable
    data class Thinking(
        override val id: String = UUID.randomUUID().toString(),
        val text: String = "",
        val signature: String? = null,
        val startedAtMs: Long? = null,
        val endedAtMs: Long? = null,
        val elapsedSeconds: Double? = null,
    ) : ReplyBlock()

    @Immutable
    data class Text(
        override val id: String = UUID.randomUUID().toString(),
        val text: String = "",
        val citations: List<TextCitation> = emptyList(),
        val isTemplate: Boolean = false,
    ) : ReplyBlock()

    @Immutable
    data class ServerToolUse(
        override val id: String = UUID.randomUUID().toString(),
        val info: ServerToolUseInfo,
    ) : ReplyBlock()

    @Immutable
    data class WebSearchResult(
        override val id: String = UUID.randomUUID().toString(),
        val toolUseId: String,
        val kind: String = "search",
        val items: List<WebSearchResultItem> = emptyList(),
        val errorCode: String? = null,
    ) : ReplyBlock()

    @Immutable
    data class WebFetchResult(
        override val id: String = UUID.randomUUID().toString(),
        val toolUseId: String,
        val kind: String = "open_page",
        val result: WebFetchResultInfo = WebFetchResultInfo(),
        val signature: String? = null,
    ) : ReplyBlock()
}

@Immutable
data class FileAttachment(
    val id: String = UUID.randomUUID().toString(),
    val serverId: String? = null,
    val serverIdScope: String? = null,
    val name: String,
    val size: Long,
    val isImage: Boolean,
    val mimeType: String,
    val localFileName: String? = null,
    // Local preference for summary projection only. It never removes a message or its original.
    val excludeFromMemory: Boolean = false,
)

enum class DraftAttachmentStatus { UPLOADING, READY, FAILED }

@Immutable
data class DraftAttachment(
    val id: String,
    val file: FileAttachment,
    val status: DraftAttachmentStatus = DraftAttachmentStatus.READY,
    val errorMessage: String? = null,
    val sourcePhotoId: Long? = null,
    /** Failed message history can still reference the uploaded object. Removing its draft must not delete it. */
    val sharedWithHistory: Boolean = false,
)

@Immutable
data class RecalledMemory(
    val roundNumbers: List<Int>,
    val spanTitles: List<String>,
    val blockText: String? = null,
)

@Immutable
data class MessageTokenUsage(
    val inputTokens: Int? = null,
    val outputTokens: Int? = null,
    val cachedInputTokens: Int? = null,
    // Billing can span multiple calls. Only the last call represents a context window.
    val contextInputTokens: Int? = null,
    val contextVersion: Long? = null,
) {
    val measuredInput: Int? get() =
        if (contextVersion == null) contextInputTokens ?: inputTokens else contextInputTokens
}

@Immutable
data class CompactionSpan(
    val id: String = UUID.randomUUID().toString(),
    val startMessageId: String,
    val endMessageId: String,
    val title: String,
    val summary: String,
    val keywords: List<String>? = null,
    val editedByUser: Boolean? = null,
    val disabled: Boolean? = null,
    val source: CompactionSource = CompactionSource.MANUAL,
    val coveredRounds: Int,
    val originalTokensEstimate: Int,
    val summaryTokensEstimate: Int,
    val model: String? = null,
    val createdAt: Long = System.currentTimeMillis(),
    val updatedAt: Long = System.currentTimeMillis(),
)

@Immutable
data class ChatMessage(
    val id: String = UUID.randomUUID().toString(),
    val parentId: String? = null,
    val selectedChildId: String? = null,
    val role: String, // "user" | "assistant" | "system"
    val content: String = "",
    val reasoning: String = "",
    val thinkingSeconds: Double? = null,
    val files: List<FileAttachment> = emptyList(),
    val blocks: List<ReplyBlock> = emptyList(),
    val status: ReplyStatus = ReplyStatus.DONE,
    val stopReason: String? = null,
    val thinkingEnabled: Boolean = false,
    val searchEnabled: Boolean = false,
    val prefixEnabled: Boolean = true,
    val latestReminder: String? = null,
    val recalledMemory: RecalledMemory? = null,
    val usage: MessageTokenUsage? = null,
    val model: String? = null,
    val billingSource: String? = null, // "rankai" | "deepseek" | null
    val createdAt: Long = System.currentTimeMillis(),
    val errorMessage: String? = null,
) {
    val isStreaming: Boolean get() = status.isLive

    val fullTextContent: String
        get() {
            if (role == "assistant" && blocks.isNotEmpty()) {
                var firstText: String? = null
                var count = 0
                for (b in blocks) {
                    if (b is ReplyBlock.Text && b.text.isNotEmpty()) {
                        count += 1
                        if (count == 1) firstText = b.text
                    }
                }
                if (count == 1) return firstText!!
                if (count > 1) {
                    return buildString {
                        for (b in blocks) if (b is ReplyBlock.Text && b.text.isNotEmpty()) append(b.text)
                    }
                }
            }
            return content
        }

    val fullThinkingContent: String
        get() {
            if (role == "assistant" && blocks.isNotEmpty()) {
                var firstThink: String? = null
                var count = 0
                for (b in blocks) {
                    if (b is ReplyBlock.Thinking && b.text.isNotEmpty()) {
                        count += 1
                        if (count == 1) firstThink = b.text
                    }
                }
                if (count == 1) return firstThink!!
                if (count > 1) {
                    return buildString {
                        var first = true
                        for (b in blocks) if (b is ReplyBlock.Thinking && b.text.isNotEmpty()) {
                            if (!first) append('\n')
                            append(b.text)
                            first = false
                        }
                    }
                }
            }
            return reasoning
        }

    val allSearchResults: List<WebSearchResultItem>
        get() {
            val seen = LinkedHashSet<String>()
            val out = mutableListOf<WebSearchResultItem>()
            for (b in blocks) {
                if (b is ReplyBlock.WebSearchResult) {
                    for (item in b.items) {
                        if (item.url.isNotBlank() && seen.add(item.url)) {
                            out.add(item)
                        }
                    }
                }
            }
            return out
        }

    val allCitations: List<TextCitation>
        get() {
            val seen = LinkedHashSet<String>()
            val out = mutableListOf<TextCitation>()
            for (b in blocks) {
                if (b is ReplyBlock.Text) {
                    for (c in b.citations) {
                        if (c.url.isNotBlank() && seen.add(c.url)) {
                            out.add(c)
                        }
                    }
                }
            }
            return out
        }

    val hasTemplateBlock: Boolean
        get() = blocks.any { it is ReplyBlock.Text && it.isTemplate }

    val canContinueReply: Boolean
        get() {
            if (role != "assistant" || !prefixEnabled) return false
            if (stopReason == "refusal" || stopReason == "tool_use") return false
            val hasToolsOrTemplate = blocks.any {
                it is ReplyBlock.ServerToolUse ||
                    it is ReplyBlock.WebSearchResult ||
                    it is ReplyBlock.WebFetchResult ||
                    (it is ReplyBlock.Text && it.isTemplate)
            }
            if (hasToolsOrTemplate) return false
            return status == ReplyStatus.STOPPED ||
                (status == ReplyStatus.DONE && stopReason == "max_tokens") ||
                (status == ReplyStatus.ERROR && content.isNotBlank())
        }
}

@Immutable
data class MessageVersionInfo(
    val ids: List<String>,
    val index: Int,
) {
    val count: Int get() = ids.size
    val canGoPrev: Boolean get() = index > 0
    val canGoNext: Boolean get() = index + 1 < ids.size
    val prevId: String? get() = if (canGoPrev) ids[index - 1] else null
    val nextId: String? get() = if (canGoNext) ids[index + 1] else null
}

/**
 * Lightweight, Compose-immutable sidebar catalog entry (mirrors iOS `SessionSummaryItem`).
 * Decouples the 2,000+ session drawer catalog from active session message payloads so
 * selecting a session or streaming replies never copies or re-groups the entire catalog.
 */
@Immutable
data class SessionSummary(
    val id: String,
    val title: String,
    val createdAt: Long,
    val updatedAt: Long,
    val isPinned: Boolean,
    val pinnedAt: Long?,
    val autoCompact: Boolean? = null,
) {
    fun toMetadataSession(): ChatSession = ChatSession(
        id = id,
        title = title,
        createdAt = createdAt,
        updatedAt = updatedAt,
        isPinned = isPinned,
        pinnedAt = pinnedAt,
        autoCompact = autoCompact,
        hasLoadedMessages = false,
    )
}

@Immutable
data class ChatSession(
    val id: String = UUID.randomUUID().toString(),
    val title: String = "",
    val rootMessageId: String? = null,
    val messages: List<ChatMessage> = emptyList(),
    val compactions: List<CompactionSpan>? = null,
    val compactionsUpdatedAt: Long? = null,
    val autoCompact: Boolean? = null,
    val createdAt: Long = System.currentTimeMillis(),
    val updatedAt: Long = System.currentTimeMillis(),
    val isPinned: Boolean = false,
    val pinnedAt: Long? = null,
    val hasLoadedMessages: Boolean = true,
    // In-memory only. Until a character retry finishes, every durable snapshot keeps the old answer.
    val retryOriginal: ChatMessage? = null,
) {
    fun beginCharacterRetry(target: ChatMessage, draft: ChatMessage): ChatSession {
        require(retryOriginal == null && target.role == "assistant" && !target.status.isLive)
        require(draft.status.isLive && draft.role == "assistant" && target == visibleMessages().lastOrNull())
        val next = draft.copy(id = target.id, parentId = target.parentId, selectedChildId = target.selectedChildId)
        return copy(messages = messages.map { if (it.id == target.id) next else it }, retryOriginal = target)
    }

    fun durableSnapshot(): ChatSession {
        val old = retryOriginal ?: return this
        return copy(messages = messages.map { if (it.id == old.id) old else it }, retryOriginal = null)
    }

    fun resolveCharacterRetry(): ChatSession {
        val old = retryOriginal ?: return this
        val reply = messages.firstOrNull { it.id == old.id } ?: return durableSnapshot()
        if (reply.status.isLive) return this
        if (reply.status != ReplyStatus.DONE || reply.fullTextContent.isBlank() || reply.hasTemplateBlock ||
            reply.stopReason !in setOf("end_turn", "stop_sequence", "stop")
        ) return durableSnapshot()
        // A retry is only permitted on the last answer. A summary ending there is now stale.
        val stale = compactions?.any { it.endMessageId == old.id && it.disabled != true } == true
        val now = System.currentTimeMillis()
        return copy(
            retryOriginal = null,
            compactions = if (stale) compactions?.map {
                if (it.endMessageId == old.id && it.disabled != true) it.copy(disabled = true, updatedAt = now) else it
            } else compactions,
            compactionsUpdatedAt = if (stale) now else compactionsUpdatedAt,
        )
    }

    fun toSummary(): SessionSummary = SessionSummary(
        id = id,
        title = title,
        createdAt = createdAt,
        updatedAt = updatedAt,
        isPinned = isPinned,
        pinnedAt = pinnedAt,
        autoCompact = autoCompact,
    )

    fun metadataOnly(): ChatSession = copy(
        messages = emptyList(),
        retryOriginal = null,
        compactions = null,
        compactionsUpdatedAt = null,
        hasLoadedMessages = false,
    )

    fun applyMetadataFrom(meta: ChatSession): ChatSession = copy(
        title = meta.title,
        isPinned = meta.isPinned,
        pinnedAt = meta.pinnedAt,
        createdAt = meta.createdAt,
        updatedAt = meta.updatedAt,
        autoCompact = meta.autoCompact ?: autoCompact,
    )

    fun normalizedTree(): ChatSession {
        if (messages.isEmpty()) return copy(rootMessageId = null)
        val byId = HashMap<String, Int>(messages.size * 2)
        messages.forEachIndexed { i, m -> if (m.id !in byId) byId[m.id] = i }

        if (rootMessageId != null && rootMessageId in byId) {
            return this
        }
        val hasAnyLinks = messages.any { it.parentId != null || it.selectedChildId != null }
        if (rootMessageId != null || hasAnyLinks) {
            val repairedRoot = messages.firstOrNull { it.parentId == null || it.parentId !in byId }?.id
                ?: messages.first().id
            return copy(rootMessageId = repairedRoot)
        }
        // Linear legacy list -> build tree pointers
        val linked = messages.mapIndexed { idx, m ->
            m.copy(
                parentId = if (idx > 0) messages[idx - 1].id else null,
                selectedChildId = if (idx + 1 < messages.size) messages[idx + 1].id else null,
            )
        }
        return copy(rootMessageId = linked.first().id, messages = linked)
    }

    fun visibleMessages(): List<ChatMessage> {
        if (messages.isEmpty()) return emptyList()
        val norm = normalizedTree()
        val byId = LinkedHashMap<String, ChatMessage>(norm.messages.size * 2)
        val lastChildByParent = HashMap<String?, String>(norm.messages.size * 2)
        for (m in norm.messages) {
            if (m.id !in byId) {
                byId[m.id] = m
                if (m.parentId != null) {
                    lastChildByParent[m.parentId] = m.id
                }
            }
        }
        val rootId = norm.rootMessageId?.takeIf { it in byId } ?: norm.messages.first().id
        val out = ArrayList<ChatMessage>(norm.messages.size)
        var cursor: String? = rootId
        while (cursor != null) {
            val msg = byId.remove(cursor) ?: break
            out.add(msg)
            val nextId = msg.selectedChildId
            cursor = if (nextId != null && nextId in byId) {
                nextId
            } else {
                // O(1) pre-indexed fallback instead of O(N^2) linear scan on 2,000+ message sessions
                lastChildByParent[msg.id]?.takeIf { it in byId }
            }
        }
        return if (out.isEmpty()) norm.messages else out
    }

    fun messageVersions(): Map<String, MessageVersionInfo> {
        if (messages.size < 2) return emptyMap()
        val norm = normalizedTree()
        val validIds = norm.messages.map { it.id }.toHashSet()
        val groups = LinkedHashMap<String?, MutableList<String>>()
        for (m in norm.messages) {
            val key = m.parentId?.takeIf { it in validIds }
            groups.getOrPut(key) { mutableListOf() }.add(m.id)
        }
        val result = HashMap<String, MessageVersionInfo>()
        for ((_, ids) in groups) {
            if (ids.size >= 2) {
                ids.forEachIndexed { idx, id ->
                    result[id] = MessageVersionInfo(ids = ids, index = idx)
                }
            }
        }
        return result
    }

    fun appendBranch(parentId: String?, newMessages: List<ChatMessage>): ChatSession {
        if (newMessages.isEmpty()) return this
        val norm = normalizedTree()
        val mutable = norm.messages.toMutableList()
        val first = newMessages.first()
        var nextRoot = norm.rootMessageId
        val resolvedParentId: String?
        val pIdx = if (parentId != null) mutable.indexOfFirst { it.id == parentId } else -1
        if (pIdx >= 0) {
            mutable[pIdx] = mutable[pIdx].copy(selectedChildId = first.id)
            resolvedParentId = parentId
        } else {
            nextRoot = first.id
            resolvedParentId = null
        }
        newMessages.forEachIndexed { offset, msg ->
            mutable.add(
                msg.copy(
                    parentId = if (offset == 0) resolvedParentId else newMessages[offset - 1].id,
                    selectedChildId = if (offset + 1 < newMessages.size) newMessages[offset + 1].id else null,
                )
            )
        }
        return norm.copy(rootMessageId = nextRoot, messages = mutable)
    }

    fun selectVersion(messageId: String): ChatSession {
        val norm = normalizedTree()
        val target = norm.messages.firstOrNull { it.id == messageId } ?: return this
        val validIds = norm.messages.map { it.id }.toHashSet()
        val resolvedParent = target.parentId?.takeIf { it in validIds }
        if (resolvedParent == null) {
            return norm.copy(rootMessageId = target.id)
        }
        val mutable = norm.messages.toMutableList()
        val pIdx = mutable.indexOfFirst { it.id == resolvedParent }
        if (pIdx >= 0) {
            mutable[pIdx] = mutable[pIdx].copy(selectedChildId = target.id)
        }
        return norm.copy(messages = mutable)
    }

    fun clonedAsBranch(
        existingTitles: Set<String>,
        untitledFallback: String = "新对话",
        branchSuffix: String = "分支",
        now: Long = System.currentTimeMillis(),
    ): ChatSession {
        val norm = normalizedTree()
        val idMap = HashMap<String, String>(norm.messages.size * 2)
        for (m in norm.messages) {
            idMap[m.id] = UUID.randomUUID().toString()
        }
        val clonedMsgs = norm.messages.map { m ->
            m.copy(
                id = idMap[m.id] ?: UUID.randomUUID().toString(),
                parentId = m.parentId?.let { idMap[it] },
                selectedChildId = m.selectedChildId?.let { idMap[it] },
                status = if (m.status.isLive) ReplyStatus.STOPPED else m.status,
            )
        }
        val clonedCompactions = norm.compactions?.mapNotNull { span ->
            val sId = idMap[span.startMessageId] ?: return@mapNotNull null
            val eId = idMap[span.endMessageId] ?: return@mapNotNull null
            span.copy(
                id = UUID.randomUUID().toString(),
                startMessageId = sId,
                endMessageId = eId,
            )
        }
        return ChatSession(
            id = UUID.randomUUID().toString(),
            title = makeUniqueBranchTitle(title, existingTitles, untitledFallback, branchSuffix),
            rootMessageId = norm.rootMessageId?.let { idMap[it] },
            messages = clonedMsgs,
            compactions = clonedCompactions,
            compactionsUpdatedAt = norm.compactionsUpdatedAt,
            autoCompact = norm.autoCompact,
            createdAt = now,
            updatedAt = now,
            isPinned = false,
            pinnedAt = null,
            hasLoadedMessages = true,
        )
    }
}

private val BRANCH_SUFFIX_REGEX = Regex("\\s*·\\s*(?:分支|Branch)(?:\\s+\\d+)?$", RegexOption.IGNORE_CASE)

fun makeUniqueBranchTitle(
    sourceTitle: String,
    existingTitles: Set<String>,
    untitledFallback: String = "新对话",
    branchSuffix: String = "分支",
): String {
    val stripped = sourceTitle.trim().replace(BRANCH_SUFFIX_REGEX, "").trim()
    val base = stripped.ifEmpty { untitledFallback }
    val first = "$base · $branchSuffix"
    if (first !in existingTitles) return first
    var idx = 2
    while ("$first $idx" in existingTitles) {
        idx += 1
    }
    return "$first $idx"
}

@Immutable
data class RankChordAccountUser(
    val id: String,
    val username: String = "",
    val canChangeUsername: Boolean = false,
    val nickname: String = "",
    val avatarUrl: String? = null,
    val primaryEmail: String = "",
    val gender: String? = null,
    val genderCustom: String? = null,
    val birthday: String? = null,
    val hasPassword: Boolean = false,
    val mfaEnabled: Boolean = false,
    val mfaEmailEnabled: Boolean = false,
    val totpEnabled: Boolean = false,
    val status: String = "active",
    val createdAt: String? = null,
) {
    val displayName: String
        get() = nickname.ifBlank { username.ifBlank { primaryEmail.ifBlank { "RankChord 用户" } } }
}

@Immutable
data class GrantedCreditLot(
    val id: String,
    val remainingBalance: String,
    val expiresAt: String? = null,
    val channelScope: String = "",
)

@Immutable
data class AccountBalance(
    val currency: String,
    val totalBalance: String,
    val formatted: String,
    val isAvailable: Boolean = true,
    val grantedBalance: String? = null,
    val toppedUpBalance: String? = null,
    val grantedLots: List<GrantedCreditLot> = emptyList(),
    val dailyQuotaMode: String? = null,
    val unlimited: Boolean? = null,
) {
    val isLow: Boolean
        get() {
            val numeric = totalBalance.toDoubleOrNull() ?: return !isAvailable
            return !isAvailable || numeric <= 0.01
        }
}

data class SessionImportOutcome(
    val addedCount: Int,
    val updatedCount: Int,
    val skippedCount: Int,
    val branchedCount: Int,
    val focusSessionId: String? = null,
) {
    val totalChanged: Int get() = addedCount + updatedCount + branchedCount
}

data class ImportProgress(
    val stage: String, // "reading" | "saving" | "importing"
    val sessionCount: Int = 0,
    val attachmentCount: Int = 0,
)

data class IncomingFileRequest(
    val fileName: String,
    val fileSize: Long,
    val mimeType: String,
    val requestId: String = UUID.randomUUID().toString(),
) {
    val archiveCandidate: Boolean
        get() = fileName.substringAfterLast('.', "").lowercase() in setOf("zip", "json", "nuwa") ||
            mimeType.contains("zip", true) || mimeType.contains("json", true)
}

@Immutable
data class AppSettings(
    val authMode: AuthMode = AuthMode.API_KEY,
    val apiKey: String = "",
    val dshToken: String = "",
    val dshAccountLabel: String = "",
    val rcAccessToken: String = "",
    val rcRefreshToken: String = "",
    val rcAccessExpiresAtSec: Long = 0L,
    val rcSessionId: String = "",
    val rcUser: RankChordAccountUser? = null,
    val rcRankaiApiKey: String = "",
    val rcRankaiKeyId: String = "",
    val rcDailyQuotaMode: String = "unlimited",
    val rcDeviceId: String = "",
    val apiProtocol: ApiProtocol = ApiProtocol.ANTHROPIC,
    val apiBaseUrl: String = NuwaDefaults.DEEPSEEK_ORIGIN,
    val apiModel: String = NuwaDefaults.DEFAULT_ANTHROPIC_MODEL,
    val systemPrompt: String = "",
    val migrationPromptHandled: Boolean = false,
    val oneClickMigrationUsed: Boolean = false,
    val thinkingEnabled: Boolean = false,
    val searchEnabled: Boolean = false,
    val ttsMuted: Boolean = true,
    val ttsVoice: TtsVoice = TtsVoice.STELLA,
    val speechEngine: SpeechEngine = SpeechEngine.AUTO,
    val hapticFeedbackEnabled: Boolean = false,
    val autoCompactEnabled: Boolean = false,
    val location: UserLocation? = null,
    val locale: AppLocale = AppLocale.ZH_CN,
    val themeMode: ThemeMode = ThemeMode.SYSTEM,
    val uiStyle: UiStyle = UiStyle.MODERN,
    val visualEffectMode: VisualEffectMode = VisualEffectMode.AUTO,
    val chatFontSize: Float = 16f,
    val followSystemFontScale: Boolean = false,
    val useClassicTextViewForThemeFont: Boolean = false,
    val alwaysExpandThinking: Boolean = false,
    val pullUpNewChatEnabled: Boolean = true,
    val cachedBalance: AccountBalance? = null,
    val legacyFreeNoticeDismissed: Boolean = false,
    val sponsoredSummaryScope: String = "",
    val characterExtractionScope: String = "",
) {
    val isClassicUi: Boolean
        get() = uiStyle == UiStyle.CLASSIC

    val isRankChordSignedIn: Boolean
        get() = (rcRefreshToken.isNotBlank() || rcAccessToken.isNotBlank()) && !rcUser?.id.isNullOrBlank()

    val hasPersonalRankAIKey: Boolean
        get() = isRankChordSignedIn && rcRankaiApiKey.isNotBlank()

    val isUsingDeepSeekAccount: Boolean
        get() = authMode == AuthMode.DEEPSEEK_ACCOUNT && dshToken.isNotBlank()

    val isUsingRankAIFree: Boolean
        get() = authMode == AuthMode.RANKAI_FREE && isRankChordSignedIn

    val hasActiveCredential: Boolean
        get() = isUsingRankAIFree || isUsingDeepSeekAccount || (authMode == AuthMode.API_KEY && apiKey.isNotBlank())

    val shouldShowLegacyFreeUpgrade: Boolean
        get() = authMode == AuthMode.RANKAI_FREE && !isRankChordSignedIn && !legacyFreeNoticeDismissed

    val effectiveProtocol: ApiProtocol
        get() = when {
            isUsingDeepSeekAccount -> ApiProtocol.ANTHROPIC
            isUsingRankAIFree -> ApiProtocol.OPENAI
            else -> apiProtocol
        }

    val effectiveBaseUrl: String
        get() = when {
            isUsingDeepSeekAccount -> NuwaDefaults.DEEPSEEK_ORIGIN
            isUsingRankAIFree -> NuwaDefaults.RANKAI_BASE_URL
            else -> apiBaseUrl.trim().ifEmpty {
                when (apiProtocol) {
                    ApiProtocol.GEMINI -> NuwaDefaults.DEFAULT_GEMINI_BASE_URL
                    ApiProtocol.OPENAI -> NuwaDefaults.DEFAULT_OPENAI_BASE_URL
                    ApiProtocol.ANTHROPIC -> NuwaDefaults.DEEPSEEK_ORIGIN
                }
            }
        }

    val effectiveSecret: String
        get() = when (authMode) {
            AuthMode.DEEPSEEK_ACCOUNT -> dshToken.trim()
            AuthMode.RANKAI_FREE -> if (hasPersonalRankAIKey) rcRankaiApiKey.trim() else ""
            AuthMode.API_KEY -> apiKey.trim()
            AuthMode.UNSELECTED -> ""
        }

    fun effectiveModel(thinking: Boolean = thinkingEnabled): String {
        if (isUsingDeepSeekAccount) return NuwaDefaults.DEFAULT_ANTHROPIC_MODEL
        if (isUsingRankAIFree) return NuwaDefaults.RANKAI_MODEL
        val raw = apiModel.trim()
        if (apiProtocol == ApiProtocol.OPENAI &&
            thinking &&
            effectiveBaseUrl.toHttpUrlOrNull()?.let { it.isHttps && it.port == 443 && it.host == "api.deepseek.com" } == true &&
            (raw.isEmpty() || raw == "deepseek-chat")
        ) {
            return "deepseek-reasoner"
        }
        return raw.ifEmpty {
            when (apiProtocol) {
                ApiProtocol.ANTHROPIC -> NuwaDefaults.DEFAULT_ANTHROPIC_MODEL
                ApiProtocol.GEMINI -> NuwaDefaults.DEFAULT_GEMINI_MODEL
                ApiProtocol.OPENAI -> NuwaDefaults.DEFAULT_OPENAI_MODEL
            }
        }
    }

    val shouldShowRankAIGiftUi: Boolean
        get() = hasPersonalRankAIKey && rcDailyQuotaMode in setOf("daily_grant", "strict_billing", "daily_random")

    val profileDisplayName: String
        get() = when {
            isUsingRankAIFree && rcUser != null -> rcUser.displayName
            isUsingDeepSeekAccount -> dshAccountLabel.ifBlank { "DeepSeek API 账号" }
            authMode == AuthMode.API_KEY && apiKey.isNotBlank() -> effectiveModel(false).ifBlank { "API Key" }
            rcUser != null -> rcUser.displayName
            else -> if (locale == AppLocale.EN_US) "Not signed in" else "未登录"
        }

    val visibleBalanceText: String?
        get() {
            if (!hasActiveCredential) return null
            if (isUsingRankAIFree) {
                if (!shouldShowRankAIGiftUi) return null
                return cachedBalance?.formatted
            }
            if (authMode == AuthMode.API_KEY && apiProtocol == ApiProtocol.GEMINI) return null
            return cachedBalance?.formatted
        }
}
