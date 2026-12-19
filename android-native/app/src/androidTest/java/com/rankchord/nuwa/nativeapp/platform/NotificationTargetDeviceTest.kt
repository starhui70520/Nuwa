package com.rankchord.nuwa.nativeapp.platform

import android.content.Intent
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.MainActivity
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 流式保活前台服务通知点击跳转目标（[StreamKeepAliveService.notificationTarget]）安全隔离真机测试。
 *
 * - **模块职责**：验证后台流式生成期间状态栏保活通知构造的回跳 `Intent` 精确指向当前已安装包名下的 [MainActivity]，且携带 `FLAG_ACTIVITY_SINGLE_TOP | FLAG_ACTIVITY_CLEAR_TOP` 复用栈顶实例。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；直接调用平台层 `StreamKeepAliveService.notificationTarget(Context)`。
 * - **核心约束**：返回的通知 `Intent` 必须严格清空 `data`、`extras`、`action` 与 `clipData`（全部为 `null`），防止点击通知返回前台时意外重放上一次外部文件分享/导入 Intent！
 */
@RunWith(AndroidJUnit4::class)
class NotificationTargetDeviceTest {
    /** 验证保活通知目标 Intent 仅唤醒当前应用主界面且不夹带任何外部导入 URI、Action 或附件载荷。 */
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
