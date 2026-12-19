package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.network.consumeCancellable
import com.rankchord.nuwa.nativeapp.ui.components.isPublicFaviconAddress
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Dns
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.Locale
import java.util.UUID
import java.util.concurrent.TimeUnit

/**
 * 模块职责：DeepSeek 公开分享链接（`/share/<id>` 或 `/a/chat/s/<id>`）在线拉取解析器与远程备份包 URL 流式下载桥接器。
 * 调用链与依赖：由分享链接/剪贴板导入入口调用；下游调用 [ArchiveSessionReader] 解析在线分享 JSON，或委托 [HistoryFileReader.withFile] 流式导入下载落盘的远程备份包（`.zip` / `.json` / `.nuwa` / `.gz`），并通过 [isPublicFaviconAddress] 逐跳校验公网 DNS 地址阻断 SSRF 重定向。
 * 核心约束与容错边界：
 * 1. 远程文件流式下载至私有缓存临时文件，硬上限 [MAX_REMOTE_ARCHIVE_BYTES]（512 MiB），全程使用 [consumeCancellable] 响应协程取消并在 `finally` 中强制清理临时下载文件。
 * 2. 禁用盲目跨主机 `followRedirects(true)`，手动限制最多 [MAX_REDIRECT_HOPS] 跳重定向并对每一跳的目标主机执行公网 IP 校验（拒绝 `127.0.0.1`、私网、链路本地与回环地址）；对 HTTP 429/502/503/504 瞬态网关错误使用非阻塞 `delay(1200L)` 退避重试一次。
 * 3. 分享导入的会话每次生成全新随机 UUID（防止同一公开分享链接覆盖既有记录），并在原分享标题为空或通用占位词时自动提取首轮提问或首个附件名作为标题。
 */
internal object SharedHistoryReader {
    private const val MAX_REMOTE_ARCHIVE_BYTES = 512L * 1024L * 1024L
    private const val MAX_REDIRECT_HOPS = 5
    private const val SHARE_BROWSER_USER_AGENT =
        "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"

    private val publicOnlyDns = object : Dns {
        override fun lookup(hostname: String): List<InetAddress> {
            val normalized = hostname.trim().lowercase(Locale.ROOT)
            if (normalized.isEmpty() || normalized == "localhost" || normalized.endsWith(".localhost") || normalized.endsWith(".local")) {
                throw UnknownHostException("不允许访问本地或内网主机：$hostname")
            }
            val addresses = Dns.SYSTEM.lookup(hostname)
            if (addresses.isEmpty() || addresses.any { !isPublicFaviconAddress(it) }) {
                throw UnknownHostException("不允许访问非公网地址：$hostname")
            }
            return addresses
        }
    }

    private val httpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(90, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .dns(publicOnlyDns)
        .build()

    /** 校验目标 URL 的协议与解析出的全部 DNS IP 均为安全公网地址，防止直连内网或 `302 -> 127.0.0.1` SSRF 攻击。 */
    internal fun validatePublicTargetUrl(rawUrl: String): HttpUrl {
        val parsed = rawUrl.toHttpUrlOrNull()
            ?: throw IllegalStateException("链接格式无效，请检查后重试")
        val scheme = parsed.scheme.lowercase(Locale.ROOT)
        if (scheme != "http" && scheme != "https") {
            throw IllegalStateException("仅支持 HTTP / HTTPS 链接")
        }
        val host = parsed.host.trim().lowercase(Locale.ROOT)
        if (host.isEmpty() || host == "localhost" || host.endsWith(".localhost") || host.endsWith(".local")) {
            throw IllegalStateException("不允许访问本地或内网链接地址")
        }
        val resolved = try {
            InetAddress.getAllByName(parsed.host)
        } catch (e: UnknownHostException) {
            throw IllegalStateException("无法解析链接主机地址（${parsed.host}）", e)
        }
        if (resolved.isEmpty() || resolved.any { !isPublicFaviconAddress(it) }) {
            throw IllegalStateException("安全拦截：不允许访问内网或保留地址")
        }
        return parsed
    }

    private sealed interface RemoteDownloadOutcome {
        data class ShareIdFound(val shareId: String) : RemoteDownloadOutcome
        data class DownloadedFile(val bytesRead: Long) : RemoteDownloadOutcome
    }

    /**
     * 解析用户输入的分享口令、分享 URL 或远程导出包下载链接 [rawInput]，并在 IO 线程作用域内向 [consume] 交付 [HistoryImportSource]。
     */
    internal suspend fun withShareInput(
        rawInput: String,
        cache: File,
        attachmentStore: AttachmentStore,
        onStage: (String) -> Unit,
        consume: suspend (HistoryImportSource) -> Unit,
    ) = withContext(Dispatchers.IO) {
        suspend fun acceptShare(id: String) = consume(HistoryImportSource.of(listOf(fetchShareSession(id))))

        val shareId = extractShareId(rawInput)
        if (shareId != null) {
            onStage("正在获取分享对话...")
            return@withContext acceptShare(shareId)
        }
        val urlMatch = Regex("""https?://[^\s<>"'`）)】》]+""").find(rawInput)
            ?: throw IllegalStateException("未识别到有效的 DeepSeek 分享链接或导出包地址")
        val targetUrl = urlMatch.value.trimEnd('.', ',', ';', ':', '!', '?', '。', '，', '；', '：', '！', '？')
        var currentUrl = validatePublicTargetUrl(targetUrl)
        onStage("正在下载链接内容...")

        val tmp = File.createTempFile("nuwa-url-import-", ".download", cache)
        // consumeCancellable 的读取闭包不是挂起函数，不能在里面再取协程上下文。先抓住 Job，读流时用它检查取消。
        val downloadJob = currentCoroutineContext()[Job]
        try {
            var outcome: RemoteDownloadOutcome? = null
            var hop = 0
            // withContext 是 inline。当前 Kotlin 版本不允许在它的闭包里写 break / continue。
            while (outcome == null && hop <= MAX_REDIRECT_HOPS) {
                currentCoroutineContext().ensureActive()
                val shareFromUrl = extractShareId(currentUrl.toString())
                if (shareFromUrl != null) {
                    outcome = RemoteDownloadOutcome.ShareIdFound(shareFromUrl)
                } else {
                val req = Request.Builder()
                    .url(currentUrl)
                    .header("User-Agent", SHARE_BROWSER_USER_AGENT)
                    .header("Accept", "*/*")
                    .get()
                    .build()
                var redirectTarget: HttpUrl? = null
                val hopOutcome = httpClient.newCall(req).consumeCancellable { res ->
                    if (res.code in setOf(301, 302, 303, 307, 308)) {
                        val location = res.header("Location")?.trim()?.takeIf { it.isNotEmpty() }
                            ?: throw IllegalStateException("重定向链接缺少目标地址（HTTP ${res.code}）")
                        if (hop >= MAX_REDIRECT_HOPS) {
                            throw IllegalStateException("链接重定向次数过多，已取消访问")
                        }
                        val nextResolved = currentUrl.resolve(location)
                            ?: throw IllegalStateException("重定向目标地址无效")
                        extractShareId(nextResolved.toString())?.let { id ->
                            return@consumeCancellable RemoteDownloadOutcome.ShareIdFound(id)
                        }
                        redirectTarget = validatePublicTargetUrl(nextResolved.toString())
                        return@consumeCancellable null
                    }
                    val finalUrl = res.request.url.toString()
                    extractShareId(finalUrl)?.let { id ->
                        return@consumeCancellable RemoteDownloadOutcome.ShareIdFound(id)
                    }
                    if (res.code in setOf(403, 404, 410)) {
                        throw IllegalStateException("链接已失效或已过期（HTTP ${res.code}）")
                    }
                    if (!res.isSuccessful) {
                        throw IllegalStateException("下载失败（HTTP ${res.code}）")
                    }
                    val body = res.body ?: throw IllegalStateException("链接内容为空")
                    var totalRead = 0L
                    body.byteStream().use { ins ->
                        FileOutputStream(tmp).use { out ->
                            val buf = ByteArray(32 * 1024)
                            var reading = true
                            while (reading) {
                                downloadJob?.ensureActive()
                                val r = ins.read(buf)
                                if (r <= 0) {
                                    reading = false
                                } else {
                                totalRead += r
                                if (totalRead > MAX_REMOTE_ARCHIVE_BYTES) {
                                    throw IllegalStateException("远程备份包超过 512 MB 上限")
                                }
                                out.write(buf, 0, r)
                                }
                            }
                        }
                    }
                    if (totalRead <= 0L) throw IllegalStateException("链接内容为空")
                    RemoteDownloadOutcome.DownloadedFile(totalRead)
                }
                if (hopOutcome != null) {
                    outcome = hopOutcome
                } else {
                    currentUrl = checkNotNull(redirectTarget)
                    hop += 1
                }
                }
            }

            when (val settled = checkNotNull(outcome) { "下载未返回有效结果" }) {
                is RemoteDownloadOutcome.ShareIdFound -> {
                    onStage("正在获取分享对话...")
                    return@withContext acceptShare(settled.shareId)
                }
                is RemoteDownloadOutcome.DownloadedFile -> {
                    val probe = ArchiveFormat.probeArchiveFile(tmp)
                    val isSupportedArchive = probe.format in setOf(
                        DetectedArchiveFormat.ZIP,
                        DetectedArchiveFormat.ZIP_WITH_PREAMBLE,
                        DetectedArchiveFormat.JSON,
                        DetectedArchiveFormat.GZIP,
                    )
                    if (isSupportedArchive) {
                        onStage("正在解析对话备份包...")
                        try {
                            return@withContext HistoryFileReader.withFile(tmp, cache, attachmentStore, { count, _ ->
                                onStage("正在读取备份（$count 条对话）")
                            }, consume)
                        } catch (e: CancellationException) {
                            throw e
                        } catch (archiveErr: Exception) {
                            // If a small JSON landing response was actually a share-wrapper payload rather than an archive, try extracting shareId
                            if (probe.format == DetectedArchiveFormat.JSON && settled.bytesRead <= 512 * 1024) {
                                val text = runCatching { tmp.readBytes().toString(Charsets.UTF_8) }.getOrDefault("")
                                extractShareId(text)?.let { id ->
                                    onStage("正在获取分享对话...")
                                    return@withContext acceptShare(id)
                                }
                            }
                            throw archiveErr
                        }
                    }
                    if (settled.bytesRead <= 512 * 1024) {
                        val html = tmp.readBytes().toString(Charsets.UTF_8)
                        extractShareId(html)?.let { id ->
                            onStage("正在获取分享对话...")
                            return@withContext acceptShare(id)
                        }
                    }
                }
            }
            throw IllegalStateException("该链接不是有效的 DeepSeek 分享链接或对话备份包")
        } finally {
            runCatching { tmp.delete() }
        }
    }

    /** 从任意包含 DeepSeek 分享路径的文本或裸分享令牌（8..64 位安全字符）中提取 `shareId`。 */
    internal fun extractShareId(input: String): String? {
        Regex("""(?:https?://)?(?:[a-z0-9-]+\.)*deepseek\.com/(?:a/chat/s|share)/([A-Za-z0-9_-]{4,64})""", RegexOption.IGNORE_CASE)
            .find(input)?.let { return it.groupValues[1] }
        val trimmed = input.trim()
        if (Regex("""^[A-Za-z0-9_-]{8,64}$""").matches(trimmed)) return trimmed
        return null
    }

    /** 请求 DeepSeek 公开分享接口拉取对话正文 JSON 并解码为独立新 [ChatSession]（含瞬态 HTTP 5xx/429 单次非阻塞协程退避重试）。 */
    private suspend fun fetchShareSession(shareId: String): ChatSession {
        val encodedId = java.net.URLEncoder.encode(shareId, "UTF-8")
        val url = "https://chat.deepseek.com/api/v0/share/content?share_id=$encodedId"
        val referer = "https://chat.deepseek.com/share/$encodedId"
        var lastCode = 0
        for (attempt in 0..1) {
            currentCoroutineContext().ensureActive()
            val req = Request.Builder()
                .url(url)
                .header("Accept", "application/json, text/plain, */*")
                .header("User-Agent", SHARE_BROWSER_USER_AGENT)
                .header("Referer", referer)
                .header("Accept-Language", "zh-CN,zh;q=0.9,en;q=0.8")
                .get()
                .build()
            val session = httpClient.newCall(req).consumeCancellable { res ->
                lastCode = res.code
                if (res.code in setOf(429, 502, 503, 504) && attempt == 0) {
                    return@consumeCancellable null
                }
                if (!res.isSuccessful) throw IllegalStateException("获取分享内容失败（HTTP ${res.code}）")
                val root = JSONObject(res.body?.string().orEmpty())
                val data = root.optJSONObject("data")
                if (root.optInt("code", -1) != 0 || data == null || data.optInt("biz_code", -1) != 0) {
                    throw IllegalStateException(data?.textOr("biz_msg")?.takeIf { it.isNotBlank() } ?: "分享链接已失效或无法访问")
                }
                val biz = data.optJSONObject("biz_data") ?: throw IllegalStateException("分享数据为空")
                val parsed = ArchiveSessionReader.read(biz, { null }, ArchiveTimestamps())
                val genericTitles = setOf("", "Shared Conversation", "来自分享的对话")
                val resolvedTitle = if (parsed.title.trim() in genericTitles) {
                    val userMsgs = parsed.visibleMessages().filter { it.role == "user" }
                    val firstPrompt = userMsgs.firstOrNull { it.content.isNotBlank() }?.content
                        ?.replace(Regex("""\s+"""), " ")?.trim()?.take(28)
                    val firstFile = userMsgs.firstOrNull { it.files.isNotEmpty() }?.files?.firstOrNull()?.name
                        ?.trim()?.take(28)
                    firstPrompt?.takeIf { it.isNotEmpty() }
                        ?: firstFile?.takeIf { it.isNotEmpty() }
                        ?: "分享导入的对话"
                } else parsed.title
                parsed.copy(id = UUID.randomUUID().toString(), title = resolvedTitle)
            }
            if (session != null) return session
            delay(1200L)
        }
        throw IllegalStateException("获取分享内容失败（HTTP $lastCode）")
    }
}
