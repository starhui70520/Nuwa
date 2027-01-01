package com.rankchord.nuwa.nativeapp.model

import androidx.compose.runtime.Immutable
import java.util.UUID
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/**
 * 模块职责：对话核心领域模型与全局配置模型定义，涵盖多语言/主题/视效/鉴权/API 协议枚举、预设渠道、
 * 结构化回复块（[ReplyBlock]）、文件附件、上下文压缩区间（[CompactionSpan]）、树状分支消息（[ChatMessage]）、
 * 会话实体（[ChatSession] / [SessionSummary]）、RankChord 账户余额及全局设置（[AppSettings]）。
 * 调用链与依赖：作为全工程最底层的纯数据契约层，被 `data/`、`network/`、`service/`、`viewmodel/` 与 `ui/` 全链路依赖；
 * 仅依赖 Compose `@Immutable` 注解与 OkHttp `HttpUrl` 解析工具。
 * 核心约束：
 * 1. 所有参与 Compose 状态流的对象均须保持不可变（`@Immutable`），修改必须通过 `copy` 产生新快照。
 * 2. [ChatSession] 采用 `(parentId, selectedChildId)` 有向树结构表达重新生成与编辑分支，`visibleMessages()` 以 O(N) 预索引遍历避免 2,000+ 条长篇小说会话退化为 O(N^2)。
 * 3. `retryOriginal` 仅驻留内存：在角色重试未正常完成前，任何落盘快照（`durableSnapshot()`）必须保留旧回复，防止半截流覆盖原正文。
 */

/** 应用界面语言枚举（简体中文 / 美式英语）。 */
enum class AppLocale(val key: String, val label: String) {
    ZH_CN("zh-CN", "简体中文"),
    EN_US("en-US", "English");

    companion object {
        fun fromKey(key: String?): AppLocale = entries.firstOrNull { it.key == key } ?: ZH_CN
    }
}

/** 明暗主题偏好模式（跟随系统 / 浅色 / 深色）。 */
enum class ThemeMode(val key: String, val zhLabel: String, val enLabel: String) {
    SYSTEM("system", "跟随系统", "System"),
    LIGHT("light", "浅色", "Light"),
    DARK("dark", "深色", "Dark");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): ThemeMode = entries.firstOrNull { it.key == key } ?: SYSTEM
    }
}

/** 界面视觉代际风格（现代新版 / 经典 v0.1 旧版）。 */
enum class UiStyle(val key: String, val zhLabel: String, val enLabel: String) {
    MODERN("modern", "最新版", "Latest"),
    CLASSIC("classic", "经典旧版 (v0.1)", "Classic (v0.1)");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): UiStyle = entries.firstOrNull { it.key == key } ?: MODERN
    }
}

/** 动效与视效档位设置（自动感知内存与省电状态 / 强制流畅 / 完整视效）。 */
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

/** 经运行时设备内存与省电模式折算后的实际渲染等级。 */
enum class NuwaVisualTier {
    SMOOTH,
    VISUAL,
}

/** 账号与模型鉴权路由模式。 */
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

/** 上游大模型接口线协议家族（OpenAI 兼容 / Anthropic 兼容 / Google Gemini 原生）。 */
enum class ApiProtocol(val key: String, val zhLabel: String, val enLabel: String) {
    OPENAI("openai", "OpenAI 兼容", "OpenAI Compatible"),
    ANTHROPIC("anthropic", "Anthropic 兼容", "Anthropic Compatible"),
    GEMINI("gemini", "Google Gemini", "Google Gemini");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): ApiProtocol = entries.firstOrNull { it.key == key } ?: ANTHROPIC
    }
}

/** 语音识别（ASR）引擎路由策略。 */
enum class SpeechEngine(val key: String, val zhLabel: String, val enLabel: String) {
    AUTO("auto", "自动", "Auto"),
    NATIVE("native", "设备原生", "Device Native"),
    CLOUD("cloud", "云端", "Cloud");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): SpeechEngine = entries.firstOrNull { it.key == key } ?: AUTO
    }
}

/** 朗读（TTS）音色偏好枚举。 */
enum class TtsVoice(val key: String, val zhLabel: String, val enLabel: String) {
    STELLA("stella", "海星（女声）", "Stella (Female)"),
    TIDE("tide", "暗潮（男声）", "Tide (Male)");

    fun label(locale: AppLocale): String = if (locale == AppLocale.EN_US) enLabel else zhLabel

    companion object {
        fun fromKey(key: String?): TtsVoice = entries.firstOrNull { it.key == key } ?: STELLA
    }
}

/** 助手消息生成生命周期状态；持久化落盘时所有 `isLive == true` 状态均自动收敛为 [STOPPED]。 */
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

/** 上下文记忆压缩触发来源（自动发送前整理 / 用户手动点击整理）。 */
enum class CompactionSource(val key: String) {
    AUTO("auto"),
    MANUAL("manual");

    companion object {
        fun fromKey(key: String?): CompactionSource = entries.firstOrNull { it.key == key } ?: MANUAL
    }
}

/** 自定义 API 渠道快速预设配置项。 */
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

/** 全局默认网关端点、默认模型标识、默认系统提示词与合规外链常量表。 */
object NuwaDefaults {
    const val DEEPSEEK_ORIGIN = "https://api.deepseek.com"
    const val RANKAI_ORIGIN = "https://api.rankai.rankchord.com"
    const val RANKAI_BASE_URL = "https://api.rankai.rankchord.com/v1"
    const val RANKAI_MODEL = "deepseek-v4.1-flash"
    const val RANKAI_TITLE_MODEL = "MiniCPM-V-4.7-35B-A3B"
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

/** 用户手动选择的地理位置信息，用于注入时间与地域上下文提醒（`latest_reminder`）。 */
@Immutable
data class UserLocation(
    val region: String,
    val province: String? = null,
    val city: String? = null,
)

/** 正文结构化网页引用角标元数据。 */
@Immutable
data class TextCitation(
    val url: String,
    val title: String? = null,
    val citedText: String? = null,
)

/** 联网搜索工具返回的单个网页结果条目。 */
@Immutable
data class WebSearchResultItem(
    val url: String,
    val title: String,
    val snippet: String? = null,
    val siteName: String? = null,
    val siteIcon: String? = null,
    val pageAge: String? = null,
)

/** 网页抓取/阅读链接工具返回的单页正文与状态信息。 */
@Immutable
data class WebFetchResultInfo(
    val url: String? = null,
    val title: String? = null,
    val publishedAt: String? = null,
    val errorCode: String? = null,
    val documentText: String? = null,
)

/** 服务端内置工具调用描述（搜索、深度搜索、打开网页、页内查找、阅读链接）。 */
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

/**
 * 助手消息结构化内容块代数数据类型，统一承载思考链（[Thinking]）、正文（[Text]）、
 * 服务端工具请求（[ServerToolUse]）与搜索/抓取结果（[WebSearchResult] / [WebFetchResult]）。
 */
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

/**
 * 消息绑定的文件或图片附件元数据。
 * `serverId` 与 `serverIdScope` 共同构成渠道隔离指纹，防止跨账号或跨协议误传远端文件引用。
 */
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

/** 输入框待发送草稿附件的上传状态。 */
enum class DraftAttachmentStatus { UPLOADING, READY, FAILED }

/** 输入框待发送草稿附件包装模型，记录上传进度与历史共享引用标记。 */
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

/** 当轮对话从已压缩历史区间中按需回溯召回的原文轮次记录。 */
@Immutable
data class RecalledMemory(
    val roundNumbers: List<Int>,
    val spanTitles: List<String>,
    val blockText: String? = null,
)

/** 单条助手回复的服务端 Token 用量统计，区分累计计费输入与最后一次调用的实际上下文窗口输入。 */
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

/**
 * 上下文记忆压缩区间模型，覆盖 `[startMessageId, endMessageId]` 闭区间内的历史问答轮次。
 * 支持用户手动编辑摘要或标记 `disabled = true` 无损还原原文进入上下文。
 */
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
    val docTypes: Map<String, String>? = null,
)

/**
 * 单条聊天消息不可变实体，支持通过 `parentId` / `selectedChildId` 构建多版本分支树。
 * 当 `blocks` 非空时，正文与思考内容优先从结构化块按需聚合，落盘时自动省略冗余顶层字段以节省约 50% 空间。
 */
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
    /** Local correction metadata. The active body is always in content/blocks. */
    val replyEdit: ReplyEdit? = null,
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

    /** Thinking can repeat a superseded answer. Keep it inspectable, out of corrected search results. */
    val searchableThinking: String get() = if (replyEdit == null) fullThinkingContent else ""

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

    /** Native calls cannot be replayed. A completed independent lookup can reuse its saved sources. */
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
            if (hasToolsOrTemplate && com.rankchord.nuwa.nativeapp.service.IndependentSearch.forContinuation(this) == null)
                return false
            return status == ReplyStatus.STOPPED ||
                (status == ReplyStatus.DONE && stopReason == "max_tokens") ||
                (status == ReplyStatus.ERROR && content.isNotBlank())
        }
}

/** 同一父节点下多版本兄弟消息的切换导航信息（如 `2 / 3` 版本指示器）。 */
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

/**
 * 完整会话实体，聚合标题、置顶状态、完整消息分支树、上下文压缩区间及内存态角色重试快照。
 * 当 `hasLoadedMessages == false` 时仅代表目录元数据壳，绝不可覆盖数据库中已有的完整消息体。
 */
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
    val fixedMemories: List<FixedMemory> = emptyList(),
    val fixedMemoriesUpdatedAt: Long? = null,
) {
    /** 开启角色回复原地重试：将旧回复暂存至内存态 [retryOriginal]，确保重试完成前任何落盘均保留原回复。 */
    fun beginCharacterRetry(target: ChatMessage, draft: ChatMessage): ChatSession {
        require(retryOriginal == null && target.role == "assistant" && !target.status.isLive)
        require(draft.status.isLive && draft.role == "assistant" && target == visibleMessages().lastOrNull())
        val next = draft.copy(id = target.id, parentId = target.parentId, selectedChildId = target.selectedChildId)
        return copy(messages = messages.map { if (it.id == target.id) next else it }, retryOriginal = target)
    }

    /** 生成用于持久化落盘的安全快照：若存在未决的角色重试，则自动回滚为重试前的原始回复。 */
    fun durableSnapshot(): ChatSession {
        val old = retryOriginal ?: return this
        return copy(messages = messages.map { if (it.id == old.id) old else it }, retryOriginal = null)
    }

    /** 结算角色重试结果：若新回复完整结束则正式提交并使覆盖该尾消息的旧压缩摘要失效，否则回退至旧回复。 */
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
        fixedMemories = emptyList(),
        fixedMemoriesUpdatedAt = null,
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

    /** 修复或补齐旧版线性消息列表的树指针与 `rootMessageId`，保证树遍历入口合法。 */
    fun normalizedTree(): ChatSession {
        if (messages.isEmpty()) return copy(rootMessageId = null)
        // The normal case already has a valid root. Do not build a throwaway index
        // before projecting the selected path and sibling versions.
        if (rootMessageId != null && messages.any { it.id == rootMessageId }) return this
        if (rootMessageId != null || messages.any { it.parentId != null || it.selectedChildId != null }) {
            val byId = messages.mapTo(HashSet(messages.size * 2)) { it.id }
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

    /** 首个同 ID 节点优先，保留原始顺序以确定缺省子节点。索引由一次投影独占。 */
    private fun indexMessages(): LinkedHashMap<String, ChatMessage> {
        val index = LinkedHashMap<String, ChatMessage>(messages.size * 2)
        for (message in messages) index.putIfAbsent(message.id, message)
        return index
    }

    /** 同一次投影共享规范化结果与 ID 索引。路径遍历会消耗索引，须先提取兄弟版本。 */
    internal fun timelineBranch(): Pair<List<ChatMessage>, Map<String, MessageVersionInfo>> {
        if (messages.isEmpty()) return emptyList<ChatMessage>() to emptyMap()
        val tree = normalizedTree()
        val byId = tree.indexMessages()
        val versions = tree.messageVersions(byId.keys)
        return tree.visibleMessages(byId) to versions
    }

    /** 沿当前根节点的选中分支提取可见消息，独立调用时不用计算兄弟版本。 */
    fun visibleMessages(): List<ChatMessage> {
        if (messages.isEmpty()) return emptyList()
        val tree = normalizedTree()
        return tree.visibleMessages(tree.indexMessages())
    }

    private fun visibleMessages(byId: MutableMap<String, ChatMessage>): List<ChatMessage> {
        val lastChildByParent = HashMap<String, String>(messages.size * 2)
        for (m in byId.values) {
            if (m.parentId != null) lastChildByParent[m.parentId] = m.id
        }
        val out = ArrayList<ChatMessage>(messages.size)
        var cursor = rootMessageId
        while (cursor != null) {
            val msg = byId.remove(cursor) ?: break
            out.add(msg)
            cursor = msg.selectedChildId?.takeIf { it in byId } ?: lastChildByParent[msg.id]
        }
        return if (out.isEmpty()) messages else out
    }

    /** 计算树中所有拥有 2 个及以上兄弟分支的消息版本切换映射表。 */
    fun messageVersions(): Map<String, MessageVersionInfo> {
        if (messages.size < 2) return emptyMap()
        val tree = normalizedTree()
        return tree.messageVersions(tree.messages.mapTo(HashSet()) { it.id })
    }

    private fun messageVersions(validIds: Set<String>): Map<String, MessageVersionInfo> {
        // 大多数父节点只有一个孩子，仅遇到第二个孩子时才分配版本列表。
        val firstChild = LinkedHashMap<String?, String>(messages.size * 2)
        val groups = HashMap<String?, MutableList<String>>()
        for (m in messages) {
            val key = m.parentId?.takeIf { it in validIds }
            val first = firstChild.putIfAbsent(key, m.id) ?: continue
            groups.getOrPut(key) { mutableListOf(first) }.add(m.id)
        }
        if (groups.isEmpty()) return emptyMap()
        val result = HashMap<String, MessageVersionInfo>()
        // 保持父组首次出现顺序，兼容不同父组里重复使用了同一 ID 的旧记录。
        for (parent in firstChild.keys) {
            val ids = groups[parent] ?: continue
            ids.forEachIndexed { idx, id ->
                result[id] = MessageVersionInfo(ids = ids, index = idx)
            }
        }
        return result
    }

    /** 在指定父节点 [parentId] 下挂载新消息链并将父节点的激活子指针切换到新分支首节点。 */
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

    /** 切换指定消息 [messageId] 为其父节点的当前激活分支版本。 */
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

    /**
     * 递归删除指定兄弟分支 [targetMessageId] 及其全部子孙消息，自动切换至相邻保留分支并清理失效压缩跨度。
     * 仅在同级兄弟版本数 >= 2 时生效，返回 `(更新后的会话, 仅被已删消息引用的本地附件文件名列表)`。
     */
    fun deleteBranch(targetMessageId: String): Pair<ChatSession, List<String>> {
        val norm = normalizedTree()
        val validIds = norm.messages.map { it.id }.toHashSet()
        val target = norm.messages.firstOrNull { it.id == targetMessageId } ?: return this to emptyList()
        val resolvedParent = target.parentId?.takeIf { it in validIds }
        val siblings = norm.messages.filter { it.parentId?.takeIf { p -> p in validIds } == resolvedParent }
        if (siblings.size < 2) return this to emptyList()
        val targetIdx = siblings.indexOfFirst { it.id == targetMessageId }
        if (targetIdx < 0) return this to emptyList()
        val fallbackId = if (targetIdx > 0) siblings[targetIdx - 1].id else siblings[targetIdx + 1].id
        return removeSubtrees(norm, setOf(targetMessageId), resolvedParent, fallbackId)
    }

    /**
     * 仅保留指定兄弟分支 [keepMessageId]（及其后代），批量裁剪同一父节点下所有其余冗余兄弟分支与失效压缩跨度。
     * 返回 `(更新后的会话, 仅被已删消息引用的本地附件文件名列表)`。
     */
    fun pruneOtherBranches(keepMessageId: String): Pair<ChatSession, List<String>> {
        val norm = normalizedTree()
        val validIds = norm.messages.map { it.id }.toHashSet()
        val keep = norm.messages.firstOrNull { it.id == keepMessageId } ?: return this to emptyList()
        val resolvedParent = keep.parentId?.takeIf { it in validIds }
        val otherRoots = norm.messages
            .filter { it.parentId?.takeIf { p -> p in validIds } == resolvedParent && it.id != keepMessageId }
            .mapTo(HashSet()) { it.id }
        if (otherRoots.isEmpty()) return this to emptyList()
        return removeSubtrees(norm, otherRoots, resolvedParent, keepMessageId)
    }

    private fun removeSubtrees(
        norm: ChatSession,
        rootIdsToRemove: Set<String>,
        resolvedParent: String?,
        nextSelectedId: String,
    ): Pair<ChatSession, List<String>> {
        val childrenByParent = HashMap<String, MutableList<String>>(norm.messages.size)
        for (m in norm.messages) {
            val pid = m.parentId
            if (pid != null) {
                childrenByParent.getOrPut(pid) { mutableListOf() }.add(m.id)
            }
        }
        val removedIds = HashSet<String>(rootIdsToRemove)
        val queue = ArrayDeque<String>(rootIdsToRemove)
        while (queue.isNotEmpty()) {
            val cur = queue.removeFirst()
            for (child in childrenByParent[cur].orEmpty()) {
                if (removedIds.add(child)) queue.addLast(child)
            }
        }
        val surviving = ArrayList<ChatMessage>(norm.messages.size - removedIds.size)
        val removedFiles = HashSet<String>()
        val survivingFiles = HashSet<String>()
        for (m in norm.messages) {
            if (m.id in removedIds) {
                for (f in m.files) f.localFileName?.takeIf { it.isNotBlank() }?.let(removedFiles::add)
            } else {
                for (f in m.files) f.localFileName?.takeIf { it.isNotBlank() }?.let(survivingFiles::add)
                val updated = when {
                    m.id == resolvedParent -> m.copy(selectedChildId = nextSelectedId)
                    m.selectedChildId in removedIds -> m.copy(selectedChildId = null)
                    else -> m
                }
                surviving.add(updated)
            }
        }
        val nextRoot = if (resolvedParent == null || norm.rootMessageId in removedIds) nextSelectedId else norm.rootMessageId
        val nextCompactions = norm.compactions
            ?.filterNot { it.startMessageId in removedIds || it.endMessageId in removedIds }
            ?.takeIf { it.isNotEmpty() }
        val compactionsChanged = nextCompactions != norm.compactions
        val retainedPins = norm.fixedMemories.filterNot { item -> item.sourceMessageIds.any(removedIds::contains) }
        val updatedSession = norm.copy(
            rootMessageId = nextRoot,
            messages = surviving,
            fixedMemories = retainedPins,
            fixedMemoriesUpdatedAt = if (retainedPins.size == norm.fixedMemories.size) norm.fixedMemoriesUpdatedAt
                else maxOf(System.currentTimeMillis(), (norm.fixedMemoriesUpdatedAt ?: 0L) + 1),
            compactions = nextCompactions,
            compactionsUpdatedAt = if (compactionsChanged) System.currentTimeMillis() else norm.compactionsUpdatedAt,
        )
        return updatedSession to (removedFiles - survivingFiles).toList()
    }

    /** 深拷贝当前会话全部消息树与有效压缩区间，重映射全部 UUID 并生成不重名的独立分支会话。 */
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
        val spanIds = mutableMapOf<String, String>()
        val clonedCompactions = norm.compactions?.mapNotNull { span ->
            val sId = idMap[span.startMessageId] ?: return@mapNotNull null
            val eId = idMap[span.endMessageId] ?: return@mapNotNull null
            span.copy(
                id = UUID.randomUUID().toString().also { spanIds[span.id] = it },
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
            fixedMemories = norm.fixedMemories.mapNotNull { it.remap(idMap, spanIds) },
            fixedMemoriesUpdatedAt = norm.fixedMemoriesUpdatedAt,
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

/** 生成不与 [existingTitles] 冲突的分支会话标题（形如 `原名 · 分支`、`原名 · 分支 2`）。 */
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

/** RankChord 统一通行证用户资料模型。 */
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

/** 账户获赠额度批次明细（含剩余金额、过期时间与渠道使用范围）。 */
@Immutable
data class GrantedCreditLot(
    val id: String,
    val remainingBalance: String,
    val expiresAt: String? = null,
    val channelScope: String = "",
)

/** 渠道账户余额汇总快照（兼容 DeepSeek、RankAI、OpenRouter、SiliconFlow 等余额格式）。 */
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

/** 历史归档批量导入合并结果统计（新增、更新、跳过、分支数及推荐聚焦会话 ID）。 */
data class SessionImportOutcome(
    val addedCount: Int,
    val updatedCount: Int,
    val skippedCount: Int,
    val branchedCount: Int,
    val focusSessionId: String? = null,
) {
    val totalChanged: Int get() = addedCount + updatedCount + branchedCount
}

/** 历史归档导入进度状态模型。 */
data class ImportProgress(
    val stage: String, // "reading" | "saving" | "importing"
    val sessionCount: Int = 0,
    val attachmentCount: Int = 0,
    /** 已完成写入的会话数，仅在 [stage] == "saving" 时有意义。 */
    val completedSessionCount: Int = 0,
)

/** 外部应用通过 `ACTION_VIEW` / `ACTION_SEND` 传入的文件待确认请求模型。 */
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

/**
 * 客户端全局配置与账号凭据运行时聚合快照。
 * 统一封装生效协议（[effectiveProtocol]）、生效端点（[effectiveBaseUrl]）、生效密钥（[effectiveSecret]）及思考模型自动路由逻辑。
 */
@Immutable
data class AppSettings(
    val authMode: AuthMode = AuthMode.API_KEY,
    val apiKey: String = "",
    val dshToken: String = "",
    val dshAccountLabel: String = "",
    val dshAccountEmail: String = "",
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
    val autoGenerateTitle: Boolean? = null,
    /** 是否向模型注入当前日期、星期与所在地区等环境上下文（`latest_reminder` / `[Current context: ...]`）；创作/角色扮演可关闭。 */
    val includeTimeContext: Boolean = true,
    /** 用户自定义的模型最大输出 Token 上限（`null` 表示跟随模型默认）。 */
    val maxOutputTokens: Int? = null,
    /** Markdown（`.md`）导出是否包含 `<details>` 深度思考折叠块；默认包含，仅影响 `.md`，不影响 `.zip` 备份。 */
    val markdownExportIncludeThinking: Boolean = true,
    /** Markdown（`.md`）导出是否在每轮 `**用户：**` 标签后输出发送时间；默认不包含，仅影响 `.md`。 */
    val markdownExportIncludeTimestamps: Boolean = false,
    val cachedBalance: AccountBalance? = null,
    val legacyFreeNoticeDismissed: Boolean = false,
    val sponsoredSummaryScope: String = "",
    val characterExtractionScope: String = "",
    val autoUseOtherQuotas: Boolean = false,
) {
    val isClassicUi: Boolean
        get() = uiStyle == UiStyle.CLASSIC

    val isRankChordSignedIn: Boolean
        get() = (rcRefreshToken.isNotBlank() || rcAccessToken.isNotBlank()) && !rcUser?.id.isNullOrBlank()

    val hasPersonalRankAIKey: Boolean
        get() = isRankChordSignedIn && rcRankaiApiKey.isNotBlank()

    val isUsingDeepSeekAccount: Boolean
        get() = authMode == AuthMode.DEEPSEEK_ACCOUNT && dshToken.isNotBlank()

    val effectiveAutoGenerateTitle: Boolean
        get() = com.rankchord.nuwa.nativeapp.service.ChatTitleGenerator.effectiveAutoGenerateTitle(
            autoGenerateTitle,
            isUsingDeepSeekAccount,
        )

    val isUsingRankAIFree: Boolean
        get() = authMode == AuthMode.RANKAI_FREE && isRankChordSignedIn

    val hasActiveCredential: Boolean
        get() = isUsingRankAIFree || isUsingDeepSeekAccount || (authMode == AuthMode.API_KEY && apiKey.isNotBlank())

    /** Snapshot the allowed channels once per turn. Manual selection stays locked after sign-out. */
    internal fun chatQuotaOrder(): List<AuthMode> = if (!autoUseOtherQuotas) {
        if (hasActiveCredential) listOf(authMode) else emptyList()
    } else buildList {
        if (isRankChordSignedIn) add(AuthMode.RANKAI_FREE)
        if (dshToken.isNotBlank()) add(AuthMode.DEEPSEEK_ACCOUNT)
        if (apiKey.isNotBlank()) add(AuthMode.API_KEY)
    }

    /** Normalize saved preferences only at the account boundary. A backup is local to one turn. */
    internal fun withPreferredQuota(previous: AuthMode = authMode): AppSettings {
        if (!autoUseOtherQuotas) return this
        val preferred = chatQuotaOrder().firstOrNull() ?: AuthMode.UNSELECTED
        if (preferred == authMode) return this
        // Saving a backup may temporarily select it in the login handler. If the preferred
        // account is unchanged, keep that account's existing memory permissions.
        if (preferred == previous) return copy(authMode = preferred)
        return copy(authMode = preferred, cachedBalance = null,
            sponsoredSummaryScope = "", characterExtractionScope = "")
    }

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

    /** 解析当前请求实际使用的模型名称；DeepSeek 官方 OpenAI 协议开启思考时自动将 `deepseek-chat` 升级为 `deepseek-reasoner`。 */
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
            isUsingDeepSeekAccount -> dshAccountLabel.ifBlank { if (locale == AppLocale.EN_US) "DeepSeek account" else "DeepSeek 账号" }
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
