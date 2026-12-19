package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDoneException

/**
 * 模块职责：历史数据库底层 SQLite 连接借用契约接口（[HistoryReader] / [HistoryWriter]）与绕过 `CursorWindow` 大小限制的单快照安全读取辅助扩展。
 * 调用链与依赖：被 [ChatDatabase]、[HistoryCatalog]、[HistoryCleanup]、[HistoryMediaIndex]、[SearchJournal] 等存储模块调用。
 * 核心约束：
 * 1. 超长会话（如千万字小说 JSON）严禁走普通 `Cursor`（受限于 Android 2MB `CursorWindow`）或多次 `substr` 分片查询（并发流式保存时可能跨 WAL 快照拼接出损坏 JSON）；必须通过单条预编译 `simpleQueryForString()` 在同一快照内一次性读取。
 * 2. 连接生命周期归属宿主 `SQLiteOpenHelper`，各 SQL 辅助函数每次操作按需借用句柄，严禁自行关闭连接。
 */

/** 只读历史数据库句柄借用接口。 */
internal interface HistoryReader {
    fun getReadableDatabase(): SQLiteDatabase
}

/** 读写历史数据库句柄借用接口。 */
internal interface HistoryWriter : HistoryReader {
    fun getWritableDatabase(): SQLiteDatabase
}

/** 检查当前数据库中是否已创建指定表 [name]（兼容尚未建表的旧版历史库）。 */
internal fun SQLiteDatabase.hasHistoryTable(name: String): Boolean =
    rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(name))
        .use { it.moveToFirst() }

/**
 * 在单一 SQLite 语句与 WAL 快照中读取指定会话 [id] 的 `payload_json`，彻底规避 `CursorWindow` 行上限与跨快照撕裂；
 * 若指定 [maxChars]，则利用 `+1` 哨兵前缀检测超长记录并直接放弃（返回 `null`），绝不解码被截断的 JSON。
 */
internal fun SQLiteDatabase.readSessionPayload(id: String, maxChars: Int? = null): String? {
    // A pending-search probe requests one bounded prefix with a sentinel. Never
    // decode a truncated record, and never concatenate pieces across snapshots.
    val sql = if (maxChars == null) "SELECT payload_json FROM sessions WHERE id = ?"
        else "SELECT substr(payload_json, 1, ?) FROM sessions WHERE id = ?"
    return compileStatement(sql).use { statement ->
        if (maxChars == null) {
            statement.bindString(1, id)
        } else {
            statement.bindLong(1, maxChars + 1L)
            statement.bindString(2, id)
        }
        try {
            statement.simpleQueryForString()?.takeIf {
                it.isNotEmpty() && (maxChars == null || it.length <= maxChars)
            }
        } catch (_: SQLiteDoneException) {
            null // Missing row. Preserve actual I/O and database errors for the caller.
        }
    }
}

internal const val CLEANUP_PAGE_SIZE = 384

/** 基于主键游标 `key > ?` 稳定分页扫描清理目标 ID 序列（每页固定 384 条）。 */
internal fun SQLiteDatabase.cleanupPages(
    select: String, key: String, args: List<String> = emptyList(),
): Sequence<List<String>> = sequence {
    var after: String? = null
    while (true) {
        val last = after
        val seek = if (last == null) "" else " AND $key > ?"
        val bindings = if (last == null) args else args + last
        val page = rawQuery("$select$seek ORDER BY $key LIMIT $CLEANUP_PAGE_SIZE", bindings.toTypedArray()).use { c ->
            buildList { while (c.moveToNext()) add(c.getString(0)) }
        }
        if (page.isEmpty()) break
        yield(page)
        if (page.size < CLEANUP_PAGE_SIZE) break
        after = page.last()
    }
}

/** 批量探查给定 [ids] 中当前仍在 `sessions` 主表内存活的会话 ID 集合。 */
internal fun SQLiteDatabase.existingChatIds(ids: List<String>): Set<String> {
    if (ids.isEmpty()) return emptySet()
    val placeholders = ids.joinToString(",") { "?" }
    return rawQuery("SELECT id FROM sessions WHERE id IN ($placeholders)", ids.toTypedArray()).use { c ->
        buildSet { while (c.moveToNext()) add(c.getString(0)) }
    }
}
