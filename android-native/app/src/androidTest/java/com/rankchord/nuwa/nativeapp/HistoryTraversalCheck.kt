package com.rankchord.nuwa.nativeapp

import android.os.SystemClock
import com.rankchord.nuwa.nativeapp.data.CatalogDirection
import com.rankchord.nuwa.nativeapp.data.HistoryCatalog
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import java.util.BitSet
import java.util.Collections
import java.util.Random

/** Checks the real drawer cursor API without keeping 300k model objects in the test process. */
internal class HistoryTraversalCheck(
    private val catalog: HistoryCatalog,
    private val count: Int,
    private val report: (String) -> Unit,
) {
    fun checkAllPages() {
        val seen = BitSet(count + 1)
        val forward = IntArray(count)
        val start = SystemClock.elapsedRealtime()
        var loaded = 0
        var pages = 0
        var pinned = 0
        var previous: SessionSummary? = null
        var page = catalog.page()
        while (true) {
            check(page.hasNewer == (pages > 0))
            check(page.rows.size == minOf(count - loaded, HistoryCatalog.PAGE_SIZE))
            for (row in page.rows) {
                val n = number(row)
                check(!seen[n]) { "Repeated catalog entry" }
                seen.set(n)
                check(row.isPinned == (n % 16_777 == 0))
                if (row.isPinned) pinned++
                val prefix = if (n == 41) "青鸟藏书" else "目录"
                check(row.title == "$prefix 第$n 卷")
                // All synthetic pin timestamps tie. The secondary key crosses page boundaries.
                previous?.let { before ->
                    check(when {
                        before.isPinned != row.isPinned -> before.isPinned
                        before.updatedAt != row.updatedAt -> before.updatedAt > row.updatedAt
                        else -> before.id > row.id
                    }) { "Catalog order changed across a timestamp tie" }
                }
                previous = row
                forward[loaded++] = n
            }
            pages++
            if (!page.hasOlder) break
            check(loaded < count)
            page = catalog.page(page.rows.last(), CatalogDirection.OLDER)
        }
        check(loaded == count && seen.cardinality() == count && pinned == count / 16_777)
        val half = SystemClock.elapsedRealtime()
        var reverse = 0
        while (true) {
            for (row in page.rows.asReversed()) {
                check(forward[--loaded] == number(row)) { "Backwards navigation returned a different session" }
            }
            reverse++
            if (!page.hasNewer) break
            check(loaded > 0)
            page = catalog.page(page.rows.first(), CatalogDirection.NEWER)
            check(page.hasOlder && page.rows.size == HistoryCatalog.PAGE_SIZE)
        }
        check(loaded == 0 && reverse == pages)
        report("stage=catalogSweep sessions=$count unique=" + seen.cardinality() +
            " pinned=$pinned pages=$pages reverse=$reverse forwardMs=" + (half - start) +
            " backwardMs=" + (SystemClock.elapsedRealtime() - half))
    }

    private fun number(row: SessionSummary): Int {
        val n = row.id.removePrefix("scale-").toInt()
        check(n in 1..count && row.id == "scale-$n")
        return n
    }

    companion object {
        /**
         * Only use IDs whose decimal text cannot be a prefix of another fixture ID.
         * Every hundredth session has messages on the sparse fixture. Sampling without
         * replacement across strata avoids a benchmark of three warm cache entries.
         */
        fun targets(count: Int, dense: Boolean, requested: Int): List<Int> {
            val step = if (dense) 1 else 100
            val low = count / 10 / step + 1
            val pool = count / step - low + 1
            val n = minOf(requested, pool)
            val random = Random(0x4e575f31L)
            val rows = MutableList(n) { i ->
                val bottom = i * pool / n
                val top = (i + 1) * pool / n
                (low + bottom + random.nextInt(top - bottom)) * step
            }
            Collections.shuffle(rows, random)
            return rows
        }
    }
}
