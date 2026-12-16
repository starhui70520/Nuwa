package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.os.Debug
import android.os.SystemClock
import android.system.Os
import android.util.Log
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import java.io.File
import java.lang.ref.WeakReference
import org.junit.Assert.assertEquals
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Reopen a throwaway, fully indexed studio fixture repeatedly without restarting its process. */
@RunWith(AndroidJUnit4::class)
class HistoryLifecycleScaleTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application
    private val clock get() = SystemClock.elapsedRealtime()
    private val owners = mutableListOf<WeakReference<ChatViewModel>>()
    private val helpers = mutableListOf<WeakReference<Any>>()

    private fun until(label: String, predicate: () -> Boolean) {
        val start = clock
        while (!predicate()) {
            check(clock - start < 60_000) { "Waiting for $label" }
            SystemClock.sleep(10)
        }
    }

    private fun exercise(): Pair<Long, Long> {
        val store = ViewModelStore()
        lateinit var model: ChatViewModel
        val begin = clock
        runner.runOnMainSync {
            val factory = ViewModelProvider.AndroidViewModelFactory.getInstance(app)
            model = ViewModelProvider(store, factory)[ChatViewModel::class.java]
        }
        try {
            until("startup") {
                check(!model.uiState.value.historyLoadFailed)
                model.uiState.value.historyLoaded &&
                    model.creationStudioState.value.groupById("scale-studio-main") != null
            }
            assertEquals(300_000, model.uiState.value.sessionCount)
            assertEquals(256, model.drawerState.value.snapshot.visibleSessionCount)
            val ready = clock
            val query = "冷杉黎明"
            runner.runOnMainSync { model.updateSearchQuery(query) }
            until("oldest record") {
                val view = model.drawerState.value
                !view.isSearching && view.searchHitsBySessionId["scale-1"]?.messageId == "a1-1"
            }
            runner.runOnMainSync { model.selectSession("scale-1", "a1-1", query) }
            until("timeline") {
                val state = model.uiState.value
                state.activeSession?.id == "scale-1" && state.activeSession?.hasLoadedMessages == true &&
                    state.activeTimeline?.sessionId == "scale-1" && !state.activeSessionLoading
            }
            assertEquals("scale-studio-main", model.creationStudioState.value.activeBinding("scale-1")?.groupId)
            check(model.uiState.value.activeSession!!.messages.last().content.contains(query))
            owners += WeakReference(model)
            for (helper in listOf(model.db, model.searchIndex, model.knowledgeDb)) {
                if (helpers.none { it.get() === helper }) helpers += WeakReference<Any>(helper)
            }
            return (ready - begin) to (clock - ready)
        } finally {
            runner.runOnMainSync { store.clear() }
        }
    }

    private fun measure(iteration: Int, ready: Long, search: Long, settled: Boolean = false) {
        val rt = Runtime.getRuntime()
        val live = owners.count { it.get() != null }
        val open = helpers.count { it.get() != null }
        val fds = File("/proc/self/fd").listFiles().orEmpty()
        val dbFds = fds.count { file ->
            val name = runCatching { Os.readlink(file.absolutePath).substringAfterLast('/') }.getOrNull()
            name != null && name.startsWith("nuwa_") && ".db" in name
        }
        val msg = "NW_SCALE stage=lifecycle iteration=$iteration settled=$settled " +
            "readyMs=$ready searchOpenMs=$search owners=$live helpers=$open uniqueHelpers=${helpers.size} " +
            "fds=${fds.size} dbFds=$dbFds heapKiB=${(rt.totalMemory() - rt.freeMemory()) / 1024} " +
            "nativeKiB=${Debug.getNativeHeapAllocatedSize() / 1024} pssKiB=${Debug.getPss()}"
        Log.i("NuwaScale", msg)
        println(msg)
    }

    @Test
    fun repeatedOwnersKeepSearchAndProjectBindings() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab" &&
            args.getString("studioScale") == "lifecycle" && args.getString("fixture") == "pairs-300000")
        check(app.checkSelfPermission(android.Manifest.permission.INTERNET) == android.content.pm.PackageManager.PERMISSION_DENIED)
        val count = (args.getString("loops")?.toInt() ?: 20).also { require(it in 2..100) }
        StudioHistoryScaleTest().exercise(seed = false, verify = false, ui = false)
        measure(0, 0, 0)
        for (iteration in 1..count) {
            val (ready, search) = exercise()
            runner.waitForIdleSync()
            measure(iteration, ready, search)
        }
        // Only at the end, to distinguish retained objects from ordinary collection lag.
        repeat(2) {
            Runtime.getRuntime().gc()
            System.runFinalization()
            SystemClock.sleep(500)
        }
        measure(count, 0, 0, settled = true)
        assertEquals("Every screen must reuse the same three helpers", 3, helpers.size)
    }
}
