package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.database.sqlite.SQLiteOpenHelper
import java.io.File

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

/**
 * Some device builds handle a bad header before notifying DatabaseErrorHandler.
 * Guard only cold opens. A live handle uses the normal helper fast path and a
 * failed check is never cached. Use the same lock order as SQLiteOpenHelper.close.
 */
abstract class DurableDatabase internal constructor(
    context: Context,
    name: String,
    version: Int,
) : SQLiteOpenHelper(context.applicationContext, name, null, version, PreserveDatabase), java.io.Closeable {
    private val databaseFile = context.applicationContext.getDatabasePath(name)
    private var lastHandle: SQLiteDatabase? = null

    @Synchronized
    final override fun getWritableDatabase(): SQLiteDatabase {
        if (lastHandle?.isOpen != true) DatabaseHeader.verify(databaseFile)
        return super.getWritableDatabase().also { lastHandle = it }
    }

    @Synchronized
    final override fun getReadableDatabase(): SQLiteDatabase {
        if (lastHandle?.isOpen != true) DatabaseHeader.verify(databaseFile)
        return super.getReadableDatabase().also { lastHandle = it }
    }

    @Synchronized
    final override fun close() {
        super.close()
        lastHandle = null
    }
}

internal object DatabaseHeader {
    private val sqlite = "SQLite format 3\u0000".toByteArray(Charsets.US_ASCII)

    fun verify(file: File) {
        if (!file.exists() || file.isFile && file.length() == 0L) {
            val sidecar = listOf("-wal", "-journal").any { File(file.path + it).length() > 0L }
            if (!sidecar) return // Fresh install or an interrupted first create.
        }
        if (file.isFile && file.length() >= 100L && file.inputStream().use { input ->
                sqlite.all { byte -> input.read() == byte.toInt() }
            }
        ) return
        throw SQLiteDatabaseCorruptException("本地数据库文件头异常，已保留原文件并停止打开")
    }
}
