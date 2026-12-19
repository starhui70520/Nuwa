package com.rankchord.nuwa.nativeapp

import android.os.CancellationSignal
import android.os.SystemClock
import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.CatalogDirection
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 纯 SQL 存储层微基准探针（脱离 Activity / Compose / ViewModel 开销的冷进程数据库耗时测量）。
 *
 * - **模块职责**：在独立新进程中直接打开已预置的大规模实验室数据库（`nuwa_native_preview.db` 与 `SearchIndexDatabase`），逐项测量主库打开、目录计数准备、首页 256 条加载、正向连翻 12 页、反向回翻 12 页、检索库打开、稀有词/标题词/高频词全文检索、目录标题回退匹配及目录一致性对账的微秒级耗时。
 * - **调用链与依赖**：仅在 `com.rankchord.nuwa.scalelab` 且 `-e phase probe` 参数下运行；依赖前序 [LargeHistoryDeviceTest] `seed` 阶段落盘的物理文件。
 * - **核心约束**：只读探测并校验正反向翻页对称性与 `reconcileCatalog() == false`（零不一致），严禁改写现有实验室数据。
 */
@RunWith(AndroidJUnit4::class)
class HistoryStorageProbeTest {
    /** 以纳秒时钟测量给定 SQL 操作并按微秒（`us=`）输出标准化 `NW_SCALE stage=sql` 日志。 */
    private fun <T> measure(label: String, operation: () -> T): T {
        val start = SystemClock.elapsedRealtimeNanos()
        val result = operation()
        Log.i("NuwaScale", "NW_SCALE stage=sql name=$label us=" + (SystemClock.elapsedRealtimeNanos() - start) / 1_000)
        return result
    }

    /** 对既有大规模实验室数据库执行完整的目录翻页、FTS 检索与一致性微基准探测。 */
    @Test
    fun measureExistingLabFixture() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab" && args.getString("phase") == "probe")
        val size = checkNotNull(args.getString("sessions")?.toIntOrNull())
        check(app.getDatabasePath("nuwa_native_preview.db").isFile)
        check(app.getDatabasePath(SearchIndexDatabase.DB_NAME).isFile)
        val db = ChatDatabase(app)
        val index = SearchIndexDatabase(app)
        try {
            measure("open") { db.readableDatabase }
            assertEquals(size, measure("counts") { db.prepareCatalog() })
            val first = measure("first") { db.catalog.page() }
            assertEquals(256, first.rows.size)
            var current = first
            measure("next12") {
                repeat(12) {
                    val page = db.catalog.page(current.rows.last(), CatalogDirection.OLDER)
                    assertEquals(256, page.rows.size)
                    assertTrue(page.rows.none { row -> current.rows.any { it.id == row.id } })
                    current = page
                }
            }
            measure("prev12") { repeat(12) { current = db.catalog.page(current.rows.first(), CatalogDirection.NEWER) } }
            assertEquals(first.rows, current.rows)
            measure("indexOpen") { index.readableDatabase }
            for ((query, name) in listOf("冷杉黎明" to "rare", "青鸟藏书" to "title", "青石街道" to "common")) {
                val hits = measure(name) {
                    index.search(query, db::readRawSessionJson, { id -> db.catalog.find(listOf(id)).firstOrNull()?.title })
                }
                assertEquals(if (name == "common") 60 else 1, hits.size)
            }
            assertEquals(1, measure("titleFallback") {
                db.catalog.matchingTitles(listOf("青鸟藏书"), emptySet(), 60, CancellationSignal())
            }.size)
            assertEquals(false, measure("consistency") { db.reconcileCatalog() })
            assertEquals(size, measure("catalogAgain") { db.prepareCatalog() })
        } finally {
            index.close()
            db.close()
        }
    }
}
