package com.rankchord.nuwa.nativeapp.network

import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import com.rankchord.nuwa.nativeapp.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.net.URLEncoder
import java.util.concurrent.TimeUnit

data class AppUpdateInfo(
    val currentVersion: String,
    val latestVersion: String,
    val hasUpdate: Boolean,
    val notes: String,
    val releaseUrl: String,
    val apkUrl: String?,
)

data class ReleaseHistoryItem(
    val id: String,
    val version: String,
    val changelog: String,
    val createdAt: String,
)

class AppUpdateService(private val appContext: Context) {
    private val client by lazy {
        OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(25, TimeUnit.SECONDS)
            .build()
    }

    private val downloadClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(20, TimeUnit.SECONDS)
            .readTimeout(120, TimeUnit.SECONDS)
            .build()
    }

    suspend fun fetchLatestUpdate(): AppUpdateInfo = withContext(Dispatchers.IO) {
        val current = normalizeVersion(BuildConfig.VERSION_NAME)
        val root = fetchPortalReleases()
        val latest = root.optJSONObject("latest")?.optJSONObject("android")
            ?: findFirstAndroidRelease(root.optJSONArray("releases"))
        if (latest == null) {
            return@withContext AppUpdateInfo(current, current, false, "", PORTAL_BASE_URL, null)
        }
        val latestVer = normalizeVersion(latest.optString("version", current))
        val id = latest.optString("id", "").trim()
        val apkUrl = if (id.isNotEmpty()) "$PORTAL_BASE_URL/api/releases/${URLEncoder.encode(id, "UTF-8")}/download" else null
        AppUpdateInfo(
            currentVersion = current,
            latestVersion = latestVer,
            hasUpdate = compareVersions(latestVer, current) > 0,
            notes = latest.optString("changelog", "").trim(),
            releaseUrl = PORTAL_BASE_URL,
            apkUrl = apkUrl,
        )
    }

    suspend fun fetchReleaseHistory(): List<ReleaseHistoryItem> = withContext(Dispatchers.IO) {
        val root = fetchPortalReleases()
        val arr = root.optJSONArray("releases") ?: return@withContext emptyList()
        val out = mutableListOf<ReleaseHistoryItem>()
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            if (o.optString("platform") != "android") continue
            if (!o.optBoolean("published", true)) continue
            val ver = normalizeVersion(o.optString("version", ""))
            if (ver.isEmpty()) continue
            out.add(
                ReleaseHistoryItem(
                    id = o.optString("id", "$ver-$i"),
                    version = ver,
                    changelog = o.optString("changelog", "").trim(),
                    createdAt = o.optString("createdAt", ""),
                )
            )
        }
        out
    }

    suspend fun downloadAndInstallApk(apkUrl: String, version: String, onProgress: (Float) -> Unit) =
        withContext(Dispatchers.IO) {
            val req = Request.Builder().url(apkUrl).get().build()
            val dir = File(appContext.cacheDir, "updates").apply { mkdirs() }
            val outFile = File(dir, "nuwa-$version.apk")
            downloadClient.newCall(req).execute().use { res ->
                if (!res.isSuccessful) throw IllegalStateException("下载安装包失败（HTTP ${res.code}）")
                val body = res.body ?: throw IllegalStateException("下载响应为空")
                val total = body.contentLength()
                var written = 0L
                body.byteStream().use { input ->
                    FileOutputStream(outFile).use { output ->
                        val buf = ByteArray(16 * 1024)
                        while (true) {
                            val read = input.read(buf)
                            if (read <= 0) break
                            output.write(buf, 0, read)
                            written += read
                            if (total > 0) {
                                onProgress((written.toFloat() / total.toFloat()).coerceIn(0f, 1f))
                            }
                        }
                    }
                }
            }
            val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", outFile)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            appContext.startActivity(intent)
        }

    private fun fetchPortalReleases(): JSONObject {
        val req = Request.Builder()
            .url(PORTAL_RELEASES_URL)
            .header("Accept", "application/json")
            .header("Cache-Control", "no-store")
            .get()
            .build()
        client.newCall(req).execute().use { res ->
            if (!res.isSuccessful) throw IllegalStateException("更新服务暂不可用（HTTP ${res.code}）")
            return JSONObject(res.body?.string().orEmpty())
        }
    }

    private fun findFirstAndroidRelease(arr: JSONArray?): JSONObject? {
        if (arr == null) return null
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            if (o.optString("platform") == "android" && o.optBoolean("published", true)) return o
        }
        return null
    }

    companion object {
        const val PORTAL_BASE_URL = "https://dl.rankchord.com"
        const val PORTAL_RELEASES_URL = "$PORTAL_BASE_URL/api/releases"

        fun normalizeVersion(raw: String): String = raw.trim().removePrefix("v").removePrefix("V")

        fun compareVersions(a: String, b: String): Int {
            val pa = normalizeVersion(a).split(Regex("[^0-9]+")).filter { it.isNotEmpty() }.map { it.toIntOrNull() ?: 0 }
            val pb = normalizeVersion(b).split(Regex("[^0-9]+")).filter { it.isNotEmpty() }.map { it.toIntOrNull() ?: 0 }
            val len = maxOf(pa.size, pb.size)
            for (i in 0 until len) {
                val va = pa.getOrElse(i) { 0 }
                val vb = pb.getOrElse(i) { 0 }
                if (va != vb) return va.compareTo(vb)
            }
            return 0
        }
    }
}
