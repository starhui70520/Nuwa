package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import org.junit.Assert.*
import org.junit.Test

class LegacyAccountChoiceTest {
    private val oldApi = mapOf("chat-demo:api-key" to "old-custom")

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
