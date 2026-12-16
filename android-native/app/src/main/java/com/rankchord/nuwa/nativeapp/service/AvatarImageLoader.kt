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

/** Account pictures are disposable. A response from a previous login may never repopulate this cache. */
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

    fun resolveUrl(raw: String?): String? {
        val value = raw?.trim()?.takeIf(String::isNotBlank) ?: return null
        val origin = RankChordAccountService.ACCOUNT_ORIGIN.toHttpUrlOrNull() ?: return null
        return origin.resolve(value)?.takeIf {
            it.isHttps && it.username.isEmpty() && it.password.isEmpty()
        }?.toString()
    }

    fun peekMemory(url: String): Bitmap? = cache.get(url)

    fun trimMemory() = cache.evictAll()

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
