package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.database.sqlite.SQLiteOpenHelper
import java.io.File

/**
 * 模块职责：主用户数据 SQLite 防误删保护基类（[DurableDatabase]）、文件头魔数前置校验器（[DatabaseHeader]）与非破坏性损坏处理器（[PreserveDatabase]）。
 * 调用链与依赖：作为 [ChatDatabase] 与 [KnowledgeDatabase] 的共同父类（注：可重建的派生全文索引库 [SearchIndexDatabase] 不使用本处理器）。
 * 核心约束：
 * 1. Android 默认 `DefaultDatabaseErrorHandler` 在检测到数据库损坏时会静默 `unlink` 删除原文件并新建空库，对无云端备份的本地对话/角色卡属于灾难性数据丢失；[PreserveDatabase] 强制抛出 [SQLiteDatabaseCorruptException] 并完整保留原文件供用户导出抢救。
 * 2. 部分 ROM 在触发 `DatabaseErrorHandler` 前就会因坏文件头直接替换库文件，故 [DurableDatabase] 在冷打开前通过 [DatabaseHeader.verify] 先行校验 16 字节 `SQLite format 3\0` 魔数，并保持与 `SQLiteOpenHelper.close()` 一致的同步锁顺序。
 */
internal object PreserveDatabase : DatabaseErrorHandler {
    /** 拦截 SQLite 损坏回调：立即抛出异常中止当前操作，严禁删除磁盘上的原始数据库文件。 */
    override fun onCorruption(dbObj: SQLiteDatabase) {
        throw SQLiteDatabaseCorruptException("本地数据库异常，已停止本次操作并保留原文件")
    }
}

/**
 * 具备冷启动文件头完整性前置校验与防静默删库能力的持久化 `SQLiteOpenHelper` 抽象基类。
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

/** SQLite 数据库物理文件头（前 16 字节魔数及最小 100 字节头长度）校验工具。 */
internal object DatabaseHeader {
    private val sqlite = "SQLite format 3\u0000".toByteArray(Charsets.US_ASCII)

    /** 校验库文件头合法性：仅允许全新未创建文件（且无残留非空 `-wal`/`-journal`）或魔数合法的 SQLite 3 文件通过。 */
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
