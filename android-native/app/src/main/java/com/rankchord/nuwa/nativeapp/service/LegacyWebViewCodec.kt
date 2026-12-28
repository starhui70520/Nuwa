package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.AccountProfileCodec
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.RecalledMemory
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.TtsVoice
import com.rankchord.nuwa.nativeapp.model.UserLocation
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID

/**
 * 模块职责：旧版 Capacitor/WebView（`chat-demo`）`localStorage` 配置、IndexedDB 会话记录与原生 `SessionVault`（`nuwa_vault/sessions/<id>.json.gz`）向原生领域模型的纯函数无损转换器。
 * 调用链与依赖：被 [LegacyWebViewMigrator] 调用；依赖 [AccountProfileCodec]、[AttachmentStore.mimeFromExtension] 与 `model` 包各实体。
 * 核心约束与容错边界：
 * 1. 原生凭据优先零覆盖（[mergeLegacySettings]）：仅当原生端尚未登录账号、未配置任何密钥且未主动关闭迁移提示时才迁入旧版登录态与 API Key；毫秒级过期时间自动折算为原生秒级，且自定义 BaseURL 必须通过无凭据 HTTPS 校验才允许导入对应 API Key。
 * 2. 确定性文件名支持断点续传（[safeLegacyFileKey]）：将旧版附件 ID 映射为安全可重入的 `legacy_<stem>` 词干，使中断后重试可直接复用已落盘附件并支持通过 [backfillMissingAttachments] 为早期仅从 Vault 抢救出文本的会话回填附件绑定。
 * 3. 状态与协议全兼容：自动将未完成流式消息（`isLive`）收敛为 `STOPPED`，兼容旧版下划线 `usage`（合并 `cache_creation` 与 `cache_read` 到总输入 Token）及扁平 Anthropic 搜索/网页抓取块结构。
 */
object LegacyWebViewCodec {
    private val SAFE_KEY_REGEX = Regex("^[A-Za-z0-9_-]{1,96}$")

    /**
     * Deterministic safe filename stem for migrated IndexedDB `files` records (`legacy_<stem>.<ext>`),
     * enabling stateless crash-resume if migration is interrupted mid-way.
     */
    fun safeLegacyFileKey(rawId: String): String {
        val trimmed = rawId.trim()
        if (trimmed.isNotEmpty() && SAFE_KEY_REGEX.matches(trimmed)) {
            return trimmed
        }
        val hash = runCatching {
            val md = MessageDigest.getInstance("SHA-256")
            md.digest(trimmed.toByteArray(Charsets.UTF_8))
                .take(16)
                .joinToString("") { "%02x".format(Locale.US, it.toInt() and 0xff) }
        }.getOrElse { Integer.toHexString(trimmed.hashCode()) }
        return "h_$hash"
    }

    /**
     * Merges legacy `chat-demo:*` localStorage key/value pairs into [current] native [AppSettings].
     * Never clobbers an already-configured native credential if the user signed in natively first.
     *
     * @return Pair(updatedSettings, didChangeAnything)
     */
    fun mergeLegacySettings(
        current: AppSettings,
        legacyStorage: Map<String, String>,
        hasNativeAccountProfile: Boolean = false,
    ): Pair<AppSettings, Boolean> {
        if (legacyStorage.isEmpty()) return current to false

        fun str(key: String): String? = legacyStorage[key]?.trim()?.takeIf { it.isNotEmpty() }

        val legacyDshToken = str("chat-demo:dsh-token")
        val legacyDshLabel = str("chat-demo:dsh-account-label")
        val legacyRcAccess = str("chat-demo:rc-access-token")
        val legacyRcRefresh = str("chat-demo:rc-refresh-token")
        val legacyRcExpiresRaw = str("chat-demo:rc-access-expires-at")?.toLongOrNull() ?: 0L
        // Legacy WebView stored `Date.now() + expiresIn * 1000` (milliseconds), while native stores seconds!
        val legacyRcExpiresSec = if (legacyRcExpiresRaw > 10_000_000_000L) {
            legacyRcExpiresRaw / 1000L
        } else {
            legacyRcExpiresRaw
        }
        val legacyRcSessionId = str("chat-demo:rc-session-id")
        val legacyRcUser = AccountProfileCodec.decodeUser(str("chat-demo:rc-user"))
        val legacyRcRankaiKey = str("chat-demo:rc-rankai-api-key")
        val legacyRcRankaiKeyId = str("chat-demo:rc-rankai-key-id")
        val legacyRcQuotaMode = str("chat-demo:rc-daily-quota-mode")
        val legacyRcDeviceId = str("chat-demo:rc-device-id")
        val legacyProtocolRaw = str("chat-demo:api-protocol")
        val legacyBaseUrl = str("chat-demo:api-base-url")
        val legacyModel = str("chat-demo:api-model")

        // Import a credential together with its original route. An explicitly malformed URL
        // must not silently select either the native profile's host or the web default.
        val legacyEndpoint = if ("chat-demo:api-base-url" in legacyStorage) legacyBaseUrl
            else NuwaDefaults.DEEPSEEK_ORIGIN
        val safeEndpoint = legacyEndpoint?.toHttpUrlOrNull()?.takeIf {
            it.isHttps && it.username.isEmpty() && it.password.isEmpty()
        }
        val legacyApiKey = str("chat-demo:api-key")?.takeIf { safeEndpoint != null }
        val legacySignedIn = (legacyRcRefresh != null || legacyRcAccess != null) && !legacyRcUser?.id.isNullOrBlank()
        val hasLegacyCredential = legacyDshToken != null || legacyApiKey != null || legacySignedIn
        val acceptProfile = !hasNativeAccountProfile && !current.legacyFreeNoticeDismissed &&
            current.apiKey.isBlank() && current.dshToken.isBlank() && current.rcUser == null &&
            current.rcAccessToken.isBlank() && current.rcRefreshToken.isBlank() && current.rcRankaiApiKey.isBlank()
        val importCredentials = acceptProfile && hasLegacyCredential
        val importRank = importCredentials && legacySignedIn
        val importProvider = importCredentials && legacyApiKey != null

        val nextDshToken = if (importCredentials && legacyDshToken != null) legacyDshToken else current.dshToken
        val nextDshLabel = when {
            importCredentials && legacyDshLabel != null -> legacyDshLabel
            nextDshToken != current.dshToken -> ""
            else -> current.dshAccountLabel
        }
        val nextRcAccess = if (importRank && legacyRcAccess != null) legacyRcAccess else current.rcAccessToken
        val nextRcRefresh = if (importRank && legacyRcRefresh != null) legacyRcRefresh else current.rcRefreshToken
        val nextRcExpires = if (importRank && legacyRcExpiresSec > 0L) legacyRcExpiresSec else current.rcAccessExpiresAtSec
        val nextRcSessionId = if (importRank && legacyRcSessionId != null) legacyRcSessionId else current.rcSessionId
        val nextRcUser = if (importRank) legacyRcUser else current.rcUser
        val nextRcRankaiKey = if (importRank && legacyRcRankaiKey != null) legacyRcRankaiKey else current.rcRankaiApiKey
        val nextRcRankaiKeyId = if (importRank && legacyRcRankaiKeyId != null) legacyRcRankaiKeyId else current.rcRankaiKeyId
        val nextRcQuotaMode = if (importRank && legacyRcQuotaMode != null) legacyRcQuotaMode else current.rcDailyQuotaMode
        val nextRcDeviceId = if (importRank && legacyRcDeviceId != null) legacyRcDeviceId else current.rcDeviceId
        val nextApiKey = if (importCredentials && legacyApiKey != null) legacyApiKey else current.apiKey

        // Match legacy chat-demo default (`openai`) when a legacy API key/baseUrl existed without explicit protocol key
        val nextProtocol = if (importProvider) {
            when (legacyProtocolRaw?.lowercase()) {
                "anthropic" -> ApiProtocol.ANTHROPIC
                "gemini" -> ApiProtocol.GEMINI
                "openai" -> ApiProtocol.OPENAI
                else -> ApiProtocol.OPENAI
            }
        } else current.apiProtocol

        val nextBaseUrl = if (importProvider) requireNotNull(legacyEndpoint) else current.apiBaseUrl
        val defaultModelForProtocol = when (nextProtocol) {
            ApiProtocol.OPENAI -> NuwaDefaults.DEFAULT_OPENAI_MODEL
            ApiProtocol.GEMINI -> NuwaDefaults.DEFAULT_GEMINI_MODEL
            ApiProtocol.ANTHROPIC -> NuwaDefaults.DEFAULT_ANTHROPIC_MODEL
        }
        val nextModel = if (importProvider) {
            legacyModel ?: defaultModelForProtocol
        } else current.apiModel

        val nextAuthMode = if (!acceptProfile) current.authMode else AuthMode.restore(
            raw = legacyStorage["chat-demo:auth-mode"]?.trim(),
            rank = legacyRcUser != null || legacyRcRefresh != null || legacyRcAccess != null,
            deepSeek = legacyDshToken != null,
            custom = str("chat-demo:api-key") != null,
        )

        // Import general UI/chat preferences if present in legacy localStorage (only when current hasn't diverged or credential imported)
        val importPrefs = acceptProfile
        val nextLocale = if (importPrefs && legacyStorage.containsKey("chat-demo:locale")) {
            AppLocale.fromKey(legacyStorage["chat-demo:locale"])
        } else current.locale

        val nextTheme = if (importPrefs && legacyStorage.containsKey("chat-demo:theme-preference")) {
            ThemeMode.fromKey(legacyStorage["chat-demo:theme-preference"])
        } else current.themeMode

        val nextFontSize = if (importPrefs && legacyStorage.containsKey("chat-demo:chat-font-size")) {
            legacyStorage["chat-demo:chat-font-size"]?.toFloatOrNull()?.coerceIn(12f, 22f) ?: current.chatFontSize
        } else current.chatFontSize

        val nextTtsVoice = if (importPrefs && legacyStorage.containsKey("chat-demo:tts-voice")) {
            TtsVoice.fromKey(legacyStorage["chat-demo:tts-voice"])
        } else current.ttsVoice

        val nextTtsMuted = if (importPrefs && legacyStorage.containsKey("chat-demo:tts-muted")) {
            legacyStorage["chat-demo:tts-muted"] != "false"
        } else current.ttsMuted

        val nextSpeechEngine = if (importPrefs && legacyStorage.containsKey("chat-demo:speech-engine")) {
            SpeechEngine.fromKey(legacyStorage["chat-demo:speech-engine"])
        } else current.speechEngine

        val nextAutoCompact = if (importPrefs && legacyStorage.containsKey("chat-demo:auto-compact-enabled")) {
            legacyStorage["chat-demo:auto-compact-enabled"] == "true"
        } else current.autoCompactEnabled

        val nextThinking = if (importPrefs && legacyStorage.containsKey("chat-demo:thinking")) {
            legacyStorage["chat-demo:thinking"] == "true"
        } else current.thinkingEnabled

        val nextSearch = if (importPrefs && legacyStorage.containsKey("chat-demo:search")) {
            legacyStorage["chat-demo:search"] == "true"
        } else current.searchEnabled

        val nextMigrationHandled = current.migrationPromptHandled ||
            legacyStorage["chat-demo:migration-prompt-handled"] == "true" ||
            hasLegacyCredential

        val nextLocation = if (importPrefs && legacyStorage.containsKey("chat-demo:location")) {
            decodeLegacyLocation(legacyStorage["chat-demo:location"]) ?: current.location
        } else current.location

        val updated = current.copy(
            authMode = nextAuthMode,
            apiKey = nextApiKey,
            dshToken = nextDshToken,
            dshAccountLabel = nextDshLabel,
            dshAccountEmail = if (nextDshToken == current.dshToken) current.dshAccountEmail else "",
            rcAccessToken = nextRcAccess,
            rcRefreshToken = nextRcRefresh,
            rcAccessExpiresAtSec = nextRcExpires,
            rcSessionId = nextRcSessionId,
            rcUser = nextRcUser,
            rcRankaiApiKey = nextRcRankaiKey,
            rcRankaiKeyId = nextRcRankaiKeyId,
            rcDailyQuotaMode = nextRcQuotaMode,
            rcDeviceId = nextRcDeviceId,
            apiProtocol = nextProtocol,
            apiBaseUrl = nextBaseUrl,
            apiModel = nextModel,
            migrationPromptHandled = nextMigrationHandled,
            thinkingEnabled = nextThinking,
            searchEnabled = nextSearch,
            ttsMuted = nextTtsMuted,
            ttsVoice = nextTtsVoice,
            speechEngine = nextSpeechEngine,
            autoCompactEnabled = nextAutoCompact,
            location = nextLocation,
            locale = nextLocale,
            themeMode = nextTheme,
            chatFontSize = nextFontSize,
        )
        return updated to (updated != current)
    }

    /**
     * Converts a raw JSON string from legacy IndexedDB `chat-demo.sessions` OR `nuwa_vault/sessions/<id>.json.gz`
     * into a lossless native [ChatSession].
     */
    fun convertLegacySession(
        rawJson: String,
        fileNameById: Map<String, String> = emptyMap(),
        strict: Boolean = false,
    ): ChatSession? = runCatching {
        val obj = JSONObject(rawJson)
        val id = obj.optSafe("id")?.takeIf { it.isNotBlank() } ?: return null
        val title = obj.optSafe("title") ?: ""
        val now = System.currentTimeMillis()
        val createdAt = obj.optLong("createdAt", now).takeIf { it > 0L } ?: now
        val updatedAt = obj.optLong("updatedAt", createdAt).takeIf { it > 0L } ?: createdAt
        val pinnedAt = if (obj.has("pinnedAt") && !obj.isNull("pinnedAt")) {
            obj.optLong("pinnedAt").takeIf { it > 0L }
        } else null
        val isPinned = if (obj.has("isPinned")) obj.optBoolean("isPinned", pinnedAt != null) else (pinnedAt != null)
        val autoCompact = if (obj.has("autoCompact") && !obj.isNull("autoCompact")) obj.optBoolean("autoCompact") else null
        val compactionsUpdatedAt = if (obj.has("compactionsUpdatedAt") && !obj.isNull("compactionsUpdatedAt")) {
            obj.optLong("compactionsUpdatedAt").takeIf { it > 0L }
        } else null

        val cArr = obj.optJSONArray("compactions")
        val compactions = if (cArr != null && cArr.length() > 0) {
            val out = ArrayList<CompactionSpan>(cArr.length())
            for (i in 0 until cArr.length()) {
                val spanObject = cArr.optJSONObject(i)
                if (spanObject == null) {
                    if (strict) return@runCatching null
                    continue
                }
                val span = runCatching { decodeLegacyCompactionSpan(spanObject, createdAt) }.getOrNull()
                if (span == null && strict) return@runCatching null
                span?.let(out::add)
            }
            out.takeIf { it.isNotEmpty() }
        } else null

        val mArr = obj.optJSONArray("messages") ?: JSONArray()
        val messages = ArrayList<ChatMessage>(mArr.length())
        for (i in 0 until mArr.length()) {
            val m = mArr.optJSONObject(i)
            if (m == null) {
                if (strict) return@runCatching null
                continue
            }
            val message = runCatching { decodeLegacyMessage(m, fileNameById, createdAt, strict) }.getOrNull()
            if (message == null && strict) return@runCatching null
            message?.let(messages::add)
        }

        ChatSession(
            id = id,
            title = title,
            rootMessageId = obj.optSafe("rootMessageId"),
            messages = messages,
            compactions = compactions,
            compactionsUpdatedAt = compactionsUpdatedAt,
            autoCompact = autoCompact,
            createdAt = createdAt,
            updatedAt = updatedAt,
            isPinned = isPinned,
            pinnedAt = pinnedAt,
            hasLoadedMessages = true,
        ).normalizedTree()
    }.getOrNull()

    private fun decodeLegacyCompactionSpan(o: JSONObject, fallbackTime: Long): CompactionSpan {
        val kwArr = o.optJSONArray("keywords")
        val keywords = if (kwArr != null) {
            List(kwArr.length()) { kwArr.textOr(it) }.filter { it.isNotBlank() }
        } else null
        return CompactionSpan(
            id = o.optSafe("id") ?: UUID.randomUUID().toString(),
            startMessageId = o.optSafe("startMessageId") ?: "",
            endMessageId = o.optSafe("endMessageId") ?: "",
            title = o.optSafe("title") ?: "",
            summary = o.optSafe("summary") ?: "",
            keywords = keywords,
            editedByUser = if (o.has("editedByUser") && !o.isNull("editedByUser")) o.optBoolean("editedByUser") else null,
            disabled = if (o.has("disabled") && !o.isNull("disabled")) o.optBoolean("disabled") else null,
            source = CompactionSource.fromKey(o.optSafe("source")),
            coveredRounds = o.optInt("coveredRounds", 0),
            originalTokensEstimate = o.optInt("originalTokensEstimate", 0),
            summaryTokensEstimate = o.optInt("summaryTokensEstimate", 0),
            model = o.optSafe("model"),
            createdAt = o.optLong("createdAt", fallbackTime),
            updatedAt = o.optLong("updatedAt", fallbackTime),
        )
    }

    private fun decodeLegacyMessage(
        m: JSONObject,
        fileNameById: Map<String, String>,
        fallbackTime: Long,
        strict: Boolean = false,
    ): ChatMessage {
        val id = m.optSafe("id")?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString()
        val role = m.optSafe("role") ?: "user"
        val createdAt = m.optLong("createdAt", fallbackTime)
        val rawStatus = ReplyStatus.fromKey(m.optSafe("status") ?: "done")
        val safeStatus = if (rawStatus.isLive) ReplyStatus.STOPPED else rawStatus

        // Legacy attachments (link `localFileName` from migrated IndexedDB `files` table!)
        val fArr = m.optJSONArray("files")
        val files = if (fArr != null && fArr.length() > 0) {
            val out = ArrayList<FileAttachment>(fArr.length())
            for (i in 0 until fArr.length()) {
                val fo = fArr.optJSONObject(i)
                if (fo == null) {
                    if (strict) throw IllegalArgumentException("Malformed legacy attachment at index $i")
                    continue
                }
                val fid = fo.optSafe("id")?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString()
                val name = fo.optSafe("name") ?: "file"
                val mime = fo.optSafe("mimeType") ?: AttachmentStore.mimeFromExtension(name)
                val localFileName = fo.optSafe("localFileName") ?: fileNameById[fid]
                out.add(
                    FileAttachment(
                        id = fid,
                        serverId = fo.optSafe("serverId"),
                        serverIdScope = fo.optSafe("serverIdScope"),
                        name = name,
                        size = fo.optLong("size", 0L),
                        isImage = fo.optBoolean("isImage", false),
                        mimeType = mime,
                        localFileName = localFileName,
                        excludeFromMemory = fo.optBoolean("excludeFromMemory", false),
                    )
                )
            }
            out
        } else emptyList()

        // Legacy blocks (Anthropic protocol blocks in chat-demo OR native blocks)
        val bArr = m.optJSONArray("blocks")
        val blocks = if (bArr != null && bArr.length() > 0) {
            val out = ArrayList<ReplyBlock>(bArr.length())
            for (i in 0 until bArr.length()) {
                val bo = bArr.optJSONObject(i)
                if (bo == null) {
                    if (strict) throw IllegalArgumentException("Malformed legacy reply block at index $i")
                    continue
                }
                val block = decodeLegacyReplyBlock(bo)
                if (block == null && strict) throw IllegalArgumentException("Unsupported legacy reply block at index $i")
                block?.let(out::add)
            }
            out
        } else emptyList()

        // Zero-copy single-block content / reasoning extraction
        val rawContent = m.optSafe("content") ?: ""
        val rawReasoning = m.optSafe("reasoning") ?: ""
        var textCount = 0
        var singleText: String? = null
        var thinkCount = 0
        var singleThink: String? = null
        var summedThinkingSec = 0.0
        for (b in blocks) {
            when (b) {
                is ReplyBlock.Text -> {
                    textCount += 1
                    if (textCount == 1) singleText = b.text
                }
                is ReplyBlock.Thinking -> {
                    if (b.text.isNotEmpty()) {
                        thinkCount += 1
                        if (thinkCount == 1) singleThink = b.text
                    }
                    b.elapsedSeconds?.takeIf { !it.isNaN() && it > 0.0 }?.let { summedThinkingSec += it }
                }
                else -> Unit
            }
        }
        val restoredContent = when {
            rawContent.isNotEmpty() || textCount == 0 -> rawContent
            textCount == 1 -> singleText.orEmpty()
            else -> buildString { for (b in blocks) if (b is ReplyBlock.Text) append(b.text) }
        }
        val restoredReasoning = when {
            rawReasoning.isNotEmpty() || thinkCount == 0 -> rawReasoning
            thinkCount == 1 -> singleThink.orEmpty()
            else -> buildString {
                var first = true
                for (b in blocks) if (b is ReplyBlock.Thinking && b.text.isNotEmpty()) {
                    if (!first) append('\n')
                    append(b.text)
                    first = false
                }
            }
        }

        val explicitThinkingSec = if (m.has("thinkingSeconds") && !m.isNull("thinkingSeconds")) {
            m.optDouble("thinkingSeconds").takeIf { !it.isNaN() && it > 0.0 }
        } else null
        val thinkingSeconds = explicitThinkingSec ?: summedThinkingSec.takeIf { it > 0.0 }

        // Legacy `usage` uses snake_case (`input_tokens`, `cache_read_input_tokens`, `cache_creation_input_tokens`, `output_tokens`)
        val usageObj = m.optJSONObject("usage")
        val usage = if (usageObj != null) {
            val hasSnake = usageObj.has("input_tokens") || usageObj.has("output_tokens") || usageObj.has("cache_read_input_tokens")
            if (hasSnake) {
                val baseIn = usageObj.optInt("input_tokens", 0)
                val cacheCreate = usageObj.optInt("cache_creation_input_tokens", 0)
                val cacheRead = usageObj.optInt("cache_read_input_tokens", 0)
                val totalIn = baseIn + cacheCreate + cacheRead
                val outTok = if (usageObj.has("output_tokens") && !usageObj.isNull("output_tokens")) usageObj.optInt("output_tokens") else null
                MessageTokenUsage(
                    inputTokens = totalIn.takeIf { it > 0 } ?: if (usageObj.has("input_tokens")) baseIn else null,
                    outputTokens = outTok,
                    cachedInputTokens = cacheRead.takeIf { it > 0 },
                )
            } else {
                MessageTokenUsage(
                    inputTokens = if (usageObj.has("inputTokens") && !usageObj.isNull("inputTokens")) usageObj.optInt("inputTokens") else null,
                    outputTokens = if (usageObj.has("outputTokens") && !usageObj.isNull("outputTokens")) usageObj.optInt("outputTokens") else null,
                    cachedInputTokens = if (usageObj.has("cachedInputTokens") && !usageObj.isNull("cachedInputTokens")) usageObj.optInt("cachedInputTokens") else null,
                )
            }
        } else null

        val recalledObj = m.optJSONObject("recalledMemory")
        val recalled = if (recalledObj != null) {
            val rArr = recalledObj.optJSONArray("roundNumbers") ?: JSONArray()
            val tArr = recalledObj.optJSONArray("spanTitles") ?: JSONArray()
            RecalledMemory(
                roundNumbers = List(rArr.length()) { rArr.optInt(it) },
                spanTitles = List(tArr.length()) { tArr.textOr(it) }.filter { it.isNotBlank() },
                blockText = recalledObj.optSafe("blockText"),
            )
        } else null

        // Legacy `error` is an object `{ message, kind, status }`; native uses `errorMessage` string
        val errorMessage = m.optSafe("errorMessage")
            ?: m.optJSONObject("error")?.optSafe("message")

        val thinkingEnabled = when {
            m.has("thinkingEnabled") -> m.optBoolean("thinkingEnabled", false)
            m.has("thinking") -> m.optBoolean("thinking", false)
            else -> thinkCount > 0
        }
        val searchEnabled = when {
            m.has("searchEnabled") -> m.optBoolean("searchEnabled", false)
            m.has("search") -> m.optBoolean("search", false)
            else -> false
        }
        val prefixEnabled = when {
            m.has("prefixEnabled") -> m.optBoolean("prefixEnabled", true)
            m.has("prefix") -> m.optBoolean("prefix", true)
            else -> true
        }

        return ChatMessage(
            id = id,
            parentId = m.optSafe("parentId"),
            selectedChildId = m.optSafe("selectedChildId"),
            role = role,
            content = restoredContent,
            reasoning = restoredReasoning,
            thinkingSeconds = thinkingSeconds,
            files = files,
            blocks = blocks,
            status = safeStatus,
            stopReason = m.optSafe("stopReason"),
            thinkingEnabled = thinkingEnabled,
            searchEnabled = searchEnabled,
            prefixEnabled = prefixEnabled,
            latestReminder = m.optSafe("latestReminder"),
            recalledMemory = recalled,
            usage = usage,
            model = m.optSafe("model"),
            billingSource = m.optSafe("billingSource")?.takeIf {
                it == "rankai" || it == "rankai-billed" || it == "deepseek"
            },
            createdAt = createdAt,
            errorMessage = errorMessage,
        )
    }

    private fun decodeLegacyReplyBlock(o: JSONObject): ReplyBlock? {
        val blockId = o.optSafe("id") ?: UUID.randomUUID().toString()
        return when (o.optSafe("type")) {
            "thinking" -> {
                val text = o.optSafe("thinking") ?: o.optSafe("text") ?: ""
                val started = when {
                    o.has("startedAtMs") && !o.isNull("startedAtMs") -> o.optLong("startedAtMs")
                    o.has("startedAt") && !o.isNull("startedAt") -> o.optLong("startedAt")
                    else -> null
                }
                val ended = when {
                    o.has("endedAtMs") && !o.isNull("endedAtMs") -> o.optLong("endedAtMs")
                    o.has("endedAt") && !o.isNull("endedAt") -> o.optLong("endedAt")
                    else -> null
                }
                val explicitElapsed = if (o.has("elapsedSeconds") && !o.isNull("elapsedSeconds")) {
                    o.optDouble("elapsedSeconds").takeIf { !it.isNaN() && it >= 0.0 }
                } else null
                val computedElapsed = if (explicitElapsed == null && started != null && ended != null && ended >= started) {
                    ((ended - started) / 1000.0).coerceAtLeast(0.1)
                } else explicitElapsed
                ReplyBlock.Thinking(
                    id = blockId,
                    text = text,
                    signature = o.optSafe("signature"),
                    startedAtMs = started,
                    endedAtMs = ended,
                    elapsedSeconds = computedElapsed,
                )
            }

            "text" -> {
                val cArr = o.optJSONArray("citations")
                val citations = if (cArr != null && cArr.length() > 0) {
                    val out = ArrayList<TextCitation>(cArr.length())
                    for (i in 0 until cArr.length()) {
                        val co = cArr.optJSONObject(i) ?: continue
                        val url = co.optSafe("url") ?: continue
                        out.add(
                            TextCitation(
                                url = url,
                                title = co.optSafe("title"),
                                citedText = co.optSafe("cited_text") ?: co.optSafe("citedText"),
                            )
                        )
                    }
                    out
                } else emptyList()
                ReplyBlock.Text(
                    id = blockId,
                    text = o.optSafe("text") ?: "",
                    citations = citations,
                    isTemplate = o.optBoolean("isTemplate", false),
                )
            }

            "server_tool_use" -> {
                val nativeInfo = o.optJSONObject("info")
                if (nativeInfo != null) {
                    val qArr = nativeInfo.optJSONArray("queries") ?: JSONArray()
                    ReplyBlock.ServerToolUse(
                        id = blockId,
                        info = ServerToolUseInfo(
                            id = nativeInfo.optSafe("id") ?: blockId,
                            name = nativeInfo.optSafe("name") ?: "deepseek_web_search",
                            kind = nativeInfo.optSafe("kind") ?: "search",
                            action = nativeInfo.optSafe("action") ?: "search",
                            queries = List(qArr.length()) { qArr.textOr(it) }.filter { it.isNotBlank() },
                            url = nativeInfo.optSafe("url"),
                            pattern = nativeInfo.optSafe("pattern"),
                        ),
                    )
                } else {
                    // Legacy WebView flat Anthropic ServerToolUseBlock with `input: { action, queries, query, url, pattern }`
                    val input = o.optJSONObject("input")
                    val queries = mutableListOf<String>()
                    input?.optJSONArray("queries")?.let { qa ->
                        for (i in 0 until qa.length()) qa.textOr(i).takeIf { it.isNotBlank() }?.let { queries.add(it) }
                    }
                    input?.optSafe("query")?.takeIf { it.isNotBlank() && it !in queries }?.let { queries.add(it) }
                    val kind = o.optSafe("kind") ?: "search"
                    val action = input?.optSafe("action") ?: if (kind == "read_link") "read_link" else "search"
                    ReplyBlock.ServerToolUse(
                        id = blockId,
                        info = ServerToolUseInfo(
                            id = o.optSafe("id") ?: blockId,
                            name = o.optSafe("name") ?: "deepseek_web_search",
                            kind = kind,
                            action = action,
                            queries = queries,
                            url = input?.optSafe("url"),
                            pattern = input?.optSafe("pattern"),
                        ),
                    )
                }
            }

            "web_search_tool_result", "web_search_result" -> {
                val toolUseId = o.optSafe("tool_use_id") ?: o.optSafe("toolUseId") ?: ""
                val kind = o.optSafe("kind") ?: "search"
                var errorCode = o.optSafe("errorCode")
                val arr = o.optJSONArray("content") ?: o.optJSONArray("items") ?: JSONArray()
                val items = ArrayList<WebSearchResultItem>(arr.length())
                for (i in 0 until arr.length()) {
                    val item = arr.optJSONObject(i) ?: continue
                    if (item.optSafe("type") == "web_search_tool_result_error") {
                        errorCode = item.optSafe("error_code") ?: errorCode ?: "unavailable"
                        continue
                    }
                    val url = item.optSafe("url") ?: continue
                    items.add(
                        WebSearchResultItem(
                            url = url,
                            title = item.optSafe("title") ?: url,
                            snippet = item.optSafe("snippet"),
                            siteName = item.optSafe("site_name") ?: item.optSafe("siteName"),
                            siteIcon = item.optSafe("site_icon") ?: item.optSafe("siteIcon"),
                            pageAge = item.optSafe("page_age") ?: item.optSafe("pageAge"),
                        )
                    )
                }
                ReplyBlock.WebSearchResult(
                    id = blockId,
                    toolUseId = toolUseId,
                    kind = kind,
                    items = items,
                    errorCode = errorCode,
                )
            }

            "web_fetch_tool_result", "web_fetch_result" -> {
                val toolUseId = o.optSafe("tool_use_id") ?: o.optSafe("toolUseId") ?: ""
                val kind = o.optSafe("kind") ?: "open_page"
                val signature = o.optSafe("signature")
                val nativeRes = o.optJSONObject("result")
                val info = if (nativeRes != null) {
                    WebFetchResultInfo(
                        url = nativeRes.optSafe("url"),
                        title = nativeRes.optSafe("title"),
                        publishedAt = nativeRes.optSafe("publishedAt"),
                        errorCode = nativeRes.optSafe("errorCode"),
                        documentText = nativeRes.optSafe("documentText"),
                    )
                } else {
                    val contentObj = o.optJSONObject("content")
                    if (contentObj?.optSafe("type") == "web_fetch_tool_result_error") {
                        WebFetchResultInfo(errorCode = contentObj.optSafe("error_code") ?: "unavailable")
                    } else {
                        val docObj = contentObj?.optJSONObject("content")
                        val sourceObj = docObj?.optJSONObject("source")
                        WebFetchResultInfo(
                            url = contentObj?.optSafe("url"),
                            title = docObj?.optSafe("title"),
                            publishedAt = contentObj?.optSafe("published_at"),
                            documentText = sourceObj?.optSafe("data"),
                        )
                    }
                }
                ReplyBlock.WebFetchResult(
                    id = blockId,
                    toolUseId = toolUseId,
                    kind = kind,
                    result = info,
                    signature = signature,
                )
            }

            else -> null
        }
    }

    /**
     * Backfills missing `localFileName` entries on an already-migrated session when a later resumed
     * pass recovers legacy binary files that were unavailable during an earlier vault-only rescue.
     * Returns `null` if no missing attachments were filled.
     */
    fun backfillMissingAttachments(existing: ChatSession, candidate: ChatSession): ChatSession? {
        val candidateFilesById = HashMap<String, String>()
        for (m in candidate.messages) {
            for (f in m.files) {
                val local = f.localFileName?.takeIf { it.isNotBlank() }
                if (local != null) candidateFilesById[f.id] = local
            }
        }
        if (candidateFilesById.isEmpty()) return null
        var anyChanged = false
        val updatedMessages = existing.messages.map { m ->
            if (m.files.isEmpty()) {
                m
            } else {
                var msgChanged = false
                val nextFiles = m.files.map { f ->
                    if (f.localFileName.isNullOrBlank()) {
                        val recovered = candidateFilesById[f.id]
                        if (recovered != null) {
                            msgChanged = true
                            anyChanged = true
                            f.copy(localFileName = recovered)
                        } else f
                    } else f
                }
                if (msgChanged) m.copy(files = nextFiles) else m
            }
        }
        return if (anyChanged) existing.copy(messages = updatedMessages, hasLoadedMessages = true) else null
    }

    private fun decodeLegacyLocation(raw: String?): UserLocation? {
        if (raw.isNullOrBlank()) return null
        return runCatching {
            val o = JSONObject(raw)
            val region = o.optSafe("region") ?: return null
            UserLocation(
                region = region,
                province = o.optSafe("province"),
                city = o.optSafe("city"),
            )
        }.getOrNull()
    }

    private fun JSONObject.optSafe(key: String): String? =
        if (!has(key) || isNull(key)) null else optString(key)
}
