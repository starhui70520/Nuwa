package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteOpenHelper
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
            repeat(2) {
                val helper = open(name)
                try {
                    val failure = runCatching { helper.writableDatabase.version }.exceptionOrNull()
                    assertTrue("A damaged database was silently replaced", failure != null)
                    assertTrue("The original database was deleted", file.isFile)
                    assertArrayEquals(original, file.readBytes())
                } finally {
                    helper.close()
                }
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
}
