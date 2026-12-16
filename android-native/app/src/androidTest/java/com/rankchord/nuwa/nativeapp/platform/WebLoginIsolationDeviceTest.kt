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

/** Test only isolated WebView stores, no navigation, network permission, credentials or shared data. */
@RunWith(AndroidJUnit4::class)
class WebLoginIsolationDeviceTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app = runner.targetContext

    @Before fun labOnly() = assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")

    private fun onMain(block: () -> Unit) {
        var raised: Throwable? = null
        runner.runOnMainSync {
            try { block() } catch (failure: Throwable) { raised = failure }
        }
        raised?.let { throw it }
    }

    private fun await(block: (Runnable) -> Unit) {
        val finished = CountDownLatch(1)
        onMain { block(Runnable { finished.countDown() }) }
        assertTrue("WebView operation did not finish", finished.await(30, TimeUnit.SECONDS))
    }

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
