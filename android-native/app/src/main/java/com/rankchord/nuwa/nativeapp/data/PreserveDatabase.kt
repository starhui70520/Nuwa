package com.rankchord.nuwa.nativeapp.data

import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException

/**
 * These files are the only local copies of the user's records. Do not allow
 * Android's default corruption handler to unlink a file and silently open an
 * empty replacement. Fail the current operation and leave recovery to the user.
 * The derived search index has its own rebuild path and does not use this handler.
 */
internal object PreserveDatabase : DatabaseErrorHandler {
    override fun onCorruption(dbObj: SQLiteDatabase) {
        throw SQLiteDatabaseCorruptException("本地数据库异常，已停止本次操作并保留原文件")
    }
}
