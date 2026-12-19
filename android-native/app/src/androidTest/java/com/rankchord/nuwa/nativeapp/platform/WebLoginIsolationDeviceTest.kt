package com.rankchord.nuwa.nativeapp.platform

import android.webkit.CookieManager
import android.webkit.WebView
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.service.AvatarImageLoader
import java.io.File
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * WebView 登录会话 Cookie 域隔离（[DeepSeekWebSession]）与退登头像缓存代数淘汰（[AvatarImageLoader]）真机测试。
 *
 * - **模块职责**：在无网络请求、无真实账号凭据的离线 `com.rankchord.nuwa.scalelab` 进程中，验证：(1) 退出平台账号登录（`DeepSeekWebSession.clearLogin`）仅精准清除 `PLATFORM` 域的登录 Cookie，绝不误删旧版迁移所需的 `CHAT` 域 Cookie 或无关第三方站点 Cookie；`clearChatCookies` 仅清理 `CHAT` 域而不波及无关站点；(2) `AvatarImageLoader.evictAll` 立即删除磁盘头像缓存并推进 `revision` 代数，使携带旧代数的在途异步头像加载被直接丢弃。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；在主线程创建离线 `WebView` 并挂载 [DeepSeekWebSession]，使用随机哨兵 Cookie 名验证系统 `CookieManager` 域清理边界。
 * - **核心约束**：测试全程不发起任何外部页面导航，并在 `finally` 中清除哨兵 Cookie 及销毁 `WebView` 实例。
 */
@RunWith(AndroidJUnit4::class)
class WebLoginIsolationDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app = runner.targetContext

    /** 限制本套件仅在隔离的 `com.rankchord.nuwa.scalelab` 包名下运行，避免触碰宿主应用真实 WebView Cookie 库。 */
    @Before fun labOnly() = assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")

    /** 在主线程同步执行代码块并将内部抛出的任何异常透传回测试线程。 */
    private fun onMain(block: () -> Unit) {
        var raised: Throwable? = null
        runner.runOnMainSync {
            try { block() } catch (failure: Throwable) { raised = failure }
        }
        raised?.let { throw it }
    }

    /** 在主线程启动带完成回调的异步 WebView/Cookie 操作并在测试线程等待最多 30 秒。 */
    private fun await(block: (Runnable) -> Unit) {
        val finished = CountDownLatch(1)
        onMain { block(Runnable { finished.countDown() }) }
        assertTrue("WebView operation did not finish", finished.await(30, TimeUnit.SECONDS))
    }

    /** 验证 `clearLogin` 仅清除平台账号域 Cookie 而保留对话迁移域与无关域 Cookie，`clearChatCookies` 仅清除对话域而不影响其他站点。 */
    @Test fun logoutDoesNotEraseMigrationOrOtherSitesAndNextLoginIsFresh() {
        val account = DeepSeekWebSession.PLATFORM
        val chat = DeepSeekWebSession.CHAT
        val unrelated = "https://example.invalid"
        val sentinel = "nuwa_lab_" + UUID.randomUUID().toString().replace("-", "")
        lateinit var view: WebView
        lateinit var web: CookieManager
        lateinit var login: CookieManager
        onMain {
            view = WebView(app)
            login = DeepSeekWebSession.attach(view)
            web = CookieManager.getInstance()
            web.setAcceptCookie(true)
            login.setAcceptCookie(true)
        }
        fun seed(jar: CookieManager, origin: String) = await { done ->
            jar.setCookie(origin, "$sentinel=1; Path=/; Secure; HttpOnly") { done.run() }
        }
        fun has(jar: CookieManager, origin: String) = jar.getCookie(origin).orEmpty().contains("$sentinel=1")
        try {
            seed(web, account)
            seed(web, chat)
            seed(web, unrelated)
            seed(login, account)
            onMain { assertTrue(has(login, account) && has(web, chat) && has(web, unrelated)) }
            await { DeepSeekWebSession.clearLogin(it) }
            onMain {
                assertFalse(has(login, account))
                assertFalse(has(web, account))
                assertTrue(has(web, chat))
                assertTrue(has(web, unrelated))
            }
            await { DeepSeekWebSession.clearChatCookies(it) }
            onMain {
                assertFalse(has(web, chat))
                assertTrue(has(web, unrelated))
            }
        } finally {
            onMain {
                web.setCookie(unrelated, "$sentinel=; Max-Age=0; Path=/; Secure")
                view.destroy()
            }
        }
    }

    /** 验证登出清空头像缓存目录并递增 `revision` 后，持旧 `revision` 的滞后加载请求返回 `null` 且不会重新创建头像缓存目录。 */
    @Test fun detachedAvatarAndObsoleteDownloadCannotReappearAfterLogout() = runBlocking {
        val folder = File(app.cacheDir, "avatars").apply { mkdirs() }
        val probe = File(folder, "lab-only.img").apply { writeText("old") }
        val previous = AvatarImageLoader.revision
        AvatarImageLoader.evictAll(app)
        assertFalse(probe.exists())
        assertNotEquals(previous, AvatarImageLoader.revision)
        assertNull(AvatarImageLoader.load(app, "https://example.invalid/probe", previous))
        assertFalse(folder.exists())
    }
}
