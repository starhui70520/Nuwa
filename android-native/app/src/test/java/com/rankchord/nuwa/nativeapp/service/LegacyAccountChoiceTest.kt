package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import org.junit.Assert.*
import org.junit.Test

/**
 * 旧版 WebView 升级迁移中的账号渠道消歧与防越权激活测试套件（`LegacyAccountChoiceTest`）。
 *
 * - 模块职责：验证 `LegacyWebViewCodec.mergeLegacySettings` 在旧版 `localStorage` 存在多个凭据、缺失或无效 `auth-mode`、
 *   原生已退登/已有账号档案、非法端点 URL 以及残缺托管 Key 等边界下，绝不静默误激活错误的计费渠道。
 * - 调用链与依赖：被 `LegacyWebViewMigrator` 在首启升级读取旧版 `localStorage` 时调用，输入原生 `AppSettings` 与 `hasNativeAccountProfile` 标志。
 * - 核心约束：
 *   1. 早期无渠道选择器的旧版本仅在只存在单一无歧义 API Key 时才自动恢复激活；同时存在 `api-key` 与 `dsh-token` 时保留凭据值但置为 `AuthMode.UNSELECTED` 待用户确认。
 *   2. 当旧版所选渠道不可用或无法识别时，严禁擅自切换到另一套已存付费 Key；原生已退出登录或已有原生账号档案时，重跑沙盒迁移绝不可重新悄悄登录旧凭据。
 *   3. 缺失自定义端点时回退至旧版默认官方 DeepSeek Origin，而明文 HTTP、带用户信息或畸形 URL 一律拒绝绑定 Key；缺少有效会话 Token 的孤立托管 Key 必须丢弃。
 */
class LegacyAccountChoiceTest {
    private val oldApi = mapOf("chat-demo:api-key" to "old-custom")

    /**
     * 验证无 `auth-mode` 记录的早期旧版存储仅在唯一凭据时自动恢复，若同时存在多渠道凭据则保持 `AuthMode.UNSELECTED` 且不激活任何密钥。
     */
    @Test fun preSelectorRestoresOnlyOneUnambiguousChannel() {
        val single = LegacyWebViewCodec.mergeLegacySettings(AppSettings(), oldApi).first
        assertEquals("old-custom", single.effectiveSecret)
        val several = LegacyWebViewCodec.mergeLegacySettings(
            AppSettings(), oldApi + ("chat-demo:dsh-token" to "saved"),
        ).first
        assertEquals(AuthMode.UNSELECTED, several.authMode)
        assertEquals("", several.effectiveSecret)
        assertFalse(several.hasActiveCredential)
        assertEquals("old-custom", several.apiKey)
        assertEquals("saved", several.dshToken)
    }

    /**
     * 验证旧版选定渠道缺少对应有效会话或模式未知时，绝不越权激活旁路 `api-key`，并仅在 `rankai-free` 缺失登录态时展示旧版免费升级提示。
     */
    @Test fun unavailableAndUnrecognizedSelectionsNeverActivateADifferentCredential() {
        for (mode in listOf("rankai-free", "deepseek-account", "unknown", "")) {
            val locked = LegacyWebViewCodec.mergeLegacySettings(
                AppSettings(), oldApi + ("chat-demo:auth-mode" to mode),
            ).first
            assertEquals("", locked.effectiveSecret)
            assertFalse(locked.hasActiveCredential)
            assertEquals(mode == "rankai-free", locked.shouldShowLegacyFreeUpgrade)
        }
    }

    /**
     * 验证用户已在原生端退出登录、停用账号或已拥有原生账号档案（`hasNativeAccountProfile = true`）时，沙盒重试不会用旧版残留 Key 覆盖当前状态。
     */
    @Test fun sandboxRetryCannotSignInOverADeletedOrInactiveAccount() {
        val signedOut = AppSettings(legacyFreeNoticeDismissed = true)
        val disabled = AppSettings(authMode = AuthMode.RANKAI_FREE, dshToken = "native")
        for (state in listOf(signedOut, disabled)) {
            val merged = LegacyWebViewCodec.mergeLegacySettings(state, oldApi).first
            assertFalse(merged.hasActiveCredential)
            assertEquals("", merged.apiKey)
            assertEquals(state.dshToken, merged.dshToken)
        }
        val retried = LegacyWebViewCodec.mergeLegacySettings(AppSettings(), oldApi, hasNativeAccountProfile = true).first
        assertFalse(retried.hasActiveCredential)
    }

    /**
     * 验证旧版未填 `api-base-url` 时默认绑定 `NuwaDefaults.DEEPSEEK_ORIGIN`，而空串、畸形、明文 `http://` 或含 `user@` 的 URL 拒绝导入 API Key。
     */
    @Test fun missingEndpointUsesTheLegacyDefaultAndInvalidEndpointNeverRebindsAKey() {
        val empty = AppSettings(apiBaseUrl = "https://native.invalid/v1")
        val web = LegacyWebViewCodec.mergeLegacySettings(empty, oldApi).first
        assertEquals(NuwaDefaults.DEEPSEEK_ORIGIN, web.apiBaseUrl)
        for (bad in listOf("", "malformed", "http://plain.invalid", "https://user@invalid.example")) {
            val rejected = LegacyWebViewCodec.mergeLegacySettings(
                empty, oldApi + ("chat-demo:api-base-url" to bad),
            ).first
            assertFalse(rejected.hasActiveCredential)
            assertEquals("", rejected.apiKey)
        }
    }

    /**
     * 验证缺少有效 `rc-access-token` 的孤立 `rc-rankai-api-key` 与 `rc-user` 不会被导入或混入其他渠道。
     */
    @Test fun detachedManagedKeyCannotJoinAnotherLegacyChannel() {
        val incomplete = oldApi + mapOf(
            "chat-demo:rc-rankai-api-key" to "unowned",
            "chat-demo:rc-user" to """{"id":"old"}""",
        )
        val merged = LegacyWebViewCodec.mergeLegacySettings(AppSettings(), incomplete).first
        assertNull(merged.rcUser)
        assertEquals("", merged.rcRankaiApiKey)
        assertFalse(merged.hasActiveCredential)
    }
}
