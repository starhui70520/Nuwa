package com.rankchord.nuwa.nativeapp.network

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.CancellationException

/**
 * Android 应用内更新包版本比较与完整性校验（[AndroidUpdateIntegrity] / [AppUpdateService]）安全单元测试。
 *
 * - **模块职责**：验证 SemVer 版本号与预发布标签（`alpha`/`beta`/`rc`/紧凑后缀/超大整型段/忽略 `+build` 元数据）严格偏序比较、发布清单元数据完整性门禁（平台、已发布态、合法 ID、1B..500MB 体积、64 位十六进制 SHA-256 与目标版本完全一致）、HTTPS 传输与防跨协议重定向策略，以及流式下载过程中的长度/哈希原子校验与异常零残留清理。
 * - **调用链与依赖**：由 JUnit4 运行；使用 `TemporaryFolder` 隔离测试文件落盘，直接覆盖 [AndroidUpdateIntegrity] 与 [AppUpdateService.compareVersions]。
 * - **核心约束**：
 *   1. 清单拉取禁止重定向，APK 下载仅允许同协议（HTTPS -> HTTPS）重定向（`followSslRedirects == false`），且严禁接受非 200（如 206 Partial Content）或明文 HTTP 响应。
 *   2. 声明长度不符、实际字节截断/超长、SHA-256 摘要不匹配或中途协程取消时，`.part` 临时文件必须在 `finally` 中彻底删除，绝不生成任何可被误装的 `.apk` 文件且不破坏目录内已有旧包。
 */
class AndroidUpdateIntegrityTest {
    @get:Rule val folder = TemporaryFolder()

    private val bytes = ByteArray(18_000) { it.toByte() }
    private val checksum = MessageDigest.getInstance("SHA-256").digest(bytes)
        .joinToString("") { "%02X".format(it) }

    /** 构造通过 SHA-256 预计算的合法 Android 已发布版本 JSON 元数据夹具。 */
    private fun release() = JSONObject().apply {
        put("platform", "android")
        put("published", true)
        put("id", "release-07")
        put("version", "v1.2.0")
        put("fileSize", bytes.size)
        put("sha256", checksum)
    }

    /** 解析并返回针对 `"1.2.0"` 通过全部校验的受信任安装包描述符。 */
    private fun approved() = requireNotNull(AndroidUpdateIntegrity.packageFor(release(), "1.2.0"))

    /** 验证预发布版本优先级、多段数字与超过 32 位整型的版本段比较、`+build` 构建元数据忽略以及未知非法版本号安全返回相等（不触发误升级）。 */
    @Test fun releaseVersionsDistinguishPrereleasesAndIgnoreBuildMetadata() {
        val ordered = listOf(
            "v1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2",
            "1.0.0-beta.10", "1.0.0-rc.1", "1.0.0", "1.0.1-beta", "1.10", "2",
        )
        for ((left, right) in ordered.zipWithNext()) {
            assertTrue(AppUpdateService.compareVersions(left, right) < 0)
            assertTrue(AppUpdateService.compareVersions(right, left) > 0)
        }
        assertEquals(0, AppUpdateService.compareVersions("V1.2+build.8", "1.2.0+build.9"))
        assertTrue(AppUpdateService.compareVersions("1.0.0", "1.0.0-beta.1") > 0)
        assertTrue(AppUpdateService.compareVersions("1.0.0", "1.0.0rc1") > 0)
        assertTrue(AppUpdateService.compareVersions("2147483648.0", "2147483647.0") > 0)
        assertEquals(0, AppUpdateService.compareVersions("unknown", "1.0.0"))
    }

    /** 验证仅字段齐全、已发布、`platform=android`、体积在 `1..500MiB` 且版本号精确匹配的清单可生成官方下载包描述，任何缺失或越界字段均返回 `null`。 */
    @Test fun installOnlyAcceptsAnExactPublishedReleaseWithCompleteMetadata() {
        val item = approved()
        assertEquals(AppUpdateService.PORTAL_BASE_URL + "/api/releases/release-07/download", item.url)
        assertTrue(item.matches(item.url, "v1.2.0"))
        assertFalse(item.matches(item.url, "1.3.0"))
        assertFalse(item.matches(item.url + "2", "1.2.0"))
        for (field in listOf("id", "fileSize", "sha256", "version")) {
            assertNull(AndroidUpdateIntegrity.packageFor(release().apply { remove(field) }, "1.2.0"))
        }
        for (value in listOf(-1L, 0L, 501L * 1024 * 1024)) {
            assertNull(AndroidUpdateIntegrity.packageFor(release().put("fileSize", value), "1.2.0"))
        }
        assertNull(AndroidUpdateIntegrity.packageFor(release().put("published", false), "1.2.0"))
        assertNull(AndroidUpdateIntegrity.packageFor(release().put("platform", "ios"), "1.2.0"))
        assertNull(AndroidUpdateIntegrity.packageFor(release().put("sha256", "missing"), "1.2.0"))
        assertNull(AndroidUpdateIntegrity.packageFor(release(), "1.3.0"))
    }

    /** 验证仅包下载客户端允许同协议重定向且两者均严禁跨协议（HTTPS<->HTTP）重定向，同时拒绝非 HTTPS、HTTP 206 分片及不完整响应标记。 */
    @Test fun onlyThePackageCanRedirectAndNeitherClientCanChangeScheme() {
        for (download in listOf(false, true)) {
            val client = AndroidUpdateIntegrity.clientBuilder(download).build()
            assertEquals(download, client.followRedirects)
            assertFalse(client.followSslRedirects)
        }
        AndroidUpdateIntegrity.checkResponse(200, https = true)
        assertThrows(IllegalStateException::class.java) { AndroidUpdateIntegrity.checkResponse(200, false) }
        assertThrows(IllegalStateException::class.java) { AndroidUpdateIntegrity.checkResponse(206, true) }
        assertThrows(IllegalStateException::class.java) { AndroidUpdateIntegrity.checkResponse(200, true, true) }
    }

    /** 验证未知 Content-Length（`-1L` 分块传输）与精确已知长度响应在字节与 SHA-256 校验通过后均独立原子重命名为 `.apk` 并回调 `(0, 1)` 区间进度。 */
    @Test fun exactAndChunkedResponsesProduceIndependentVerifiedPackages() {
        val output = folder.newFolder()
        val saved = listOf(-1L, bytes.size.toLong()).map { length ->
            val progress = mutableListOf<Float>()
            val file = AndroidUpdateIntegrity.save(bytes.inputStream(), length, approved(), output, { progress.add(it) })
            assertArrayEquals(bytes, file.readBytes())
            assertEquals("apk", file.extension)
            assertTrue(progress.isNotEmpty())
            assertTrue(progress.all { it > 0f && it < 1f })
            file
        }
        assertNotEquals(saved[0], saved[1])
        assertEquals(saved.toSet(), output.listFiles()!!.toSet())
    }

    /** 验证长度声明不符、字节少 1B/多 1B、首字节篡改（哈希失败）以及下载中途 `CancellationException` 取消均不留下任何 `.part` 或新 `.apk` 文件。 */
    @Test fun mismatchesAndCancellationLeaveNoStagedOrInstallableArtifacts() {
        val output = folder.newFolder()
        val old = File(output, "previous.apk").apply { writeText("existing") }
        val cases = listOf(
            bytes to bytes.size.toLong() + 1L,
            bytes.copyOf(bytes.size - 1) to -1L,
            bytes.copyOf(bytes.size + 1) to -1L,
            bytes.copyOf().apply { this[0] = 1 } to bytes.size.toLong(),
        )
        for ((body, length) in cases) {
            assertThrows(IllegalStateException::class.java) {
                AndroidUpdateIntegrity.save(body.inputStream(), length, approved(), output, {})
            }
        }
        var reads = 0
        assertThrows(CancellationException::class.java) {
            AndroidUpdateIntegrity.save(bytes.inputStream(), -1L, approved(), output, {}) {
                if (++reads == 2) throw CancellationException()
            }
        }
        assertEquals("existing", old.readText())
        assertEquals(listOf(old), output.listFiles()!!.toList())
    }
}
