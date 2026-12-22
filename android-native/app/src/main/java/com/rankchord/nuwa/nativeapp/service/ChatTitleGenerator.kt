package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 模块职责：对话标题自动总结、临时标题识别与输出清洗服务（全渠道支持 DeepSeek 账号 / RankAI / OpenAI / Gemini / 标准 Anthropic）。
 * 调用链与依赖：由 `ChatViewModel` 在首轮落盘、首轮重试/编辑/续写、临时标题自动修复以及用户手动点击「AI 生成标题」时通过后台协程异步调用，底层复用 [AiStreamClient.streamChat]。
 * 核心约束与容错边界：
 * 1. 默认全渠道开启：[effectiveAutoGenerateTitle] 在用户未显式关闭时对所有渠道（含 RankAI 官方渠道与自定义 API Key）默认开启，并保留设置页随时关闭的能力。
 * 2. 极小上下文、超时与单次重试保护：仅摘取用户提问前 500 字（纯附件消息自动降级为文件名列表）与助手回复前 1000 字，关闭思考、搜索与扩展工具，限时 25 秒；遇瞬态网络波动自动退避重试 1 次（鉴权/余额错误不重试），失败回调诊断日志且绝不中断对话。
 * 3. 严格输出清洗：[sanitize] 剥离闭合与未闭合 `<think>`/`<reasoning>`/`<thought>` 块、Markdown 标题井号、引导前缀、成对引号/书名号及尾部标点，拒收通用占位标题，仅保留首行有效短标题（≤ 32 字符）。
 */
object ChatTitleGenerator {
    private const val MAX_QUESTION_CHARS = 500
    private const val MAX_ANSWER_CHARS = 1000
    private const val MAX_COLLECTED_CHARS = 2048
    private const val MAX_TITLE_CHARS = 32
    private const val PROVISIONAL_TITLE_CHARS = 24
    private const val TIMEOUT_MS = 25_000L
    private const val RETRY_DELAY_MS = 1_200L

    private val CLOSED_THINK_REGEX = Regex("""<(?:think|reasoning|thought)>[\s\S]*?</(?:think|reasoning|thought)>""", RegexOption.IGNORE_CASE)
    private val UNCLOSED_THINK_REGEX = Regex("""<(?:think|reasoning|thought)>[\s\S]*$""", RegexOption.IGNORE_CASE)
    private val LEADING_PREFIX_REGEX = Regex(
        """^(?:标题|对话标题|会话标题|题目|小说标题|主题|Title|Chat Title|Summary)\s*[:：\-—]\s*""",
        RegexOption.IGNORE_CASE,
    )
    private val WHITESPACE_REGEX = Regex("""\s+""")
    private val PLACEHOLDER_TITLES = setOf("新对话", "未命名对话", "new chat", "untitled", "untitled chat")

    internal const val SYSTEM_PROMPT =
        "You summarize a chat conversation into a single concise, descriptive title in the same language as the user's message " +
            "(4 to 14 Chinese characters or 2 to 6 English words). " +
            "For creative writing, stories, novels, or articles, prefer the work's own title or core literary theme instead of repeating the user's instruction phrasing. " +
            "Reply with ONLY the plain title text — no quotes, no book-title marks, no markdown, no prefixes, no trailing punctuation, no explanation."

    /** 计算当前账号模式下的最终自动生标题开关状态：未显式关闭时全渠道默认开启，显式关闭时严格尊重用户选择。 */
    fun effectiveAutoGenerateTitle(preference: Boolean?, isUsingDeepSeekAccount: Boolean): Boolean =
        preference ?: true

    /** 提取提问摘要文本（纯附件消息无正文时回退为附件文件名列表）。 */
    fun questionSummary(question: ChatMessage): String {
        val text = question.content.trim()
        if (text.isNotEmpty()) return text
        return question.files.map { it.name.trim() }.filter { it.isNotEmpty() }.joinToString(", ")
    }

    /** 构造首轮落盘时的即时临时占位标题（单行空白折叠，最多 24 字符）。 */
    fun provisionalTitle(questionText: String, fallback: String = "新对话"): String =
        questionText.replace(WHITESPACE_REGEX, " ").trim().take(PROVISIONAL_TITLE_CHARS).ifEmpty { fallback }

    /** 判断会话当前标题是否仍为空、默认占位或首条提问的原始截断临时标题（用于安全触发补齐，绝不覆盖用户手动重命名）。 */
    fun isProvisionalTitle(
        currentTitle: String,
        firstUserMessage: ChatMessage?,
        fallback: String = "新对话",
    ): Boolean {
        val trimmed = currentTitle.trim()
        if (trimmed.isEmpty() || trimmed == fallback) return true
        val firstSummary = firstUserMessage?.let(::questionSummary)?.trim().orEmpty()
        if (firstSummary.isEmpty()) return false
        return trimmed == provisionalTitle(firstSummary, fallback)
    }

    /** 为首轮问答构造紧凑的低开销标题总结用户提示词。 */
    fun buildUserPrompt(question: String, answer: String, locale: AppLocale): String {
        val q = question.trim().take(MAX_QUESTION_CHARS)
        val a = answer.trim().take(MAX_ANSWER_CHARS)
        return if (locale == AppLocale.EN_US) {
            "User: $q\n\nAssistant: $a\n\nConcise title:"
        } else {
            "用户：$q\n\n助手：$a\n\n请提炼一个简洁准确的概括标题："
        }
    }

    /** 清洗模型返回的标题原文，剔除闭合/未闭合思考标签、引号、书名号、Markdown 符号与多余尾标点；无效或占位标题返回 `null`。 */
    fun sanitize(raw: String): String? {
        val withoutClosedThink = CLOSED_THINK_REGEX.replace(raw, " ")
        val withoutThink = UNCLOSED_THINK_REGEX.replace(withoutClosedThink, " ")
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
        if (cleaned.lowercase() in PLACEHOLDER_TITLES) return null
        return cleaned.take(MAX_TITLE_CHARS).trim().ifEmpty { null }
    }

    /** 使用调用方快照的 [settings] 异步发起一次极短总结请求并返回清洗后的标题；瞬态失败自动重试一次，异常通过 [onFailure] 上报并静默返回 `null`。 */
    suspend fun generate(
        aiClient: AiStreamClient,
        settings: AppSettings,
        question: String,
        answer: String,
        onFailure: ((String) -> Unit)? = null,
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
        var lastReason: String? = null
        for (attempt in 0..1) {
            try {
                val result = withTimeoutOrNull(TIMEOUT_MS) {
                    val out = StringBuilder()
                    aiClient.streamChat(params).collect { ev ->
                        if (ev is StreamEvent.TextDelta && out.length < MAX_COLLECTED_CHARS) {
                            val remain = MAX_COLLECTED_CHARS - out.length
                            out.append(ev.text.take(remain))
                        }
                    }
                    sanitize(out.toString())
                }
                if (!result.isNullOrBlank()) return result
                lastReason = "empty_or_timeout"
            } catch (e: CancellationException) {
                throw e
            } catch (e: AiStreamException) {
                lastReason = "http_${e.httpStatus}:${e.kind}"
                val nonRetryable = e.httpStatus in setOf(401, 402, 403)
                if (nonRetryable) break
            } catch (e: Exception) {
                lastReason = e.javaClass.simpleName
            }
            if (attempt == 0) delay(RETRY_DELAY_MS)
        }
        if (lastReason != null) onFailure?.invoke(lastReason)
        return null
    }
}
