package com.rankchord.nuwa.nativeapp.network

import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.content.FileProvider
import com.rankchord.nuwa.nativeapp.BuildConfig
import com.rankchord.nuwa.nativeapp.service.AndroidResourcePolicy
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * 模块职责：应用版本更新检查、历史更新日志拉取与 APK 下载校验调起系统安装器服务。
 * 调用链与依赖：被 `ChatViewModel` 与关于设置页面调用，委托 [AndroidUpdateIntegrity] 完成清单签名摘要核验与文件原子落盘，通过 AndroidX `FileProvider` 拉起系统包安装界面。
 * 核心约束：
 * 1. 所有网络 I/O 均在 `Dispatchers.IO` 上执行；清单拉取禁止 HTTP 重定向，APK 下载仅允许同协议 HTTPS 重定向且强制声明 `Accept-Encoding: identity` 以校验原始文件长度。
 * 2. 下载前与拉起安装器前双重校验 `@Volatile approvedPackage` 未发生版本漂移；若调起安装器失败，立即删除缓存目录中的 `.apk` 文件。
 */

/** 最新版本检查结果模型。 */
data class AppUpdateInfo(
    val currentVersion: String,
    val latestVersion: String,
    val hasUpdate: Boolean,
    val notes: String,
    val releaseUrl: String,
    val apkUrl: String?,
)

/** 单条历史版本发布日志模型。 */
data class ReleaseHistoryItem(
    val id: String,
    val version: String,
    val changelog: String,
    val createdAt: String,
)

/** 官方发布门户（`dl.rankchord.com`）版本检查与安全自更新服务。 */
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

    /** 拉取官方门户最新发布清单并与当前 `BuildConfig.VERSION_NAME` 比较，缓存通过完整性预审的安装包契约。 */
    suspend fun fetchLatestUpdate(): AppUpdateInfo = withContext(Dispatchers.IO) {
        val current = normalizeVersion(BuildConfig.VERSION_NAME)
        val root = fetchPortalReleases()
        val latest = root.optJSONObject("latest")?.optJSONObject("android")
            ?.takeIf { it.optBoolean("published", true) && (it.optNullable("platform") ?: "android") == "android" }
            ?: findFirstAndroidRelease(root.optJSONArray("releases"))
        if (latest == null) {
            approvedPackage = null
            return@withContext AppUpdateInfo(current, current, false, "", PORTAL_BASE_URL, null)
        }
        val latestVer = normalizeVersion(latest.optNullable("version") ?: current)
        val hasUpdate = compareVersions(latestVer, current) > 0
        // Older manifests can still link to the Portal. An install needs complete metadata.
        val approved = if (hasUpdate) AndroidUpdateIntegrity.packageFor(latest, latestVer) else null
        approvedPackage = approved
        AppUpdateInfo(
            currentVersion = current,
            latestVersion = latestVer,
            hasUpdate = hasUpdate,
            notes = latest.optNullable("changelog")?.trim().orEmpty(),
            releaseUrl = PORTAL_BASE_URL,
            apkUrl = approved?.url,
        )
    }

    /** 拉取已发布的 Android 端历史更新日志列表。 */
    suspend fun fetchReleaseHistory(): List<ReleaseHistoryItem> = withContext(Dispatchers.IO) {
        val root = fetchPortalReleases()
        val arr = root.optJSONArray("releases") ?: return@withContext emptyList()
        val out = mutableListOf<ReleaseHistoryItem>()
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            if (o.optNullable("platform") != "android") continue
            if (!o.optBoolean("published", true)) continue
            val ver = normalizeVersion(o.optNullable("version").orEmpty())
            if (ver.isEmpty()) continue
            out.add(
                ReleaseHistoryItem(
                    id = o.optNullable("id") ?: "$ver-$i",
                    version = ver,
                    changelog = o.optNullable("changelog")?.trim().orEmpty(),
                    createdAt = o.optNullable("createdAt").orEmpty(),
                )
            )
        }
        out
    }

    /** 下载经清单预审通过的 APK，校验字节数与 SHA-256 通过后通过 `FileProvider` 调起系统安装界面。 */
    suspend fun downloadAndInstallApk(apkUrl: String, version: String, onProgress: (Float) -> Unit) =
        withContext(Dispatchers.IO) {
            if (AndroidResourcePolicy.requiresUnknownSourcesPermission(
                    Build.VERSION.SDK_INT,
                    appContext.packageManager.canRequestPackageInstalls(),
                )
            ) {
                throw AppUpdateInstallPermissionRequired()
            }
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
            if (o.optNullable("platform") == "android" && o.optBoolean("published", true)) return o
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

/** 系统尚未允许当前应用安装门户下载的 APK。 */
class AppUpdateInstallPermissionRequired : IllegalStateException(
    "请在系统设置中允许 Nuwa 安装未知来源应用后重试",
)
