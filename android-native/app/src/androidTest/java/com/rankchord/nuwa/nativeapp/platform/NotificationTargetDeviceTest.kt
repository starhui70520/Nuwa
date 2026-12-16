package com.rankchord.nuwa.nativeapp.platform

import android.content.Intent
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.MainActivity
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class NotificationTargetDeviceTest {
    @Test fun streamReturnsToTheInstalledLauncherWithNoImportedContent() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = checkNotNull(StreamKeepAliveService.notificationTarget(app))
        assertEquals(app.packageName, intent.component?.packageName)
        assertEquals(MainActivity::class.java.name, intent.component?.className)
        assertEquals(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP, intent.flags)
        assertNull(intent.data)
        assertNull(intent.extras)
        assertNull(intent.action)
        assertNull(intent.clipData)
    }
}
