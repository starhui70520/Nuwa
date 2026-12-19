package com.rankchord.nuwa.nativeapp.ui.components

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.thumbnailSampleSize
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import okhttp3.Dns
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.InetAddress
import java.net.UnknownHostException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

/**
 * 模块职责：联网搜索引用来源站点图标（Favicon）的安全并发加载、在途请求合并（Request Coalescing）与内存 LRU 缓存器。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ReplyProcessView` 中的搜索来源列表与徽标组件调用 [prefetchFavicons] 及 [loadFaviconCoalesced]；低内存回调调用 [trimFaviconMemoryCache]。
 * - 下游依赖：调用 [FaviconSource] 执行同站候选 URL 构造、公网 IP 校验与流式限长读取，调用 [FaviconIco] 解码 `.ico` 格式。
 *
 * 网络安全（抗 SSRF）与内存性能约束：
 * - 专用 `faviconHttpClient` 禁用所有 HTTP/HTTPS 自动重定向，并在自定义 `Dns` 解析阶段强校验所有解析 IP 均为公网单播地址（[isPublicFaviconAddress]），防止恶意搜索结果探测内网服务。
 * - 全局 `Semaphore(4)` 限制并发下载数，`faviconInFlight` 按 `cacheKey` 合并同一站点的并发拉取；失败 URL 记入 5 分钟负缓存（上限 256 条）避免列表滚动反复重试死链。
 * - 位图先通过 `inJustDecodeBounds` 计算采样率，超过 96px 的大图统一缩放到 64x64 并立即 `recycle()` 临时原图，LRU 缓存上限固定为 160 张。
 */

internal val faviconBitmapCache = LruCache<String, Bitmap>(160)
private val faviconPermits = Semaphore(4)
private val faviconScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
private val faviconInFlight = ConcurrentHashMap<String, Deferred<Bitmap?>>()
private val failedFaviconUrls = object : LinkedHashMap<String, Long>(128, 0.75f, true) {
    override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Long>?): Boolean = size > 256
}
private val failedFaviconLock = Any()

private val faviconHttpClient: OkHttpClient by lazy {
    OkHttpClient.Builder()
        .connectTimeout(2500, TimeUnit.MILLISECONDS)
        .readTimeout(3500, TimeUnit.MILLISECONDS)
        .callTimeout(6, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .retryOnConnectionFailure(false)
        .dns(object : Dns {
            override fun lookup(hostname: String): List<InetAddress> {
                val resolved = Dns.SYSTEM.lookup(hostname)
                if (resolved.isEmpty() || !resolved.all(::isPublicFaviconAddress)) {
                    throw UnknownHostException("Non-public favicon address")
                }
                return resolved
            }
        })
        .build()
}

private const val FAVICON_USER_AGENT =
    "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"

/** 清空进程内 Favicon 位图 LRU 缓存与失败 URL 负缓存（供系统内存紧张时主动释放）。 */
fun trimFaviconMemoryCache() {
    faviconBitmapCache.evictAll()
    synchronized(failedFaviconLock) { failedFaviconUrls.clear() }
}

private fun isFaviconMarkedFailed(url: String): Boolean = synchronized(failedFaviconLock) {
    val failedAt = failedFaviconUrls[url] ?: return false
    if (System.currentTimeMillis() - failedAt > 5 * 60_000L) {
        failedFaviconUrls.remove(url)
        return false
    }
    true
}

private fun markFaviconFailed(url: String) = synchronized(failedFaviconLock) {
    failedFaviconUrls[url] = System.currentTimeMillis()
}

private fun decodeDataUriFavicon(raw: String?): Bitmap? {
    if (raw == null || raw.length > MAX_FAVICON_DATA_URI) return null
    val trimmed = raw.trim()
    if (!trimmed.startsWith("data:image/", ignoreCase = true)) return null
    val comma = trimmed.indexOf(',')
    if (comma <= 0 || !trimmed.substring(0, comma).contains(";base64", ignoreCase = true)) return null
    val bytes = runCatching {
        android.util.Base64.decode(trimmed.substring(comma + 1), android.util.Base64.DEFAULT)
    }.getOrNull() ?: return null
    return runCatching { decodeFaviconBitmap(bytes) }.getOrNull()
}

private fun decodeSampledFavicon(bytes: ByteArray, offset: Int, length: Int): Bitmap? {
    if (!icoRangeFits(bytes.size, offset, length)) return null
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, offset, length, bounds)
    val sample = thumbnailSampleSize(bounds.outWidth, bounds.outHeight, 96) ?: return null
    return BitmapFactory.decodeByteArray(bytes, offset, length, BitmapFactory.Options().apply { inSampleSize = sample })
}

private fun decodeFaviconBitmap(bytes: ByteArray): Bitmap? {
    if (bytes.isEmpty() || bytes.size > MAX_FAVICON_BYTES) return null
    // Reject HTML / XML / SVG / JSON error payloads immediately.
    val firstNonWs = bytes.firstOrNull { it != 0x20.toByte() && it != 0x09.toByte() && it != 0x0A.toByte() && it != 0x0D.toByte() }
    if (firstNonWs == '<'.code.toByte() || firstNonWs == '{'.code.toByte()) return null
    val rawBmp = decodeSampledFavicon(bytes, 0, bytes.size) ?: run {
        val ico = selectBestIcoEntry(bytes) ?: return null
        if (ico.isPng) {
            decodeSampledFavicon(bytes, ico.offset, ico.size)
        } else {
            val (w, h, pixels) = decodeIcoDibToArgb(bytes, ico) ?: return null
            Bitmap.createBitmap(pixels, w, h, Bitmap.Config.ARGB_8888)
        }
    } ?: return null
    return if (rawBmp.width > 96 || rawBmp.height > 96) {
        val scaled = Bitmap.createScaledBitmap(rawBmp, 64, 64, true)
        if (scaled !== rawBmp) rawBmp.recycle()
        scaled
    } else {
        rawBmp
    }
}

private fun fetchFaviconBitmap(url: String): Bitmap? {
    if (isFaviconMarkedFailed(url)) return null
    val bmp = runCatching {
        val req = Request.Builder()
            .url(url)
            .header("User-Agent", FAVICON_USER_AGENT)
            .header("Accept", "image/avif,image/webp,image/png,image/jpeg,image/x-icon,image/*;q=0.8")
            .get()
            .build()
        faviconHttpClient.newCall(req).execute().use { res ->
            if (!res.isSuccessful) return@use null
            val body = res.body ?: return@use null
            val bytes = body.byteStream().use { readFaviconBytes(it, body.contentLength()) } ?: return@use null
            decodeFaviconBitmap(bytes)
        }
    }.onFailure { err ->
        if (err is CancellationException) throw err
    }.getOrNull()
    if (bmp == null) markFaviconFailed(url)
    return bmp
}

internal fun faviconHostKey(pageUrl: String): String? =
    extractHostFromUrl(pageUrl)?.let { "host:$it" }

private fun cacheFavicon(cacheKey: String, hostKey: String?, bmp: Bitmap): Bitmap {
    // Store under a single canonical key per site instead of 3 duplicate references in the 160-slot LRU.
    faviconBitmapCache.put(hostKey ?: cacheKey, bmp)
    return bmp
}

/** 为一批联网搜索结果异步预取尚未命中内存缓存的站点图标。 */
internal fun prefetchFavicons(items: List<WebSearchResultItem>) {
    for (item in items) {
        val candidates = buildFaviconCandidateUrls(item.siteIcon, item.url)
        val hostKey = faviconHostKey(item.url)
        val cacheKey = candidates.firstOrNull() ?: hostKey ?: item.url
        val cached = faviconBitmapCache.get(cacheKey)
            ?: hostKey?.let { faviconBitmapCache.get(it) }
            ?: candidates.firstNotNullOfOrNull { faviconBitmapCache.get(it) }
        if (cached == null && (candidates.isNotEmpty() || !item.siteIcon.isNullOrBlank())) {
            loadFaviconCoalesced(cacheKey, hostKey, item.siteIcon, candidates)
        }
    }
}

/**
 * 按 `cacheKey` 合并并发请求加载站点图标：优先尝试 `data:image` Base64 内联图标，随后按优先级轮询同站候选 HTTPS URL。
 * 采用 `CoroutineStart.LAZY` 确保任务先写入 `faviconInFlight` 再启动，保证极速完成时 `finally` 也能可靠移除自身条目。
 */
internal fun loadFaviconCoalesced(
    cacheKey: String,
    hostKey: String?,
    siteIcon: String?,
    candidates: List<String>,
): Deferred<Bitmap?> {
    val coalescingKey = hostKey ?: cacheKey
    val task = faviconInFlight.computeIfAbsent(coalescingKey) {
        // Start after registration so even an immediate cache hit can clean up its entry.
        faviconScope.async(start = CoroutineStart.LAZY) {
            try {
                faviconPermits.withPermit {
                    (hostKey?.let { faviconBitmapCache.get(it) } ?: faviconBitmapCache.get(cacheKey))?.let {
                        return@withPermit it
                    }
                    decodeDataUriFavicon(siteIcon)?.let { return@withPermit cacheFavicon(cacheKey, hostKey, it) }
                    for (url in candidates) {
                        val bmp = faviconBitmapCache.get(url) ?: fetchFaviconBitmap(url) ?: continue
                        return@withPermit cacheFavicon(cacheKey, hostKey, bmp)
                    }
                    null
                }
            } finally {
                faviconInFlight.remove(coalescingKey)
            }
        }
    }
    task.start()
    return task
}
