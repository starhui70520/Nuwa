package com.rankchord.nuwa.nativeapp

import android.app.Application
import android.os.Debug
import android.os.SystemClock
import android.util.JsonReader
import android.util.Log
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import java.io.File
import java.util.BitSet
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 1 万至 50 万级大规模历史会话全量 ZIP 流式导出内存有界性与归档完整性压测。
 *
 * - **模块职责**：在 [LargeHistoryDeviceTest] 预置大规模数据的 `scalelab` 安装实例上，通过 [ChatViewModel.exportSessionsToTempZip] 将全库会话导出为 v3 格式 ZIP 文件，实时监控导出期间峰值 Java 堆与 PSS 内存，并以流式 `ZipInputStream` + `JsonReader` 与随机访问 `ZipFile` 双重校验所有 `size + 2` 个 ZIP 条目的 CRC、索引条数与抽样消息正文。
 * - **调用链与依赖**：在 `-e phase export` 下独立运行，或由 [LargeHistoryDeviceTest] 在 `roundTrip=true` 时调用 [checkExport]（`retain = true` 将产物移至 `filesDir/scale-roundtrip.zip` 供 [LargeHistoryRestoreTest] 消费）。
 * - **核心约束**：
 *   1. 导出与校验全过程均须采用流式与 `BitSet` 位图去重，严禁把数十万 JSON 对象一次性读入堆内存。
 *   2. 导出完成后 `cacheDir` 下不得残留任何 `nuwa-export-*` 临时文件。
 */
@RunWith(AndroidJUnit4::class)
class LargeHistoryExportTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application
    private val args = InstrumentationRegistry.getArguments()
    private val size = (args.getString("sessions")?.toIntOrNull() ?: 300_000).also {
        require(it in 10_000..500_000 && it % 1_000 == 0)
    }
    private val dense = args.getString("shape") == "pairs"
    private val now get() = SystemClock.elapsedRealtime()

    /** 输出带 `NW_SCALE` 标记的大规模导出阶段指标。 */
    private fun report(fields: String) {
        Log.i("NuwaScale", "NW_SCALE $fields")
        println("NW_SCALE $fields")
    }

    /** 流式扫描并验证导出 ZIP 的 `manifest.json`、`chat_session_index.json` 与全部 `chat_sessions/scale-*.json` 条目唯一性、消息计数及 CRC 校验和。 */
    private fun verifyArchive(file: File) {
        val verifyStart = now
        val bodies = BitSet(size + 1)
        val rows = BitSet(size + 1)
        var messages = 0
        var manifest = false
        var index = false
        fun claim(id: String, seen: BitSet): Int {
            val n = id.removePrefix("scale-").toInt()
            check(id == "scale-$n" && n in 1..size && !seen[n]) { "Invalid or duplicate session $id" }
            seen.set(n)
            return n
        }
        ZipInputStream(file.inputStream().buffered(64 * 1024)).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                when (entry.name) {
                    "manifest.json" -> {
                        assertFalse(manifest)
                        assertEquals(3, JSONObject(zip.readBytes().decodeToString()).getInt("export_format_version"))
                        manifest = true
                    }
                    "chat_session_index.json" -> {
                        assertFalse(index)
                        // Reader borrows the current entry. Do not close the underlying ZIP.
                        val reader = JsonReader(zip.reader(Charsets.UTF_8))
                        reader.beginArray()
                        while (reader.hasNext()) {
                            reader.beginObject()
                            var id = ""
                            var count = -1
                            while (reader.hasNext()) {
                                when (reader.nextName()) {
                                    "id" -> id = reader.nextString()
                                    "message_count" -> count = reader.nextInt()
                                    else -> reader.skipValue()
                                }
                            }
                            reader.endObject()
                            val n = claim(id, rows)
                            assertEquals(expectedMessages(n), count)
                            messages += count
                        }
                        reader.endArray()
                        index = true
                    }
                    else -> {
                        val n = claim(entry.name.removePrefix("chat_sessions/").removeSuffix(".json"), bodies)
                        assertEquals("chat_sessions/scale-$n.json", entry.name)
                        if (n == 1 || n == size / 2 || n == size || n == 41) {
                            val payload = JSONObject(zip.readBytes().decodeToString())
                            assertEquals(expectedMessages(n), payload.getJSONArray("messages").length())
                        }
                    }
                }
                // This inflates and verifies the CRC of every other entry too.
                zip.closeEntry()
            }
        }
        report("stage=exportStreamChecked ms=" + (now - verifyStart))
        ZipFile(file).use { zip ->
            assertEquals(size + 2, zip.size())
            for (id in listOf(1, size / 2, size)) {
                val entry = checkNotNull(zip.getEntry("chat_sessions/scale-$id.json"))
                zip.getInputStream(entry).use { data ->
                    assertEquals(expectedMessages(id),
                        JSONObject(data.readBytes().decodeToString()).getJSONArray("messages").length())
                }
            }
        }
        assertTrue(manifest && index)
        assertEquals(size, bodies.cardinality())
        assertEquals(bodies, rows)
        assertEquals(if (dense) size * 2 else size, messages)
    }

    /** 根据夹具疏密形态（`pairs` 或 `archive`）计算第 `n` 号合成会话应有的消息总条数。 */
    private fun expectedMessages(n: Int): Int = when {
        dense -> 2
        n == 1 || (n % 100 == 0 && n != 100) -> 100
        else -> 0
    }

    /** 独立 Instrumentation 导出压测入口（需显式传入 `-e phase export`）。 */
    @Test
    fun verifyFullExportOnDisk() {
        assumeTrue(args.getString("phase") == "export")
        checkExport(args.getString("retain") == "true")
    }

    /** 执行全库流式导出、后台峰值内存采样、归档双向核验及按需保留回环文件（`retain = true`）。 */
    internal fun checkExport(retain: Boolean) = runBlocking {
        check(app.packageName == "com.rankchord.nuwa.scalelab")
        val store = ViewModelStore()
        lateinit var model: ChatViewModel
        runner.runOnMainSync {
            model = ViewModelProvider(store, ViewModelProvider.AndroidViewModelFactory.getInstance(app))[ChatViewModel::class.java]
        }
        var high = 0L
        var peakPss = 0
        val start = now
        val runtime = Runtime.getRuntime()
        val monitor = launch(Dispatchers.Default) {
            var nextSample = start
            while (true) {
                high = maxOf(high, runtime.totalMemory() - runtime.freeMemory())
                if (now >= nextSample) {
                    peakPss = maxOf(peakPss, Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }.totalPss)
                    report("stage=exportProgress ms=" + (now - start) + " heapHighKiB=" + high / 1024 + " pssKiB=$peakPss")
                    nextSample = now + 15_000
                }
                delay(250)
            }
        }
        try {
            withTimeout(90_000) {
                while (!model.uiState.value.historyLoaded && !model.uiState.value.historyLoadFailed) delay(25)
            }
            assertEquals(size, model.uiState.value.sessionCount)
            val exportStart = now
            val (_, file) = model.exportSessionsToTempZip()
            try {
                val written = now
                report("stage=exportWritten bytes=" + file.length() + " heapHighKiB=" + high / 1024 + " pssKiB=$peakPss")
                verifyArchive(file)
                val verified = now
                monitor.cancel()
                monitor.join()
                assertTrue(app.cacheDir.listFiles().orEmpty().none { it.name.startsWith("nuwa-export-") })
                report("stage=exportChecked sessions=$size dense=$dense bytes=" + file.length() +
                    " exportMs=" + (written - exportStart) + " checkMs=" + (verified - written) +
                    " heapHighKiB=" + high / 1024 + " pssKiB=$peakPss")
                if (retain) {
                    check(file.renameTo(File(app.filesDir, "scale-roundtrip.zip")))
                }
            } finally {
                check(file.delete() || !file.exists())
            }
        } finally {
            monitor.cancel()
            runner.runOnMainSync { store.clear() }
        }
    }
}
