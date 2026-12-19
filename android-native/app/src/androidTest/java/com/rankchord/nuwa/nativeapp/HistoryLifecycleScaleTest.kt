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

/**
 * 30 万规模会话下 [ChatViewModel] 反复创建/销毁的生命周期泄漏与连接池单例复用压测。
 *
 * - **模块职责**：在不重启进程的前提下对预置 300,000 条已索引工坊会话夹具连续执行 `2..100` 轮 `ChatViewModel` 创建、目录加载、最老记录全文检索（`"冷杉黎明"` -> `"scale-1"`）、时间线打开及 `ViewModelStore.clear()`，监控弱引用存活数、`/proc/self/fd` 文件描述符总数、数据库 FD 数、Java 堆、Native 堆与 PSS 内存。
 * - **调用链与依赖**：仅在离线 `com.rankchord.nuwa.scalelab` 且参数 `studioScale=lifecycle` & `fixture=pairs-300000` 时激活；前置复用 [StudioHistoryScaleTest] 校验夹具，下游监控 [ChatViewModel] 与 [HistoryStorage] 持有的三套数据库实例。
 * - **核心约束**：跨任意多轮界面宿主重建，所有 `ChatViewModel` 必须严格共享同一组单例（`ChatDatabase`、`SearchIndexDatabase`、`KnowledgeDatabase` 共 3 个唯一实例），防止数据库连接、WAL 文件描述符或 ViewModel 实例泄漏。
 */
@RunWith(AndroidJUnit4::class)
class HistoryLifecycleScaleTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application
    private val clock get() = SystemClock.elapsedRealtime()
    private val owners = mutableListOf<WeakReference<ChatViewModel>>()
    private val helpers = mutableListOf<WeakReference<Any>>()

    /** 轮询等待条件满足，超过 60 秒则抛出超时断言异常。 */
    private fun until(label: String, predicate: () -> Boolean) {
        val start = clock
        while (!predicate()) {
            check(clock - start < 60_000) { "Waiting for $label" }
            SystemClock.sleep(10)
        }
    }

    /** 执行单轮 ViewModel 冷建、30 万目录就绪、全文搜索定位 `scale-1` 并加载时间线，记录弱引用后销毁宿主并返回（启动耗时, 搜索打开耗时）。 */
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

    /** 采集当前弱引用存活对象数、`/proc/self/fd` 中 `nuwa_*.db*` 描述符数量及 JVM/Native/PSS 内存指标并输出 `NW_SCALE` 日志。 */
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

    /** 驱动多轮 ViewModel 生命周期压测并在末尾触发 GC 以区分真实引用泄漏与常规回收延迟，断言全局仅复用 3 个数据库 Helper 实例。 */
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
