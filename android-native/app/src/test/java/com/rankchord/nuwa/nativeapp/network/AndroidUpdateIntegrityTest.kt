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

class AndroidUpdateIntegrityTest {
    @get:Rule val folder = TemporaryFolder()

    private val bytes = ByteArray(18_000) { it.toByte() }
    private val checksum = MessageDigest.getInstance("SHA-256").digest(bytes)
        .joinToString("") { "%02X".format(it) }

    private fun release() = JSONObject().apply {
        put("platform", "android")
        put("published", true)
        put("id", "release-07")
        put("version", "v1.2.0")
        put("fileSize", bytes.size)
        put("sha256", checksum)
    }

    private fun approved() = requireNotNull(AndroidUpdateIntegrity.packageFor(release(), "1.2.0"))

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
