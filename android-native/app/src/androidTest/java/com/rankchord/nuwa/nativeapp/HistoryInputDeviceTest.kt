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

@RunWith(AndroidJUnit4::class)
class HistoryInputDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application

    private fun waitFor(label: String, ready: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 60_000
        while (!ready()) {
            check(SystemClock.elapsedRealtime() < deadline) { "Timed out waiting for $label" }
            SystemClock.sleep(20)
        }
    }

    private fun uri(file: File) = FileProvider.getUriForFile(app, app.packageName + ".fileprovider", file)

    private fun copies() = File(app.cacheDir, "imports").listFiles().orEmpty()
        .filter { it.name.startsWith("nuwa-input-") }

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
