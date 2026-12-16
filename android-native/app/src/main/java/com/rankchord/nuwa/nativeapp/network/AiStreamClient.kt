package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.model.AccountBalance
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.GrantedCreditLot
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.AttachmentPolicy
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.trySendBlocking
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.asRequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.URI
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import kotlin.math.min

sealed class StreamEvent {
    data class BlockStart(val index: Int, val block: ReplyBlock) : StreamEvent()
    data class TextDelta(val index: Int, val text: String) : StreamEvent()
    data class ThinkingDelta(val index: Int, val text: String) : StreamEvent()
    data class SignatureDelta(val index: Int, val signature: String) : StreamEvent()
    data class CitationDelta(val index: Int, val citation: TextCitation) : StreamEvent()
    data class BlockStop(val index: Int) : StreamEvent()
    data class PrependToolBlocks(val blocks: List<ReplyBlock>) : StreamEvent()
    data class Usage(val inputTokens: Int?, val outputTokens: Int?, val cachedInputTokens: Int? = null) : StreamEvent()
    data class Meta(val stopReason: String? = null, val title: String? = null) : StreamEvent()
    data object DisablePrefix : StreamEvent()
}

enum class OpenAIFileStyle { DEEPSEEK_FLAT, OPENAI_NESTED, UNSUPPORTED, UNKNOWN }
enum class OpenAISearchMode { DEEPSEEK_TOOLS, OPENAI_WEB_SEARCH_OPTIONS, NONE }

sealed class AiFailureKind {
    data object Generic : AiFailureKind()
    data object MissingCurrentAttachments : AiFailureKind()
    data object InterruptedStream : AiFailureKind()
    data object Input32kLimit : AiFailureKind()
    data object OpenAISearchRejected : AiFailureKind()
    data object OpenAIThinkingRejected : AiFailureKind()
    data object OpenAIFileBlockRejected : AiFailureKind()
    data class TooManyImages(val reportedCap: Int) : AiFailureKind()
    data class UnsupportedImage(val messageIndex: Int, val blockIndex: Int) : AiFailureKind()
    data class InvalidatedFiles(val fileIds: Set<String>) : AiFailureKind()
}

class AiStreamException(
    message: String,
    val httpStatus: Int = 0,
    val kind: AiFailureKind = AiFailureKind.Generic,
    // A gateway can write a status inside an already accepted stream. Never retry it as an HTTP rejection.
    val gatewayStatus: Int? = null,
) : Exception(message)

data class StreamChatParams(
    val protocol: ApiProtocol,
    val baseUrl: String,
    val secret: String,
    val useAccount: Boolean,
    val model: String,
    val systemPrompt: String,
    val history: List<ChatMessage>,
    val compactions: List<CompactionSpan>?,
    val question: ChatMessage,
    val prefixReply: ChatMessage? = null,
    val thinkingEnabled: Boolean = false,
    val searchEnabled: Boolean = false,
    val wantsTitle: Boolean = false,
    val latestReminder: String? = null,
    val omitExtendedFor1M: Boolean = false,
    val imageCap: Int = AiStreamClient.MAX_REQUEST_IMAGES,
    val rejectedImageIds: Set<String> = emptySet(),
    val openAISearchModeOverride: OpenAISearchMode? = null,
    val openAIIncludeThinkingOverride: Boolean? = null,
    val openAIFileStyleOverride: OpenAIFileStyle? = null,
    val openAIForceInlineFallback: Boolean = false,
    val onAttachmentsBuilt: ((RequestAttachments) -> Unit)? = null,
)

class AiStreamClient internal constructor(
    private val attachmentStore: AttachmentStore?,
    streamClientFactory: () -> OkHttpClient,
) {
    @JvmOverloads
    constructor(attachmentStore: AttachmentStore? = null) : this(attachmentStore, {
        OkHttpClient.Builder()
            .followRedirects(false)
            .connectionPool(okhttp3.ConnectionPool(5, 45, TimeUnit.SECONDS))
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(300, TimeUnit.SECONDS)
            .writeTimeout(90, TimeUnit.SECONDS)
            .callTimeout(3600, TimeUnit.SECONDS)
            .pingInterval(20, TimeUnit.SECONDS) // Keep HTTP/2 alive across 5G CGNAT during long thinking pauses & detect dead muxes
            .retryOnConnectionFailure(false) // NEVER silently retry post-header paid model POSTs; pre-header stale sockets handled explicitly
            .build()
    })

    private val streamClient by lazy(streamClientFactory)

    fun evictStaleConnections() {
        runCatching { streamClient.connectionPool.evictAll() }
    }

    /** Each collector owns exactly its current HTTP attempt, including fallback requests. */
    private class StreamCall {
        private var stopped = false
        private var call: okhttp3.Call? = null

        @Synchronized fun attach(next: okhttp3.Call): okhttp3.Call {
            if (stopped) throw CancellationException("Stream cancelled")
            call = next
            return next
        }

        fun stop() {
            val active = synchronized(this) {
                stopped = true
                call.also { call = null }
            }
            active?.cancel()
        }
    }

    private fun executeStreamWithPreHeaderRecovery(
        req: Request,
        owner: StreamCall,
        onResponse: (okhttp3.Response) -> Unit,
    ) {
        // A reset after writing a paid POST but before receiving response headers is ambiguous.
        // Retry only when the request body never started, even on a pooled socket.
        val body = checkNotNull(req.body)
        val started = java.util.concurrent.atomic.AtomicBoolean()
        val guarded = req.newBuilder().post(object : okhttp3.RequestBody() {
            override fun contentType() = body.contentType()
            override fun contentLength() = body.contentLength()
            override fun isOneShot() = true
            override fun writeTo(sink: okio.BufferedSink) {
                started.set(true)
                body.writeTo(sink)
            }
        }).build()
        var attempt = 0
        while (true) {
            var responseHeadersReceived = false
            val callReq = if (attempt == 0) {
                guarded
            } else {
                guarded.newBuilder().header("Connection", "close").build()
            }
            try {
                owner.attach(streamClient.newCall(callReq)).execute().use { res ->
                    responseHeadersReceived = true
                    onResponse(res)
                }
                return
            } catch (e: java.io.IOException) {
                if (isBrokenSocketTransportError(e)) {
                    evictStaleConnections()
                }
                if (!started.get() && !responseHeadersReceived && attempt == 0 && isPreHeaderSafeSocketRetryable(e)) {
                    attempt += 1
                    try {
                        Thread.sleep(200L)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        throw e
                    }
                    continue
                }
                throw e
            }
        }
    }

    private val uploadClient by lazy {
        OkHttpClient.Builder()
            .followRedirects(false)
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(180, TimeUnit.SECONDS)
            .writeTimeout(180, TimeUnit.SECONDS)
            .build()
    }

    private val quickClient by lazy {
        OkHttpClient.Builder()
            .followRedirects(false)
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .build()
    }

    private val jsonMediaType by lazy { "application/json; charset=utf-8".toMediaType() }

    private data class TimedCap<T>(val value: T, val expiresAtMs: Long)
    private val openAIFileCapCache = ConcurrentHashMap<String, TimedCap<OpenAIFileStyle>>()
    private val openAISearchCapCache = ConcurrentHashMap<String, TimedCap<OpenAISearchMode>>()
    private val usageUnsupportedUntil = ConcurrentHashMap<String, Long>()
    private val openAIThinkingUnsupportedCache = ConcurrentHashMap<String, Long>()

    fun openAIFileStyleFor(baseUrl: String): OpenAIFileStyle {
        val origin = normalizeOrigin(baseUrl).lowercase()
        val now = System.currentTimeMillis()
        openAIFileCapCache[origin]?.let { if (it.expiresAtMs > now) return it.value }
        return if (isKnownDeepSeekFilesHost(origin)) OpenAIFileStyle.DEEPSEEK_FLAT else OpenAIFileStyle.UNKNOWN
    }

    fun cacheOpenAIFileStyle(baseUrl: String, style: OpenAIFileStyle) {
        val origin = normalizeOrigin(baseUrl).lowercase()
        val ttl = if (style == OpenAIFileStyle.UNSUPPORTED) {
            if (isRankAIHost(origin)) 120_000L else 600_000L
        } else 3_600_000L
        openAIFileCapCache[origin] = TimedCap(style, System.currentTimeMillis() + ttl)
    }

    fun openAISearchModeFor(baseUrl: String, model: String): OpenAISearchMode {
        val origin = normalizeOrigin(baseUrl).lowercase()
        val key = "$origin::${model.lowercase()}"
        val now = System.currentTimeMillis()
        openAISearchCapCache[key]?.let { if (it.expiresAtMs > now) return it.value }
        return when {
            isDeepSeekHost(origin) || isRankAIHost(origin) -> OpenAISearchMode.DEEPSEEK_TOOLS
            isOpenAIOfficialHost(origin) -> OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS
            model.lowercase().contains("deepseek") -> OpenAISearchMode.DEEPSEEK_TOOLS
            else -> OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS
        }
    }

    fun cacheOpenAISearchMode(baseUrl: String, model: String, mode: OpenAISearchMode) {
        val origin = normalizeOrigin(baseUrl).lowercase()
        val key = "$origin::${model.lowercase()}"
        val ttl = if (mode == OpenAISearchMode.NONE) {
            if (isRankAIHost(origin)) 120_000L else 600_000L
        } else 3_600_000L
        openAISearchCapCache[key] = TimedCap(mode, System.currentTimeMillis() + ttl)
    }

    fun nextOpenAISearchFallback(
        baseUrl: String,
        current: OpenAISearchMode,
        tried: Set<OpenAISearchMode>,
    ): OpenAISearchMode {
        val origin = normalizeOrigin(baseUrl).lowercase()
        if (current == OpenAISearchMode.DEEPSEEK_TOOLS &&
            OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS !in tried &&
            !isDeepSeekHost(origin)
        ) {
            return OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS
        }
        if (current == OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS &&
            OpenAISearchMode.DEEPSEEK_TOOLS !in tried &&
            !isOpenAIOfficialHost(origin)
        ) {
            return OpenAISearchMode.DEEPSEEK_TOOLS
        }
        return OpenAISearchMode.NONE
    }

    fun shouldIncludeOpenAIThinking(baseUrl: String): Boolean {
        val origin = normalizeOrigin(baseUrl).lowercase()
        if (!isDeepSeekHost(origin) && !isRankAIHost(origin)) return false
        val exp = openAIThinkingUnsupportedCache[origin] ?: return true
        return System.currentTimeMillis() >= exp
    }

    fun markOpenAIThinkingUnsupported(baseUrl: String) {
        val origin = normalizeOrigin(baseUrl).lowercase()
        val ttl = if (isRankAIHost(origin)) 120_000L else 600_000L
        openAIThinkingUnsupportedCache[origin] = System.currentTimeMillis() + ttl
    }

    suspend fun verifyApiKey(protocol: ApiProtocol, baseUrl: String, rawKey: String) = withContext(Dispatchers.IO) {
        val key = rawKey.trim()
        if (key.isEmpty()) throw AiStreamException("请输入 API Key")
        if (!Regex("""^[\x21-\x7e]+$""").matches(key)) {
            throw AiStreamException("API Key 包含非法字符或空格，请检查后重试")
        }
        val req = ProviderRequests.verify(protocol, baseUrl, key)
        quickClient.newCall(req).execute().use { res ->
            if (res.isSuccessful) return@withContext
            if ((protocol == ApiProtocol.OPENAI || protocol == ApiProtocol.GEMINI) && (res.code == 404 || res.code == 405)) {
                return@withContext
            }
            val raw = res.body?.string().orEmpty()
            val mappedStatus = if (protocol == ApiProtocol.GEMINI && res.code == 400 &&
                (raw.contains("API_KEY_INVALID", ignoreCase = true) || raw.contains("API key not valid", ignoreCase = true))
            ) 401 else res.code
            throw classifyHttpError(mappedStatus, raw, protocol)
        }
    }

    suspend fun uploadFile(
        file: File,
        attachment: FileAttachment,
        settings: AppSettings,
    ): String = withContext(Dispatchers.IO) {
        val useAccount = settings.isUsingDeepSeekAccount
        val isOpenAI = !useAccount && settings.effectiveProtocol == ApiProtocol.OPENAI
        val secret = settings.effectiveSecret
        if (secret.isEmpty()) throw AiStreamException("当前通道尚未获得上传授权")
        val baseUrl = settings.effectiveBaseUrl
        AttachmentPolicy.validateUpload(attachment, file.length(), AttachmentPolicy.isRankAI(settings))
        val purpose = AttachmentStore.uploadPurpose(attachment.name, attachment.isImage)
        val mediaType = attachment.mimeType.ifBlank { "application/octet-stream" }.toMediaType()

        val multipart = MultipartBody.Builder().setType(MultipartBody.FORM)
        if (isOpenAI) {
            // MUST append purpose BEFORE file field for OpenAI / RankAI
            multipart.addFormDataPart("purpose", purpose ?: "user_data")
            multipart.addFormDataPart("file", attachment.name, file.asRequestBody(mediaType))
        } else {
            if (purpose != null && (useAccount || !isAnthropicOfficialHost(baseUrl))) {
                multipart.addFormDataPart("purpose", purpose)
            }
            multipart.addFormDataPart("file", attachment.name, file.asRequestBody(mediaType))
        }

        val url = if (isOpenAI) {
            resolveOpenAIEndpoint(baseUrl, "files")
        } else {
            resolveAnthropicEndpoint(baseUrl, useAccount, "files")
        }
        val req = ProviderRequests.fileRequest(url, secret, useAccount, isOpenAI)
            .header("Accept", "application/json")
            .post(multipart.build())
            .build()

        uploadClient.newCall(req).execute().use { res ->
            val raw = res.body?.string().orEmpty()
            if (!res.isSuccessful) {
                throw classifyHttpError(res.code, raw, settings.effectiveProtocol)
            }
            val id = runCatching { JSONObject(raw).optString("id", "").trim() }.getOrDefault("")
            if (id.isEmpty() || id == "null") throw AiStreamException("文件上传成功但未返回 file_id")
            id
        }
    }

    suspend fun deleteFile(fileId: String, settings: AppSettings) = withContext(Dispatchers.IO) {
        if (fileId.isBlank()) return@withContext
        val useAccount = settings.isUsingDeepSeekAccount
        val isOpenAI = !useAccount && settings.effectiveProtocol == ApiProtocol.OPENAI
        val secret = settings.effectiveSecret
        if (secret.isEmpty()) return@withContext
        val baseUrl = settings.effectiveBaseUrl
        val endpoint = if (isOpenAI) resolveOpenAIEndpoint(baseUrl, "files") else resolveAnthropicEndpoint(baseUrl, useAccount, "files")
        val url = "$endpoint/${URLEncoder.encode(fileId, "UTF-8")}"
        val req = ProviderRequests.fileRequest(url, secret, useAccount, isOpenAI)
            .delete()
            .build()
        runCatching { quickClient.newCall(req).execute().close() }
    }

    fun streamChat(params: StreamChatParams): Flow<StreamEvent> = streamChat(params, null)

    internal fun streamChat(params: StreamChatParams, vision: CharacterVisionImage?): Flow<StreamEvent> = callbackFlow {
        val currentScope = providerScope(params.protocol, params.baseUrl, params.secret, params.useAccount)
        val owner = StreamCall()
        val emitEvent: (StreamEvent) -> Unit = { event ->
            if (trySendBlocking(event).isFailure) throw CancellationException("Stream closed")
        }
        val job = launch(Dispatchers.IO) {
            try {
                // Upload and model request share the same cancellation owner and provider snapshot.
                val request = vision?.attach(params, currentScope) { upload ->
                    var id = ""
                    executeStreamWithPreHeaderRecovery(upload, owner) { response ->
                        if (!response.isSuccessful) throw AiStreamException("当前渠道拒绝了识图图片", response.code)
                        val value = JSONObject(response.peekBody(64 * 1024L).string()).opt("id")
                        if (value is String || value is Number) id = value.toString()
                    }
                    id
                } ?: params
                val inline = vision?.takeIf { request.question.files.single().serverId == null }
                when (request.protocol) {
                    ApiProtocol.GEMINI -> executeGeminiStream(request, owner, emitEvent, inline)
                    ApiProtocol.OPENAI -> executeOpenAIStream(request, currentScope, owner, emitEvent, inline)
                    ApiProtocol.ANTHROPIC -> executeAnthropicStream(request, currentScope, owner, emitEvent, inline)
                }
                close()
            } catch (e: Exception) {
                close(e)
            }
        }
        awaitClose {
            owner.stop()
            job.cancel()
        }
    }.buffer(128)

    private fun executeAnthropicStream(
        params: StreamChatParams,
        currentScope: String,
        owner: StreamCall,
        emit: (StreamEvent) -> Unit,
        inlineVision: CharacterVisionImage?,
    ) {
        val origin = normalizeOrigin(params.baseUrl)
        val isAnthropicOfficial = !params.useAccount && isAnthropicOfficialHost(origin)
        val isDeepSeekTarget = params.useAccount || (!isAnthropicOfficial && inlineVision == null)
        val url = resolveAnthropicEndpoint(params.baseUrl, params.useAccount, "messages")

        val projected = ContextCompaction.projectContextItems(params.history, params.compactions) { file ->
            attachmentStore?.localFile(file)?.length()
        }
        val trace = RequestAttachments.Builder(params)
        val rawMessages = mutableListOf<JSONObject>()
        var prevReminder: String? = null
        var hasFileBlocks = false

        fun maybeAddReminder(rawRem: String?) {
            if (!isDeepSeekTarget || rawRem.isNullOrBlank()) return
            val norm = LocationCatalog.normalizeLatestReminder(rawRem)
            if (norm != prevReminder) {
                rawMessages.add(JSONObject().put("role", "latest_reminder").put("content", norm))
                prevReminder = norm
            }
        }

        var imageSlots = params.imageCap.coerceAtLeast(0)
        fun referenceParts(files: List<FileAttachment>, current: Boolean, carried: Boolean): List<FileAttachment> {
            val accepted = ArrayList<FileAttachment>()
            for (file in files.asReversed()) {
                val duplicate = carried && trace.alreadyRetained(file)
                if ((!current && file.isImage && file.id in params.rejectedImageIds) ||
                    !isServerIdUsable(file.serverId, file.serverIdScope, currentScope, isOpenAI = false) ||
                    (file.isImage && imageSlots == 0) || duplicate) {
                    if (!current) trace.omittedHistory(duplicate)
                    continue
                }
                if (file.isImage) imageSlots--
                trace.retain(file)
                accepted.add(file)
            }
            return accepted.asReversed()
        }
        val currentFiles = referenceParts(params.question.files, current = true, carried = false)
        val selected = projected.asReversed().map { item ->
            when (item) {
                is ProjectedContextItem.Compaction -> referenceParts(item.carriedFiles, current = false, carried = true)
                is ProjectedContextItem.Round -> referenceParts(item.round.question.files, current = false, carried = false)
            }
        }.asReversed()
        for ((index, item) in projected.withIndex()) {
            val files = selected[index]
            when (item) {
                is ProjectedContextItem.Compaction -> {
                    val (uText, aText) = ContextCompaction.toCompactionMessagePair(item.span, files)
                    if (files.isNotEmpty()) {
                        val (uContent, usedFile) = buildAnthropicUserContent(files, uText, trace, false)
                        if (usedFile) hasFileBlocks = true
                        rawMessages.add(JSONObject().put("role", "user").put("content", uContent))
                    } else {
                        rawMessages.add(JSONObject().put("role", "user").put("content", uText))
                    }
                    rawMessages.add(JSONObject().put("role", "assistant").put("content", aText))
                }
                is ProjectedContextItem.Round -> {
                    val q = item.round.question
                    val r = item.round.reply
                    maybeAddReminder(r.latestReminder)
                    val qText = if (!r.recalledMemory?.blockText.isNullOrBlank()) {
                        if (q.content.isBlank()) r.recalledMemory!!.blockText!! else "${r.recalledMemory!!.blockText}\n\n${q.content}"
                    } else q.content
                    val (uContent, usedFile) = buildAnthropicUserContent(files, qText, trace, false)
                    if (usedFile) hasFileBlocks = true
                    rawMessages.add(JSONObject().put("role", "user").put("content", uContent))
                    val aBlocks = buildAnthropicAssistantBlocks(r, isPrefix = false, includeThinking = false, includeReadLinks = isDeepSeekTarget)
                    if (aBlocks.length() > 0) {
                        rawMessages.add(JSONObject().put("role", "assistant").put("content", aBlocks))
                    } else {
                        rawMessages.add(JSONObject().put("role", "assistant").put("content", r.fullTextContent))
                    }
                }
            }
        }

        maybeAddReminder(params.latestReminder)
        val currentText = if (isDeepSeekTarget) params.question.content else ProviderRequests.currentText(params)
        val (curUserContent, curUsedFile) = if (inlineVision != null) {
            inlineVision.inlineContent(params.protocol, currentText, trace) to false
        } else buildAnthropicUserContent(currentFiles, currentText, trace, true)
        if (curUsedFile) hasFileBlocks = true
        rawMessages.add(JSONObject().put("role", "user").put("content", curUserContent))

        params.prefixReply?.takeIf { it.canContinueReply }?.let { pref ->
            val pBlocks = buildAnthropicAssistantBlocks(pref, isPrefix = true, includeThinking = params.thinkingEnabled, includeReadLinks = isDeepSeekTarget)
            if (pBlocks.length() > 0) {
                rawMessages.add(JSONObject().put("role", "assistant").put("content", pBlocks))
            }
        }

        val msgArray = JSONArray()
        rawMessages.forEach { msgArray.put(it) }
        trace.finish(msgArray)

        val systemText = params.systemPrompt.trim().ifEmpty {
            if (isDeepSeekTarget) NuwaDefaults.DEFAULT_SYSTEM_PROMPT else ""
        }
        val body = JSONObject().apply {
            put("model", params.model)
            put("messages", msgArray)
            put("stream", true)
            if (systemText.isNotEmpty()) put("system", systemText)
            if (isDeepSeekTarget) {
                put("thinking", JSONObject().put("type", if (params.thinkingEnabled) "enabled" else "disabled"))
                val hasDocWithoutSearch = !params.searchEnabled &&
                    params.question.files.any { !it.isImage } &&
                    !Regex("https?://", RegexOption.IGNORE_CASE).containsMatchIn(params.question.content)
                val omitExtended = params.omitExtendedFor1M || hasDocWithoutSearch
                put("safety_check", JSONObject().put("level", if (omitExtended) "low" else "high"))
                if (!omitExtended) {
                    val tools = JSONArray().put(
                        JSONObject().put("type", "deepseek_read_url").put("name", "deepseek_read_url")
                    )
                    if (params.searchEnabled) {
                        tools.put(JSONObject().put("type", "deepseek_web_search").put("name", "deepseek_web_search"))
                    }
                    put("tools", tools)
                    if (params.wantsTitle) put("title", JSONObject().put("enabled", true))
                }
            } else {
                put("max_tokens", 4096)
                if (params.thinkingEnabled) {
                    put("thinking", JSONObject().put("type", "enabled").put("budget_tokens", 2048))
                }
            }
        }

        val req = Request.Builder()
            .url(url)
            .header("Content-Type", "application/json")
            .header("Accept", "text/event-stream")
            .apply {
                ProviderRequests.anthropic(this, params.secret, params.useAccount, !isDeepSeekTarget, hasFileBlocks)
            }
            .post(body.toString().toRequestBody(jsonMediaType))
            .build()

        executeStreamWithPreHeaderRecovery(req, owner) { res ->
            if (!res.isSuccessful) {
                throw classifyHttpError(res.code, res.body?.string().orEmpty(), ApiProtocol.ANTHROPIC)
            }
            val ct = res.header("Content-Type").orEmpty().lowercase()
            if (!ct.contains("text/event-stream")) {
                throw AiStreamException("服务端没有返回流式回复。")
            }
            val stream = res.body?.byteStream() ?: throw AiStreamException("服务端未返回有效流")
            parseAnthropicSse(stream, params.wantsTitle, emit)
        }
    }

    private fun streamFrame(raw: String): JSONObject? {
        if (raw.equals("ping", true) || raw.equals("keep-alive", true)) return null
        try {
            return JSONObject(raw)
        } catch (_: org.json.JSONException) {
            // Never skip a damaged delta then accept a later marker as a complete reply/summary.
            throw AiStreamException("回复中有无法读取的片段，请重试。", kind = AiFailureKind.InterruptedStream)
        }
    }

    internal fun parseAnthropicSse(stream: java.io.InputStream, wantsTitle: Boolean, emit: (StreamEvent) -> Unit) {
        var eventName = ""
        val dataLines = mutableListOf<String>()
        var gotStopReason = false
        var lastStopReason: String? = null

        fun flush() {
            if (dataLines.isEmpty()) {
                if (eventName == "error") throw ProviderRequests.gatewayError("")
                eventName = ""
                return
            }
            val raw = dataLines.joinToString("\n").trim()
            val curEvent = eventName
            dataLines.clear()
            eventName = ""
            val obj = when {
                curEvent == "error" -> try {
                    JSONObject(raw)
                } catch (_: org.json.JSONException) {
                    throw ProviderRequests.gatewayError(raw)
                }
                raw.isEmpty() -> return
                raw == "[DONE]" -> {
                    if (!gotStopReason) emit(StreamEvent.Meta(stopReason = "end_turn"))
                    gotStopReason = true
                    return
                }
                else -> streamFrame(raw) ?: return
            }
            val type = obj.optString("type", curEvent)

            if (curEvent == "error" || type == "error" || obj.has("error")) {
                val errObj = obj.optJSONObject("error")
                val msg = errObj?.optString("message")?.takeIf { it.isNotBlank() }
                    ?: obj.optString("message").takeIf { it.isNotBlank() }
                    ?: "流式生成出错"
                throw AiStreamException(msg)
            }

            when (type) {
                "message_start" -> {
                    obj.optJSONObject("message")?.optJSONObject("usage")?.let { u ->
                        val inp = u.optInt("input_tokens", 0) + u.optInt("cache_creation_input_tokens", 0) + u.optInt("cache_read_input_tokens", 0)
                        val cached = if (u.has("cache_read_input_tokens") && !u.isNull("cache_read_input_tokens")) {
                            u.optInt("cache_read_input_tokens", 0).takeIf { it > 0 || inp > 0 }
                        } else null
                        val out = if (u.has("output_tokens") && !u.isNull("output_tokens")) u.optInt("output_tokens") else null
                        emit(StreamEvent.Usage(inp.takeIf { it > 0 }, out, cached))
                    }
                }
                "content_block_start" -> {
                    val idx = obj.optInt("index", 0)
                    val cb = obj.optJSONObject("content_block") ?: return
                    val block = parseAnthropicContentBlock(cb)
                    if (block != null) {
                        emit(StreamEvent.BlockStart(idx, block))
                    } else if (cb.optString("type") == "tool_use") {
                        emit(StreamEvent.DisablePrefix)
                    }
                }
                "content_block_delta" -> {
                    val idx = obj.optInt("index", 0)
                    val delta = obj.optJSONObject("delta") ?: return
                    when (delta.optString("type")) {
                        "text_delta" -> delta.optString("text", "").takeIf { it.isNotEmpty() }?.let {
                            emit(StreamEvent.TextDelta(idx, it))
                        }
                        "thinking_delta" -> delta.optString("thinking", "").takeIf { it.isNotEmpty() }?.let {
                            emit(StreamEvent.ThinkingDelta(idx, it))
                        }
                        "signature_delta" -> delta.optString("signature", "").takeIf { it.isNotEmpty() }?.let {
                            emit(StreamEvent.SignatureDelta(idx, it))
                        }
                        "citations_delta" -> delta.optJSONObject("citation")?.let { c ->
                            val cUrl = c.optString("url", "").trim()
                            if (cUrl.isNotEmpty()) {
                                emit(
                                    StreamEvent.CitationDelta(
                                        idx,
                                        TextCitation(
                                            url = cUrl,
                                            title = c.optNullable("title"),
                                            citedText = c.optNullable("cited_text"),
                                        )
                                    )
                                )
                            }
                        }
                    }
                }
                "content_block_stop" -> {
                    emit(StreamEvent.BlockStop(obj.optInt("index", 0)))
                }
                "message_delta" -> {
                    obj.optJSONObject("usage")?.let { u ->
                        val inp = u.optInt("input_tokens", 0) + u.optInt("cache_creation_input_tokens", 0) + u.optInt("cache_read_input_tokens", 0)
                        val cached = if (u.has("cache_read_input_tokens") && !u.isNull("cache_read_input_tokens")) {
                            u.optInt("cache_read_input_tokens", 0).takeIf { it > 0 || inp > 0 }
                        } else null
                        val out = if (u.has("output_tokens") && !u.isNull("output_tokens")) u.optInt("output_tokens") else null
                        emit(StreamEvent.Usage(inp.takeIf { it > 0 }, out, cached))
                    }
                    obj.optJSONObject("delta")?.let { d ->
                        val stopReason = d.optNullable("stop_reason")
                        if (stopReason != null) {
                            gotStopReason = true
                            lastStopReason = stopReason
                        }
                        val title = d.optNullable("title")?.takeIf {
                            wantsTitle && (lastStopReason == null || lastStopReason == "end_turn" || lastStopReason == "max_tokens")
                        }
                        if (stopReason != null || title != null) {
                            emit(StreamEvent.Meta(stopReason = stopReason, title = title))
                        }
                    }
                }
                "message_stop" -> {
                    if (!gotStopReason) {
                        gotStopReason = true
                        emit(StreamEvent.Meta(stopReason = "end_turn"))
                    }
                }
            }
        }

        BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { reader ->
            while (true) {
                val line = reader.readLine() ?: break
                if (line.isEmpty()) {
                    flush()
                    continue
                }
                when {
                    line.startsWith("event:") -> eventName = line.removePrefix("event:").trim()
                    line.startsWith("data:") -> {
                        val payload = line.removePrefix("data:").trimStart()
                        if (payload == "[DONE]") {
                            flush()
                            if (!gotStopReason) emit(StreamEvent.Meta(stopReason = "end_turn"))
                            gotStopReason = true
                        } else {
                            dataLines.add(payload)
                        }
                    }
                }
            }
            flush()
        }
        if (!gotStopReason) {
            throw AiStreamException("连接意外中断，未能完整接收回复。", kind = AiFailureKind.InterruptedStream)
        }
    }

    private fun parseAnthropicContentBlock(cb: JSONObject): ReplyBlock? {
        return when (cb.optString("type")) {
            "text" -> {
                val citArr = cb.optJSONArray("citations")
                val cits = if (citArr != null) {
                    List(citArr.length()) { i ->
                        citArr.optJSONObject(i)?.let { c ->
                            val u = c.optString("url", "").trim()
                            if (u.isEmpty()) null else TextCitation(u, c.optNullable("title"), c.optNullable("cited_text"))
                        }
                    }.filterNotNull()
                } else emptyList()
                ReplyBlock.Text(
                    text = cb.optString("text", ""),
                    citations = cits,
                    isTemplate = cb.optBoolean("is_template", false),
                )
            }
            "thinking" -> ReplyBlock.Thinking(
                text = cb.optString("thinking", ""),
                signature = cb.optNullable("signature"),
                startedAtMs = System.currentTimeMillis(),
            )
            "server_tool_use" -> {
                val input = cb.optJSONObject("input")
                val qArr = input?.optJSONArray("queries")
                val queries = if (qArr != null) List(qArr.length()) { qArr.optString(it) }.filter { it.isNotBlank() } else emptyList()
                val singleQuery = input?.optNullable("query")?.let { listOf(it) }.orEmpty()
                ReplyBlock.ServerToolUse(
                    info = ServerToolUseInfo(
                        id = cb.optString("id", UUID.randomUUID().toString()),
                        name = cb.optString("name", "deepseek_web_search"),
                        kind = cb.optString("kind", "search").ifBlank { "search" },
                        action = input?.optString("action", "")?.ifBlank {
                            if (cb.optString("name") == "deepseek_read_url") "read_link" else "search"
                        } ?: "search",
                        queries = if (queries.isNotEmpty()) queries else singleQuery,
                        url = input?.optNullable("url"),
                        pattern = input?.optNullable("pattern"),
                    )
                )
            }
            "web_search_tool_result" -> {
                val toolUseId = cb.optString("tool_use_id", "")
                val kind = cb.optString("kind", "search")
                var errCode: String? = null
                val items = mutableListOf<WebSearchResultItem>()
                val contentVal = cb.opt("content")
                if (contentVal is JSONObject && contentVal.optString("type") == "web_search_tool_result_error") {
                    errCode = contentVal.optString("error_code", "error")
                } else if (contentVal is JSONArray) {
                    for (i in 0 until contentVal.length()) {
                        val entry = contentVal.optJSONObject(i) ?: continue
                        if (entry.optString("type") == "web_search_tool_result_error") {
                            errCode = entry.optString("error_code", "error")
                        } else {
                            val u = entry.optString("url", "").trim()
                            if (u.isNotEmpty()) {
                                items.add(
                                    WebSearchResultItem(
                                        url = u,
                                        title = entry.optString("title", u).ifBlank { u },
                                        snippet = entry.optNullable("snippet") ?: entry.optNullable("content"),
                                        siteName = entry.optNullable("site_name") ?: entry.optNullable("siteName"),
                                        siteIcon = entry.optNullable("site_icon") ?: entry.optNullable("favicon") ?: entry.optNullable("icon"),
                                        pageAge = entry.optNullable("page_age") ?: entry.optNullable("published_at") ?: entry.optNullable("date"),
                                    )
                                )
                            }
                        }
                    }
                }
                ReplyBlock.WebSearchResult(toolUseId = toolUseId, kind = kind, items = items, errorCode = errCode)
            }
            "web_fetch_tool_result" -> {
                val toolUseId = cb.optString("tool_use_id", "")
                val kind = cb.optString("kind", "open_page")
                val sig = cb.optNullable("signature")
                val cObj = cb.optJSONObject("content")
                val info = if (cObj?.optString("type") == "web_fetch_tool_result_error") {
                    WebFetchResultInfo(errorCode = cObj.optString("error_code", "error"))
                } else {
                    val inner = cObj?.optJSONObject("content")
                    val docData = if (kind == "read_link") inner?.optJSONObject("source")?.optNullable("data") else null
                    WebFetchResultInfo(
                        url = cObj?.optNullable("url"),
                        title = inner?.optNullable("title") ?: cObj?.optNullable("title"),
                        publishedAt = cObj?.optNullable("published_at"),
                        documentText = docData,
                    )
                }
                ReplyBlock.WebFetchResult(toolUseId = toolUseId, kind = kind, result = info, signature = sig)
            }
            else -> null
        }
    }

    private fun executeOpenAIStream(
        params: StreamChatParams,
        currentScope: String,
        owner: StreamCall,
        emit: (StreamEvent) -> Unit,
        inlineVision: CharacterVisionImage?,
    ) {
        val url = resolveOpenAIEndpoint(params.baseUrl, "chat/completions")
        val fileStyle = params.openAIFileStyleOverride ?: openAIFileStyleFor(params.baseUrl)
        val allowFileBlocks = !params.openAIForceInlineFallback && fileStyle != OpenAIFileStyle.UNSUPPORTED
        val searchMode = params.openAISearchModeOverride ?: openAISearchModeFor(params.baseUrl, params.model)
        val includeThinking = params.openAIIncludeThinkingOverride ?: shouldIncludeOpenAIThinking(params.baseUrl)

        val projected = ContextCompaction.projectContextItems(params.history, params.compactions) { file ->
            attachmentStore?.localFile(file)?.length()
        }
        val trace = RequestAttachments.Builder(params)
        data class RawTurn(val role: String, val text: String, val files: List<FileAttachment>, val span: CompactionSpan? = null)
        val rawTurns = mutableListOf<RawTurn>()
        for (item in projected) {
            when (item) {
                is ProjectedContextItem.Compaction -> {
                    val (uText, aText) = ContextCompaction.toCompactionMessagePair(item.span, item.carriedFiles)
                    rawTurns.add(RawTurn("user", uText, item.carriedFiles, item.span))
                    rawTurns.add(RawTurn("assistant", aText, emptyList()))
                }
                is ProjectedContextItem.Round -> {
                    val q = item.round.question
                    val r = item.round.reply
                    val qText = if (!r.recalledMemory?.blockText.isNullOrBlank()) {
                        if (q.content.isBlank()) r.recalledMemory!!.blockText!! else "${r.recalledMemory!!.blockText}\n\n${q.content}"
                    } else q.content
                    rawTurns.add(RawTurn("user", qText, q.files))
                    rawTurns.add(RawTurn("assistant", r.fullTextContent, emptyList()))
                }
            }
        }
        val currentIndex = rawTurns.size
        rawTurns.add(RawTurn("user", ProviderRequests.currentText(params), params.question.files))
        params.prefixReply?.takeIf { it.canContinueReply }?.let { pref ->
            if (pref.fullTextContent.isNotEmpty()) {
                rawTurns.add(RawTurn("assistant", pref.fullTextContent, emptyList()))
            }
        }

        // Allocate image & inline text-file budgets current turn first, then reverse history
        // so 400+ images & multi-MB novel files NEVER OOM request JSON construction!
        var totalImgBudget = params.imageCap
        var inlineImgBudget = min(MAX_OPENAI_INLINE_IMAGES, totalImgBudget)
        var inlineTextBudgetChars = MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS
        val isRankAI = AttachmentPolicy.isRankAI(params.protocol, params.baseUrl, params.useAccount)
        var inlineBytes = inlineImageBudgetBytes()
        val builtTurnContents = arrayOfNulls<Any>(rawTurns.size)

        for (idx in rawTurns.indices.reversed()) {
            val turn = rawTurns[idx]
            if (idx == currentIndex && inlineVision != null) {
                builtTurnContents[idx] = inlineVision.inlineContent(params.protocol, turn.text, trace)
                continue
            }
            if (turn.role != "user" || turn.files.isEmpty()) {
                builtTurnContents[idx] = turn.text
                continue
            }
            val current = idx == currentIndex
            val parts = JSONArray()
            val extraText = StringBuilder()
            val included = mutableListOf<FileAttachment>()
            for (f in turn.files) {
                val rejected = !current && f.isImage && f.id in params.rejectedImageIds
                val duplicate = turn.span != null && trace.alreadyRetained(f)
                if (rejected || duplicate || (f.isImage && totalImgBudget <= 0)) {
                    if (!current) trace.omittedHistory(duplicate)
                    continue
                }
                val usableServerId = isServerIdUsable(f.serverId, f.serverIdScope, currentScope, isOpenAI = true)
                val oversizeVision = isRankAI && f.isImage && f.size > AttachmentPolicy.RANKAI_VISION_BYTES
                if (allowFileBlocks && usableServerId && !oversizeVision) {
                    parts.put(trace.bind(makeOpenAIFilePart(f.serverId!!, fileStyle), f, current, reference = true))
                } else if (f.isImage) {
                    val dataUrl = if (inlineImgBudget > 0 && inlineBytes > 0) {
                        attachmentStore?.readImageAsDataUrl(f, minOf(inlineBytes, AttachmentStore.MAX_OPENAI_INLINE_IMAGE_BYTES))
                    } else null
                    if (dataUrl == null) {
                        if (!current) trace.omittedHistory()
                        continue
                    }
                    val block = JSONObject().put("type", "image_url").put("image_url", JSONObject().put("url", dataUrl))
                    parts.put(trace.bind(block, f, current, reference = false))
                    inlineImgBudget--
                    inlineBytes -= ((dataUrl.length - dataUrl.indexOf(',') - 1) / 4) * 3
                } else {
                    val perFileBytes = minOf(AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES, inlineTextBudgetChars.toLong() * 2L)
                    val inlined = if (inlineTextBudgetChars > 0 && (!current ||
                            (attachmentStore?.localFile(f)?.length() ?: Long.MAX_VALUE) <= perFileBytes)) {
                        attachmentStore?.readInlineTextFile(f, maxBytes = perFileBytes)
                    } else null
                    if (inlined == null || (current && inlined.length > inlineTextBudgetChars)) {
                        if (!current) trace.omittedHistory()
                        continue
                    }
                    val clamped = if (inlined.length > inlineTextBudgetChars) {
                        inlined.take(inlineTextBudgetChars) + "\n...[已达单次内联上限]"
                    } else inlined
                    inlineTextBudgetChars = (inlineTextBudgetChars - clamped.length).coerceAtLeast(0)
                    if (extraText.isNotEmpty()) extraText.append("\n\n")
                    extraText.append(clamped)
                    trace.inlineText(f, current)
                }
                included.add(f)
                if (f.isImage) totalImgBudget--
            }
            val bodyText = turn.span?.let { ContextCompaction.toCompactionMessagePair(it, included).first } ?: turn.text
            val combinedText = buildString {
                if (extraText.isNotEmpty()) {
                    append(extraText)
                    if (bodyText.isNotBlank()) append("\n\n")
                }
                append(bodyText)
            }
            if (parts.length() > 0) {
                if (combinedText.isNotBlank()) parts.put(JSONObject().put("type", "text").put("text", combinedText))
                builtTurnContents[idx] = parts
            } else {
                builtTurnContents[idx] = combinedText.ifBlank { "[图片]" }
            }
        }

        val origin = normalizeOrigin(params.baseUrl)
        val msgArray = JSONArray()
        val sys = params.systemPrompt.trim().ifEmpty {
            if (isDeepSeekHost(origin) || isRankAIHost(origin)) NuwaDefaults.DEFAULT_SYSTEM_PROMPT else ""
        }
        if (sys.isNotEmpty()) {
            msgArray.put(JSONObject().put("role", "system").put("content", sys))
        }
        for (idx in rawTurns.indices) {
            msgArray.put(JSONObject().put("role", rawTurns[idx].role).put("content", builtTurnContents[idx] ?: rawTurns[idx].text))
        }

        trace.finish(msgArray)
        val body = JSONObject().apply {
            put("model", params.model)
            put("messages", msgArray)
            put("stream", true)
            if (includeThinking) {
                put("thinking", JSONObject().put("type", if (params.thinkingEnabled) "enabled" else "disabled"))
            }
            if (params.searchEnabled) {
                when (searchMode) {
                    OpenAISearchMode.DEEPSEEK_TOOLS -> {
                        put(
                            "tools",
                            JSONArray()
                                .put(JSONObject().put("type", "deepseek_read_url").put("name", "deepseek_read_url"))
                                .put(JSONObject().put("type", "deepseek_web_search").put("name", "deepseek_web_search"))
                        )
                    }
                    OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS -> {
                        put("web_search_options", JSONObject())
                    }
                    OpenAISearchMode.NONE -> Unit
                }
            }
        }

        val cacheKey = "$url#${params.model}"
        var includeUsage = (usageUnsupportedUntil[cacheKey] ?: 0L) <= System.currentTimeMillis()
        if (includeUsage) body.put("stream_options", JSONObject().put("include_usage", true))
        while (true) {
            val req = Request.Builder()
                .url(url)
                .header("Content-Type", "application/json")
                .header("Accept", "text/event-stream")
                .apply { if (params.secret.isNotBlank()) header("Authorization", "Bearer ${params.secret}") }
                .post(body.toString().toRequestBody(jsonMediaType))
                .build()

            var retryWithoutUsage = false
            executeStreamWithPreHeaderRecovery(req, owner) { res ->
                if (!res.isSuccessful) {
                    val error = res.body?.string().orEmpty()
                    if (includeUsage && ProviderRequests.rejectsUsage(res.code, error)) {
                        retryWithoutUsage = true
                        return@executeStreamWithPreHeaderRecovery
                    }
                    throw classifyHttpError(res.code, error, ApiProtocol.OPENAI)
                }
                val ct = res.header("Content-Type").orEmpty().lowercase()
                if (ct.contains("application/json")) {
                    throw classifyHttpError(res.code, res.body?.string().orEmpty(), ApiProtocol.OPENAI)
                }
                val stream = res.body?.byteStream() ?: throw AiStreamException("服务端未返回有效流")
                parseOpenAISse(stream, emit)
            }
            if (!retryWithoutUsage) return
            includeUsage = false
            body.remove("stream_options")
            usageUnsupportedUntil[cacheKey] = System.currentTimeMillis() + TimeUnit.HOURS.toMillis(6)
        }
    }

    internal fun parseOpenAISse(stream: java.io.InputStream, emit: (StreamEvent) -> Unit) {
        var nextBlockIdx = 0
        var activeThinkingIdx: Int? = null
        var activeTextIdx: Int? = null
        var sawDoneOrFinish = false
        var emittedFinish = false
        var syntheticToolSeq = 0
        val pendingUrlCitations = mutableListOf<WebSearchResultItem>()
        val fallbackSearchResults = mutableListOf<WebSearchResultItem>()
        val fallbackIndexByUrl = HashMap<String, Int>()
        val seenToolUseIds = HashSet<String>()
        val emittedToolResultIds = HashSet<String>()
        var emittedAnyText = false
        val deferredToolBlocks = mutableListOf<ReplyBlock>()
        val dataLines = mutableListOf<String>()

        fun recordFallbackSources(items: List<WebSearchResultItem>) {
            for (item in items) {
                val existingIdx = fallbackIndexByUrl[item.url]
                if (existingIdx != null) {
                    val prev = fallbackSearchResults[existingIdx]
                    fallbackSearchResults[existingIdx] = WebSearchResultItem(
                        url = prev.url,
                        title = if (prev.title == prev.url && item.title.isNotBlank()) item.title else prev.title,
                        snippet = prev.snippet?.takeIf { it.isNotBlank() } ?: item.snippet,
                        siteName = prev.siteName?.takeIf { it.isNotBlank() } ?: item.siteName,
                        siteIcon = prev.siteIcon?.takeIf { it.isNotBlank() } ?: item.siteIcon,
                        pageAge = prev.pageAge?.takeIf { it.isNotBlank() } ?: item.pageAge,
                    )
                } else {
                    fallbackIndexByUrl[item.url] = fallbackSearchResults.size
                    fallbackSearchResults.add(item)
                }
            }
        }

        fun closeThinking() {
            activeThinkingIdx?.let {
                emit(StreamEvent.BlockStop(it))
                activeThinkingIdx = null
            }
        }

        fun closeText() {
            activeTextIdx?.let {
                emit(StreamEvent.BlockStop(it))
                activeTextIdx = null
            }
        }

        fun emitOrDeferToolBlock(block: ReplyBlock) {
            if (emittedAnyText) {
                deferredToolBlocks.add(block)
            } else {
                closeThinking(); closeText()
                val idx = nextBlockIdx++
                emit(StreamEvent.BlockStart(idx, block))
                emit(StreamEvent.BlockStop(idx))
            }
        }

        fun emitToolEventObject(ev: JSONObject, forceComplete: Boolean = false) {
            // Anthropic-style content_block inside server_tool_event
            ev.optJSONObject("content_block")?.let { cb ->
                val block = parseAnthropicContentBlock(cb) ?: return
                when (block) {
                    is ReplyBlock.ServerToolUse -> if (seenToolUseIds.add(block.info.id)) {
                        emitOrDeferToolBlock(block)
                    }
                    is ReplyBlock.WebSearchResult -> if (emittedToolResultIds.add(block.toolUseId)) {
                        emitOrDeferToolBlock(block)
                    }
                    is ReplyBlock.WebFetchResult -> if (emittedToolResultIds.add(block.toolUseId)) {
                        emitOrDeferToolBlock(block)
                    }
                    else -> emitOrDeferToolBlock(block)
                }
                return
            }
            val call = ev.optJSONObject("call") ?: ev
            val callIndex = if (call.has("index") && !call.isNull("index")) {
                call.optInt("index", -1).takeIf { it >= 0 }
            } else null
            val id = call.optString("id", "").trim().ifEmpty {
                if (callIndex != null) "srvtoolu_oai_$callIndex" else "srvtoolu_oai_${syntheticToolSeq++}"
            }
            val name = call.optString("name", "").ifBlank { call.optString("type", "deepseek_web_search") }
            val actionObj = call.optJSONObject("action")
            val rawAction = (actionObj?.optString("action", "")?.ifBlank { actionObj.optString("type", "") }
                ?: call.optString("action", "")).lowercase()
            val isReadUrl = name == "deepseek_read_url" || call.optString("type", "") == "deepseek_read_url" || rawAction == "read_link"
            val validKinds = setOf("search", "deep_search", "image_search", "deep_image_search", "read_link")
            val rawKind = call.optString("kind", "").ifBlank { ev.optString("kind", "") }
            val kind = if (rawKind in validKinds) rawKind else if (isReadUrl) "read_link" else "search"
            val action = when {
                isReadUrl || rawAction == "read_link" -> "read_link"
                rawAction == "open_page" -> "open_page"
                rawAction == "find_in_page" -> "find_in_page"
                else -> "search"
            }
            val queries = mutableListOf<String>()
            (actionObj?.optJSONArray("queries") ?: call.optJSONArray("queries"))?.let { qa ->
                for (i in 0 until qa.length()) qa.optString(i).trim().takeIf { it.isNotEmpty() }?.let { if (it !in queries) queries.add(it) }
            }
            (actionObj?.optNullable("query") ?: call.optNullable("query"))?.let { if (it !in queries) queries.add(it) }
            val actionUrl = actionObj?.optNullable("url") ?: call.optNullable("url")
            val actionPattern = actionObj?.optNullable("pattern") ?: call.optNullable("pattern")
            val evType = ev.optString("type", "").lowercase()
            val effectiveComplete = forceComplete || evType == "call_completed"
            val rawStatus = (call.optString("status", "").ifBlank { ev.optString("status", "") }).lowercase()
            val status = if (rawStatus.isEmpty() && effectiveComplete) "completed" else rawStatus

            if (seenToolUseIds.add(id)) {
                emitOrDeferToolBlock(
                    ReplyBlock.ServerToolUse(
                        info = ServerToolUseInfo(
                            id = id,
                            name = if (isReadUrl) "deepseek_read_url" else "deepseek_web_search",
                            kind = kind,
                            action = action,
                            queries = queries,
                            url = actionUrl,
                            pattern = actionPattern,
                        )
                    )
                )
            }

            if (action == "search") {
                val searchKind = if (kind == "read_link") "search" else kind
                val sourcesArr = call.optJSONArray("sources")
                    ?: call.optJSONArray("results")
                    ?: ev.optJSONArray("sources")
                    ?: ev.optJSONArray("results")
                if (status == "failed") {
                    if (emittedToolResultIds.add(id)) {
                        emitOrDeferToolBlock(ReplyBlock.WebSearchResult(toolUseId = id, kind = searchKind, items = emptyList(), errorCode = "unavailable"))
                    }
                } else if (sourcesArr != null || status == "completed") {
                    val items = sourcesArr?.let { parseSearchItemsArray(it) }.orEmpty()
                    if ((items.isNotEmpty() || status == "completed") && emittedToolResultIds.add(id)) {
                        emitOrDeferToolBlock(ReplyBlock.WebSearchResult(toolUseId = id, kind = searchKind, items = items))
                    }
                }
            } else {
                val resObj = call.optJSONObject("result") ?: ev.optJSONObject("result")
                if ((status == "completed" || status == "failed" || resObj != null) && emittedToolResultIds.add(id)) {
                    val fetchKind = if (kind == "read_link") "read_link" else "deep_search"
                    val errCode = resObj?.optNullable("error_code") ?: if (status == "failed") "unavailable" else null
                    val info = if (errCode != null) {
                        WebFetchResultInfo(errorCode = errCode)
                    } else {
                        WebFetchResultInfo(
                            url = resObj?.optNullable("url") ?: actionUrl,
                            title = resObj?.optNullable("title"),
                            publishedAt = resObj?.optNullable("published_at"),
                        )
                    }
                    emitOrDeferToolBlock(ReplyBlock.WebFetchResult(toolUseId = id, kind = fetchKind, result = info))
                }
            }
        }

        fun flush() {
            if (dataLines.isEmpty()) return
            val raw = dataLines.joinToString("\n").trim()
            dataLines.clear()
            if (raw.isEmpty()) return
            if (raw == "[DONE]") {
                sawDoneOrFinish = true
                return
            }
            val obj = streamFrame(raw) ?: return
            obj.optJSONObject("error")?.let { err ->
                throw AiStreamException(err.optString("message", "流式接口返回错误"))
            }
            obj.optJSONObject("usage")?.let { u ->
                emit(ProviderRequests.openAIUsage(u))
            }
            obj.optJSONObject("server_tool_event")?.let {
                emitToolEventObject(it, forceComplete = it.optString("type").equals("call_completed", ignoreCase = true))
            }
            // Accumulate top-level search_results / citations across all chunks (synthesized at stream end if no tool results)
            obj.optJSONArray("search_results")?.let { recordFallbackSources(parseSearchItemsArray(it)) }
            obj.optJSONArray("citations")?.let { recordFallbackSources(parseSearchItemsArray(it)) }

            val choice = obj.optJSONArray("choices")?.optJSONObject(0) ?: return
            choice.optJSONObject("server_tool_event")?.let {
                emitToolEventObject(it, forceComplete = it.optString("type").equals("call_completed", ignoreCase = true))
            }
            val delta = choice.optJSONObject("delta")
            if (delta != null) {
                delta.optJSONArray("server_tool_calls")?.let { arr ->
                    for (i in 0 until arr.length()) arr.optJSONObject(i)?.let { emitToolEventObject(it, forceComplete = true) }
                }
                val reasoning = delta.optNullable("reasoning_content") ?: delta.optNullable("reasoning")
                if (!reasoning.isNullOrEmpty()) {
                    closeText()
                    if (activeThinkingIdx == null) {
                        activeThinkingIdx = nextBlockIdx++
                        emit(StreamEvent.BlockStart(activeThinkingIdx!!, ReplyBlock.Thinking(startedAtMs = System.currentTimeMillis())))
                    }
                    emit(StreamEvent.ThinkingDelta(activeThinkingIdx!!, reasoning))
                }
                val content = delta.optNullable("content")
                if (!content.isNullOrEmpty()) {
                    emittedAnyText = true
                    closeThinking()
                    if (activeTextIdx == null) {
                        activeTextIdx = nextBlockIdx++
                        emit(StreamEvent.BlockStart(activeTextIdx!!, ReplyBlock.Text()))
                    }
                    emit(StreamEvent.TextDelta(activeTextIdx!!, content))
                }
                delta.optJSONArray("annotations")?.let { anns ->
                    for (i in 0 until anns.length()) {
                        val item = anns.optJSONObject(i) ?: continue
                        val cit = item.optJSONObject("url_citation") ?: item
                        val cUrl = cit.optString("url", "").trim()
                        if (cUrl.isNotEmpty()) {
                            val title = cit.optNullable("title")
                            if (activeTextIdx == null) {
                                activeTextIdx = nextBlockIdx++
                                emit(StreamEvent.BlockStart(activeTextIdx!!, ReplyBlock.Text()))
                            }
                            emit(StreamEvent.CitationDelta(activeTextIdx!!, TextCitation(url = cUrl, title = title)))
                            pendingUrlCitations.add(WebSearchResultItem(url = cUrl, title = title ?: cUrl))
                        }
                    }
                }
            }
            val finish = choice.optNullable("finish_reason")
            if (finish != null) {
                sawDoneOrFinish = true
                emittedFinish = true
                val mapped = when (finish) {
                    "length" -> "max_tokens"
                    "content_filter" -> "refusal"
                    "stop", "end_turn" -> "end_turn"
                    "tool_calls", "function_call" -> "tool_use"
                    else -> finish
                }
                emit(StreamEvent.Meta(stopReason = mapped))
            }
        }

        BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { reader ->
            while (true) {
                val line = reader.readLine() ?: break
                if (line.isEmpty()) {
                    flush()
                    continue
                }
                if (line.startsWith("data:")) {
                    val payload = line.removePrefix("data:").trimStart()
                    if (payload == "[DONE]") {
                        flush()
                        sawDoneOrFinish = true
                    } else {
                        dataLines.add(payload)
                    }
                }
            }
            flush()
        }
        closeThinking()
        closeText()
        if (emittedToolResultIds.isEmpty()) {
            if (fallbackSearchResults.isEmpty() && pendingUrlCitations.isNotEmpty()) {
                recordFallbackSources(pendingUrlCitations)
            }
            if (fallbackSearchResults.isNotEmpty()) {
                val tid = "srvtoolu_oai_synth_${syntheticToolSeq++}"
                deferredToolBlocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "search", "search")))
                deferredToolBlocks.add(ReplyBlock.WebSearchResult(toolUseId = tid, kind = "search", items = fallbackSearchResults.toList()))
            }
        }
        if (deferredToolBlocks.isNotEmpty()) {
            emit(StreamEvent.PrependToolBlocks(deferredToolBlocks.toList()))
        }
        if (!sawDoneOrFinish) {
            throw AiStreamException("连接意外中断，未能完整接收回复。", kind = AiFailureKind.InterruptedStream)
        }
        if (!emittedFinish) emit(StreamEvent.Meta(stopReason = "end_turn"))
    }

    private fun executeGeminiStream(
        params: StreamChatParams,
        owner: StreamCall,
        emit: (StreamEvent) -> Unit,
        inlineVision: CharacterVisionImage?,
    ) {
        val url = resolveGeminiStreamUrl(params.baseUrl, params.model)
        var includeThinking = params.thinkingEnabled
        var includeSearch = params.searchEnabled

        for (attempt in 0 until 3) {
            val body = buildGeminiRequestBody(params, includeThinking, includeSearch, inlineVision)
            val req = Request.Builder()
                .url(url)
                .header("Content-Type", "application/json")
                .header("Accept", "text/event-stream")
                .header("x-goog-api-key", params.secret)
                .post(body.toString().toRequestBody(jsonMediaType))
                .build()

            var shouldContinueAttempt = false
            executeStreamWithPreHeaderRecovery(req, owner) { res ->
                if (!res.isSuccessful) {
                    val raw = res.body?.string().orEmpty()
                    if (attempt < 2) {
                        if (includeThinking && (res.code == 400 || res.code == 422) &&
                            Regex("thinkingConfig|includeThoughts|thinking_config|include_thoughts|thinking is not supported|thought summaries", RegexOption.IGNORE_CASE).containsMatchIn(raw)
                        ) {
                            includeThinking = false
                            shouldContinueAttempt = true
                            return@executeStreamWithPreHeaderRecovery
                        }
                        if (includeSearch && (
                                ((res.code == 400 || res.code == 422) &&
                                    Regex("google_search|googleSearch|search grounding|grounding is not supported|tools.*not supported", RegexOption.IGNORE_CASE).containsMatchIn(raw)) ||
                                    (res.code == 429 && Regex("exceeded your current quota|RESOURCE_EXHAUSTED", RegexOption.IGNORE_CASE).containsMatchIn(raw))
                                )
                        ) {
                            includeSearch = false
                            shouldContinueAttempt = true
                            return@executeStreamWithPreHeaderRecovery
                        }
                    }
                    throw classifyHttpError(res.code, raw, ApiProtocol.GEMINI)
                }
                val stream = res.body?.byteStream() ?: throw AiStreamException("服务端未返回有效流")
                parseGeminiSse(stream, emit)
            }
            if (!shouldContinueAttempt) return
        }
    }

    private fun buildGeminiRequestBody(
        params: StreamChatParams,
        includeThinking: Boolean,
        includeSearch: Boolean,
        inlineVision: CharacterVisionImage?,
    ): JSONObject {
        val projected = ContextCompaction.projectContextItems(params.history, params.compactions) { file ->
            attachmentStore?.localFile(file)?.length()
        }
        val trace = RequestAttachments.Builder(params)
        data class GTurn(val role: String, val text: String, val files: List<FileAttachment>, val span: CompactionSpan? = null)
        val rawTurns = mutableListOf<GTurn>()
        for (item in projected) {
            when (item) {
                is ProjectedContextItem.Compaction -> {
                    val (u, a) = ContextCompaction.toCompactionMessagePair(item.span, item.carriedFiles)
                    rawTurns.add(GTurn("user", u, item.carriedFiles, item.span))
                    rawTurns.add(GTurn("model", a, emptyList()))
                }
                is ProjectedContextItem.Round -> {
                    val q = item.round.question
                    val r = item.round.reply
                    val qText = if (!r.recalledMemory?.blockText.isNullOrBlank()) {
                        if (q.content.isBlank()) r.recalledMemory!!.blockText!! else "${r.recalledMemory!!.blockText}\n\n${q.content}"
                    } else q.content
                    rawTurns.add(GTurn("user", qText, q.files))
                    rawTurns.add(GTurn("model", r.fullTextContent, emptyList()))
                }
            }
        }
        val currentIndex = rawTurns.size
        rawTurns.add(GTurn("user", ProviderRequests.currentText(params), params.question.files))
        params.prefixReply?.takeIf { it.canContinueReply }?.let { pref ->
            if (pref.fullTextContent.isNotEmpty()) rawTurns.add(GTurn("model", pref.fullTextContent, emptyList()))
        }

        var remImgs = min(MAX_OPENAI_INLINE_IMAGES, params.imageCap)
        var remBytes = AttachmentStore.MAX_GEMINI_INLINE_FILE_BYTES
        var remText = MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS
        val partsByTurn = arrayOfNulls<JSONArray>(rawTurns.size)
        for (idx in rawTurns.indices.reversed()) {
            val t = rawTurns[idx]
            if (idx == currentIndex && inlineVision != null) {
                partsByTurn[idx] = inlineVision.inlineContent(params.protocol, t.text, trace)
                continue
            }
            val arr = JSONArray()
            val extra = StringBuilder()
            val current = idx == currentIndex
            val included = mutableListOf<FileAttachment>()
            for (f in t.files) {
                val m = f.mimeType.lowercase()
                val binary = f.isImage || m == "application/pdf" || m.startsWith("audio/") || m.startsWith("video/")
                val length = attachmentStore?.localFile(f)?.length() ?: 0L
                val duplicate = t.span != null && trace.alreadyRetained(f)
                if (length <= 0L || duplicate ||
                    (f.isImage && (remImgs <= 0 || (!current && f.id in params.rejectedImageIds)))) {
                    if (!current) trace.omittedHistory(duplicate)
                    continue
                }
                if (binary) {
                    val pair = if (length <= remBytes) attachmentStore?.readRawBase64(f, remBytes) else null
                    if (pair == null) {
                        if (!current) trace.omittedHistory()
                        continue
                    }
                    val block = JSONObject().put("inlineData", JSONObject().put("mimeType", pair.first).put("data", pair.second))
                    arr.put(trace.bind(block, f, current, reference = false))
                    remBytes -= length.toInt()
                    if (f.isImage) remImgs--
                } else {
                    val inline = if (remText > 0 && (!current || length <= AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES))
                        attachmentStore?.readInlineTextFile(f) else null
                    if (inline == null || inline.length > remText) {
                        if (!current) trace.omittedHistory()
                        continue
                    }
                    if (extra.isNotEmpty()) extra.append("\n\n")
                    extra.append(inline)
                    remText -= inline.length
                    trace.inlineText(f, current)
                }
                included.add(f)
            }
            val bodyText = t.span?.let { ContextCompaction.toCompactionMessagePair(it, included).first } ?: t.text
            val combined = buildString {
                if (extra.isNotEmpty()) {
                    append(extra)
                    if (bodyText.isNotBlank()) append("\n\n")
                }
                append(bodyText)
            }
            if (combined.isNotBlank()) arr.put(JSONObject().put("text", combined))
            if (arr.length() == 0) arr.put(JSONObject().put("text", " "))
            partsByTurn[idx] = arr
        }

        // Merge adjacent same-role turns (Gemini rejects consecutive identical roles)
        val contents = JSONArray()
        var lastRole: String? = null
        var lastParts: JSONArray? = null
        for (idx in rawTurns.indices) {
            val role = rawTurns[idx].role
            val p = partsByTurn[idx] ?: continue
            if (role == lastRole && lastParts != null) {
                for (i in 0 until p.length()) lastParts.put(p.get(i))
            } else {
                val nextParts = JSONArray()
                for (i in 0 until p.length()) nextParts.put(p.get(i))
                contents.put(JSONObject().put("role", role).put("parts", nextParts))
                lastRole = role
                lastParts = nextParts
            }
        }

        trace.finish(contents, key = "parts")
        return JSONObject().apply {
            val sys = params.systemPrompt.trim()
            if (sys.isNotEmpty()) {
                put("systemInstruction", JSONObject().put("parts", JSONArray().put(JSONObject().put("text", sys))))
            }
            put("contents", contents)
            if (includeThinking) {
                put("generationConfig", JSONObject().put("thinkingConfig", JSONObject().put("includeThoughts", true)))
            }
            if (includeSearch) {
                put("tools", JSONArray().put(JSONObject().put("google_search", JSONObject())))
            }
        }
    }

    internal fun parseGeminiSse(stream: java.io.InputStream, emit: (StreamEvent) -> Unit) {
        var finished = false
        var nextBlockIdx = 0
        var activeThinkingIdx: Int? = null
        var activeTextIdx: Int? = null
        val queries = LinkedHashSet<String>()
        val results = LinkedHashMap<String, WebSearchResultItem>()
        val dataLines = mutableListOf<String>()

        fun closeThinking() {
            activeThinkingIdx?.let { emit(StreamEvent.BlockStop(it)); activeThinkingIdx = null }
        }
        fun closeText() {
            activeTextIdx?.let { emit(StreamEvent.BlockStop(it)); activeTextIdx = null }
        }

        fun flush() {
            if (dataLines.isEmpty()) return
            val raw = dataLines.joinToString("\n").trim()
            dataLines.clear()
            if (raw.isEmpty() || raw == "[DONE]") return
            val obj = streamFrame(raw) ?: return
            obj.optJSONObject("error")?.let { err ->
                throw AiStreamException(err.optString("message", "Gemini 流式返回错误"))
            }
            obj.optJSONObject("usageMetadata")?.let { u ->
                val inp = u.optInt("promptTokenCount", 0).takeIf { it > 0 }
                val cached = u.optInt("cachedContentTokenCount", 0).takeIf { it > 0 }
                val out = (u.optInt("candidatesTokenCount", 0) + u.optInt("thoughtsTokenCount", 0)).takeIf { it > 0 }
                emit(StreamEvent.Usage(inp, out, cached))
            }
            val blockReason = obj.optJSONObject("promptFeedback")?.optNullable("blockReason")
            if (blockReason != null) {
                finished = true
                emit(StreamEvent.Meta(stopReason = "refusal"))
                return
            }
            val cand = obj.optJSONArray("candidates")?.optJSONObject(0) ?: return
            cand.optJSONObject("groundingMetadata")?.let { gm ->
                gm.optJSONArray("webSearchQueries")?.let { qa ->
                    for (i in 0 until qa.length()) qa.optString(i).trim().takeIf { it.isNotEmpty() }?.let { queries.add(it) }
                }
                gm.optJSONArray("groundingChunks")?.let { ca ->
                    for (i in 0 until ca.length()) {
                        val web = ca.optJSONObject(i)?.optJSONObject("web") ?: continue
                        val u = web.optString("uri", "").trim()
                        if (u.isNotEmpty()) {
                            results.putIfAbsent(u, WebSearchResultItem(url = u, title = web.optString("title", u).ifBlank { u }))
                        }
                    }
                }
            }
            cand.optJSONObject("content")?.optJSONArray("parts")?.let { parts ->
                for (i in 0 until parts.length()) {
                    val p = parts.optJSONObject(i) ?: continue
                    val text = p.optString("text", "")
                    if (text.isEmpty()) continue
                    if (p.optBoolean("thought", false)) {
                        closeText()
                        if (activeThinkingIdx == null) {
                            activeThinkingIdx = nextBlockIdx++
                            emit(StreamEvent.BlockStart(activeThinkingIdx!!, ReplyBlock.Thinking(startedAtMs = System.currentTimeMillis())))
                        }
                        emit(StreamEvent.ThinkingDelta(activeThinkingIdx!!, text))
                    } else {
                        closeThinking()
                        if (activeTextIdx == null) {
                            activeTextIdx = nextBlockIdx++
                            emit(StreamEvent.BlockStart(activeTextIdx!!, ReplyBlock.Text()))
                        }
                        emit(StreamEvent.TextDelta(activeTextIdx!!, text))
                    }
                }
            }
            val fin = cand.optNullable("finishReason")
            if (fin != null) {
                finished = true
                val mapped = when (fin) {
                    "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY" -> "refusal"
                    "MAX_TOKENS" -> "max_tokens"
                    "STOP" -> "end_turn"
                    else -> throw AiStreamException("模型未能正常完成回复", kind = AiFailureKind.InterruptedStream)
                }
                emit(StreamEvent.Meta(stopReason = mapped))
            }
        }

        BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { reader ->
            while (true) {
                val line = reader.readLine() ?: break
                if (line.isEmpty()) { flush(); continue }
                if (line.startsWith("data:")) dataLines.add(line.removePrefix("data:").trimStart())
            }
            flush()
        }
        closeThinking(); closeText()
        if (!finished) throw AiStreamException("连接意外中断，未能完整接收回复。", kind = AiFailureKind.InterruptedStream)
        if (queries.isNotEmpty() || results.isNotEmpty()) {
            val tid = "srvtoolu_gemini_search_0"
            emit(
                StreamEvent.PrependToolBlocks(
                    listOf(
                        ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "search", "search", queries.toList())),
                        ReplyBlock.WebSearchResult(toolUseId = tid, kind = "search", items = results.values.toList()),
                    )
                )
            )
        }
    }

    suspend fun fetchBalance(settings: AppSettings): AccountBalance? = withContext(Dispatchers.IO) {
        if (!settings.hasActiveCredential) return@withContext null
        if (settings.isUsingRankAIFree && !settings.hasPersonalRankAIKey) return@withContext null
        if (!settings.isUsingDeepSeekAccount && !settings.isUsingRankAIFree && settings.apiProtocol == ApiProtocol.GEMINI) {
            return@withContext null
        }
        val secret = settings.effectiveSecret
        if (secret.isBlank()) return@withContext null
        val origin = normalizeOrigin(settings.effectiveBaseUrl)
        val preferCny = settings.locale == AppLocale.ZH_CN

        fun getJson(url: String, useDshHeader: Boolean): JSONObject? {
            val req = Request.Builder()
                .url(url)
                .header("Accept", "application/json")
                .apply {
                    if (useDshHeader) header("x-dsh-auth-token", secret) else header("Authorization", "Bearer $secret")
                }
                .get()
                .build()
            return runCatching {
                quickClient.newCall(req).execute().use { res ->
                    if (!res.isSuccessful) return@use null
                    JSONObject(res.body?.string().orEmpty())
                }
            }.getOrNull()
        }

        if (settings.isUsingDeepSeekAccount) {
            return@withContext getJson("${NuwaDefaults.DEEPSEEK_ORIGIN}/user/balance", true)?.let { parseDeepSeekBalance(it, preferCny) }
        }
        if (isRankAIHost(origin)) {
            val json = getJson("$origin/v1/user/balance", false) ?: getJson("$origin/user/balance", false)
            return@withContext json?.let { parseDeepSeekBalance(it, preferCny) }
        }
        // Generic DeepSeek-format balance endpoints
        (getJson("$origin/user/balance", false) ?: getJson("$origin/v1/user/balance", false))?.let { json ->
            parseDeepSeekBalance(json, preferCny)?.let { return@withContext it }
        }
        val low = origin.lowercase()
        if (low.contains("openrouter.ai")) {
            getJson("$origin/api/v1/credits", false)?.let { root ->
                val d = root.optJSONObject("data") ?: root
                if (d.has("total_credits")) {
                    val remain = (d.optDouble("total_credits", 0.0) - d.optDouble("total_usage", 0.0)).coerceAtLeast(0.0)
                    return@withContext AccountBalance("USD", remain.toString(), formatCurrency("USD", remain), remain > 0.0)
                }
            }
        }
        if (low.contains("siliconflow")) {
            getJson("$origin/v1/user/info", false)?.let { root ->
                val d = root.optJSONObject("data") ?: root
                val bal = d.optString("totalBalance", "").toDoubleOrNull()
                if (bal != null) {
                    return@withContext AccountBalance("CNY", bal.toString(), formatCurrency("CNY", bal), bal > 0.0)
                }
            }
        }
        // Legacy OpenAI / OneAPI billing
        getJson("$origin/v1/dashboard/billing/subscription", false)?.let { sub ->
            val limit = sub.optDouble("hard_limit_usd", -1.0)
            if (limit > 0.0 && limit < 10_000_000.0) {
                val df = SimpleDateFormat("yyyy-MM-dd", Locale.US)
                val now = System.currentTimeMillis()
                val startStr = df.format(Date(now - 99L * 86_400_000L))
                val endStr = df.format(Date(now + 86_400_000L))
                val usedUsd = (getJson("$origin/v1/dashboard/billing/usage?start_date=$startStr&end_date=$endStr", false)
                    ?.optDouble("total_usage", 0.0) ?: 0.0) / 100.0
                val remain = (limit - usedUsd).coerceAtLeast(0.0)
                return@withContext AccountBalance("USD", remain.toString(), formatCurrency("USD", remain), remain > 0.0)
            }
        }
        null
    }

    private fun parseDeepSeekBalance(o: JSONObject, preferCny: Boolean): AccountBalance? {
        val infos = o.optJSONArray("balance_infos") ?: return null
        if (infos.length() == 0) return null
        val list = List(infos.length()) { infos.optJSONObject(it) }.filterNotNull()
        val preferredCur = if (preferCny) "CNY" else "USD"
        val picked = list.firstOrNull { it.optString("currency").equals(preferredCur, true) && (it.optString("total_balance").toDoubleOrNull() ?: 0.0) > 0.0 }
            ?: list.firstOrNull { (it.optString("total_balance").toDoubleOrNull() ?: 0.0) > 0.0 }
            ?: list.firstOrNull { it.optString("currency").equals(preferredCur, true) }
            ?: list.first()

        val cur = picked.optString("currency", "CNY")
        val totalStr = picked.optString("total_balance", "0")
        val totalVal = totalStr.toDoubleOrNull() ?: 0.0
        val lotsArr = o.optJSONArray("granted_lots") ?: JSONArray()
        val lots = List(lotsArr.length()) { i ->
            lotsArr.optJSONObject(i)?.let { lo ->
                GrantedCreditLot(
                    id = lo.optString("id", "$i"),
                    remainingBalance = lo.opt("remaining_balance")?.toString() ?: lo.opt("remaining_credits")?.toString() ?: "0",
                    expiresAt = lo.optNullable("expires_at"),
                    channelScope = lo.optString("channel_scope", ""),
                )
            }
        }.filterNotNull()
        return AccountBalance(
            currency = cur,
            totalBalance = totalStr,
            formatted = formatCurrency(cur, totalVal),
            isAvailable = o.optBoolean("is_available", totalVal > 0.0),
            grantedBalance = picked.optNullable("granted_balance"),
            toppedUpBalance = picked.optNullable("topped_up_balance"),
            grantedLots = lots,
            dailyQuotaMode = o.optNullable("app_daily_quota_mode"),
            unlimited = if (o.has("unlimited") && !o.isNull("unlimited")) o.optBoolean("unlimited") else null,
        )
    }

    private fun buildAnthropicUserContent(
        files: List<FileAttachment>, text: String, trace: RequestAttachments.Builder, current: Boolean,
    ): Pair<Any, Boolean> {
        val blocks = JSONArray()
        for (f in files) {
            val block = JSONObject()
                .put("type", if (f.isImage) "image" else "document")
                .put("source", JSONObject().put("type", "file").put("file_id", f.serverId))
            blocks.put(trace.bind(block, f, current, reference = true))
        }
        if (blocks.length() == 0) return text.ifBlank { "[附件未发送]" } to false
        if (text.isNotBlank()) {
            blocks.put(JSONObject().put("type", "text").put("text", text))
        }
        return blocks to true
    }

    internal fun buildAnthropicAssistantBlocks(
        reply: ChatMessage,
        isPrefix: Boolean,
        includeThinking: Boolean,
        includeReadLinks: Boolean,
    ): JSONArray {
        val out = JSONArray()
        val fetchById = reply.blocks.filterIsInstance<ReplyBlock.WebFetchResult>().associateBy { it.toolUseId }
        val textBuf = StringBuilder()
        var emittedPriorText = false

        fun flushText() {
            if (textBuf.isNotEmpty()) {
                out.put(JSONObject().put("type", "text").put("text", textBuf.toString()))
                textBuf.clear()
                emittedPriorText = true
            }
        }

        for (b in reply.blocks) {
            when (b) {
                is ReplyBlock.Text -> {
                    if (b.isTemplate) continue
                    if (textBuf.isEmpty() && emittedPriorText && b.text.isNotEmpty()) {
                        textBuf.append("\n\n")
                    }
                    textBuf.append(b.text)
                }
                is ReplyBlock.Thinking -> {
                    if (isPrefix && b.text.isBlank()) continue
                    flushText()
                    if (isPrefix && includeThinking) {
                        out.put(
                            JSONObject()
                                .put("type", "thinking")
                                .put("thinking", b.text)
                                .put("signature", b.signature ?: "")
                        )
                    }
                }
                is ReplyBlock.ServerToolUse -> {
                    flushText()
                    if (includeReadLinks && b.info.kind == "read_link") {
                        val res = fetchById[b.info.id] ?: continue
                        if (res.result.errorCode == null && res.signature.isNullOrBlank()) continue
                        out.put(
                            JSONObject()
                                .put("type", "server_tool_use")
                                .put("id", b.info.id)
                                .put("name", b.info.name)
                                .put("kind", "read_link")
                                .put("input", JSONObject().apply {
                                    put("action", "read_link")
                                    if (b.info.url != null) put("url", b.info.url)
                                })
                        )
                        val resultObj = JSONObject()
                            .put("type", "web_fetch_tool_result")
                            .put("tool_use_id", b.info.id)
                            .put("kind", "read_link")
                        if (res.signature != null) resultObj.put("signature", res.signature)
                        if (res.result.errorCode != null) {
                            resultObj.put("content", JSONObject().put("type", "web_fetch_tool_result_error").put("error_code", res.result.errorCode))
                        } else {
                            resultObj.put(
                                "content",
                                JSONObject()
                                    .put("type", "web_fetch_result")
                                    .put("url", res.result.url ?: b.info.url ?: "")
                                    .put("published_at", res.result.publishedAt ?: JSONObject.NULL)
                                    .put(
                                        "content",
                                        JSONObject()
                                            .put("type", "document")
                                            .put("title", res.result.title ?: JSONObject.NULL)
                                            .put(
                                                "source",
                                                JSONObject()
                                                    .put("type", "text")
                                                    .put("media_type", "text/plain")
                                                    .put("data", res.result.documentText ?: "")
                                            )
                                    )
                            )
                        }
                        out.put(resultObj)
                    }
                }
                is ReplyBlock.WebSearchResult,
                is ReplyBlock.WebFetchResult -> {
                    flushText()
                }
            }
        }
        flushText()
        if (out.length() == 0 && reply.content.isNotEmpty()) {
            out.put(JSONObject().put("type", "text").put("text", reply.content))
        }
        return out
    }

    private fun makeOpenAIFilePart(fileId: String, style: OpenAIFileStyle): JSONObject =
        if (style == OpenAIFileStyle.OPENAI_NESTED) {
            JSONObject().put("type", "file").put("file", JSONObject().put("file_id", fileId))
        } else {
            JSONObject().put("type", "file").put("file_id", fileId)
        }

    private fun parseSearchItemsArray(arr: JSONArray): List<WebSearchResultItem> {
        val out = mutableListOf<WebSearchResultItem>()
        for (i in 0 until arr.length()) {
            val raw = arr.opt(i) ?: continue
            if (raw is String && raw.startsWith("http")) {
                out.add(WebSearchResultItem(url = raw, title = raw))
            } else if (raw is JSONObject) {
                val u = raw.optString("url", "").trim()
                if (u.isNotEmpty()) {
                    out.add(
                        WebSearchResultItem(
                            url = u,
                            title = raw.optString("title", u).ifBlank { u },
                            snippet = raw.optNullable("snippet") ?: raw.optNullable("content"),
                            siteName = raw.optNullable("site_name") ?: raw.optNullable("siteName"),
                            siteIcon = raw.optNullable("site_icon") ?: raw.optNullable("favicon") ?: raw.optNullable("icon"),
                            pageAge = raw.optNullable("page_age") ?: raw.optNullable("published_at") ?: raw.optNullable("date"),
                        )
                    )
                }
            }
        }
        return out
    }

    private fun classifyHttpError(status: Int, rawBody: String, protocol: ApiProtocol): AiStreamException {
        val rawMsg = extractRawErrorMessage(rawBody)
        if (Regex("""user input too long.*exceeds max 32768 tokens""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
            return AiStreamException(rawMsg, status, AiFailureKind.Input32kLimit)
        }
        Regex("""Too many images:\s*max\s+(\d+)\s+images""", RegexOption.IGNORE_CASE).find(rawMsg)?.let { m ->
            val cap = m.groupValues[1].toIntOrNull()
            if (cap != null && cap >= 0) return AiStreamException(rawMsg, status, AiFailureKind.TooManyImages(cap))
        }
        if (status == 400) {
            Regex("""messages\.(\d+)\.content\.(\d+):.*(?:unsupported image|invalid image|image is too large|too large to process)""", RegexOption.IGNORE_CASE)
                .find(rawMsg)?.let { m ->
                    val mi = m.groupValues[1].toIntOrNull()
                    val bi = m.groupValues[2].toIntOrNull()
                    if (mi != null && bi != null) {
                        return AiStreamException(rawMsg, status, AiFailureKind.UnsupportedImage(mi, bi))
                    }
                }
        }
        if (status == 400 || status == 422) {
            if (Regex("""file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id""", RegexOption.IGNORE_CASE)
                    .containsMatchIn(rawMsg)
            ) {
                val ids = Regex("""file-(?:api|rk)-[\w-]+|\bfile-[a-zA-Z0-9_-]{12,}\b""")
                    .findAll(rawMsg).map { it.value }.toSet()
                return AiStreamException(rawMsg, status, AiFailureKind.InvalidatedFiles(ids))
            }
            if (protocol == ApiProtocol.OPENAI) {
                if (Regex("""web_search_options|deepseek_web_search|deepseek_read_url|unknown.*tool|tools.*not supported""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
                    return AiStreamException(rawMsg, status, AiFailureKind.OpenAISearchRejected)
                }
                if (Regex("""unknown.*thinking|unrecognized.*thinking|thinking.*not supported""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
                    return AiStreamException(rawMsg, status, AiFailureKind.OpenAIThinkingRejected)
                }
                if (Regex("""type.*file.*not supported|invalid.*file_id|file_id.*required""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg)) {
                    return AiStreamException(rawMsg, status, AiFailureKind.OpenAIFileBlockRejected)
                }
            }
        }

        val friendly = when {
            status == 401 -> "API Key 无效或已过期，请检查后重试"
            status == 402 -> "账户余额不足，请充值后重试"
            status == 413 -> "文件体积超过服务端限制（HTTP 413），请压缩或精简后重试"
            status == 429 -> "请求过于频繁（HTTP 429），请稍后再试"
            status >= 500 -> "服务器繁忙（HTTP $status），请稍后再试"
            Regex("""User file count limit exceeded.*?limit (\d+)""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg) -> {
                val lim = Regex("""limit (\d+)""", RegexOption.IGNORE_CASE).find(rawMsg)?.groupValues?.get(1) ?: ""
                "服务端文件数量已达上限（最多 $lim 个），请清理旧文件后重试"
            }
            Regex("""User storage quota exceeded.*?limit ([\d.]+) GB""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg) -> {
                val lim = Regex("""limit ([\d.]+) GB""", RegexOption.IGNORE_CASE).find(rawMsg)?.groupValues?.get(1) ?: ""
                "服务端文件存储空间已满（上限 $lim GB）"
            }
            Regex("""You have uploaded an (?:unsupported|invalid) (?:file|image)|The image is too large to process|password-protected|Failed to recognize the file""", RegexOption.IGNORE_CASE).containsMatchIn(rawMsg) -> {
                "文件格式不受支持或无法解析（可能已加密或图片过大）"
            }
            rawMsg.isNotBlank() -> rawMsg
            else -> "请求失败（HTTP $status）"
        }
        return AiStreamException(friendly, status, AiFailureKind.Generic)
    }

    private fun extractRawErrorMessage(raw: String): String {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return ""
        return runCatching {
            val obj = JSONObject(trimmed)
            val errObj = obj.optJSONObject("error")
            errObj?.optString("message")?.takeIf { it.isNotBlank() }
                ?: obj.optString("message").takeIf { it.isNotBlank() }
                ?: obj.optString("error").takeIf { it.isNotBlank() }
                ?: trimmed
        }.getOrDefault(trimmed.take(400))
    }

    private fun JSONObject.optNullable(key: String): String? =
        if (!has(key) || isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }

    companion object {
        const val FILES_BETA_HEADER = "files-api-2025-04-14"
        internal fun inlineImageBudgetBytes(): Int =
            (Runtime.getRuntime().maxMemory() / 8).coerceIn(20 * AttachmentPolicy.MIB, 64 * AttachmentPolicy.MIB).toInt()

        const val MAX_REQUEST_IMAGES = 600
        const val MAX_OPENAI_INLINE_IMAGES = 16
        const val MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS = 320_000

        fun normalizeOrigin(raw: String): String {
            val clean = raw.trim().trimEnd('/')
            if (clean.isEmpty()) return NuwaDefaults.DEEPSEEK_ORIGIN
            return clean.replace(Regex("""/(?:v1|anthropic(?:/v1)?)$""", RegexOption.IGNORE_CASE), "")
        }

        fun resolveAnthropicEndpoint(rawBaseUrl: String, useAccount: Boolean, path: String): String {
            if (useAccount) return "${NuwaDefaults.DEEPSEEK_ORIGIN}/anthropic/v1/$path"
            val origin = normalizeOrigin(rawBaseUrl.trim().trimEnd('/').removeSuffix("/v1/messages"))
            return if (isAnthropicOfficialHost(origin)) {
                "$origin/v1/$path"
            } else {
                "$origin/anthropic/v1/$path"
            }
        }

        fun resolveOpenAIEndpoint(rawBaseUrl: String, endpoint: String = "chat/completions"): String {
            val clean = rawBaseUrl.trim().trimEnd('/')
            if (clean.isEmpty()) return "${NuwaDefaults.DEEPSEEK_ORIGIN}/v1/$endpoint"
            if (clean.endsWith("/chat/completions")) {
                return if (endpoint == "chat/completions") clean else clean.removeSuffix("/chat/completions") + "/$endpoint"
            }
            val path = runCatching { URI(clean).path?.trimEnd('/').orEmpty() }.getOrDefault("")
            return if (path.isEmpty()) "$clean/v1/$endpoint" else "$clean/$endpoint"
        }

        fun resolveGeminiBaseUrl(raw: String): String {
            val trimmed = raw.trim().trimEnd('/').ifEmpty { NuwaDefaults.DEFAULT_GEMINI_BASE_URL }
            val stripped = trimmed
                .replace(Regex(""":(?:streamGenerateContent|generateContent)$""", RegexOption.IGNORE_CASE), "")
                .replace(Regex("""/models(?:/[^/]+)?$""", RegexOption.IGNORE_CASE), "")
                .trimEnd('/')
            return if (Regex("""/v1(?:beta|alpha)?$""", RegexOption.IGNORE_CASE).containsMatchIn(stripped)) {
                stripped
            } else {
                "$stripped/v1beta"
            }
        }

        fun resolveGeminiStreamUrl(rawBase: String, rawModel: String): String {
            val base = resolveGeminiBaseUrl(rawBase)
            val model = rawModel.trim()
                .ifEmpty { NuwaDefaults.DEFAULT_GEMINI_MODEL }
                .replace(Regex("""^models/""", RegexOption.IGNORE_CASE), "")
            val encoded = URLEncoder.encode(model, "UTF-8").replace("+", "%20")
            return "$base/models/$encoded:streamGenerateContent?alt=sse"
        }

        fun fnv1a32Fingerprint(secret: String): String {
            val trimmed = secret.trim()
            if (trimmed.isEmpty()) return "none"
            var hash = 0x811c9dc5u
            for (b in trimmed.toByteArray(Charsets.UTF_8)) {
                hash = (hash xor (b.toUInt() and 0xFFu)) * 0x01000193u
            }
            return hash.toString(16).padStart(8, '0')
        }

        fun providerScope(protocol: ApiProtocol, baseUrl: String, secret: String, useAccount: Boolean): String {
            val fp = fnv1a32Fingerprint(secret)
            return if (useAccount) {
                "dsh:${NuwaDefaults.DEEPSEEK_ORIGIN}:$fp"
            } else {
                "${protocol.key}:${normalizeOrigin(baseUrl).lowercase()}:$fp"
            }
        }

        fun isServerIdUsable(serverId: String?, scope: String?, currentScope: String, isOpenAI: Boolean): Boolean {
            if (serverId.isNullOrBlank()) return false
            if (!scope.isNullOrBlank()) return scope == currentScope
            // Old DeepSeek imports predate channel binding. Do not forward these IDs to relays.
            val origin = currentScope.substringAfter(':').substringBeforeLast(':')
            return origin.startsWith("https://", ignoreCase = true) &&
                (isDeepSeekHost(origin) || (!isOpenAI && isAnthropicOfficialHost(origin)))
        }

        private fun hostOf(url: String): String =
            runCatching { URI(url).host?.lowercase().orEmpty() }.getOrDefault("")

        fun isDeepSeekHost(url: String): Boolean {
            val h = hostOf(url)
            return h == "deepseek.com" || h.endsWith(".deepseek.com")
        }

        fun isRankAIHost(url: String): Boolean {
            val h = hostOf(url)
            return h == "rankai.rankchord.com" || h.endsWith(".rankai.rankchord.com")
        }

        fun isOpenAIOfficialHost(url: String): Boolean {
            val h = hostOf(url)
            return h == "api.openai.com" || h.endsWith(".openai.com")
        }

        fun isAnthropicOfficialHost(url: String): Boolean {
            val h = hostOf(url)
            return h == "anthropic.com" || h.endsWith(".anthropic.com")
        }

        fun isKnownDeepSeekFilesHost(url: String): Boolean = isDeepSeekHost(url) || isRankAIHost(url)

        internal fun isBrokenSocketTransportError(e: Throwable): Boolean {
            val msg = e.message.orEmpty().lowercase()
            val cls = e.javaClass.simpleName.lowercase()
            return e is java.io.EOFException ||
                cls.contains("connectionshutdown") ||
                cls.contains("streamreset") ||
                msg.contains("unexpected end of stream") ||
                msg.contains("stream was reset") ||
                msg.contains("connection reset") ||
                msg.contains("broken pipe") ||
                msg.contains("connection abort") ||
                msg.contains("socket closed")
        }

        internal fun isPreHeaderSafeSocketRetryable(e: Throwable): Boolean {
            if (e is java.net.SocketTimeoutException ||
                e is java.io.InterruptedIOException ||
                e is javax.net.ssl.SSLException ||
                e is java.net.UnknownHostException
            ) {
                return false
            }
            val msg = e.message.orEmpty().lowercase()
            if (msg.contains("timed out") || msg.contains("timeout") || msg.contains("canceled") || msg.contains("cancelled")) {
                return false
            }
            return isBrokenSocketTransportError(e)
        }

        fun friendlyNetworkErrorMessage(
            e: Throwable,
            locale: AppLocale = AppLocale.ZH_CN,
            receivedAnyContent: Boolean = true,
        ): String {
            val isEn = locale == AppLocale.EN_US
            val msg = e.message.orEmpty().lowercase()
            return when {
                e is java.net.UnknownHostException || msg.contains("unable to resolve host") ->
                    if (isEn) "Unable to resolve server address. Check Wi-Fi, mobile data, or DNS and retry."
                    else "无法解析服务器域名，请检查网络、DNS 或代理设置后重试"
                e is java.net.SocketTimeoutException || msg.contains("timed out") || msg.contains("timeout") ->
                    if (isEn) "Connection timed out. The server responded slowly—please retry."
                    else "网络连接超时，服务端响应较慢，请稍后重试"
                e is java.net.ConnectException || msg.contains("failed to connect") ->
                    if (isEn) "Unable to reach the server. Check your network or proxy settings."
                    else "无法连接到服务器，请检查网络或代理设置后重试"
                e is javax.net.ssl.SSLException ->
                    if (isEn) "Secure TLS connection failed. Check your network or system clock."
                    else "安全连接（TLS/SSL）建立失败，请检查网络环境或系统时间后重试"
                isBrokenSocketTransportError(e) ->
                    if (!receivedAnyContent) {
                        if (isEn) "Connection dropped before the server responded. Please retry."
                        else "网络连接意外断开，未能收到服务端响应，请稍后重试"
                    } else {
                        if (isEn) "Connection dropped before the reply finished. Please retry."
                        else "连接中途意外断开，未能完整接收回复，请稍后重试"
                    }
                else ->
                    if (isEn) "Network connection interrupted. Please check your network and retry."
                    else "网络连接中断，请检查网络状况后重试"
            }
        }

        fun formatCurrency(currency: String, value: Double): String {
            val num = if (value != 0.0 && abs(value) < 0.01) {
                String.format(Locale.US, "%.4f", value).trimEnd('0').trimEnd('.')
            } else {
                String.format(Locale.US, "%.2f", value)
            }
            return when (currency.uppercase()) {
                "CNY", "RMB" -> "¥$num"
                "USD" -> "$$num"
                "EUR" -> "€$num"
                else -> "$currency $num"
            }
        }
    }
}
