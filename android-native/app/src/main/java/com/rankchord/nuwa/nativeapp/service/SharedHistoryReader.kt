package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.TimeUnit

/** Resolve a public share or stage a downloaded backup for the scoped local reader. */
internal object SharedHistoryReader {
    private const val MAX_REMOTE_ARCHIVE_BYTES = 512L * 1024L * 1024L
    private const val SHARE_BROWSER_USER_AGENT =
        "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"

    private val httpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(90, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()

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
        onStage("正在下载链接内容...")
        val req = Request.Builder()
            .url(targetUrl)
            .header("User-Agent", SHARE_BROWSER_USER_AGENT)
            .header("Accept", "*/*")
            .get()
            .build()
        httpClient.newCall(req).execute().use { res ->
            val finalUrl = res.request.url.toString()
            extractShareId(finalUrl)?.let { id ->
                onStage("正在获取分享对话...")
                return@withContext acceptShare(id)
            }
            if (res.code in setOf(403, 404, 410)) {
                throw IllegalStateException("链接已失效或已过期（HTTP ${res.code}）")
            }
            if (!res.isSuccessful) {
                throw IllegalStateException("下载失败（HTTP ${res.code}）")
            }
            val body = res.body ?: throw IllegalStateException("链接内容为空")
            val tmp = File.createTempFile("nuwa-url-import-", ".download", cache)
            try {
                var totalRead = 0L
                val magic = ByteArray(4)
                var magicFilled = 0
                body.byteStream().use { ins ->
                    FileOutputStream(tmp).use { out ->
                        val buf = ByteArray(32 * 1024)
                        while (true) {
                            val r = ins.read(buf)
                            if (r <= 0) break
                            totalRead += r
                            if (totalRead > MAX_REMOTE_ARCHIVE_BYTES) {
                                throw IllegalStateException("远程备份包超过 512 MB 上限")
                            }
                            if (magicFilled < 4) {
                                val copyLen = minOf(4 - magicFilled, r)
                                System.arraycopy(buf, 0, magic, magicFilled, copyLen)
                                magicFilled += copyLen
                            }
                            out.write(buf, 0, r)
                        }
                    }
                }
                if (totalRead <= 0L) throw IllegalStateException("链接内容为空")
                val isZip = magicFilled >= 4 && magic[0] == 0x50.toByte() && magic[1] == 0x4B.toByte() &&
                    (magic[2] == 0x03.toByte() || magic[2] == 0x05.toByte())
                if (isZip) {
                    onStage("正在解析对话压缩包...")
                    return@withContext HistoryFileReader.withFile(tmp, cache, attachmentStore, { count, _ ->
                        onStage("正在读取备份（$count 条对话）")
                    }, consume)
                }
                if (totalRead <= 512 * 1024) {
                    val html = tmp.readBytes().toString(Charsets.UTF_8)
                    extractShareId(html)?.let { id ->
                        onStage("正在获取分享对话...")
                        return@withContext acceptShare(id)
                    }
                }
            } finally {
                runCatching { tmp.delete() }
            }
            throw IllegalStateException("该链接不是有效的 DeepSeek 分享链接或对话备份包")
        }
    }

    private fun extractShareId(input: String): String? {
        Regex("""(?:https?://)?(?:[a-z0-9-]+\.)*deepseek\.com/(?:a/chat/s|share)/([A-Za-z0-9_-]{4,64})""", RegexOption.IGNORE_CASE)
            .find(input)?.let { return it.groupValues[1] }
        val trimmed = input.trim()
        if (Regex("""^[A-Za-z0-9_-]{8,64}$""").matches(trimmed)) return trimmed
        return null
    }

    private fun fetchShareSession(shareId: String): ChatSession {
        val encodedId = java.net.URLEncoder.encode(shareId, "UTF-8")
        val url = "https://chat.deepseek.com/api/v0/share/content?share_id=$encodedId"
        val referer = "https://chat.deepseek.com/share/$encodedId"
        var lastCode = 0
        for (attempt in 0..1) {
            val req = Request.Builder()
                .url(url)
                .header("Accept", "application/json, text/plain, */*")
                .header("User-Agent", SHARE_BROWSER_USER_AGENT)
                .header("Referer", referer)
                .header("Accept-Language", "zh-CN,zh;q=0.9,en;q=0.8")
                .get()
                .build()
            httpClient.newCall(req).execute().use { res ->
                lastCode = res.code
                if (res.code in setOf(429, 502, 503, 504) && attempt == 0) {
                    Thread.sleep(1200L)
                    return@use
                }
                if (!res.isSuccessful) throw IllegalStateException("获取分享内容失败（HTTP ${res.code}）")
                val root = JSONObject(res.body?.string().orEmpty())
                val data = root.optJSONObject("data")
                if (root.optInt("code", -1) != 0 || data == null || data.optInt("biz_code", -1) != 0) {
                    throw IllegalStateException(data?.textOr("biz_msg")?.takeIf { it.isNotBlank() } ?: "分享链接已失效或无法访问")
                }
                val biz = data.optJSONObject("biz_data") ?: throw IllegalStateException("分享数据为空")
                val session = ArchiveSessionReader.read(biz, { null }, ArchiveTimestamps())
                val genericTitles = setOf("", "Shared Conversation", "来自分享的对话")
                val resolvedTitle = if (session.title.trim() in genericTitles) {
                    val userMsgs = session.visibleMessages().filter { it.role == "user" }
                    val firstPrompt = userMsgs.firstOrNull { it.content.isNotBlank() }?.content
                        ?.replace(Regex("""\s+"""), " ")?.trim()?.take(28)
                    val firstFile = userMsgs.firstOrNull { it.files.isNotEmpty() }?.files?.firstOrNull()?.name
                        ?.trim()?.take(28)
                    firstPrompt?.takeIf { it.isNotEmpty() }
                        ?: firstFile?.takeIf { it.isNotEmpty() }
                        ?: "分享导入的对话"
                } else session.title
                return session.copy(id = UUID.randomUUID().toString(), title = resolvedTitle)
            }
        }
        throw IllegalStateException("获取分享内容失败（HTTP $lastCode）")
    }
}
