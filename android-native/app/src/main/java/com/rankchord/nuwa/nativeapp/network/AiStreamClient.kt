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
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.AttachmentPolicy
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.FixedRuleFocus
import com.rankchord.nuwa.nativeapp.service.ContextTransmission
import com.rankchord.nuwa.nativeapp.service.DocumentRecall
import com.rankchord.nuwa.nativeapp.service.PlainTextUploadNormalizer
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
import java.io.File
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import kotlin.math.min

/**
 * 模块职责：多协议（Anthropic Messages / OpenAI Chat Completions / Google Gemini）统一流式推理、远程文件上传/删除、API Key 连通性核验与多渠道账户余额查询核心网络客户端。
 * 调用链与依赖：由 `ChatViewModel`、上下文压缩器、导演角色编排器及识图导入服务共享调用；
 * 向下编排 [ProviderEndpoints]、[ProviderRequests]、[ProviderErrors]、[FileReferenceScope]、[RequestAttachments]、
 * [ResponseEventStream] 以及三大协议的 `*StreamDecoder`，并与 `ContextCompaction`、`AttachmentStore` 协同组装多模态上下文。
 * 核心约束：
 * 1. **防重复计费传输安全**：`streamClient` 显式关闭 `followRedirects` 与 `retryOnConnectionFailure`，开启 20s HTTP/2 Ping 保活；[executeStreamWithPreHeaderRecovery] 仅在请求体**尚未写出任何字节**（`!started.get()`）且未收到响应头时，才针对连接池陈旧死连接自动驱逐并重试 1 次。
 * 2. **逆序多模态预算分配**：OpenAI 与 Gemini 构建请求时均严格遵循“当轮最新提问优先 -> 历史对话由近及远逆序扣减”分配图片张数、JVM 1/8 堆内联图片字节预算（20~64 MiB）与 320K 内联文本字符上限，彻底杜绝数百张附图与大文本附件撑爆请求 JSON 造成 OOM。
 * 3. **渠道能力自适应缓存**：按源站/模型带 TTL 缓存 OpenAI 文件块风格、联网搜索工具模式、`thinking` 参数兼容性与 `stream_options.include_usage` 支持情况。
 */
class AiStreamClient internal constructor(
    private val attachmentStore: AttachmentStore?,
    customQuickClient: OkHttpClient?,
    customUploadClient: OkHttpClient?,
    streamClientFactory: () -> OkHttpClient,
) {
    internal constructor(
        attachmentStore: AttachmentStore?,
        customQuickClient: OkHttpClient?,
        streamClientFactory: () -> OkHttpClient,
    ) : this(attachmentStore, customQuickClient, null, streamClientFactory)

    internal constructor(
        attachmentStore: AttachmentStore?,
        streamClientFactory: () -> OkHttpClient,
    ) : this(attachmentStore, null, null, streamClientFactory)

    @JvmOverloads
    constructor(attachmentStore: AttachmentStore? = null) : this(attachmentStore, null, null, {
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

    /** 主动清空流式连接池中的空闲连接（在检测到半开死连接或网络切换时调用）。 */
    fun evictStaleConnections() {
        runCatching { streamClient.connectionPool.evictAll() }
    }

    /** Each collector owns exactly its current HTTP attempt, including fallback requests. */
    private class StreamCall(val markUnsent: Boolean) {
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

    /**
     * 执行流式 POST 请求并具备“零已发送字节”安全前置重连能力：若连接池复用的陈旧 Socket 在请求体写出前即复位，则驱逐连接池并以 `Connection: close` 重连一次。
     */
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
            val call = owner.attach(streamClient.newCall(callReq))
            try {
                call.execute().use { res ->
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
                if (owner.markUnsent && !started.get() && !responseHeadersReceived && !call.isCanceled() &&
                    e !is javax.net.ssl.SSLException && !e.message.orEmpty().equals("Canceled", true)
                ) throw StreamNotSent(e)
                throw e
            }
        }
    }

    private val uploadClient by lazy {
        customUploadClient ?: OkHttpClient.Builder()
            .followRedirects(false)
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(180, TimeUnit.SECONDS)
            .writeTimeout(180, TimeUnit.SECONDS)
            .build()
    }

    private val quickClient by lazy {
        customQuickClient ?: OkHttpClient.Builder()
            .followRedirects(false)
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .build()
    }

    private val jsonMediaType by lazy { "application/json; charset=utf-8".toMediaType() }

    private val openAIFileCapCache = CapabilityCache<OpenAIFileStyle>()
    private val openAISearchCapCache = CapabilityCache<OpenAISearchMode>()
    private val usageUnsupported = CapabilityCache<Unit>()
    private val openAIThinkingUnsupportedCache = CapabilityCache<Unit>()

    private fun unsupportedTtlMs(origin: String): Long =
        if (isRankAIHost(origin)) RANKAI_UNSUPPORTED_TTL_MS else UNSUPPORTED_TTL_MS

    fun openAIFileStyleFor(baseUrl: String): OpenAIFileStyle {
        val origin = normalizeOrigin(baseUrl).lowercase()
        openAIFileCapCache[origin]?.let { return it }
        return if (isKnownDeepSeekFilesHost(origin)) OpenAIFileStyle.DEEPSEEK_FLAT else OpenAIFileStyle.UNKNOWN
    }

    fun cacheOpenAIFileStyle(baseUrl: String, style: OpenAIFileStyle) {
        val origin = normalizeOrigin(baseUrl).lowercase()
        val ttl = if (style == OpenAIFileStyle.UNSUPPORTED) {
            unsupportedTtlMs(origin)
        } else SUPPORTED_TTL_MS
        openAIFileCapCache.put(origin, style, ttl)
    }

    fun openAISearchModeFor(baseUrl: String, model: String): OpenAISearchMode {
        val origin = normalizeOrigin(baseUrl).lowercase()
        val key = "$origin::${model.lowercase()}"
        openAISearchCapCache[key]?.let { return it }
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
            unsupportedTtlMs(origin)
        } else SUPPORTED_TTL_MS
        openAISearchCapCache.put(key, mode, ttl)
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
        return openAIThinkingUnsupportedCache[origin] == null
    }

    fun markOpenAIThinkingUnsupported(baseUrl: String) {
        val origin = normalizeOrigin(baseUrl).lowercase()
        openAIThinkingUnsupportedCache.put(origin, Unit, unsupportedTtlMs(origin))
    }

    /** 校验用户输入的自定义 API Key 格式合法性（仅限可打印非空白 ASCII）及目标协议端点连通性。 */
    suspend fun verifyApiKey(protocol: ApiProtocol, baseUrl: String, rawKey: String) = withContext(Dispatchers.IO) {
        val key = rawKey.trim()
        if (key.isEmpty()) throw AiStreamException("请输入 API Key")
        if (!Regex("""^[\x21-\x7e]+$""").matches(key)) {
            throw AiStreamException("API Key 包含非法字符或空格，请检查后重试")
        }
        val req = ProviderRequests.verify(protocol, baseUrl, key)
        quickClient.newCall(req).consumeCancellable { res ->
            if (res.isSuccessful) return@consumeCancellable
            val isStandardAnthropicProxy = protocol == ApiProtocol.ANTHROPIC &&
                ProviderEndpoints.resolveAnthropicMode(baseUrl, useAccount = false) == AnthropicWireMode.STANDARD_PROXY
            if ((protocol == ApiProtocol.OPENAI || protocol == ApiProtocol.GEMINI || isStandardAnthropicProxy) &&
                (res.code == 404 || res.code == 405)
            ) {
                return@consumeCancellable
            }
            val raw = res.rejectionBody()
            val mappedStatus = if (protocol == ApiProtocol.GEMINI && res.code == 400 &&
                (raw.contains("API_KEY_INVALID", ignoreCase = true) || raw.contains("API key not valid", ignoreCase = true))
            ) 401 else res.code
            throw classifyHttpError(mappedStatus, raw, protocol)
        }
    }

    /** 将本地附件通过 `multipart/form-data` 上传至当前生效渠道的 Files API（OpenAI/RankAI 严格保证 `purpose` 字段位于 `file` 之前），返回远端 `file_id`。 */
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
        val isRankAi = AttachmentPolicy.isRankAI(settings)
        AttachmentPolicy.validateUpload(attachment, file.length(), isRankAi)
        if (!isOpenAI &&
            ProviderEndpoints.resolveAnthropicMode(baseUrl, useAccount, isRankAi) == AnthropicWireMode.STANDARD_PROXY &&
            (attachment.isImage || attachment.mimeType.equals("application/pdf", ignoreCase = true) ||
                AttachmentPolicy.inlineTextSourceAllowed(attachment, file.length()))
        ) {
            return@withContext "inline:${attachment.id.ifBlank { "local" }}"
        }
        val purpose = AttachmentStore.uploadPurpose(attachment.name, attachment.isImage)
        val wireMode = ProviderEndpoints.resolveAnthropicMode(baseUrl, useAccount, isRankAi)
        val mediaType = attachment.mimeType.ifBlank { "application/octet-stream" }.toMediaType()
        val url = if (isOpenAI) {
            resolveOpenAIEndpoint(baseUrl, "files")
        } else {
            resolveAnthropicEndpoint(baseUrl, useAccount, "files", isRankAi)
        }
        try {
            postUploadMultipart(
                url = url,
                secret = secret,
                useAccount = useAccount,
                isOpenAI = isOpenAI,
                purpose = purpose,
                wireMode = wireMode,
                fileName = attachment.name,
                body = file.asRequestBody(mediaType),
                protocol = settings.effectiveProtocol,
            )
        } catch (e: AiStreamException) {
            if (e.kind is AiFailureKind.UnsupportedFileType && !attachment.isImage) {
                val normalized = PlainTextUploadNormalizer.normalizeToUtf8(file, attachment)
                if (normalized != null) {
                    return@withContext postUploadMultipart(
                        url = url,
                        secret = secret,
                        useAccount = useAccount,
                        isOpenAI = isOpenAI,
                        purpose = purpose,
                        wireMode = wireMode,
                        fileName = attachment.name,
                        body = normalized.toRequestBody("text/plain; charset=utf-8".toMediaType()),
                        protocol = settings.effectiveProtocol,
                    )
                }
            }
            throw e
        }
    }

    private suspend fun postUploadMultipart(
        url: String,
        secret: String,
        useAccount: Boolean,
        isOpenAI: Boolean,
        purpose: String?,
        wireMode: AnthropicWireMode,
        fileName: String,
        body: okhttp3.RequestBody,
        protocol: ApiProtocol,
    ): String {
        val multipart = MultipartBody.Builder().setType(MultipartBody.FORM)
        if (isOpenAI) {
            // MUST append purpose BEFORE file field for OpenAI / RankAI
            multipart.addFormDataPart("purpose", purpose ?: "user_data")
            multipart.addFormDataPart("file", fileName, body)
        } else {
            if (purpose != null && wireMode == AnthropicWireMode.DEEPSEEK_EXT) {
                multipart.addFormDataPart("purpose", purpose)
            }
            multipart.addFormDataPart("file", fileName, body)
        }
        val req = ProviderRequests.fileRequest(url, secret, useAccount, isOpenAI)
            .header("Accept", "application/json")
            .post(multipart.build())
            .build()

        return uploadClient.newCall(req).consumeCancellable { res ->
            val raw = res.rejectionBody()
            if (!res.isSuccessful) {
                throw classifyHttpError(res.code, raw, protocol)
            }
            val id = runCatching {
                val reference = JSONObject(raw).opt("id")
                when (reference) {
                    is String, is Number -> reference.toString().trim()
                    else -> ""
                }
            }.getOrDefault("")
            if (id.isEmpty() || id == "null") throw AiStreamException("文件上传成功但未返回 file_id")
            id
        }
    }

    /** 尽最大努力按当前渠道凭据删除远端已上传的 `file_id`（忽略远端已过期或网络异常，绝不跨账号重试）。 */
    suspend fun deleteFile(fileId: String, settings: AppSettings) = withContext(Dispatchers.IO) {
        if (fileId.isBlank() || fileId.startsWith("inline:")) return@withContext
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
        try {
            quickClient.newCall(req).consumeCancellable { }
        } catch (_: java.io.IOException) {
            // Remote originals also expire. Never retry a delete with a different account.
        }
    }

    /** 启动缓冲容量为 128 的冷 `Flow` 流式对话请求，支持协程取消时同步调用 `StreamCall.stop()` 立即断开底层 HTTP 连接。 */
    fun streamChat(params: StreamChatParams): Flow<StreamEvent> = streamChat(params, null)

    internal fun streamChat(
        params: StreamChatParams,
        vision: CharacterVisionImage?,
        markUnsent: Boolean = false,
    ): Flow<StreamEvent> = callbackFlow {
        val currentScope = providerScope(params.protocol, params.baseUrl, params.secret, params.useAccount)
        val owner = StreamCall(markUnsent)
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
                } ?: if (params.focusedRuleSources.isEmpty()) params else params.copy(
                    history = FixedRuleFocus.history(params.history, params.compactions, params.focusedRuleSources),
                )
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

    private fun transmission(
        base: List<ProjectedContextItem>,
        params: StreamChatParams,
        scope: String?,
    ): ContextTransmission.Layout {
        val available: (FileAttachment) -> Boolean = { file ->
            (scope != null && file.canReferenceFrom(scope)) || attachmentStore?.localFile(file) != null
        }
        val selected = params.imageMemory?.project(base, params.history, params.question.files,
            params.documentQuery, available) ?: base
        val files = ContextTransmission.distinctUploads(selected, params.question.files, available)
        val layout = ContextTransmission.layout(files, params.history, params.documentQuery,
            allowReminder = params.prefixReply == null && params.question.files.isEmpty() &&
                params.imageMemory?.hits.isNullOrEmpty() && params.allowedHistoryImages == null,
            available = available)
        if (params.fixedMemoryText.isBlank() && params.independentSearchText.isBlank()) return layout
        return layout.copy(reminder = listOf(layout.reminder, params.independentSearchText, params.fixedMemoryText)
            .filter { it.isNotBlank() }.joinToString("\n\n"))
    }

    /** 组装 Anthropic / DeepSeek Anthropic 扩展协议请求报文（含压缩区间投影、`latest_reminder`、前缀续写、`read_link` 历史签名回传与内置搜索工具）并解码 SSE 流。 */
    private fun executeAnthropicStream(
        params: StreamChatParams,
        currentScope: String,
        owner: StreamCall,
        emit: (StreamEvent) -> Unit,
        inlineVision: CharacterVisionImage?,
    ) {
        val isRankAi = AttachmentPolicy.isRankAI(params.protocol, params.baseUrl, params.useAccount)
        val wireMode = ProviderEndpoints.resolveAnthropicMode(params.baseUrl, params.useAccount, isRankAi)
        val isDeepSeekTarget = wireMode == AnthropicWireMode.DEEPSEEK_EXT && inlineVision == null
        val useInlineProxyAttachments = wireMode == AnthropicWireMode.STANDARD_PROXY && inlineVision == null
        val url = resolveAnthropicEndpoint(params.baseUrl, params.useAccount, "messages", isRankAi)

        val anthropicRuleTextCache = HashMap<String, String?>()
        val cachedAnthropicRuleText: (FileAttachment) -> String? = { file ->
            anthropicRuleTextCache.getOrPut(file.id) { attachmentStore?.readTextForCompaction(file, 16_000) }
        }
        val baseProjection = ContextCompaction.projectContextItems(
            params.history,
            params.compactions,
            documentQuery = params.documentQuery,
            currentFiles = params.question.files,
            canSendImage = { file -> file.canReferenceFrom(currentScope) || attachmentStore?.localFile(file) != null },
            readRuleText = cachedAnthropicRuleText,
        ) { file ->
            attachmentStore?.localFile(file)?.length()
        }
        val layout = transmission(baseProjection, params, currentScope)
        val projected = layout.items
        val trace = params.attachmentTrace()
        val rawMessages = mutableListOf<JSONObject>()
        var prevReminder: String? = null
        var hasFileBlocks = false

        fun maybeAddReminder(rawRem: String?) {
            if (!isDeepSeekTarget || params.latestReminder.isNullOrBlank() || rawRem.isNullOrBlank()) return
            val norm = LocationCatalog.normalizeLatestReminder(rawRem)
            if (norm != prevReminder) {
                rawMessages.add(JSONObject().put("role", "latest_reminder").put("content", norm))
                prevReminder = norm
            }
        }

        if (useInlineProxyAttachments) {
            data class ProxyUserTurn(
                val text: String,
                val files: List<FileAttachment>,
                val span: CompactionSpan? = null,
                val assistantReply: ChatMessage? = null,
                val assistantText: String? = null,
            )
            val userTurns = mutableListOf<ProxyUserTurn>()
            for (item in projected) {
                when (item) {
                    is ProjectedContextItem.Compaction -> {
                        val (uText, aText) = ContextCompaction.toCompactionMessagePair(item.span, item.carriedFiles)
                        userTurns.add(ProxyUserTurn(uText, trace.historyFiles(item), span = item.span, assistantText = aText))
                    }
                    is ProjectedContextItem.Round -> {
                        val q = item.round.question
                        val r = item.round.reply
                        val qText = if (!r.recalledMemory?.blockText.isNullOrBlank()) {
                            if (q.content.isBlank()) r.recalledMemory!!.blockText!! else "${r.recalledMemory!!.blockText}\n\n${q.content}"
                        } else q.content
                        userTurns.add(ProxyUserTurn(qText, trace.historyFiles(item), assistantReply = r))
                    }
                }
            }
            val currentTurnIdx = userTurns.size
            userTurns.add(ProxyUserTurn(layout.question(ProviderRequests.currentText(params)), params.question.files))

            var totalImgBudget = params.imageCap.coerceAtLeast(0)
            var inlineImgBudget = min(MAX_OPENAI_INLINE_IMAGES, totalImgBudget)
            var inlineBytes = inlineImageBudgetBytes()
            var inlineTextBudgetChars = MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS
            val builtUserContents = arrayOfNulls<Any>(userTurns.size)
            val fullyDeliveredFileIds = HashSet<String>()

            for (idx in userTurns.indices.reversed()) {
                val turn = userTurns[idx]
                if (turn.files.isEmpty()) {
                    builtUserContents[idx] = turn.text
                    continue
                }
                val current = idx == currentTurnIdx
                val blocks = JSONArray()
                val extraText = StringBuilder()
                val included = mutableListOf<FileAttachment>()
                for (f in turn.files) {
                    val duplicate = turn.span != null && trace.alreadyRetained(f)
                    if (duplicate || (f.isImage && totalImgBudget <= 0)) {
                        if (!current) trace.omittedHistory(duplicate)
                        continue
                    }
                    if (f.isImage) {
                        val encoded = if (inlineImgBudget > 0 && inlineBytes > 0) {
                            readAnthropicInlineBase64(f, minOf(inlineBytes, AttachmentStore.MAX_OPENAI_INLINE_IMAGE_BYTES))
                        } else null
                        if (encoded == null) {
                            if (!current) trace.omittedHistory()
                            continue
                        }
                        val block = JSONObject()
                            .put("type", "image")
                            .put("source", JSONObject().put("type", "base64").put("media_type", encoded.first).put("data", encoded.second))
                        blocks.put(trace.bind(block, f, current, reference = false))
                        inlineImgBudget--
                        inlineBytes -= (encoded.second.length / 4) * 3
                    } else if (f.mimeType.equals("application/pdf", ignoreCase = true)) {
                        val encoded = if (inlineBytes > 0) {
                            readAnthropicInlineBase64(f, minOf(inlineBytes, AttachmentStore.MAX_GEMINI_INLINE_FILE_BYTES))
                        } else null
                        if (encoded == null) {
                            if (!current) trace.omittedHistory()
                            continue
                        }
                        val block = JSONObject()
                            .put("type", "document")
                            .put("source", JSONObject().put("type", "base64").put("media_type", "application/pdf").put("data", encoded.second))
                        blocks.put(trace.bind(block, f, current, reference = false))
                        inlineBytes -= (encoded.second.length / 4) * 3
                        fullyDeliveredFileIds.add(f.id)
                    } else {
                        val perFileBytes = minOf(AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES, inlineTextBudgetChars.toLong() * 2L)
                        val inlined = if (AttachmentPolicy.inlineTextReadAllowed(
                                f, attachmentStore?.localFile(f)?.length() ?: Long.MAX_VALUE,
                                current, inlineTextBudgetChars, perFileBytes,
                            )) {
                            attachmentStore?.readInlineTextFile(f, maxBytes = perFileBytes)
                        } else null
                        if (inlined == null || (current && inlined.length > inlineTextBudgetChars)) {
                            if (!current) trace.omittedHistory()
                            continue
                        }
                        val wasTruncated = inlined.length > inlineTextBudgetChars ||
                            inlined.substringBefore('>').contains(" truncated=\"true\"")
                        val clamped = if (inlined.length > inlineTextBudgetChars) {
                            inlined.take(inlineTextBudgetChars) + "\n...[已达单次内联上限]"
                        } else inlined
                        if (!wasTruncated) fullyDeliveredFileIds.add(f.id)
                        inlineTextBudgetChars = (inlineTextBudgetChars - clamped.length).coerceAtLeast(0)
                        if (extraText.isNotEmpty()) extraText.append("\n\n")
                        extraText.append(clamped)
                        trace.inlineText(f, current, complete = !wasTruncated)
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
                if (blocks.length() > 0) {
                    if (combinedText.isNotBlank()) blocks.put(JSONObject().put("type", "text").put("text", combinedText))
                    builtUserContents[idx] = blocks
                } else {
                    builtUserContents[idx] = combinedText.ifBlank { "[附件未发送]" }
                }
            }

            if (params.compactions?.any { it.disabled != true } == true && !DocumentRecall.declines(params.documentQuery)) {
                val postBudgetAnchor = ContextCompaction.buildAnchoredRuleSpan(
                    visibleMessages = params.history,
                    compactions = params.compactions,
                    readRuleText = cachedAnthropicRuleText,
                    documentQuery = params.documentQuery,
                    currentFiles = params.question.files,
                    isTailFileDelivered = { it.id in fullyDeliveredFileIds },
                )
                if (postBudgetAnchor != null) {
                    val (anchorUser, anchorAssistant) = ContextCompaction.toCompactionMessagePair(postBudgetAnchor)
                    val anchorIndex = userTurns.indexOfFirst { it.span?.id?.startsWith("rule-anchor-") == true }
                    if (anchorIndex >= 0) {
                        builtUserContents[anchorIndex] = anchorUser
                    } else {
                        rawMessages.add(JSONObject().put("role", "user").put("content", anchorUser))
                        rawMessages.add(JSONObject().put("role", "assistant").put("content", anchorAssistant))
                    }
                }
            }

            for (idx in userTurns.indices) {
                val turn = userTurns[idx]
                rawMessages.add(JSONObject().put("role", "user").put("content", builtUserContents[idx] ?: turn.text))
                if (turn.assistantText != null) {
                    rawMessages.add(JSONObject().put("role", "assistant").put("content", turn.assistantText))
                } else if (turn.assistantReply != null) {
                    val r = turn.assistantReply
                    val aBlocks = buildAnthropicAssistantBlocks(r, isPrefix = false, includeThinking = false, includeReadLinks = false)
                    if (aBlocks.length() > 0) {
                        rawMessages.add(JSONObject().put("role", "assistant").put("content", aBlocks))
                    } else {
                        rawMessages.add(JSONObject().put("role", "assistant").put("content", r.fullTextContent))
                    }
                }
            }
        } else {
            var imageSlots = params.imageCap.coerceAtLeast(0)
            fun referenceParts(files: List<FileAttachment>, current: Boolean, carried: Boolean): List<FileAttachment> {
                val accepted = ArrayList<FileAttachment>()
                for (file in files.asReversed()) {
                    val duplicate = carried && trace.alreadyRetained(file)
                    if (!isServerIdUsable(file.serverId, file.serverIdScope, currentScope, isOpenAI = false) ||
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
                    is ProjectedContextItem.Compaction -> referenceParts(trace.historyFiles(item), current = false, carried = true)
                    is ProjectedContextItem.Round -> referenceParts(trace.historyFiles(item), current = false, carried = false)
                }
            }.asReversed()
            val refDeliveredFileIds = HashSet<String>()
            currentFiles.forEach { refDeliveredFileIds.add(it.id) }
            selected.forEach { list -> list.forEach { refDeliveredFileIds.add(it.id) } }
            val refPostAnchor = if (params.compactions?.any { it.disabled != true } == true && !DocumentRecall.declines(params.documentQuery)) {
                ContextCompaction.buildAnchoredRuleSpan(
                    visibleMessages = params.history,
                    compactions = params.compactions,
                    readRuleText = cachedAnthropicRuleText,
                    documentQuery = params.documentQuery,
                    currentFiles = params.question.files,
                    isTailFileDelivered = { it.id in refDeliveredFileIds },
                )
            } else null
            val anchorIndex = projected.indexOfFirst {
                it is ProjectedContextItem.Compaction && it.span.id.startsWith("rule-anchor-")
            }
            if (refPostAnchor != null && anchorIndex < 0) {
                val (anchorUser, anchorAssistant) = ContextCompaction.toCompactionMessagePair(refPostAnchor)
                rawMessages.add(JSONObject().put("role", "user").put("content", anchorUser))
                rawMessages.add(JSONObject().put("role", "assistant").put("content", anchorAssistant))
            }
            for ((index, item) in projected.withIndex()) {
                val files = selected[index]
                when (item) {
                    is ProjectedContextItem.Compaction -> {
                        val effectiveSpan = if (index == anchorIndex && refPostAnchor != null) refPostAnchor else item.span
                        val (uText, aText) = ContextCompaction.toCompactionMessagePair(effectiveSpan, files)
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
            val currentText = layout.question(if (isDeepSeekTarget) params.question.content else ProviderRequests.currentText(params))
            val (curUserContent, curUsedFile) = if (inlineVision != null) {
                inlineVision.inlineContent(params.protocol, currentText, trace) to false
            } else buildAnthropicUserContent(currentFiles, currentText, trace, true)
            if (curUsedFile) hasFileBlocks = true
            rawMessages.add(JSONObject().put("role", "user").put("content", curUserContent))
        }

        params.prefixReply?.takeIf { it.canContinueReply }?.let { pref ->
            val pBlocks = buildAnthropicAssistantBlocks(
                reply = pref,
                isPrefix = true,
                includeThinking = params.thinkingEnabled,
                includeReadLinks = isDeepSeekTarget,
                requireSignedThinking = !isDeepSeekTarget,
            )
            if (pBlocks.length() > 0) {
                rawMessages.add(JSONObject().put("role", "assistant").put("content", pBlocks))
                // 标准 Anthropic 开启 extended thinking 时不允许以 assistant 预填结尾（即使首块是带签名 thinking 也报 400）；
                // 对齐 Web：一律追加合成 user 续写轮次。仅 DeepSeek Anthropic 扩展保留 assistant prefill。
                if (!isDeepSeekTarget && params.thinkingEnabled) {
                    rawMessages.add(JSONObject().put("role", "user").put("content", SYNTHETIC_CONTINUE_PROMPT))
                }
            }
        }

        val msgArray = JSONArray()
        rawMessages.forEach { msgArray.put(it) }

        val systemText = params.systemPrompt.trim().ifEmpty {
            if (isDeepSeekTarget) NuwaDefaults.DEFAULT_SYSTEM_PROMPT else ""
        }
        val body = JSONObject().apply {
            put("model", params.model)
            put("messages", msgArray)
            put("stream", true)
            if (systemText.isNotEmpty()) put("system", systemText)
            if (isDeepSeekTarget) {
                params.maxOutputTokens?.coerceIn(256, 131_072)?.let { put("max_tokens", it) }
                put("thinking", JSONObject().put("type", if (params.thinkingEnabled) "enabled" else "disabled"))
                val hasDocWithoutSearch = !params.searchEnabled &&
                    params.question.files.any { !it.isImage } &&
                    !Regex("https?://", RegexOption.IGNORE_CASE).containsMatchIn(params.question.content)
                val omitExtended = params.omitExtendedFor1M || hasDocWithoutSearch
                put("safety_check", JSONObject().put("level", if (omitExtended) "low" else "high"))
                if (!omitExtended && params.independentSearchText.isBlank() &&
                    (params.searchEnabled || params.allowNativeLinkReading)) {
                    val tools = JSONArray().put(
                        JSONObject().put("type", "deepseek_read_url").put("name", "deepseek_read_url")
                    )
                    if (params.searchEnabled) {
                        tools.put(JSONObject().put("type", "deepseek_web_search").put("name", "deepseek_web_search"))
                    }
                    put("tools", tools)
                }
                if (!omitExtended && params.wantsTitle) put("title", JSONObject().put("enabled", true))
            } else {
                val budgetTokens = 4096
                val configuredMax = params.maxOutputTokens?.coerceIn(256, 131_072)
                val maxTokens = if (configuredMax != null) {
                    if (params.thinkingEnabled) maxOf(configuredMax, budgetTokens + 1024) else configuredMax
                } else {
                    if (params.thinkingEnabled) maxOf(8192, budgetTokens + 4096) else 8192
                }
                put("max_tokens", maxTokens)
                if (params.thinkingEnabled) {
                    put("thinking", JSONObject().put("type", "enabled").put("budget_tokens", budgetTokens))
                }
                if (wireMode == AnthropicWireMode.OFFICIAL && params.searchEnabled) {
                    put(
                        "tools",
                        JSONArray().put(
                            JSONObject()
                                .put("type", "web_search_20250305")
                                .put("name", "web_search")
                        ),
                    )
                }
            }
        }

        trace.finish(msgArray, options = RequestAttachments.Options(extended = isDeepSeekTarget && body.has("tools")))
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
                throw classifyHttpError(res.code, res.rejectionBody(), ApiProtocol.ANTHROPIC)
            }
            val ct = res.header("Content-Type").orEmpty().lowercase()
            if (!ct.contains("text/event-stream")) {
                throw AiStreamException("服务端没有返回流式回复。")
            }
            val stream = res.body?.source()?.let { ResponseEventStream(it) } ?: throw AiStreamException("服务端未返回有效流")
            parseAnthropicSse(stream, params.wantsTitle, emit)
        }
    }

    internal fun parseAnthropicSse(stream: java.io.InputStream, wantsTitle: Boolean, emit: (StreamEvent) -> Unit) =
        AnthropicStreamDecoder.decode(stream, wantsTitle, emit)

    /** 组装 OpenAI 兼容协议请求报文（含逆序图片/文本内联预算控制、多风格 `file_id` 与搜索工具适配、`include_usage` 拒收自动剥离重试）并解码 SSE 流。 */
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

        val openAIRuleTextCache = HashMap<String, String?>()
        val cachedOpenAIRuleText: (FileAttachment) -> String? = { file ->
            openAIRuleTextCache.getOrPut(file.id) { attachmentStore?.readTextForCompaction(file, 16_000) }
        }
        val baseProjection = ContextCompaction.projectContextItems(
            params.history,
            params.compactions,
            documentQuery = params.documentQuery,
            currentFiles = params.question.files,
            canSendImage = { file -> file.canReferenceFrom(currentScope) || attachmentStore?.localFile(file) != null },
            readRuleText = cachedOpenAIRuleText,
        ) { file ->
            attachmentStore?.localFile(file)?.length()
        }
        val layout = transmission(baseProjection, params, currentScope)
        val projected = layout.items
        val trace = params.attachmentTrace()
        data class RawTurn(val role: String, val text: String, val files: List<FileAttachment>, val span: CompactionSpan? = null)
        val rawTurns = mutableListOf<RawTurn>()
        for (item in projected) {
            when (item) {
                is ProjectedContextItem.Compaction -> {
                    val (uText, aText) = ContextCompaction.toCompactionMessagePair(item.span, item.carriedFiles)
                    rawTurns.add(RawTurn("user", uText, trace.historyFiles(item), item.span))
                    rawTurns.add(RawTurn("assistant", aText, emptyList()))
                }
                is ProjectedContextItem.Round -> {
                    val q = item.round.question
                    val r = item.round.reply
                    val qText = if (!r.recalledMemory?.blockText.isNullOrBlank()) {
                        if (q.content.isBlank()) r.recalledMemory!!.blockText!! else "${r.recalledMemory!!.blockText}\n\n${q.content}"
                    } else q.content
                    rawTurns.add(RawTurn("user", qText, trace.historyFiles(item)))
                    rawTurns.add(RawTurn("assistant", r.fullTextContent, emptyList()))
                }
            }
        }
        val origin = normalizeOrigin(params.baseUrl)
        val supportsOpenAIPrefix = params.useAccount || isDeepSeekHost(origin) || isRankAIHost(origin)
        var hasTrailingAssistantPrefix = false
        val currentIndex = rawTurns.size
        rawTurns.add(RawTurn("user", layout.question(ProviderRequests.currentText(params)), params.question.files))
        params.prefixReply?.takeIf { it.canContinueReply }?.let { pref ->
            if (pref.fullTextContent.isNotEmpty()) {
                rawTurns.add(RawTurn("assistant", pref.fullTextContent, emptyList()))
                if (supportsOpenAIPrefix) {
                    hasTrailingAssistantPrefix = true
                } else {
                    rawTurns.add(RawTurn("user", SYNTHETIC_CONTINUE_PROMPT, emptyList()))
                }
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
        val fullyDeliveredFileIds = HashSet<String>()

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
                val duplicate = turn.span != null && trace.alreadyRetained(f)
                if (duplicate || (f.isImage && totalImgBudget <= 0)) {
                    if (!current) trace.omittedHistory(duplicate)
                    continue
                }
                val usableServerId = isServerIdUsable(f.serverId, f.serverIdScope, currentScope, isOpenAI = true)
                val oversizeVision = isRankAI && f.isImage && f.size > AttachmentPolicy.RANKAI_VISION_BYTES
                if (allowFileBlocks && usableServerId && !oversizeVision) {
                    parts.put(trace.bind(makeOpenAIFilePart(f.serverId!!, fileStyle), f, current, reference = true))
                    fullyDeliveredFileIds.add(f.id)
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
                    val inlined = if (AttachmentPolicy.inlineTextReadAllowed(
                            f, attachmentStore?.localFile(f)?.length() ?: Long.MAX_VALUE,
                            current, inlineTextBudgetChars, perFileBytes,
                        )) {
                        attachmentStore?.readInlineTextFile(f, maxBytes = perFileBytes)
                    } else null
                    if (inlined == null || (current && inlined.length > inlineTextBudgetChars)) {
                        if (!current) trace.omittedHistory()
                        continue
                    }
                    val wasTruncated = inlined.length > inlineTextBudgetChars ||
                        inlined.substringBefore('>').contains(" truncated=\"true\"")
                    val clamped = if (inlined.length > inlineTextBudgetChars) {
                        inlined.take(inlineTextBudgetChars) + "\n...[已达单次内联上限]"
                    } else inlined
                    if (!wasTruncated) fullyDeliveredFileIds.add(f.id)
                    inlineTextBudgetChars = (inlineTextBudgetChars - clamped.length).coerceAtLeast(0)
                    if (extraText.isNotEmpty()) extraText.append("\n\n")
                    extraText.append(clamped)
                    trace.inlineText(f, current, complete = !wasTruncated)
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

        var prependedAnchorPair: Pair<String, String>? = null
        if (params.compactions?.any { it.disabled != true } == true && !DocumentRecall.declines(params.documentQuery)) {
            val postBudgetAnchor = ContextCompaction.buildAnchoredRuleSpan(
                visibleMessages = params.history,
                compactions = params.compactions,
                readRuleText = cachedOpenAIRuleText,
                documentQuery = params.documentQuery,
                currentFiles = params.question.files,
                isTailFileDelivered = { it.id in fullyDeliveredFileIds },
            )
            if (postBudgetAnchor != null) {
                val pair = ContextCompaction.toCompactionMessagePair(postBudgetAnchor)
                val anchorIndex = rawTurns.indexOfFirst { it.span?.id?.startsWith("rule-anchor-") == true }
                if (anchorIndex >= 0) {
                    builtTurnContents[anchorIndex] = pair.first
                } else {
                    prependedAnchorPair = pair
                }
            }
        }

        val msgArray = JSONArray()
        val sys = params.systemPrompt.trim().ifEmpty {
            if (isDeepSeekHost(origin) || isRankAIHost(origin)) NuwaDefaults.DEFAULT_SYSTEM_PROMPT else ""
        }
        if (sys.isNotEmpty()) {
            msgArray.put(JSONObject().put("role", "system").put("content", sys))
        }
        if (prependedAnchorPair != null) {
            msgArray.put(JSONObject().put("role", "user").put("content", prependedAnchorPair.first))
            msgArray.put(JSONObject().put("role", "assistant").put("content", prependedAnchorPair.second))
        }
        for (idx in rawTurns.indices) {
            val msgObj = JSONObject()
                .put("role", rawTurns[idx].role)
                .put("content", builtTurnContents[idx] ?: rawTurns[idx].text)
            if (hasTrailingAssistantPrefix && idx == rawTurns.lastIndex && rawTurns[idx].role == "assistant") {
                msgObj.put("prefix", true)
            }
            msgArray.put(msgObj)
        }

        val body = JSONObject().apply {
            put("model", params.model)
            put("messages", msgArray)
            put("stream", true)
            params.maxOutputTokens?.coerceIn(256, 131_072)?.let { put("max_tokens", it) }
            params.samplingTemperature?.let { value ->
                require(value in 0.0..2.0) { "samplingTemperature must be between 0 and 2" }
                put("temperature", value)
            }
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

        trace.finish(msgArray, options = RequestAttachments.Options(
            search = if (params.searchEnabled) searchMode else OpenAISearchMode.NONE,
            thinking = body.has("thinking"),
            files = if (allowFileBlocks) fileStyle else OpenAIFileStyle.UNSUPPORTED,
        ))
        val cacheKey = "$url#${params.model}"
        var includeUsage = usageUnsupported[cacheKey] == null
        if (includeUsage) body.put("stream_options", JSONObject().put("include_usage", true))
        while (true) {
            val req = Request.Builder()
                .url(url)
                .header("Content-Type", "application/json")
                .header("Accept", "text/event-stream")
                .apply { if (params.secret.isNotBlank()) header("Authorization", "Bearer ${params.secret}") }
                .post(body.toString().toRequestBody(jsonMediaType))
                .build()

            val bytes = checkNotNull(req.body).contentLength()
            params.checkWireSize(bytes)
            var retryWithoutUsage = false
            executeStreamWithPreHeaderRecovery(req, owner) { res ->
                if (!res.isSuccessful) {
                    val error = res.rejectionBody()
                    if (params.mayRetryWithoutUsage(includeUsage, res.code, error)) {
                        retryWithoutUsage = true
                        return@executeStreamWithPreHeaderRecovery
                    }
                    val failure = classifyHttpError(res.code, error, ApiProtocol.OPENAI)
                    if (params.sponsoredByteLimitExclusive != null && failure.sizeRejected) {
                        throw AiStreamException(failure.message.orEmpty(), res.code, failure.kind,
                            sizeRejected = true, rejectedBytes = bytes)
                    }
                    throw failure
                }
                val ct = res.header("Content-Type").orEmpty().lowercase()
                if (ct.contains("application/json")) {
                    throw classifyHttpError(res.code, res.rejectionBody(), ApiProtocol.OPENAI)
                }
                val stream = res.body?.source()?.let { ResponseEventStream(it) } ?: throw AiStreamException("服务端未返回有效流")
                parseOpenAISse(stream, emit)
            }
            if (!retryWithoutUsage) return
            includeUsage = false
            body.remove("stream_options")
            usageUnsupported.put(cacheKey, Unit, USAGE_UNSUPPORTED_TTL_MS)
        }
    }

    internal fun parseOpenAISse(stream: java.io.InputStream, emit: (StreamEvent) -> Unit) =
        OpenAIStreamDecoder.decode(stream, emit)

    /** 组装 Google Gemini 流式请求（对不支持 `thinkingConfig` 或 `google_search` 工具的模型最多自动剥离参数重试 2 次）并解码 SSE 流。 */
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
                    val raw = res.rejectionBody()
                    if (attempt < 2) {
                        if (includeThinking && (res.code == 400 || res.code == 422) &&
                            Regex("thinkingConfig|includeThoughts|thinking_config|include_thoughts|thinking is not supported|thought summaries", RegexOption.IGNORE_CASE).containsMatchIn(raw)
                        ) {
                            includeThinking = false
                            shouldContinueAttempt = true
                            return@executeStreamWithPreHeaderRecovery
                        }
                        if (includeSearch && (res.code == 400 || res.code == 422) &&
                        Regex("google_search|googleSearch|search grounding|grounding is not supported|tools.*not supported",
                            RegexOption.IGNORE_CASE).containsMatchIn(raw)
                    ) {
                        includeSearch = false
                            shouldContinueAttempt = true
                            return@executeStreamWithPreHeaderRecovery
                        }
                    }
                    throw classifyHttpError(res.code, raw, ApiProtocol.GEMINI)
                }
                val stream = res.body?.source()?.let { ResponseEventStream(it) } ?: throw AiStreamException("服务端未返回有效流")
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
        val geminiRuleTextCache = HashMap<String, String?>()
        val cachedGeminiRuleText: (FileAttachment) -> String? = { file ->
            geminiRuleTextCache.getOrPut(file.id) { attachmentStore?.readTextForCompaction(file, 16_000) }
        }
        val baseProjection = ContextCompaction.projectContextItems(
            params.history,
            params.compactions,
            documentQuery = params.documentQuery,
            currentFiles = params.question.files,
            canSendImage = { file -> attachmentStore?.localFile(file) != null },
            readRuleText = cachedGeminiRuleText,
        ) { file ->
            attachmentStore?.localFile(file)?.length()
        }
        val layout = transmission(baseProjection, params, null)
        val projected = layout.items
        val trace = params.attachmentTrace()
        data class GTurn(val role: String, val text: String, val files: List<FileAttachment>, val span: CompactionSpan? = null)
        val rawTurns = mutableListOf<GTurn>()
        for (item in projected) {
            when (item) {
                is ProjectedContextItem.Compaction -> {
                    val (u, a) = ContextCompaction.toCompactionMessagePair(item.span, item.carriedFiles)
                    rawTurns.add(GTurn("user", u, trace.historyFiles(item), item.span))
                    rawTurns.add(GTurn("model", a, emptyList()))
                }
                is ProjectedContextItem.Round -> {
                    val q = item.round.question
                    val r = item.round.reply
                    val qText = if (!r.recalledMemory?.blockText.isNullOrBlank()) {
                        if (q.content.isBlank()) r.recalledMemory!!.blockText!! else "${r.recalledMemory!!.blockText}\n\n${q.content}"
                    } else q.content
                    rawTurns.add(GTurn("user", qText, trace.historyFiles(item)))
                    rawTurns.add(GTurn("model", r.fullTextContent, emptyList()))
                }
            }
        }
        val currentIndex = rawTurns.size
        rawTurns.add(GTurn("user", layout.question(ProviderRequests.currentText(params)), params.question.files))
        params.prefixReply?.takeIf { it.canContinueReply }?.let { pref ->
            if (pref.fullTextContent.isNotEmpty()) {
                rawTurns.add(GTurn("model", pref.fullTextContent, emptyList()))
                rawTurns.add(GTurn("user", SYNTHETIC_CONTINUE_PROMPT, emptyList()))
            }
        }

        var remImgs = min(MAX_OPENAI_INLINE_IMAGES, params.imageCap)
        var remBytes = AttachmentStore.MAX_GEMINI_INLINE_FILE_BYTES
        var remText = MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS
        val partsByTurn = arrayOfNulls<JSONArray>(rawTurns.size)
        val fullyDeliveredFileIds = HashSet<String>()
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
                    (f.isImage && remImgs <= 0)) {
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
                    fullyDeliveredFileIds.add(f.id)
                } else {
                    val inline = if (AttachmentPolicy.inlineTextReadAllowed(
                            f, length, current, remText, AttachmentStore.MAX_INLINE_TEXT_FILE_BYTES,
                        ))
                        attachmentStore?.readInlineTextFile(f) else null
                    if (inline == null || inline.length > remText) {
                        if (!current) trace.omittedHistory()
                        continue
                    }
                    if (extra.isNotEmpty()) extra.append("\n\n")
                    extra.append(inline)
                    remText -= inline.length
                    if (!inline.substringBefore('>').contains(" truncated=\"true\"")) {
                        fullyDeliveredFileIds.add(f.id)
                    }
                    trace.inlineText(f, current, complete = f.id in fullyDeliveredFileIds)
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

        var prependedAnchorPair: Pair<String, String>? = null
        if (params.compactions?.any { it.disabled != true } == true && !DocumentRecall.declines(params.documentQuery)) {
            val postBudgetAnchor = ContextCompaction.buildAnchoredRuleSpan(
                visibleMessages = params.history,
                compactions = params.compactions,
                readRuleText = cachedGeminiRuleText,
                documentQuery = params.documentQuery,
                currentFiles = params.question.files,
                isTailFileDelivered = { it.id in fullyDeliveredFileIds },
            )
            if (postBudgetAnchor != null) {
                val pair = ContextCompaction.toCompactionMessagePair(postBudgetAnchor)
                val anchorIndex = rawTurns.indexOfFirst { it.span?.id?.startsWith("rule-anchor-") == true }
                if (anchorIndex >= 0) {
                    partsByTurn[anchorIndex] = JSONArray().put(JSONObject().put("text", pair.first))
                } else {
                    prependedAnchorPair = pair
                }
            }
        }

        // Merge adjacent same-role turns (Gemini rejects consecutive identical roles)
        val contents = JSONArray()
        var lastRole: String? = null
        var lastParts: JSONArray? = null
        if (prependedAnchorPair != null) {
            val uParts = JSONArray().put(JSONObject().put("text", prependedAnchorPair.first))
            contents.put(JSONObject().put("role", "user").put("parts", uParts))
            val mParts = JSONArray().put(JSONObject().put("text", prependedAnchorPair.second))
            contents.put(JSONObject().put("role", "model").put("parts", mParts))
            lastRole = "model"
            lastParts = mParts
        }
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
            val genConfig = JSONObject()
            if (includeThinking) {
                genConfig.put("thinkingConfig", JSONObject().put("includeThoughts", true))
            }
            params.maxOutputTokens?.coerceIn(256, 131_072)?.let { genConfig.put("maxOutputTokens", it) }
            if (genConfig.length() > 0) {
                put("generationConfig", genConfig)
            }
            if (includeSearch) {
                put("tools", JSONArray().put(JSONObject().put("google_search", JSONObject())))
            }
        }
    }

    internal fun parseGeminiSse(stream: java.io.InputStream, emit: (StreamEvent) -> Unit) =
        GeminiStreamDecoder.decode(stream, emit)

    /** 查询当前生效渠道的账户余额（依次适配 DeepSeek 账号、RankAI、通用 DeepSeek 格式、OpenRouter、SiliconFlow 及 OneAPI/OpenAI 账单接口）。 */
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

        suspend fun getJson(url: String, useDshHeader: Boolean): JSONObject? {
            val req = Request.Builder()
                .url(url)
                .header("Accept", "application/json")
                .apply {
                    if (useDshHeader) header("x-dsh-auth-token", secret) else header("Authorization", "Bearer $secret")
                }
                .get()
                .build()
            return try {
                quickClient.newCall(req).consumeCancellable { res ->
                    if (!res.isSuccessful) return@consumeCancellable null
                    JSONObject(res.body?.string().orEmpty())
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                null
            }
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
                val bal = d.optNullable("totalBalance")?.toDoubleOrNull()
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
        val picked = list.firstOrNull {
            it.optNullable("currency").equals(preferredCur, true) &&
                (it.optNullable("total_balance")?.toDoubleOrNull() ?: 0.0) > 0.0
        }
            ?: list.firstOrNull { (it.optNullable("total_balance")?.toDoubleOrNull() ?: 0.0) > 0.0 }
            ?: list.firstOrNull { it.optNullable("currency").equals(preferredCur, true) }
            ?: list.first()

        val cur = picked.optNullable("currency") ?: "CNY"
        val totalStr = picked.optNullable("total_balance") ?: "0"
        val totalVal = totalStr.toDoubleOrNull() ?: 0.0
        val lotsArr = o.optJSONArray("granted_lots") ?: JSONArray()
        val lots = List(lotsArr.length()) { i ->
            lotsArr.optJSONObject(i)?.let { lo ->
                GrantedCreditLot(
                    id = lo.optNullable("id") ?: "$i",
                    remainingBalance = lo.optNullable("remaining_balance") ?: lo.optNullable("remaining_credits") ?: "0",
                    expiresAt = lo.optNullable("expires_at"),
                    channelScope = lo.optNullable("channel_scope").orEmpty(),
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

    private fun readAnthropicInlineBase64(file: FileAttachment, maxBytes: Int): Pair<String, String>? {
        val store = attachmentStore ?: return null
        val local = store.localFile(file) ?: return null
        if (local.length() in 1L..maxBytes.toLong()) {
            val bytes = runCatching { local.readBytes() }.getOrNull() ?: return null
            val mime = file.mimeType.ifBlank { if (file.isImage) "image/jpeg" else "application/pdf" }
            return mime to java.util.Base64.getEncoder().encodeToString(bytes)
        }
        if (!file.isImage) return null
        val dataUrl = store.readImageAsDataUrl(file, maxBytes) ?: return null
        val comma = dataUrl.indexOf(',')
        if (comma <= 5 || !dataUrl.startsWith("data:")) return null
        val mime = dataUrl.substring(5, comma).substringBefore(';').ifBlank { "image/jpeg" }
        return mime to dataUrl.substring(comma + 1)
    }

    internal fun buildAnthropicAssistantBlocks(
        reply: ChatMessage,
        isPrefix: Boolean,
        includeThinking: Boolean,
        includeReadLinks: Boolean,
        requireSignedThinking: Boolean = false,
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
                    if (isPrefix && (b.text.isBlank() || (requireSignedThinking && b.signature.isNullOrBlank()))) continue
                    flushText()
                    if (isPrefix && includeThinking && (!requireSignedThinking || !b.signature.isNullOrBlank())) {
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

    companion object {
        private val RANKAI_UNSUPPORTED_TTL_MS = TimeUnit.MINUTES.toMillis(2)
        private val UNSUPPORTED_TTL_MS = TimeUnit.MINUTES.toMillis(10)
        private val SUPPORTED_TTL_MS = TimeUnit.HOURS.toMillis(1)
        private val USAGE_UNSUPPORTED_TTL_MS = TimeUnit.HOURS.toMillis(6)

        const val FILES_BETA_HEADER = ProviderRequests.FILES_BETA_HEADER
        internal fun inlineImageBudgetBytes(): Int =
            (Runtime.getRuntime().maxMemory() / 8).coerceIn(20 * AttachmentPolicy.MIB, 64 * AttachmentPolicy.MIB).toInt()

        const val MAX_REQUEST_IMAGES = DEFAULT_REQUEST_IMAGE_CAP
        const val MAX_OPENAI_INLINE_IMAGES = 16
        const val MAX_TOTAL_OPENAI_INLINE_TEXT_CHARS = 320_000

        private const val SYNTHETIC_CONTINUE_PROMPT =
            "Continue seamlessly from the exact point where your previous response stopped. Do not repeat any text already written, and do not add any preamble."

        // Compatibility entry points for existing callers. Transport internals use the same pure policies.
        fun normalizeOrigin(raw: String): String = ProviderEndpoints.normalizeOrigin(raw)

        fun resolveAnthropicMode(
            rawBaseUrl: String,
            useAccount: Boolean,
            isRankAiFree: Boolean = false,
        ): AnthropicWireMode = ProviderEndpoints.resolveAnthropicMode(rawBaseUrl, useAccount, isRankAiFree)

        fun resolveAnthropicEndpoint(
            rawBaseUrl: String,
            useAccount: Boolean,
            path: String,
            isRankAiFree: Boolean = false,
        ): String = ProviderEndpoints.resolveAnthropicEndpoint(rawBaseUrl, useAccount, path, isRankAiFree)

        fun resolveOpenAIEndpoint(rawBaseUrl: String, endpoint: String = "chat/completions"): String =
            ProviderEndpoints.resolveOpenAIEndpoint(rawBaseUrl, endpoint)

        fun resolveGeminiBaseUrl(raw: String): String = ProviderEndpoints.resolveGeminiBaseUrl(raw)

        fun resolveGeminiStreamUrl(rawBase: String, rawModel: String): String =
            ProviderEndpoints.resolveGeminiStreamUrl(rawBase, rawModel)

        fun fnv1a32Fingerprint(secret: String): String = FileReferenceScope.fnv1a32Fingerprint(secret)

        fun providerScope(protocol: ApiProtocol, baseUrl: String, secret: String, useAccount: Boolean): String =
            FileReferenceScope.providerScope(protocol, baseUrl, secret, useAccount)

        fun isServerIdUsable(serverId: String?, scope: String?, currentScope: String, isOpenAI: Boolean): Boolean =
            FileReferenceScope.isServerIdUsable(serverId, scope, currentScope, isOpenAI)

        fun isDeepSeekHost(url: String): Boolean = ProviderEndpoints.isDeepSeekHost(url)
        fun isRankAIHost(url: String): Boolean = ProviderEndpoints.isRankAIHost(url)
        fun isOpenAIOfficialHost(url: String): Boolean = ProviderEndpoints.isOpenAIOfficialHost(url)
        fun isAnthropicOfficialHost(url: String): Boolean = ProviderEndpoints.isAnthropicOfficialHost(url)
        fun isKnownDeepSeekFilesHost(url: String): Boolean = ProviderEndpoints.isKnownDeepSeekFilesHost(url)

        internal fun isBrokenSocketTransportError(e: Throwable): Boolean {
            val msg = e.message.orEmpty().lowercase()
            val cause = e.cause
            return e is java.io.EOFException ||
                e is okhttp3.internal.http2.ConnectionShutdownException ||
                e is okhttp3.internal.http2.StreamResetException ||
                cause is okhttp3.internal.http2.ConnectionShutdownException ||
                cause is okhttp3.internal.http2.StreamResetException ||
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
            if (e is StreamNotSent && e.cause != null) {
                return friendlyNetworkErrorMessage(e.cause!!, locale, receivedAnyContent)
            }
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
