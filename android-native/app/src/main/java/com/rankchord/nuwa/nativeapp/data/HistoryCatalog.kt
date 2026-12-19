package com.rankchord.nuwa.nativeapp.data

import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.os.CancellationSignal
import com.rankchord.nuwa.nativeapp.model.SessionSummary

/**
 * 模块职责：侧边栏会话目录表（`session_catalog`）的固定内存上界游标分页器与标题兜底扫描器。
 * 调用链与依赖：由 [ChatDatabase] 与 [StudioHistory] 实例化，向抽屉列表、[HistoryIndexer] 与 [HistorySearch]
 * 提供基于复合索引键 `(is_pinned, pinned_at, updated_at, id)` 的双向分页、按 ID 批量查询及未建索引标题匹配。
 * 核心约束：
 * 1. 时间戳并不唯一，所有排序与翻页游标必须包含 `id` 作为平局决胜键，保证 300k 会话规模下翻页绝不丢行或重复。
 * 2. 针对 Android 旧版 SQLite（如 3.19）无法对 `COALESCE(pinned_at, updated_at)` 走复合索引的范围扫描缺陷，将 `pinned_at IS NULL` 与 `pinned_at IS NOT NULL` 拆为两次 `INDEXED BY` 精确查找并在内存归并排序。
 */

/** 侧边栏单页会话摘要切片及前后可翻页边界标记。 */
internal data class CatalogPage(
    val rows: List<SessionSummary>,
    val hasNewer: Boolean,
    val hasOlder: Boolean,
) {
    companion object {
        val EMPTY = CatalogPage(emptyList(), false, false)
    }
}

/** 目录游标翻页方向（首页、向更新方向回翻、向更早方向下翻）。 */
internal enum class CatalogDirection { FIRST, NEWER, OLDER }

/**
 * 面向 300k 级历史目录的索引驱动分页与检索访问器；当注入 [ordinaryReader] 时自动排除已绑定工坊项目/角色的会话。
 */
internal class HistoryCatalog(
    private val store: HistoryReader,
    private val ordinaryReader: SQLiteDatabase? = null,
) {
    private val db get() = ordinaryReader ?: store.getReadableDatabase()

    /** 读取当前目录表的总行数（委托 [CatalogCounts] 缓存以避免全表扫描）。 */
    fun count(): Int = CatalogCounts.read(db).catalog

    /**
     * 以 [anchor] 为游标按 [direction] 获取最多 [size] 条会话摘要。
     * 分别检索 `pinned_at IS NULL` 与 `pinned_at IS NOT NULL` 子区间以强制命中 B-tree 索引，杜绝全表回表排序。
     */
    fun page(
        anchor: SessionSummary? = null,
        direction: CatalogDirection = CatalogDirection.FIRST,
        size: Int = PAGE_SIZE,
    ): CatalogPage {
        require(size in 1..1024)
        require((anchor == null) == (direction == CatalogDirection.FIRST))
        val newer = direction == CatalogDirection.NEWER
        val rows = ArrayList<SessionSummary>(size + 1)
        val firstPinned = anchor?.isPinned ?: true
        val groups = if (firstPinned == newer) listOf(firstPinned) else listOf(firstPinned, !firstPinned)
        val order = if (newer) ORDER.reversed() else ORDER
        for (pinned in groups) {
            val remaining = size + 1 - rows.size
            if (remaining == 0) break
            val key = anchor?.takeIf { it.isPinned == pinned }
            val matches = ArrayList<SessionSummary>(remaining)
            seek(matches, pinned, hasPinTime = false, key, newer, remaining)
            val before = matches.size
            seek(matches, pinned, hasPinTime = true, key, newer, remaining)
            if (before > 0 && matches.size > before) matches.sortWith(order)
            rows.addAll(matches.subList(0, minOf(matches.size, remaining)))
        }
        val more = rows.size > size
        if (more) rows.removeAt(rows.lastIndex)
        if (newer) rows.reverse()
        return CatalogPage(
            rows = rows,
            hasNewer = if (newer) more else anchor != null,
            hasOlder = if (newer) anchor != null else more,
        )
    }

    private fun seek(
        rows: MutableList<SessionSummary>,
        pinned: Boolean,
        hasPinTime: Boolean,
        anchor: SessionSummary?,
        newer: Boolean,
        limit: Int,
    ) {
        val order = if (newer) "ASC" else "DESC"
        val cmp = if (newer) ">" else "<"
        val args = ArrayList<String>(5)
        val sql = buildString {
            append("SELECT $COLUMNS FROM session_catalog INDEXED BY ")
            // Some imported rows retain a timestamp after being unpinned. SQLite 3.19
            // otherwise scans the entire unpinned range and sorts it on every page.
            // A literal predicate lets the planner prove the partial index applies.
            if (!pinned && hasPinTime && !db.isReadOnly) {
                append("idx_catalog_unpinned_time WHERE is_pinned = 0 AND pinned_at IS NOT NULL")
            } else {
                append("idx_catalog_sort WHERE is_pinned = ?")
                args.add(if (pinned) "1" else "0")
                append(if (hasPinTime) " AND pinned_at IS NOT NULL" else " AND pinned_at IS NULL")
            }
            if (ordinaryReader != null) {
                append(" AND NOT EXISTS (SELECT 1 FROM visible_bindings b WHERE b.session_id=session_catalog.id)")
            }
            if (anchor != null) {
                if (pinned) {
                    // Both pin groups compare against the same logical tuple, even when the
                    // anchor has an explicit pin time and a legacy neighbor has only updated_at.
                    val key = if (hasPinTime) "pinned_at" else "updated_at"
                    append(" AND ($key, updated_at, id) $cmp (CAST(? AS INTEGER), CAST(? AS INTEGER), ?)")
                    args.add((anchor.pinnedAt ?: anchor.updatedAt).toString())
                } else {
                    append(" AND (updated_at, id) $cmp (CAST(? AS INTEGER), ?)")
                }
                args.add(anchor.updatedAt.toString())
                args.add(anchor.id)
            }
            append(" ORDER BY ")
            if (pinned && hasPinTime) append("pinned_at $order, ")
            append("updated_at $order, id $order LIMIT ?")
            args.add(limit.toString())
        }
        db.rawQuery(sql, args.toTypedArray()).use { cursor ->
            while (cursor.moveToNext()) rows.add(cursor.catalogSummary())
        }
    }

    /** 按指定 ID 集合分批（每批 400 个绑定参数）查询目录摘要。 */
    fun find(ids: Collection<String>): List<SessionSummary> {
        if (ids.isEmpty()) return emptyList()
        val output = ArrayList<SessionSummary>(ids.size)
        ids.asSequence().chunked(400).forEach { slice ->
            val binds = slice.joinToString(",") { "?" }
            db.rawQuery("SELECT $COLUMNS FROM session_catalog WHERE id IN ($binds)", slice.toTypedArray()).use { c ->
                while (c.moveToNext()) output.add(c.catalogSummary())
            }
        }
        return output
    }

    /** 查询以 [prefix] 开头的所有既有会话标题集合，供创建分支时生成不重名标题。 */
    fun branchTitles(prefix: String): Set<String> =
        db.rawQuery("SELECT title FROM session_catalog WHERE instr(title, ?) = 1", arrayOf(prefix)).use { c ->
            buildSet { while (c.moveToNext()) add(c.getString(0)) }
        }

    /** 按主键 `id > after` 稳定分页拉取 `(id, updated_at)` 对，供后台索引回填核对版本（避免 `updated_at` 排序在并发编辑时漏行）。 */
    fun timestamps(after: String?, size: Int = 256): List<Pair<String, Long>> {
        require(size in 1..1024)
        val sql = "SELECT id, updated_at FROM session_catalog " + if (after == null) {
            "ORDER BY id LIMIT ?"
        } else {
            "WHERE id > ? ORDER BY id LIMIT ?"
        }
        val args = if (after == null) arrayOf(size.toString()) else arrayOf(after, size.toString())
        return db.rawQuery(sql, args).use { c ->
            buildList(size) { while (c.moveToNext()) add(c.getString(0) to c.getLong(1)) }
        }
    }

    /** 按主键升序流式遍历全库目录摘要（供全量导出迭代使用，每批加载一页）。 */
    fun allById(): Sequence<SessionSummary> = sequence {
        var last: String? = null
        while (true) {
            val cursorId = last
            val where = if (cursorId == null) "" else "WHERE id > ?"
            val args = cursorId?.let { arrayOf(it) }
            val rows = db.rawQuery(
                "SELECT $COLUMNS FROM session_catalog $where ORDER BY id LIMIT $PAGE_SIZE", args,
            ).use { c -> buildList { while (c.moveToNext()) add(c.catalogSummary()) } }
            yieldAll(rows)
            if (rows.size < PAGE_SIZE) break
            last = rows.last().id
        }
    }

    /**
     * 针对尚未同步至 FTS 二级索引的会话标题执行顺序扫描兜底匹配（支持可取消 [signal] 与全半角折叠核验）。
     */
    fun matchingTitles(
        clauses: List<String>,
        excluded: Set<String>,
        limit: Int,
        signal: CancellationSignal,
        pendingOnly: Boolean = false,
    ): List<SessionSummary> {
        if (clauses.isEmpty() || limit <= 0) return emptyList()
        val found = ArrayList<SessionSummary>(limit)
        val columnFilter = clauses.take(8).joinToString(" AND ") { term ->
            if (term.any { it in 'a'..'z' }) "instr(lower(title), ?) > 0" else "instr(title, ?) > 0"
        }
        val folded = clauses.any { clause -> clause.any { it in '!'..'~' } }
        val match = if (folded) "($columnFilter) OR title GLOB '*[！-～]*'" else columnFilter
        // This is a fallback for missing postings, not an ordered index lookup.
        // A sequential scan avoids one random table read per title on slow flash.
        val sql = if (pendingOnly) {
            // Drive lookups from the usually empty queue, even before SQLite has statistics.
            "SELECT $COLUMNS FROM ${SearchJournal.TABLE} p CROSS JOIN session_catalog c " +
                "WHERE c.id=p.session_id AND ($match) ORDER BY p.seq DESC"
        } else {
            "SELECT $COLUMNS FROM session_catalog NOT INDEXED WHERE $match ORDER BY rowid DESC"
        }
        db.rawQuery(sql, clauses.take(8).toTypedArray(), signal).use { c ->
            while (found.size < limit && c.moveToNext()) {
                signal.throwIfCanceled()
                if (c.getString(0) in excluded) continue
                if (SearchTokenizer.extractSnippet(c.getString(1), clauses) != null) found.add(c.catalogSummary())
            }
        }
        return found
    }

    companion object {
        const val PAGE_SIZE = 256
        private const val COLUMNS = "id, title, is_pinned, pinned_at, created_at, updated_at, auto_compact"

        val ORDER = Comparator<SessionSummary> { a, b ->
            val pinned = b.isPinned.compareTo(a.isPinned)
            if (pinned != 0) return@Comparator pinned
            if (a.isPinned) {
                val pinTime = (b.pinnedAt ?: b.updatedAt).compareTo(a.pinnedAt ?: a.updatedAt)
                if (pinTime != 0) return@Comparator pinTime
            }
            val time = b.updatedAt.compareTo(a.updatedAt)
            if (time != 0) time else b.id.compareTo(a.id)
        }
    }
}

/** 将 `session_catalog` 固定列序的当前游标行映射为不可变 [SessionSummary]。 */
internal fun Cursor.catalogSummary() = SessionSummary(
    id = getString(0), title = getString(1),
    isPinned = getInt(2) != 0, pinnedAt = if (isNull(3)) null else getLong(3),
    createdAt = getLong(4), updatedAt = getLong(5),
    autoCompact = if (isNull(6)) null else getInt(6) != 0,
)
