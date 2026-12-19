package com.rankchord.nuwa.nativeapp.model

import com.rankchord.nuwa.nativeapp.ui.components.ApiVerification
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

/**
 * 自定义服务商路由草稿切换（[ProviderDraft]）与异步连接验证器（[ApiVerification]）防竞态单元测试。
 *
 * - **模块职责**：验证用户在设置表单切换 API 协议时，官方已知端点（如 OpenAI / DeepSeek / Anthropic）同步联动切换默认地址与模型而第三方自定义中转网关保持原地址不变；校验跨 URL 携带 API Key 的同源安全策略（协议、主机、端口、禁止 userinfo 伪装）；以及 [ApiVerification] 取消/重置后旧在途响应绝不篡改新一轮表单状态。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [ProviderDraft] 与 UI 组件状态辅助类 [ApiVerification]。
 * - **核心约束**：`canCarryKeyTo` 必须严格拒绝降级为 `http://`、非标端口、`user@evil` 域名欺骗以及包含官方域名前缀/路径片段的伪造主机，仅允许大小写/默认 `:443` 等价的同主机 HTTPS 地址复用密钥。
 */
class ProviderDraftTest {
    /** 验证已知官方端点随协议切换自动替换默认网关与模型、自定义中转地址保持原对象不变，且密钥跨地址复用严格校验 HTTPS 同源。 */
    @Test fun knownRoutesSwitchTogetherButCustomRelaysRemainUntouched() {
        val openai = ProviderDraft("https://api.openai.com/v1", "gpt-model")
        assertEquals(ProviderDraft(NuwaDefaults.DEEPSEEK_ORIGIN, NuwaDefaults.DEFAULT_ANTHROPIC_MODEL),
            openai.forProtocol(ApiProtocol.ANTHROPIC))
        val thirdParty = openai.forProtocol(ApiProtocol.ANTHROPIC, thirdParty = true)
        assertEquals("https://api.anthropic.com", thirdParty.baseUrl)
        assertFalse(openai.canCarryKeyTo(thirdParty.baseUrl))
        assertFalse(openai.canCarryKeyTo("http://api.openai.com/v1"))
        assertFalse(openai.canCarryKeyTo("https://api.openai.com:8180/"))
        assertFalse(openai.canCarryKeyTo("https://api.openai.com@other.invalid/"))
        assertTrue(openai.canCarryKeyTo("https://API.OPENAI.com:443/v1/"))
        for (base in listOf("https://api.openai.com.invalid", "https://unit.invalid/api.anthropic.com",
            "https://api.deepseek.com:8181", "https://unit.invalid/v1")) {
            val relay = ProviderDraft(base, "custom")
            assertSame(relay, relay.forProtocol(ApiProtocol.GEMINI))
        }
    }

    /** 验证 `ApiVerification.reset()` 取消前序挂起请求后，即使旧协程恢复也不得写入 `saved` 结果或覆盖后续新请求的错误信息。 */
    @Test fun cancellationAndAnObsoleteReplyCannotMutateANewerForm() = runBlocking {
        val verification = ApiVerification()
        val gate = CompletableDeferred<Unit>()
        var saved = false
        verification.start(this) { gate.await(); saved = true }
        yield()
        assertTrue(verification.busy)
        verification.reset()
        gate.complete(Unit)
        verification.start(this) { error("new request") }
        yield()
        assertFalse(verification.busy)
        assertFalse(saved)
        assertEquals("new request", verification.error)
        verification.reset()
        assertNull(verification.error)
    }
}
