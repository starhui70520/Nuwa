package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.os.SystemClock
import androidx.core.content.FileProvider
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SettingsPrefs
import com.rankchord.nuwa.nativeapp.service.HistoryInputCache
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.UUID

/**
 * 外部传入文件与归档导入暂存缓存（[HistoryInputCache] + [ChatViewModel]）并发交接真机测试。
 *
 * - **模块职责**：验证通过 `FileProvider` 传入历史文件时的自源外部 URI 拦截、延迟复制（展示确认弹窗前零临时副本）、连续投递新文件对旧候选的原子替换、过期候选点击防误导、文件选择器导入进行中（持有 `importingHistory` 互斥态）时对挂起外部文件的安全拒绝与保留，以及忽略/销毁 ViewModel 时的临时副本零泄漏。
 * - **调用链与依赖**：仅在隔离的 `com.rankchord.nuwa.scalelab` 包名下运行；使用真实 `ViewModelProvider` 创建 [ChatViewModel]，通过测试 `FileProvider` 构造 `content://` URI 驱动 `handleIncomingExternalUri`、`offerIncomingFile`、`acceptPendingIncomingAsImport` 与 `importFromUri`。
 * - **核心约束**：
 *   1. `handleIncomingExternalUri` 必须拒绝指向本应用自身 `FileProvider` 的外部 Intent URI，防止自我反射读取应用私有文件。
 *   2. 任何导入成功、失败、重复跳过、手动关闭弹窗或 `ViewModelStore.clear()` 后，`cacheDir/imports` 下不得残留任何 `nuwa-input-*` 临时拷贝文件，且原始源文件字节完好无损。
 */
@RunWith(AndroidJUnit4::class)
class HistoryInputDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application

    /** 轮询等待条件达成，超时 60 秒抛出带标签诊断异常。 */
    private fun waitFor(label: String, ready: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 60_000
        while (!ready()) {
            check(SystemClock.elapsedRealtime() < deadline) { "Timed out waiting for $label" }
            SystemClock.sleep(20)
        }
    }

    /** 为测试文件生成本应用 `FileProvider` 对应的 `content://` URI。 */
    private fun uri(file: File) = FileProvider.getUriForFile(app, app.packageName + ".fileprovider", file)

    /** 列出导入缓存目录中当前存在的所有 `nuwa-input-` 临时副本文件。 */
    private fun copies() = File(app.cacheDir, "imports").listFiles().orEmpty()
        .filter { it.name.startsWith("nuwa-input-") }

    /**
     * 端到端验证外部文件预检、新候选替换、旧引用失效、与并发选择器导入互斥保留、正式导入落盘、重复导入幂等跳过及 ViewModel 销毁清理全流程。
     */
    @Test
    fun providerInputIsReservedBeforeCopyAndSurvivesRejectedHandoff() {
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")
        SettingsPrefs(app).apply {
            setLegacyWebViewMigrated(true)
            setLegacyWebViewOriginMigrated(true)
        }
        val sessionId = UUID.randomUUID().toString()
        val raw = """[{"id":"$sessionId","title":"导入清理","mapping":{"msg":{"message":{"id":1,"role":"USER","fragments":[{"type":"REQUEST","content":"春山暮雨"}]}}}}]"""
        val exports = File(app.cacheDir, "exports").apply { mkdirs() }
        val first = File.createTempFile("nuwa-origin-", ".json", exports).apply { writeText(raw) }
        val second = File.createTempFile("nuwa-origin-", ".json", exports).apply { writeText(raw) }
        val invalid = File.createTempFile("nuwa-origin-", ".zip", exports).apply { writeText("broken archive") }
        val owner = ViewModelStore()
        lateinit var model: ChatViewModel
        try {
            runner.runOnMainSync {
                model = ViewModelProvider(owner, ViewModelProvider.AndroidViewModelFactory.getInstance(app))[ChatViewModel::class.java]
            }
            waitFor("initial catalog") { model.uiState.value.historyLoaded }
            val count = model.uiState.value.sessionCount
            // Actual external ingress rejects a URI referring to the app's own provider.
            runner.runOnMainSync {
                model.handleIncomingExternalUri(uri(first))
                assertNull(model.uiState.value.pendingIncomingFile)
            }
            // Use our test FileProvider to exercise metadata and the trusted handoff locally.
            runner.runOnMainSync { model.offerIncomingFile(uri(first), initial = true) }
            waitFor("first provider") { model.uiState.value.pendingIncomingFile?.fileName == first.name }
            val old = model.uiState.value.pendingIncomingFile!!
            assertTrue(copies().isEmpty())
            runner.runOnMainSync {
                model.offerIncomingFile(uri(first), initial = true)
                model.offerIncomingFile(uri(second))
            }
            waitFor("replace") { model.uiState.value.pendingIncomingFile?.fileName == second.name && copies().isEmpty() }
            val pending = model.uiState.value.pendingIncomingFile!!
            runner.runOnMainSync {
                model.acceptPendingIncomingAsImport(old)
                assertEquals(pending, model.uiState.value.pendingIncomingFile)
            }
            assertTrue(copies().isEmpty())
            runner.runOnMainSync {
                // create() takes this monitor on the IO dispatcher. Keep the picker in flight
                // while the second handoff runs, even if the malformed input takes only a
                // few microseconds to reject. Never wait for IO while holding the monitor.
                synchronized(HistoryInputCache) {
                    model.importFromUri(uri(invalid))
                    assertTrue("picker did not reserve the import", model.uiState.value.importingHistory)
                    model.acceptPendingIncomingAsImport()
                    assertEquals(second.name, model.uiState.value.pendingIncomingFile?.fileName)
                    assertTrue(copies().isEmpty())
                }
            }
            waitFor("failed picker cleanup") { !model.uiState.value.importingHistory && copies().isEmpty() }
            assertEquals(count, model.uiState.value.sessionCount)
            runner.runOnMainSync { model.acceptPendingIncomingAsImport() }
            waitFor("import") {
                !model.uiState.value.importingHistory && model.uiState.value.sessionCount == count + 1 &&
                    !model.uiState.value.activeSessionLoading && copies().isEmpty()
            }
            assertNotNull(model.db.readRawSessionJson(sessionId))
            runner.runOnMainSync { model.importFromUri(uri(first)) }
            waitFor("repeat import") { !model.uiState.value.importingHistory && copies().isEmpty() }
            assertEquals(count + 1, model.uiState.value.sessionCount)
            runner.runOnMainSync { model.offerIncomingFile(uri(first)) }
            waitFor("dismissable input") { model.uiState.value.pendingIncomingFile != null }
            runner.runOnMainSync { model.dismissPendingIncomingFile() }
            assertTrue(copies().isEmpty())
            runner.runOnMainSync { model.offerIncomingFile(uri(second)) }
            waitFor("pending on close") { model.uiState.value.pendingIncomingFile != null }
            runner.runOnMainSync { owner.clear() }
            assertTrue(copies().isEmpty())
            assertEquals(raw, first.readText())
            assertEquals(raw, second.readText())
            assertEquals("broken archive", invalid.readText())
        } finally {
            runner.runOnMainSync { owner.clear() }
            ChatDatabase(app).use { db ->
                if (db.readRawSessionJson(sessionId) != null) db.deleteSessions(setOf(sessionId))
            }
            first.delete()
            second.delete()
            invalid.delete()
        }
    }
}
