package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 模块职责：新对话首轮完成后的轻量级对话标题自动总结与清洗服务（支持 OpenAI / Gemini / 标准 Anthropic / RankAI 等未内置标题字段的渠道）。
 * 调用链与依赖：由 `ChatViewModel` 在首轮回复落盘后通过独立后台协程异步调用，底层复用 [AiStreamClient.streamChat]。
 * 核心约束与容错边界：
 * 1. 计费透明默认策略：[effectiveAutoGenerateTitle] 在用户未显式操作开关时，对自带零额外请求开销的 DeepSeek 账号模式默认开启，对需额外发起一次模型调用的自定义 API Key / RankAI 渠道默认关闭，杜绝静默扣费。
 * 2. 极小上下文与超时保护：仅摘取用户首问前 400 字与助手回复前 600 字，关闭思考、搜索与扩展工具，限时 25 秒；任何网络或解析异常均静默回退，不中断对话、不弹窗打扰。
 * 3. 严格输出清洗：[sanitize] 剔除 `<think>` 块、Markdown 标题井号、引号/书名号及尾部标点，仅保留首行有效短标题（≤ 32 字符）。
 */
object ChatTitleGenerator {
    private const val MAX_QUESTION_CHARS = 400
    private const val MAX_ANSWER_CHARS = 600
    private const val MAX_COLLECTED_CHARS = 512
    private const val MAX_TITLE_CHARS = 32
    private const val TIMEOUT_MS = 25_000L

    private val THINK_BLOCK_REGEX = Regex("""<think>[\s\S]*?</think>""", RegexOption.IGNORE_CASE)
    private val LEADING_PREFIX_REGEX = Regex("""^(?:标题|对话标题|题目|Title|Chat Title)\s*[:：\-—]\s*""", RegexOption.IGNORE_CASE)
    private val WHITESPACE_REGEX = Regex("""\s+""")

    internal const val SYSTEM_PROMPT =
        "You summarize a chat conversation into a single concise title. " +
            "Reply with ONLY the title in the same language as the user's message " +
            "(at most 16 Chinese characters or 8 English words). " +
            "No quotes, no markdown, no prefixes, no trailing punctuation, no explanation."

    /** 计算当前账号模式下的最终自动生标题开关状态：未显式设置时仅对零额外调用开销的 DeepSeek 账号默认开启。 */
    fun effectiveAutoGenerateTitle(preference: Boolean?, isUsingDeepSeekAccount: Boolean): Boolean =
        preference ?: isUsingDeepSeekAccount

    /** 为首轮问答构造紧凑的低开销标题总结用户提示词。 */
    fun buildUserPrompt(question: String, answer: String, locale: AppLocale): String {
        val q = question.trim().take(MAX_QUESTION_CHARS)
        val a = answer.trim().take(MAX_ANSWER_CHARS)
        return if (locale == AppLocale.EN_US) {
            "User: $q\n\nAssistant: $a\n\nTitle:"
        } else {
            "用户：$q\n\n助手：$a\n\n请总结一个简短标题："
        }
    }

    /** 清洗模型返回的标题原文，剔除思考标签、引号、Markdown 符号与多余尾标点；无效时返回 `null`。 */
    fun sanitize(raw: String): String? {
        val withoutThink = THINK_BLOCK_REGEX.replace(raw, " ")
        val firstLine = withoutThink
            .lineSequence()
            .map { it.trim() }
            .firstOrNull { it.isNotEmpty() }
            ?: return null
        var cleaned = firstLine
            .replace(Regex("""^#+\s*"""), "")
            .replace(Regex("""^[-*•·]\s+"""), "")
            .replace(LEADING_PREFIX_REGEX, "")
            .replace(WHITESPACE_REGEX, " ")
            .trim()
        // Strip trailing punctuation and balanced outer wrappers (quotes / Chinese brackets / markdown emphasis)
        cleaned = cleaned.trimEnd('。', '.', '！', '!', '？', '?', '：', ':', '；', ';', '，', ',').trim()
        var changed = true
        while (changed && cleaned.length >= 2) {
            changed = false
            val pairs = listOf(
                "\"" to "\"", "'" to "'", "`" to "`", "**" to "**", "*" to "*",
                "“" to "”", "‘" to "’", "「" to "」", "『" to "』", "《" to "》", "【" to "】",
            )
            for ((open, close) in pairs) {
                if (cleaned.startsWith(open) && cleaned.endsWith(close) && cleaned.length > open.length + close.length) {
                    cleaned = cleaned.substring(open.length, cleaned.length - close.length).trim()
                    changed = true
                }
            }
        }
        cleaned = cleaned.trimEnd('。', '.', '！', '!', '？', '?', '：', ':', '；', ';', '，', ',').trim()
        if (cleaned.isEmpty()) return null
        return cleaned.take(MAX_TITLE_CHARS).trim().ifEmpty { null }
    }

    /** 使用调用方快照的 [settings] 异步发起一次极短总结请求并返回清洗后的标题；异常或超时静默返回 `null`。 */
    suspend fun generate(
        aiClient: AiStreamClient,
        settings: AppSettings,
        question: String,
        answer: String,
    ): String? {
        if (!settings.hasActiveCredential) return null
        if (question.isBlank() && answer.isBlank()) return null
        val prompt = buildUserPrompt(question, answer, settings.locale)
        val params = StreamChatParams(
            protocol = settings.effectiveProtocol,
            baseUrl = settings.effectiveBaseUrl,
            secret = settings.effectiveSecret,
            useAccount = settings.isUsingDeepSeekAccount,
            model = settings.effectiveModel(thinking = false),
            systemPrompt = SYSTEM_PROMPT,
            history = emptyList(),
            compactions = null,
            question = ChatMessage(role = "user", content = prompt, status = ReplyStatus.DONE),
            thinkingEnabled = false,
            searchEnabled = false,
            wantsTitle = false,
            omitExtendedFor1M = true,
        )
        return try {
            withTimeoutOrNull(TIMEOUT_MS) {
                val out = StringBuilder()
                aiClient.streamChat(params).collect { ev ->
                    if (ev is StreamEvent.TextDelta && out.length < MAX_COLLECTED_CHARS) {
                        val remain = MAX_COLLECTED_CHARS - out.length
                        out.append(ev.text.take(remain))
                    }
                }
                sanitize(out.toString())
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }
}
