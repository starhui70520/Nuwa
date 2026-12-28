package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LoginMethodPickerTest {
    @Test fun noSavedOptionsFromPartialOrBlankCredentials() {
        assertTrue(AppSettings().savedLogins().isEmpty())
        assertTrue(AppSettings(rcUser = RankChordAccountUser("local"), apiKey = " ", dshToken = " ").savedLogins().isEmpty())
        assertTrue(AppSettings(rcAccessToken = "test").savedLogins().isEmpty())
    }

    @Test fun savedModesRequireAnExplicitChoice() {
        val settings = AppSettings(
            authMode = AuthMode.UNSELECTED,
            rcUser = RankChordAccountUser("local"), rcRefreshToken = "test",
            dshToken = "test", apiKey = "test", apiBaseUrl = "https://example.org/v1",
        )
        val list = settings.savedLogins()
        assertEquals(listOf(LoginMethod.RANK, LoginMethod.HARNESS, LoginMethod.CUSTOM), list)
        assertEquals(listOf(AuthMode.RANKAI_FREE, AuthMode.DEEPSEEK_ACCOUNT, AuthMode.API_KEY), list.map { it.mode })
        assertFalse(settings.hasActiveCredential)
    }

    @Test fun apiKeyLabelFollowsProviderInsteadOfTheAccountSignIn() {
        val s = AppSettings(authMode = AuthMode.RANKAI_FREE, apiKey = "test")
        assertEquals(listOf(LoginMethod.DEEPSEEK_KEY), s.savedLogins())
        assertEquals(listOf(LoginMethod.CUSTOM), s.copy(apiBaseUrl = "https://example.org/deepseek.com").savedLogins())
        val both = s.copy(dshToken = "test")
        assertEquals(listOf(LoginMethod.HARNESS, LoginMethod.DEEPSEEK_KEY), both.savedLogins())
        assertFalse(both.hasActiveCredential)
    }

    @Test fun signInAndApiKeyOptionsAreDistinguishableWithoutColor() {
        for (en in listOf(true, false)) {
            assertEquals(4, LoginMethod.entries.map { it.name(en) }.toSet().size)
            assertEquals(4, LoginMethod.entries.map { it.caption(en, false) }.toSet().size)
            assertTrue(LoginMethod.HARNESS.name(en).contains("Harness"))
            assertTrue(LoginMethod.DEEPSEEK_KEY.name(en).contains("API"))
        }
    }
}
