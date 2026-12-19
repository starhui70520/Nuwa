package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteOpenHelper
import android.database.sqlite.SQLiteDatabaseCorruptException
import java.io.File
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

/**
 * 损坏 SQLite 数据库字节保留与防静默清库（Database Retention）真机测试。
 *
 * - **模块职责**：验证 [ChatDatabase] 与 [KnowledgeDatabase] 在面对非法头部字节、二次打开截断文件以及“空主库文件 + 非空 `-wal` 伴生日志”异常状态时，始终抛出 [SQLiteDatabaseCorruptException] 并原封不动保留磁盘原始字节。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；所有测试均创建一次性 UUID 命名的数据库文件，验证自定义数据库防删保护（避免 Android 默认 `DefaultDatabaseErrorHandler` 静默删除用户受损库并新建空库）。
 * - **核心约束**：严禁使用应用生产数据库名；无论是首次读写打开、同一 Helper 重试打开还是关闭后重新实例化 Helper 打开，受损主库文件与 `-wal` 文件字节均不得被篡改或抹除。
 */
@RunWith(AndroidJUnit4::class)
class DatabaseRetentionDeviceTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext

    /**
     * 通用受损文件打开校验：写入 8KB 非法伪随机字节后，连续校验读写模式、只读模式及新 Helper 实例重开均抛出 [SQLiteDatabaseCorruptException] 且文件字节零变化。
     */
    private fun verifyRejectedOpen(open: (String) -> SQLiteOpenHelper) {
        val name = "broken-lab-${UUID.randomUUID()}.db"
        val file = app.getDatabasePath(name)
        file.parentFile?.mkdirs()
        check(file.createNewFile())
        val original = ByteArray(8192) { (it * 13 + 1).toByte() }
        try {
            file.writeBytes(original)
            val helper = open(name)
            try {
                repeat(2) { attempt ->
                    val failure = runCatching {
                        (if (attempt == 0) helper.writableDatabase else helper.readableDatabase).version
                    }.exceptionOrNull()
                    assertTrue("A damaged database was silently replaced", failure is SQLiteDatabaseCorruptException)
                    assertTrue("The original database was deleted", file.isFile)
                    assertArrayEquals(original, file.readBytes())
                }
            } finally {
                helper.close()
            }
            val reopened = open(name)
            try {
                val failure = runCatching { reopened.writableDatabase.version }.exceptionOrNull()
                assertTrue("A damaged database survived only the first open", failure is SQLiteDatabaseCorruptException)
                assertArrayEquals(original, file.readBytes())
            } finally {
                reopened.close()
            }
        } finally {
            app.deleteDatabase(name)
        }
    }

    /** 验证聊天主库 [ChatDatabase] 打开损坏文件时每次均拒绝并完整保留原始字节。 */
    @Test fun failedChatOpenRetainsOriginalBytesOnEveryAttempt() {
        verifyRejectedOpen { ChatDatabase(app, it) }
    }

    /** 验证角色工坊知识库 [KnowledgeDatabase] 打开损坏文件时每次均拒绝并完整保留原始字节。 */
    @Test fun failedKnowledgeOpenRetainsOriginalBytesOnEveryAttempt() {
        verifyRejectedOpen { KnowledgeDatabase(app, it) }
    }

    /** 验证正常初始化并关闭的 Helper 在底层文件被截断至 22 字节后再次重开时，仍会重新校验文件头并拦截损坏状态。 */
    @Test fun closeThenReopenChecksHeaderAgain() {
        val name = "reopen-lab-${UUID.randomUUID()}.db"
        val file = app.getDatabasePath(name)
        val helper = ChatDatabase(app, name)
        try {
            assertTrue(helper.writableDatabase.version > 0)
            helper.close()
            assertTrue(helper.readableDatabase.version > 0)
            helper.close()
            val cut = file.readBytes().copyOf(22)
            file.writeBytes(cut)
            assertTrue(runCatching { helper.readableDatabase }.exceptionOrNull() is SQLiteDatabaseCorruptException)
            assertArrayEquals(cut, file.readBytes())
        } finally {
            helper.close()
            app.deleteDatabase(name)
        }
    }

    /** 验证当主 `.db` 文件意外变为空文件（0 字节）但存在非空 `-wal` 预写日志时，打开操作拒绝覆写并保护 `-wal` 原始现场供后续恢复。 */
    @Test fun emptyMainFileMustNotDiscardAnExistingWal() {
        val name = "companion-lab-${UUID.randomUUID()}.db"
        val file = app.getDatabasePath(name)
        file.parentFile?.mkdirs()
        val wal = File(file.path + "-wal")
        val bytes = ByteArray(198) { it.toByte() }
        val helper = KnowledgeDatabase(app, name)
        try {
            check(file.createNewFile())
            wal.writeBytes(bytes)
            assertTrue(runCatching { helper.writableDatabase }.exceptionOrNull() is SQLiteDatabaseCorruptException)
            assertArrayEquals(bytes, wal.readBytes())
        } finally {
            helper.close()
            app.deleteDatabase(name)
        }
    }
}
