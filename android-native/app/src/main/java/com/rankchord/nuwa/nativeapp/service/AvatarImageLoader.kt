package com.rankchord.nuwa.nativeapp.service

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.setValue
import com.rankchord.nuwa.nativeapp.network.RankChordAccountService
import java.io.File
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * 模块职责：RankChord 账号头像的受控 HTTPS 下载、两级缓存（内存 LRU + 私有磁盘缓存）与登录态切换世代隔离器。
 * 调用链与依赖：由个人中心与顶栏账号头像 UI 组件调用；依赖 [RankChordAccountService] 获取授信源域名与 User-Agent。
 * 核心约束与容错边界：
 * 1. 来源与传输安全：[resolveUrl] 仅允许相对于 `ACCOUNT_ORIGIN` 解析后仍为 HTTPS 且不含 URL 用户名/密码段的地址，并禁用跨协议 SSL 重定向，体积上限 8 MiB。
 * 2. 跨账号世代隔离：登出或切换账号调用 [evictAll] 时在同步锁 `boundary` 内递增 Compose 可观察 [revision]、清空内存缓存并将旧磁盘目录原子重命名为待异步销毁的 `old-avatars-*` 隔离目录；任何旧世代在途网络响应写回前比对 `expected != revision` 即直接丢弃，绝不污染新登录态。
 */
internal object AvatarImageLoader {
    private const val MAX_BYTES = 8 * 1024 * 1024
    private val cache = LruCache<String, Bitmap>(24)
    private val boundary = Any()
    private var diskEnabled = true
    var revision by mutableLongStateOf(0L)
        private set

    private val client by lazy {
        OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).readTimeout(20, TimeUnit.SECONDS)
            .followSslRedirects(false).build()
    }

    /** 将相对或绝对头像地址相对于账号服务根源解析为安全的 HTTPS URL 字符串。 */
    fun resolveUrl(raw: String?): String? {
        val value = raw?.trim()?.takeIf(String::isNotBlank) ?: return null
        val origin = RankChordAccountService.ACCOUNT_ORIGIN.toHttpUrlOrNull() ?: return null
        return origin.resolve(value)?.takeIf {
            it.isHttps && it.username.isEmpty() && it.password.isEmpty()
        }?.toString()
    }

    /** 同步读取内存缓存中的头像位图。 */
    fun peekMemory(url: String): Bitmap? = cache.get(url)

    /** 内存吃紧时清空内存头像缓存（保留磁盘缓存）。 */
    fun trimMemory() = cache.evictAll()

    /** 登录态变更时递增缓存世代号、清空内存缓存并原子剥离异步清理旧磁盘头像目录。 */
    fun evictAll(context: Context) {
        val root = File(context.cacheDir, "avatars")
        val old = synchronized(boundary) {
            revision++
            cache.evictAll()
            val detached = File(context.cacheDir, "old-avatars-${UUID.randomUUID()}")
            diskEnabled = !root.exists() || root.renameTo(detached)
            detached.takeIf { diskEnabled && it.isDirectory }
        }
        // Delete only a detached cache. Never let delayed cleanup remove the next login's files.
        if (old != null) Dispatchers.IO.dispatch(kotlin.coroutines.EmptyCoroutineContext) {
            runCatching {
                old.listFiles().orEmpty().forEach { if (it.isFile) it.delete() }
                old.delete()
            }
        }
    }

    /**
     * 按期望登录世代 [expected] 加载头像位图（内存 -> 磁盘 -> 网络下载降采样至 <= 512px），并在写回缓存前二次校验世代未发生切换。
     */
    suspend fun load(context: Context, url: String, expected: Long): Bitmap? = withContext(Dispatchers.IO) {
        val disk = File(context.cacheDir, "avatars")
        val hash = MessageDigest.getInstance("SHA-256").digest(url.toByteArray())
            .joinToString("") { "%02x".format(it) }.take(24)
        val target = File(disk, "$hash.img")
        val local = synchronized(boundary) {
            if (expected != revision) return@withContext null
            cache.get(url)?.let { return@withContext it }
            if (diskEnabled && target.length() in 1..MAX_BYTES.toLong()) {
                runCatching { target.inputStream() }.getOrNull()
            } else null
        }
        val fromDisk = local?.use { runCatching { decode(it.readBytes()) }.getOrNull() }
        val bytes = if (fromDisk == null) download(url) ?: return@withContext null else null
        val image = fromDisk ?: decode(requireNotNull(bytes)) ?: return@withContext null
        // Do not hold the login boundary while writing a multi-megabyte image.
        val temp = if (bytes == null) null else runCatching {
            val (part, output) = synchronized(boundary) {
                if (expected != revision || !diskEnabled) return@runCatching null
                disk.mkdirs()
                // Open while this revision owns the directory. Never reopen a detached path.
                val file = File.createTempFile("avatar-", ".part", disk)
                file to file.outputStream()
            }
            try {
                output.use { it.write(bytes) }
                part
            } catch (error: Exception) {
                part.delete()
                throw error
            }
        }.getOrNull()
        try {
            synchronized(boundary) {
                if (expected != revision) return@withContext null
                cache.put(url, image)
                if (diskEnabled && temp != null) runCatching { check(temp.renameTo(target)) }
            }
            image
        } finally {
            temp?.delete()
        }
    }

    private fun download(url: String): ByteArray? = runCatching {
        val request = Request.Builder().url(url).header("User-Agent", RankChordAccountService.USER_AGENT).build()
        client.newCall(request).execute().use { response ->
            if (!response.isSuccessful) return@use null
            val body = response.body ?: return@use null
            if (body.contentLength() > MAX_BYTES || body.source().request(MAX_BYTES + 1L)) return@use null
            body.bytes().takeIf { it.isNotEmpty() }
        }
    }.getOrNull()

    private fun decode(bytes: ByteArray): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        val longest = maxOf(bounds.outWidth, bounds.outHeight)
        if (longest <= 0) return null
        var sample = 1
        while (longest / sample > 512) sample *= 2
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
    }
}
