package com.rankchord.nuwa.nativeapp

import android.os.SystemClock
import com.rankchord.nuwa.nativeapp.data.CatalogDirection
import com.rankchord.nuwa.nativeapp.data.HistoryCatalog
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import java.util.BitSet
import java.util.Collections
import java.util.Random

/**
 * 30 万规模目录全页双向游标遍历校验器与分层抽样目标生成器。
 *
 * - **模块职责**：在不将 30 万个模型对象同时驻留测试进程内存的前提下（仅用 `BitSet` + `IntArray`），驱动真实 [HistoryCatalog.page] 从首页正向翻到底页再从底页反向翻回首页，逐行核对唯一性、置顶标记、标题模板、跨页时间戳并列下的二级排序键单调性以及正反向序列严格镜像一致。
 * - **调用链与依赖**：供 [LargeHistoryDeviceTest] 在开启 `checkCoverage=true` 时调用遍历目录并生成分层无放回随机搜索抽样集。
 * - **核心约束**：内存占用必须严格 O(N bits + N ints) 有界，杜绝因测试校验器自身持有 `SessionSummary` 引用导致 OOM 或干扰被测堆内存曲线。
 */
internal class HistoryTraversalCheck(
    private val catalog: HistoryCatalog,
    private val count: Int,
    private val report: (String) -> Unit,
) {
    /** 正向扫完整个目录并反向逐页回退校验每一行序号、置顶数与严格全序不变量，输出 `stage=catalogSweep` 耗时报告。 */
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

    /** 解析并校验形如 `"scale-<n>"` 的标准合成会话 ID 序号。 */
    private fun number(row: SessionSummary): Int {
        val n = row.id.removePrefix("scale-").toInt()
        check(n in 1..count && row.id == "scale-$n")
        return n
    }

    companion object {
        /**
         * 生成固定随机种子下的分层无放回抽样会话序号列表：
         * - 仅选取 `count / 10` 以上的较大十进制编号，避免短数字成为其他会话编号前缀；
         * - 稀疏夹具（`dense == false`）按 100 步长仅抽取带正文的会话，消除只测几个热缓存页的基准失真。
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
