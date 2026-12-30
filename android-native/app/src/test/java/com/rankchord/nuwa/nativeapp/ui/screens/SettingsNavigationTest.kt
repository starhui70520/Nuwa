package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SettingsNavigationTest {
    @Test
    fun quotaHintShowsOnlyEnabledRoutesAndMissingBackup() {
        val all = AppSettings(
            authMode = AuthMode.API_KEY, apiKey = "custom", dshToken = "account",
            rcUser = RankChordAccountUser("test"), rcAccessToken = "session",
            locale = AppLocale.ZH_CN, autoUseOtherQuotas = true,
        ).withPreferredQuota()
        assertEquals("RankChord → DeepSeek → API", quotaOrderLabel(all))
        assertEquals("RankChord → API", quotaOrderLabel(all.copy(dshToken = "")))
        assertEquals("DeepSeek → API", quotaOrderLabel(all.copy(rcUser = null)))
        assertEquals("RankChord → DeepSeek", quotaOrderLabel(all.copy(apiKey = "")))
        val single = all.copy(rcUser = null, apiKey = "")
        assertEquals("暂无备用渠道", quotaOrderLabel(single))
        assertEquals("No backup configured", quotaOrderLabel(single.copy(locale = AppLocale.EN_US)))
        assertEquals("RankChord → DeepSeek → API", quotaOrderLabel(single.copy(autoUseOtherQuotas = false)))
        assertEquals(LoginMethod.RANK, accountChoices(all).single { it.current }.method)
    }

    private val apiSettings = AppSettings(
        authMode = AuthMode.API_KEY, apiKey = "offline", apiModel = "custom-model",
        apiProtocol = ApiProtocol.OPENAI, locale = AppLocale.ZH_CN,
    )
    private val profile = RankChordAccountUser(
        id = "local", username = "lin", nickname = "林知夏", avatarUrl = "/avatar/lin.png",
    )

    @Test
    fun signedOutAndKeyOnlyKeepTheOriginalHeaderEvenWithCachedProfileData() {
        val signedOut = AppSettings(locale = AppLocale.ZH_CN, rcUser = profile, dshAccountLabel = "Old")
        assertEquals(SettingsAccountHeader("账号与 API", "未登录", SettingsAvatar.WELCOME),
            settingsAccountHeader(signedOut))
        assertEquals(SettingsAccountHeader("Account & API", "Not signed in", SettingsAvatar.WELCOME),
            settingsAccountHeader(signedOut.copy(locale = AppLocale.EN_US)))
        assertEquals(SettingsAccountHeader("账号与 API", "custom-model", SettingsAvatar.WELCOME),
            settingsAccountHeader(apiSettings.copy(rcUser = profile)))
    }

    @Test
    fun rankChordProfileFollowsLoginAndEditsIndependentlyOfTheApiKey() {
        val signedIn = apiSettings.copy(rcUser = profile, rcRefreshToken = "offline")
        val header = SettingsAccountHeader("林知夏", "@lin", SettingsAvatar.RANKCHORD, profile.avatarUrl)
        assertEquals(header, settingsAccountHeader(signedIn))
        assertEquals(header, settingsAccountHeader(signedIn.copy(authMode = AuthMode.RANKAI_FREE)))
        val changed = signedIn.copy(rcUser = profile.copy(nickname = "  ", avatarUrl = null))
        assertEquals(header.copy(title = "lin", subtitle = "账号与 API", avatarUrl = null), settingsAccountHeader(changed))
        assertEquals(settingsAccountHeader(apiSettings), settingsAccountHeader(signedIn.copy(rcRefreshToken = "")))
    }

    @Test
    fun rankChordEmailAppearsBelowTheNameOnBothPagesOnlyWhileSignedIn() {
        val user = profile.copy(primaryEmail = "  lin@example.com  ")
        val signedIn = apiSettings.copy(rcUser = user, rcAccessToken = "offline")
        for (mode in listOf(AuthMode.RANKAI_FREE, AuthMode.API_KEY)) {
            val settings = signedIn.copy(authMode = mode)
            val header = settingsAccountHeader(settings)
            assertEquals("林知夏", header.title)
            assertEquals("lin@example.com", header.subtitle)
            val row = accountChoices(settings).single { it.method == LoginMethod.RANK }
            assertEquals(header.title, row.title)
            assertEquals(header.subtitle, row.subtitle)
        }
        val emailOnly = settingsAccountHeader(signedIn.copy(rcUser = user.copy(nickname = "", username = "")))
        assertEquals("RankChord", emailOnly.title)
        assertEquals("lin@example.com", emailOnly.subtitle)
        val expired = signedIn.copy(rcAccessToken = "")
        assertFalse(settingsAccountHeader(expired).toString().contains("lin@example.com"))
        assertFalse(accountChoices(expired).toString().contains("lin@example.com"))
    }

    @Test
    fun deepSeekUsesTheHarnessMarkAndRespectsTheActiveAccount() {
        val deepSeek = apiSettings.copy(dshToken = "offline", dshAccountLabel = "  Summer  ", locale = AppLocale.EN_US)
        val header = SettingsAccountHeader("Summer", "Account & API", SettingsAvatar.DEEPSEEK)
        assertEquals(header, settingsAccountHeader(deepSeek))
        assertEquals(header.copy(title = "DeepSeek Harness"), settingsAccountHeader(deepSeek.copy(dshAccountLabel = "")))
        val both = deepSeek.copy(rcUser = profile, rcAccessToken = "offline")
        assertEquals(SettingsAvatar.RANKCHORD, settingsAccountHeader(both).avatar)
        assertEquals(header, settingsAccountHeader(both.copy(authMode = AuthMode.DEEPSEEK_ACCOUNT)))
    }

    @Test
    fun deepSeekEmailIsShownOnBothPagesWithALegacyFallbackAndClearedOnLogout() {
        val login = apiSettings.copy(
            authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "offline",
            dshAccountLabel = "小岛", dshAccountEmail = "island@example.com",
        )
        assertEquals(SettingsAccountHeader("小岛", "island@example.com", SettingsAvatar.DEEPSEEK),
            settingsAccountHeader(login))
        val row = accountChoices(login).single { it.current }
        assertEquals("小岛", row.title)
        assertEquals("island@example.com", row.subtitle)
        val legacy = login.copy(dshAccountLabel = "island@example.com", dshAccountEmail = "")
        assertEquals(SettingsAccountHeader("DeepSeek Harness", "island@example.com", SettingsAvatar.DEEPSEEK),
            settingsAccountHeader(legacy))
        val expired = login.copy(dshToken = "")
        assertFalse(accountChoices(expired).toString().contains("island@example.com"))
        assertFalse(settingsAccountHeader(expired).toString().contains("island@example.com"))
    }

    @Test
    fun accountOverviewKeepsOneRowPerCredentialAndOnlyMarksAnActiveLogin() {
        val all = apiSettings.copy(
            apiBaseUrl = "https://example.org/v1", rcUser = profile, rcAccessToken = "rank-test-token",
            dshToken = "harness-test-token", dshAccountLabel = "清晨", apiKey = "private-test-token",
        )
        for (mode in AuthMode.entries) {
            val rows = accountChoices(all.copy(authMode = mode))
            assertEquals(listOf(LoginMethod.RANK, LoginMethod.HARNESS, LoginMethod.CUSTOM), rows.map { it.method })
            assertTrue(rows.all { it.saved })
            assertEquals(if (mode == AuthMode.UNSELECTED) emptyList() else listOf(mode),
                rows.filter { it.current }.map { it.method.mode })
            assertFalse(rows.toString().contains("test-token"))
            assertFalse(rows.toString().contains("example.org"))
        }
        val rank = accountChoices(all.copy(authMode = AuthMode.RANKAI_FREE)).single { it.current }
        assertEquals("林知夏", rank.title)
        val harness = accountChoices(all.copy(authMode = AuthMode.DEEPSEEK_ACCOUNT)).single { it.current }
        assertEquals("清晨", harness.title)
        val expired = accountChoices(all.copy(authMode = AuthMode.RANKAI_FREE, rcAccessToken = ""))
        assertFalse(expired.any { it.current })
        assertFalse(expired.toString().contains("林知夏"))
        assertEquals(2, expired.count { it.saved })
    }

    @Test
    fun blankOrOfficialKeysUseTheRightSetupActionAndMark() {
        val empty = accountChoices(AppSettings(rcUser = profile, dshAccountLabel = "stale"))
        assertEquals(3, empty.size)
        assertFalse(empty.any { it.current || it.saved })
        assertFalse(empty.toString().contains("stale"))
        assertEquals(LoginMethod.CUSTOM, empty.last().method)
        val official = accountChoices(apiSettings.copy(apiBaseUrl = "https://api.deepseek.com/v1"))
        assertEquals(LoginMethod.DEEPSEEK_KEY, official.single { it.current }.method)
        assertEquals("custom-model", official.single { it.current }.subtitle)
        assertFalse(official.first { it.method == LoginMethod.HARNESS }.saved)
        val custom = accountChoices(apiSettings.copy(apiBaseUrl = "https://api.deepseek.com.invalid/v1"))
        assertEquals(LoginMethod.CUSTOM, custom.single { it.current }.method)
    }

    @Test
    fun nestedPagesReturnToTheirOwnSection() {
        assertEquals(SettingsPage.ACCOUNT, SettingsPage.API_EDITOR.parent)
        assertEquals(SettingsPage.CHAT, SettingsPage.LOCATION.parent)
        assertEquals(SettingsPage.ABOUT, SettingsPage.CHANGELOG.parent)
        assertNull(SettingsPage.ROOT.parent)
        for (page in SettingsPage.entries - setOf(SettingsPage.API_EDITOR, SettingsPage.LOCATION, SettingsPage.CHANGELOG, SettingsPage.ROOT)) {
            assertEquals(SettingsPage.ROOT, page.parent)
        }
    }

    @Test
    fun widthAndFontScaleDetermineWhetherBothColumnsFit() {
        assertFalse(useTwoSettingsColumns(412f, 1f))
        assertFalse(useTwoSettingsColumns(699f, .85f))
        assertTrue(useTwoSettingsColumns(700f, 1f))
        assertFalse(useTwoSettingsColumns(740f, 1.3f))
        assertTrue(useTwoSettingsColumns(915f, 1.3f))
        assertFalse(useTwoSettingsColumns(915f, 1.6f))
    }

    @Test
    fun customChannelsDoNotInheritDeepSeekTopUp() {
        for (endpoint in listOf(
            "https://api.example.org/v1",
            "https://api.example.org/deepseek.com",
            "https://api.deepseek.com.example.org/",
            "https://api.deepseek.com@other.example/v1",
        )) {
            val custom = AppSettings(apiKey = "test-only", apiProtocol = ApiProtocol.OPENAI, apiBaseUrl = endpoint)
            assertEquals(SettingsBilling.EXTERNAL, settingsBilling(custom))
        }
        assertEquals(SettingsBilling.EXTERNAL, settingsBilling(AppSettings()))
        assertEquals(SettingsBilling.EXTERNAL, settingsBilling(AppSettings(authMode = AuthMode.UNSELECTED)))
    }

    @Test
    fun supportedAccountsStillReachTheirOwnBilling() {
        val ranked = AppSettings(
            authMode = AuthMode.RANKAI_FREE, rcUser = RankChordAccountUser("test"),
            rcAccessToken = "test-only",
        )
        val deepSeek = AppSettings(authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "test-only")
        val officialApi = AppSettings(apiKey = "test-only", apiBaseUrl = "https://api.deepseek.com/v1")
        assertEquals(SettingsBilling.RANK_AI, settingsBilling(ranked))
        assertEquals(SettingsBilling.DEEPSEEK, settingsBilling(deepSeek))
        assertEquals(SettingsBilling.DEEPSEEK, settingsBilling(officialApi))
    }

    @Test
    fun titleIsTheSameInNavigationAndOnThePage() {
        val zh = AppLocale.ZH_CN
        assertEquals("账号与 API", SettingsPage.ACCOUNT.title(zh))
        assertEquals("问题反馈", SettingsPage.FEEDBACK.title(zh))
        assertEquals("关于 Nuwa", SettingsPage.ABOUT.title(zh))
        assertEquals("搜索与工具", SettingsPage.SEARCH_TOOLS.title(zh))
        assertEquals("Account & API", SettingsPage.ACCOUNT.title(AppLocale.EN_US))
        assertEquals("Feedback", SettingsPage.FEEDBACK.title(AppLocale.EN_US))
        for (locale in AppLocale.entries) {
            val labels = SettingsPage.entries.map { it.title(locale) }
            assertTrue(labels.all { it.isNotBlank() })
            assertEquals(labels.size, labels.distinct().size)
        }
    }

    @Test
    fun onlyIndependentSectionsArePairedInWideWindows() {
        val pairs = setOf(
            SettingsPage.ROOT, SettingsPage.ACCOUNT, SettingsPage.API_EDITOR, SettingsPage.BALANCE, SettingsPage.DATA, SettingsPage.SEARCH_TOOLS,
            SettingsPage.CHAT, SettingsPage.INTERFACE, SettingsPage.VOICE, SettingsPage.FEEDBACK,
        )
        assertEquals(pairs, SettingsPage.entries.filter { it.canSplit() }.toSet())
        assertFalse(useTwoSettingsColumns(360f, 1f))
        assertTrue(useTwoSettingsColumns(800f, 1f))
        assertFalse(useTwoSettingsColumns(800f, 1.5f))
        assertTrue(aboutLayout(800f, 360f, 1f).split)
    }
}
