package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

/**
 * 聊天请求路由作用域绑定（`ChatRequestScope`）与草稿附件预上传隔离（`DraftUploads`）单元测试。
 *
 * - 模块职责：验证登录失效或退登时的防跨渠道自动扣费隔离、活跃聊天协程对当前激活路由变更的精准取消绑定、
 *   同账号重登对旧请求子协程树的彻底阻断，以及 `DraftUploads` 在 `NonCancellable` 慢上传退登吊销与多草稿并发重试/移除下的归属隔离。
 * - 调用链与依赖：由 `ChatViewModel` 在发起聊天生成与附件后台预上传时通过 `AccountOperations.beginChatRequest()` 绑定协程生命周期。
 * - 核心约束：
 *   1. RankChord 登录失效或 DeepSeek 账号退登时，必须保持当前 `authMode` 并清空 `effectiveSecret`，绝不自动滑落去消耗用户已保存的自定义付费 `apiKey` 或另一账号额度，直至用户显式切换渠道。
 *   2. 仅当已持久化的变更触及当前正在使用的认证路由时才取消在途聊天任务；未落盘的失败退登、无关旁路退登或同渠道托管 Key 自动续期均不打断当前对话流。
 *   3. 即使预上传协程内部使用 `NonCancellable` 屏蔽取消信号，账号退出登录后迟到返回的 `serverId` 也严禁发布（必须触发 `onRevoked` 回退本地态）。
 */
class ChatRequestScopeTest {
    private val all = AppSettings(
        authMode = AuthMode.RANKAI_FREE, rcAccessToken = "session", rcRankaiApiKey = "personal",
        rcUser = RankChordAccountUser("fixture"), apiKey = "custom", dshToken = "saved",
    )
    private var current = all
    private var writable = true
    private val accounts = AccountOperations({ current }) { _, next, _ ->
        if (writable) current = next
        writable
    }

    /**
     * 验证 RankChord 登录态失效后停留在当前模式且 `hasActiveCredential = false`，不会擅自启用旁路 `apiKey` 或 `dshToken`，仅在用户主动切换到 `API_KEY` 后才生效。
     */
    @Test fun invalidLoginRequiresUserSelectionEvenWithOtherPaidChannels() {
        accounts.beginRankRequest().invalid()
        assertEquals(AuthMode.RANKAI_FREE, current.authMode)
        assertFalse(current.shouldShowLegacyFreeUpgrade)
        assertFalse(current.hasActiveCredential)
        assertEquals("", current.effectiveSecret)
        assertEquals("custom", current.apiKey)
        assertEquals("saved", current.dshToken)
        accounts.update { it.copy(authMode = AuthMode.API_KEY) }
        assertTrue(current.hasActiveCredential)
        assertEquals("custom", current.effectiveSecret)
    }

    /**
     * 验证退出 DeepSeek 账号后不会自动切去消费已存的 RankAI 个人密钥，必须等待用户显式更改 `authMode`。
     */
    @Test fun deepSeekLogoutNeverSpendsFromOtherAccounts() {
        current = all.copy(authMode = AuthMode.DEEPSEEK_ACCOUNT)
        assertTrue(accounts.signOutDeepSeek())
        assertEquals(AuthMode.DEEPSEEK_ACCOUNT, current.authMode)
        assertFalse(current.hasActiveCredential)
        assertEquals("", current.effectiveSecret)
        assertTrue(current.hasPersonalRankAIKey)
        accounts.update { it.copy(authMode = AuthMode.RANKAI_FREE) }
        assertEquals("personal", current.effectiveSecret)
    }

    /**
     * 验证存储写入失败的退登、无关渠道退登以及同渠道内开关/托管 Key 刷新均保持在途聊天协程存活，唯有已提交的活跃路由切换才立即取消任务。
     */
    @Test fun onlyACommittedChangeToTheActiveRouteStopsWork() = runBlocking {
        val original = accounts.beginChatRequest()
        val job = launch(start = CoroutineStart.UNDISPATCHED) { original.bind(); awaitCancellation() }
        writable = false
        assertFalse(accounts.signOutRankChord())
        assertTrue(job.isActive)
        writable = true
        accounts.signOutDeepSeek()
        accounts.update { it.copy(thinkingEnabled = true, rcRankaiApiKey = "renewed") }
        assertTrue(job.isActive)
        accounts.update { it.copy(authMode = AuthMode.API_KEY) }
        assertTrue(job.isCancelled)
        assertFalse(original.isCurrent())
        job.join()
    }

    /**
     * 验证退登后即便同一用户立即重新登录，退登前启动的父子请求协程树也无法跨代次存活进入下一阶段。
     */
    @Test fun sameUserReloginCannotAdoptALateRequestOrItsChildren() = runBlocking {
        val old = accounts.beginChatRequest()
        val gate = CompletableDeferred<Unit>()
        var nextStage = false
        val parent = launch(start = CoroutineStart.UNDISPATCHED) {
            old.bind()
            launch(start = CoroutineStart.UNDISPATCHED) { gate.await() }.join()
            nextStage = true
        }
        accounts.signOutRankChord()
        accounts.update(setOf(AuthMode.RANKAI_FREE)) { all }
        gate.complete(Unit)
        parent.join()
        assertFalse(nextStage)
        assertTrue(runCatching { old.bind() }.exceptionOrNull() is CancellationException)
        assertTrue(accounts.beginChatRequest().isCurrent())
    }

    /**
     * 验证 `DraftUploads` 面对处于 `NonCancellable` 块中无视取消的上传任务，在用户退出登录时立即回调 `onRevoked` 并在上传最终返回时丢弃过期的服务端文件 ID。
     */
    @Test fun draftWorkerThatIgnoresCancellationCannotPublishAfterLogout() = runBlocking {
        val transfers = DraftUploads(this)
        val late = CompletableDeferred<String>()
        val changes = mutableListOf<String>()
        transfers.start("chat", "file", accounts.beginChatRequest(), onRevoked = { changes.add("local") },
            upload = { withContext(NonCancellable) { late.await() } },
            onComplete = { changes.add(it.getOrThrow()) })
        yield()
        accounts.signOutRankChord()
        late.complete("retired server id")
        yield()
        assertEquals(listOf("local"), changes)
    }

    /**
     * 验证同一附件名在不同会话草稿间的并发上传互不干扰：对草稿 `"a"` 重试仅替换 `"a"` 的旧任务，移除草稿 `"b"` 的附件不影响 `"a"` 的最新上传完成回调。
     */
    @Test fun retriesAndRemovalOnlyAffectTheOwningDraft() = runBlocking {
        val transfers = DraftUploads(this)
        val changes = mutableListOf<String>()
        val waits = (1..3).map { CompletableDeferred<String>() }
        fun start(draft: String, index: Int) {
            transfers.start(draft, "same", accounts.beginChatRequest(), onRevoked = { changes.add("revoked") },
                upload = { waits[index].await() }, onComplete = { changes.add(it.getOrThrow()) })
        }
        start("a", 0)
        start("b", 1)
        yield()
        start("a", 2)
        transfers.remove("b", "same")
        waits.forEachIndexed { i, job -> job.complete(i.toString()) }
        yield()
        assertEquals(listOf("2"), changes)
    }
}
