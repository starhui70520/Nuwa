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

/** Never use the app's own database names. All files are private throwaway fixtures. */
@RunWith(AndroidJUnit4::class)
class DatabaseRetentionDeviceTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext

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

    @Test fun failedChatOpenRetainsOriginalBytesOnEveryAttempt() {
        verifyRejectedOpen { ChatDatabase(app, it) }
    }

    @Test fun failedKnowledgeOpenRetainsOriginalBytesOnEveryAttempt() {
        verifyRejectedOpen { KnowledgeDatabase(app, it) }
    }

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
