package com.rankchord.nuwa.nativeapp.network

import okhttp3.OkHttpClient
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.security.MessageDigest
import java.util.Locale

/**
 * 模块职责：应用内自更新 APK 下载完整性核验器（[AndroidUpdateIntegrity]）与符合 SemVer 语义的版本号比较器（[AndroidReleaseVersion]）。
 * 调用链与依赖：被 [AppUpdateService] 在检查版本清单与下载落盘 APK 安装包时调用。
 * 核心约束：
 * 1. 仅接受官方固定源站 `https://dl.rankchord.com` 签发的合法 `releaseId`、非零且不超过 500 MiB 的精确字节长度及 64 位十六进制 SHA-256 摘要；严禁跨协议（HTTPS -> HTTP）重定向或 `206 Partial Content` 分片响应。
 * 2. 下载流先写入随机 `.part` 临时文件，边写边算 SHA-256 并严格校验实收字节数与摘要完全吻合、执行 `fd.sync()` 刷盘后，才原子重命名为 `.apk`，任一步失败或取消均在 `finally` 中物理销毁残片。
 */
internal object AndroidUpdateIntegrity {
    const val PORTAL_BASE_URL = "https://dl.rankchord.com"
    private const val MAX_APK_BYTES = 500L * 1024 * 1024 // Same limit as the Portal upload route.
    private val releaseId = Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
    private val digestFormat = Regex("[a-fA-F0-9]{64}")

    /** 经发布清单完整性校验通过的待下载安装包契约。 */
    data class Package(val url: String, val version: String, val bytes: Long, val digest: String) {
        fun matches(apkUrl: String, latestVersion: String): Boolean =
            url == apkUrl && version == AndroidReleaseVersion.normalize(latestVersion)
    }

    /** 从发布清单 JSON 条目解析并校验目标版本的完整下载元数据（缺大小、缺 SHA-256 或格式非法均返回 `null`）。 */
    fun packageFor(item: JSONObject, version: String): Package? {
        if (item.optString("platform", "android") != "android" || !item.optBoolean("published", true)) {
            return null
        }
        val id = (item.opt("id") as? String)?.trim() ?: return null
        val bytes = item.opt("fileSize")?.toString()?.toLongOrNull() ?: return null
        val digest = (item.opt("sha256") as? String)?.trim() ?: return null
        val itemVersion = (item.opt("version") as? String)?.let { AndroidReleaseVersion.normalize(it) }
        if (itemVersion != version || !releaseId.matches(id)) return null
        if (bytes !in 1L..MAX_APK_BYTES || !digestFormat.matches(digest)) return null
        val url = PORTAL_BASE_URL + "/api/releases/$id/download"
        return Package(url, version, bytes, digest.lowercase(Locale.ROOT))
    }

    // The package route can redirect to HTTPS storage. The manifest is served directly.
    fun clientBuilder(download: Boolean): OkHttpClient.Builder = OkHttpClient.Builder()
        .followRedirects(download)
        .followSslRedirects(false)

    fun checkResponse(code: Int, https: Boolean, partial: Boolean = false) {
        check(https && code == 200 && !partial) { "更新服务未返回完整的 HTTPS 响应（HTTP $code）" }
    }

    /** 流式接收 APK 字节流，实时执行字节上限防护、SHA-256 完整性校验、`fsync` 落盘与原子重命名发布。 */
    fun save(
        input: InputStream,
        declaredLength: Long,
        expected: Package,
        directory: File,
        onProgress: (Float) -> Unit,
        checkActive: () -> Unit = {},
    ): File {
        check(declaredLength == -1L || declaredLength == expected.bytes) { "安装包大小与发布信息不符" }
        check(directory.isDirectory || directory.mkdirs() || directory.isDirectory) { "无法准备更新目录" }
        val temporary = File.createTempFile("nuwa-", ".part", directory)
        try {
            val hash = MessageDigest.getInstance("SHA-256")
            var received = 0L
            FileOutputStream(temporary).use { output ->
                val buffer = ByteArray(16 * 1024)
                while (true) {
                    checkActive()
                    val count = input.read(buffer)
                    if (count < 0) break
                    check(count > 0 && count <= expected.bytes - received) { "安装包大小与发布信息不符" }
                    output.write(buffer, 0, count)
                    hash.update(buffer, 0, count)
                    received += count
                    if (received < expected.bytes) {
                        onProgress((received.toFloat() / expected.bytes.toFloat()).coerceAtMost(0.99f))
                    }
                }
                check(received == expected.bytes) { "安装包下载不完整，请重试" }
                val hex = hash.digest().joinToString("") { (it.toInt() and 0xff).toString(16).padStart(2, '0') }
                check(hex == expected.digest) { "安装包校验失败，请重新检查更新" }
                output.fd.sync()
            }
            checkActive()
            val apk = File(directory, temporary.nameWithoutExtension + ".apk")
            check(!apk.exists() && temporary.renameTo(apk)) { "保存安装包失败" }
            return apk
        } finally {
            temporary.delete()
        }
    }
}

/** 支持任意长度数字段、SemVer 预发布标签优先级（正式版 > 预发布版）且忽略 `+build` 元数据的安全版本号比较器。 */
internal object AndroidReleaseVersion {
    fun normalize(raw: String): String = raw.trim().removePrefix("v").removePrefix("V")

    private val version = Regex(
        """^([0-9]+(?:\.[0-9]+)*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$""",
    )
    private val compactSuffix = Regex("""(?<=\d)(?=[A-Za-z])""")
    private data class Value(val numbers: List<String>, val prerelease: List<String>)

    private fun parse(raw: String): Value? {
        val normalized = normalize(raw)
        val match = version.matchEntire(normalized)
            ?: version.matchEntire(compactSuffix.replaceFirst(normalized, "-"))
            ?: return null
        val prerelease = match.groups[2]?.value?.split('.') ?: emptyList()
        return Value(match.groupValues[1].split('.'), prerelease)
    }

    private fun numeric(a: String, b: String): Int {
        val left = a.trimStart('0')
        val right = b.trimStart('0')
        return left.length.compareTo(right.length).takeIf { it != 0 } ?: left.compareTo(right)
    }

    fun compare(a: String, b: String): Int {
        // A malformed version is insufficient evidence to offer an automatic upgrade.
        val left = parse(a) ?: return 0
        val right = parse(b) ?: return 0
        for (i in 0 until maxOf(left.numbers.size, right.numbers.size)) {
            val result = numeric(left.numbers.getOrElse(i) { "0" }, right.numbers.getOrElse(i) { "0" })
            if (result != 0) return result
        }
        val one = left.prerelease
        val two = right.prerelease
        if (one.isEmpty() || two.isEmpty()) return one.isEmpty().compareTo(two.isEmpty())
        for (i in 0 until minOf(one.size, two.size)) {
            val aNumeric = one[i].all { it in '0'..'9' }
            val bNumeric = two[i].all { it in '0'..'9' }
            val result = when {
                aNumeric && bNumeric -> numeric(one[i], two[i])
                aNumeric -> -1
                bNumeric -> 1
                else -> one[i].compareTo(two[i])
            }
            if (result != 0) return result
        }
        return one.size.compareTo(two.size)
    }
}
