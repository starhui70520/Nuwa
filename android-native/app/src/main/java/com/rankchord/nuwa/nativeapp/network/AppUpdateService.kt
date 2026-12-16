package com.rankchord.nuwa.nativeapp.network

import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import com.rankchord.nuwa.nativeapp.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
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
    @Volatile private var approvedPackage: AndroidUpdateIntegrity.Package? = null

    private val client by lazy {
        AndroidUpdateIntegrity.clientBuilder(download = false)
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(25, TimeUnit.SECONDS)
            .build()
    }

    private val downloadClient by lazy {
        AndroidUpdateIntegrity.clientBuilder(download = true)
            .connectTimeout(20, TimeUnit.SECONDS)
            .readTimeout(120, TimeUnit.SECONDS)
            .build()
    }

    suspend fun fetchLatestUpdate(): AppUpdateInfo = withContext(Dispatchers.IO) {
        val current = normalizeVersion(BuildConfig.VERSION_NAME)
        val root = fetchPortalReleases()
        val latest = root.optJSONObject("latest")?.optJSONObject("android")
            ?.takeIf { it.optBoolean("published", true) && it.optString("platform", "android") == "android" }
            ?: findFirstAndroidRelease(root.optJSONArray("releases"))
        if (latest == null) {
            approvedPackage = null
            return@withContext AppUpdateInfo(current, current, false, "", PORTAL_BASE_URL, null)
        }
        val latestVer = normalizeVersion(latest.optString("version", current))
        val hasUpdate = compareVersions(latestVer, current) > 0
        // Older manifests can still link to the Portal. An install needs complete metadata.
        val approved = if (hasUpdate) AndroidUpdateIntegrity.packageFor(latest, latestVer) else null
        approvedPackage = approved
        AppUpdateInfo(
            currentVersion = current,
            latestVersion = latestVer,
            hasUpdate = hasUpdate,
            notes = latest.optString("changelog", "").trim(),
            releaseUrl = PORTAL_BASE_URL,
            apkUrl = approved?.url,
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
            val expected = approvedPackage?.takeIf { it.matches(apkUrl, version) }
                ?: throw IllegalStateException("更新信息已变更，请重新检查更新")
            val req = Request.Builder().url(expected.url).header("Accept-Encoding", "identity").get().build()
            val outFile = downloadClient.newCall(req).execute().use { res ->
                AndroidUpdateIntegrity.checkResponse(
                    res.code, res.request.url.isHttps, partial = res.header("Content-Range") != null,
                )
                val body = res.body ?: throw IllegalStateException("下载响应为空")
                body.byteStream().use { input ->
                    AndroidUpdateIntegrity.save(
                        input, body.contentLength(), expected, File(appContext.cacheDir, "updates"),
                        onProgress, checkActive = { ensureActive() },
                    )
                }
            }
            try {
                ensureActive()
                check(approvedPackage == expected) { "更新信息已变更，请重新检查更新" }
                val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", outFile)
                val intent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, "application/vnd.android.package-archive")
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                onProgress(1f)
                appContext.startActivity(intent)
            } catch (error: Throwable) {
                outFile.delete()
                throw error
            }
        }

    private fun fetchPortalReleases(): JSONObject {
        val req = Request.Builder()
            .url(PORTAL_RELEASES_URL)
            .header("Accept", "application/json")
            .header("Cache-Control", "no-store")
            .get()
            .build()
        client.newCall(req).execute().use { res ->
            AndroidUpdateIntegrity.checkResponse(res.code, res.request.url.isHttps)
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
        const val PORTAL_BASE_URL = AndroidUpdateIntegrity.PORTAL_BASE_URL
        const val PORTAL_RELEASES_URL = "$PORTAL_BASE_URL/api/releases"

        fun normalizeVersion(raw: String): String = AndroidReleaseVersion.normalize(raw)

        fun compareVersions(a: String, b: String): Int = AndroidReleaseVersion.compare(a, b)
    }
}
