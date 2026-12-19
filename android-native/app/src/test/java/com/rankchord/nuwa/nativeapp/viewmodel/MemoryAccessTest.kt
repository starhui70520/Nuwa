package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.Assert.*
import org.junit.Test

/**
 * 后台记忆操作计费与隐私授权门禁（`MemoryAccess` / `MemoryApproval`）及后台会话引用计数（`BackgroundSessions`）单元测试。
 *
 * - 模块职责：验证上下文自动/手动摘要与角色记忆提取的渠道授权边界、与端点/模型/密钥哈希绑定的细粒度可撤销授权范围、
 *   `MemoryApproval` 确认弹窗防跨会话/防过期重复确认，以及 `BackgroundSessions` 多后台任务并发钉住同一会话时的引用计数生命周期。
 * - 调用链与依赖：被 `ChatViewModel` 在触发 `CompactionBatch` 与后台角色记忆提取前检查，驱动 `MemoryPermissionDialog` 授权交互。
 * - 核心约束：
 *   1. 自定义第三方 `API_KEY`、`DEEPSEEK_ACCOUNT` 或未登录状态默认严禁静默发起后台摘要或记忆提取（防未经授权向第三方传输数据或产生隐性扣费）；已登录 `RANKAI_FREE` 默认允许平台赞助摘要，但角色记忆提取仍需用户按 `rcUser.id` 显式授权（切换用户自动失效，同用户刷新 Token 保持有效）。
 *   2. 授予自定义渠道的权限与 `(apiBaseUrl, apiModel, apiKey)` 摘要绑定，任何一项变更立即失效且持久化字段绝不明文包含 `apiKey`。
 *   3. `MemoryApproval` 严格校验当前会话 ID、渠道配置一致性与请求实例唯一性（单次触发幂等）；`BackgroundSessions` 实行基于所有者的幂等释放句柄，旧后台任务在会话被删除重建后释放旧句柄绝不能抹除新钉住的同名会话。
 */
class MemoryAccessTest {
    private val self = AppSettings(authMode = AuthMode.API_KEY, apiKey = "local-test",
        apiBaseUrl = "http://localhost:11434/v1", apiModel = "sample")

    /**
     * 验证第三方 API Key、DeepSeek 账号与未登录态无隐式摘要或提取权限；已登录 RankChord 账号默认支持摘要，而记忆提取授权严格绑定特定 `rcUser.id`。
     */
    @Test fun noImplicitThirdPartyOrChargePermission() {
        val other = self.copy(authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "self-test")
        for (s in listOf(self, other, self.copy(authMode = AuthMode.RANKAI_FREE))) {
            assertFalse(MemoryAccess.allowsSummary(s.copy(autoCompactEnabled = true)))
            assertFalse(MemoryAccess.allowsExtraction(s))
        }
        val managed = self.copy(authMode = AuthMode.RANKAI_FREE, rcAccessToken = "test", rcUser = RankChordAccountUser("a"))
        assertTrue(MemoryAccess.allowsSummary(managed))
        assertFalse(MemoryAccess.allowsExtraction(managed))
        val granted = MemoryAccess.setExtraction(managed, true)
        assertFalse(MemoryAccess.allowsExtraction(granted.copy(rcUser = RankChordAccountUser("b"))))
        assertTrue(MemoryAccess.allowsExtraction(granted.copy(rcAccessToken = "new")))
    }

    /**
     * 验证摘要授权与记忆提取授权相互独立、支持随时撤销，一旦修改 Base URL、模型名或 API Key 立即自动失效，且授权指纹不泄露明文密钥。
     */
    @Test fun scopedGrantsAreIndependentRevocableAndNeverFollowAnEditedChannel() {
        val agreed = MemoryAccess.setSummary(self, true)
        assertTrue(MemoryAccess.allowsSummary(agreed))
        assertFalse(MemoryAccess.allowsExtraction(agreed))
        assertFalse(MemoryAccess.allowsSummary(MemoryAccess.setSummary(agreed, false)))
        assertFalse(MemoryAccess.allowsSummary(agreed.copy(apiBaseUrl = "https://other.test")))
        assertFalse(MemoryAccess.allowsSummary(agreed.copy(apiModel = "other")))
        assertFalse(MemoryAccess.allowsSummary(agreed.copy(apiKey = "other")))
        assertFalse(agreed.sponsoredSummaryScope.contains(self.apiKey))
    }

    /**
     * 验证 `MemoryApproval` 拒绝错误会话、已修改模型配置、用户点击拒绝、重置前的过期请求以及同一有效请求的第二次重复确认。
     */
    @Test fun noStaleDoubleOrWrongConversationApprovals() {
        val approval = MemoryApproval()
        var calls = 0
        fun request(): MemoryApproval.Request {
            approval.request(MemoryApproval.Operation.SUMMARY, "a", self) { calls++ }
            return approval.pending.value!!
        }
        approval.respond(request(), true, "b", self)
        approval.respond(request(), true, "a", self.copy(apiModel = "other"))
        approval.respond(request(), false, "a", self)
        val stale = request()
        approval.reset()
        val valid = request()
        approval.respond(stale, true, "a", self)
        assertEquals(0, calls)
        repeat(2) { approval.respond(valid, true, "a", self) }
        assertEquals(1, calls)
        assertNull(approval.pending.value)
    }

    /**
     * 验证 `BackgroundSessions` 在摘要与记忆提取共同钉住同一会话时，单方重复释放不影响另一方，且 `forget` 删除后重新钉住的新会话不会被前一代残留句柄误清理。
     */
    @Test fun releasingPinAfterNavigationOrDeleteCannotEraseAnotherOwner() {
        val sessions = BackgroundSessions()
        val a = ChatSession(id = "a")
        val summary = sessions.pin(a)
        val extraction = sessions.pin(a)
        sessions.update(a.copy(title = "saved"))
        summary()
        summary()
        assertEquals("saved", sessions["a"]?.title)
        sessions.forget("a")
        assertNull(sessions["a"])
        val replacement = sessions.pin(a.copy(title = "new"))
        extraction()
        assertEquals("new", sessions["a"]?.title)
        replacement()
        assertNull(sessions["a"])
    }
}
