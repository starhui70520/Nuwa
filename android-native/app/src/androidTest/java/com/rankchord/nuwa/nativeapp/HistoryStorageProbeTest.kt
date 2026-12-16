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

/** Measure individual SQL operations in a new process, without Activity/ViewModel initialization. */
@RunWith(AndroidJUnit4::class)
class HistoryStorageProbeTest {
    private fun <T> measure(label: String, operation: () -> T): T {
        val start = SystemClock.elapsedRealtimeNanos()
        val result = operation()
        Log.i("NuwaScale", "NW_SCALE stage=sql name=$label us=" + (SystemClock.elapsedRealtimeNanos() - start) / 1_000)
        return result
    }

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
