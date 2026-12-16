package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.AccountBalance
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class AccountPreferencesDeviceTest {
    private val base = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefix = "account-fixture-" + UUID.randomUUID()
    private val names = mutableSetOf<String>()
    private val context = object : ContextWrapper(base) {
        override fun getApplicationContext(): Context = this
        override fun getSharedPreferences(name: String, mode: Int): SharedPreferences {
            val isolated = "$prefix-$name"
            names.add(isolated)
            return baseContext.getSharedPreferences(isolated, mode)
        }
    }
    private val general = context.getSharedPreferences("nuwa_native_settings_v2", Context.MODE_PRIVATE)
    private val vault = context.getSharedPreferences("nuwa_native_secrets_v2", Context.MODE_PRIVATE)

    @After
    fun cleanUp() {
        names.forEach { base.deleteSharedPreferences(it) }
    }

    @Test
    fun expiredOrRemovedSelectionRemainsLockedAfterRestart() {
        val prefs = SettingsPrefs(context)
        val first = prefs.load().copy(
            apiKey = "custom", authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "previous",
            rcUser = RankChordAccountUser("fixture"), rcAccessToken = "session", rcRankaiApiKey = "personal",
        )
        assertTrue(prefs.save(first, sync = true))
        assertTrue(prefs.save(first.copy(dshToken = ""), sync = true, clear = setOf(AuthMode.DEEPSEEK_ACCOUNT)))
        val restarted = SettingsPrefs(context).load()
        assertEquals(AuthMode.DEEPSEEK_ACCOUNT, restarted.authMode)
        assertFalse(restarted.hasActiveCredential)
        assertTrue(restarted.hasPersonalRankAIKey)
        assertEquals("custom", restarted.apiKey)
        assertEquals("", restarted.effectiveSecret)
    }

    @Test
    fun unreadablePreSelectorCredentialCannotSilentlySelectAnotherChannel() {
        assertTrue(vault.edit().putString("nuwa_api_key", "custom")
            .putString("nuwa_dsh_token", "enc:v1:damaged").commit())
        val state = SettingsPrefs(context).load()
        assertEquals(AuthMode.UNSELECTED, state.authMode)
        assertFalse(state.hasActiveCredential)
        assertEquals("", state.effectiveSecret)
        assertEquals("custom", state.apiKey)
    }

    @Test
    fun interruptedMirrorCannotRestorePriorConsentOrADeletedLogin() {
        val prefs = SettingsPrefs(context)
        val first = prefs.load().copy(authMode = AuthMode.RANKAI_FREE,
            rcUser = RankChordAccountUser("fixture"), rcAccessToken = "session",
            sponsoredSummaryScope = "old-grant", characterExtractionScope = "old-grant")
        assertTrue(prefs.save(first, sync = true))
        val before = general.getString("nuwa.accountCommit", null)
        val cleared = first.copy(rcUser = null, rcAccessToken = "",
            legacyFreeNoticeDismissed = true, sponsoredSummaryScope = "", characterExtractionScope = "")
        assertTrue(prefs.save(cleared, sync = true, clear = setOf(AuthMode.RANKAI_FREE)))
        assertTrue(general.edit().putString("nuwa.accountCommit", before)
            .putBoolean("nuwa.legacyFreeNoticeDismissed", false)
            .putString("nuwa.sponsoredSummaryScope", "old-grant")
            .putString("nuwa.characterExtractionScope", "old-grant").commit())
        val restarted = SettingsPrefs(context)
        val recovered = restarted.load()
        assertTrue(restarted.hasNativeAccountProfile())
        assertFalse(recovered.hasActiveCredential)
        assertFalse(recovered.shouldShowLegacyFreeUpgrade)
        assertEquals("", recovered.sponsoredSummaryScope)
        assertEquals("", recovered.characterExtractionScope)
    }

    @Test
    fun upgradesOnlyReadableLegacyFieldsAndClearsOnExplicitSignOut() {
        val valid = requireNotNull(NuwaSecretVault.encrypt("active"))
        val damaged = "enc:v1:damaged"
        assertTrue(vault.edit().putString("nuwa_api_key", "old")
            .putString("nuwa_rc_refresh_token", damaged)
            .putString("nuwa_dsh_token", valid).commit())
        val prefs = SettingsPrefs(context)
        val state = prefs.load()
        assertEquals("old", state.apiKey)
        assertEquals("active", state.dshToken)
        assertEquals("", state.rcRefreshToken)
        val encrypted = vault.getString("nuwa_api_key", null)!!
        assertTrue(encrypted.startsWith("enc:v1:"))
        assertTrue(prefs.save(state.copy(systemPrompt = "ordinary edit"), sync = true))
        assertEquals(damaged, vault.getString("nuwa_rc_refresh_token", null))
        assertEquals(valid, vault.getString("nuwa_dsh_token", null))
        assertTrue(prefs.save(state, sync = true, clear = setOf(AuthMode.RANKAI_FREE)))
        assertEquals("", vault.getString("nuwa_rc_refresh_token", null))
        assertEquals(encrypted, vault.getString("nuwa_api_key", null))
        assertEquals("active", SettingsPrefs(context).load().dshToken)
    }

    @Test
    fun recoversAccountAndRouteTogetherAfterInterruptedMirror() {
        val prefs = SettingsPrefs(context)
        val first = prefs.load().copy(authMode = AuthMode.RANKAI_FREE,
            apiBaseUrl = "https://one.invalid", rcUser = RankChordAccountUser("a"),
            rcAccessToken = "first", rcRefreshToken = "refresh-a", rcRankaiApiKey = "account-a",
            cachedBalance = AccountBalance("CNY", "7", "7"))
        assertTrue(prefs.save(first, sync = true))
        val previous = general.getString("nuwa.accountCommit", null)
        val oldUser = general.getString("nuwa.rcUser", null)
        val oldBalance = general.getString("nuwa.cachedBalance", null)
        val second = first.copy(apiBaseUrl = "https://two.invalid", rcUser = RankChordAccountUser("b"),
            rcAccessToken = "second", rcRefreshToken = "refresh-b", rcRankaiApiKey = "account-b",
            cachedBalance = null)
        assertTrue(prefs.save(second, sync = true))
        assertNotEquals(previous, vault.getString("nuwa.accountCommit", null))
        assertTrue(general.edit().putString("nuwa.accountCommit", previous)
            .putString("nuwa.apiBaseUrl", first.apiBaseUrl)
            .putString("nuwa.rcUser", oldUser).putString("nuwa.cachedBalance", oldBalance).commit())
        val restarted = SettingsPrefs(context)
        val recovered = restarted.load()
        assertEquals(second.rcUser, recovered.rcUser)
        assertEquals(second.rcAccessToken, recovered.rcAccessToken)
        assertEquals(second.rcRefreshToken, recovered.rcRefreshToken)
        assertEquals(second.rcRankaiApiKey, recovered.rcRankaiApiKey)
        assertEquals(second.apiBaseUrl, recovered.apiBaseUrl)
        assertNull(recovered.cachedBalance)
        assertTrue(restarted.save(recovered, sync = true))
        assertEquals(vault.getString("nuwa.accountCommit", null), general.getString("nuwa.accountCommit", null))
        assertEquals(second.apiBaseUrl, general.getString("nuwa.apiBaseUrl", null))
    }

    @Test
    fun encryptionFailureRejectsTheEntireChangeWithoutPlaintextFallback() {
        val accounts = AccountPreferences(general, vault, encrypt = { null })
        val state = AppSettings(apiKey = "input")
        assertFalse(accounts.save(state, general.edit(), emptySet()))
        assertTrue(vault.all.isEmpty())
        assertTrue(general.all.isEmpty())
        val nested = "enc:v1:user-supplied"
        val sealed = requireNotNull(NuwaSecretVault.encrypt(nested))
        assertNotEquals(nested, sealed)
        assertEquals(nested to false, NuwaSecretVault.decrypt(sealed))
    }

    @Test
    fun commitFailureRollsBackSharedPreferencesMemoryAndAllowsRetry() {
        val real = SettingsPrefs(context)
        val original = real.load().copy(apiKey = "first")
        assertTrue(real.save(original, sync = true))
        val before = vault.all
        var fail = true
        val unreliable = object : SharedPreferences by vault {
            override fun edit(): SharedPreferences.Editor {
                val actual = vault.edit()
                return object : SharedPreferences.Editor by actual {
                    override fun commit(): Boolean = actual.commit() && !fail
                }
            }
        }
        val accounts = AccountPreferences(general, unreliable)
        accounts.load()
        accounts.loaded(original)
        val next = original.copy(apiKey = "next", apiBaseUrl = "https://next.invalid")
        assertFalse(accounts.save(next, general.edit(), emptySet()))
        assertEquals(before, vault.all)
        assertEquals(original.apiKey, SettingsPrefs(context).load().apiKey)
        fail = false
        assertTrue(accounts.save(next, general.edit(), emptySet()))
        assertEquals(next.apiKey, SettingsPrefs(context).load().apiKey)
    }
}
