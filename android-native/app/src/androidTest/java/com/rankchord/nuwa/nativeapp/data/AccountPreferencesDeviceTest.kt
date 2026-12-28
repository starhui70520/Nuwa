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
import com.rankchord.nuwa.nativeapp.model.UiStyle
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

/**
 * 账号与密钥首选项（[SettingsPrefs] / [AccountPreferences] / [NuwaSecretVault]）真机持久化安全与一致性测试。
 *
 * - **模块职责**：验证常规配置（`nuwa_native_settings_v2`）与加密凭据库（`nuwa_native_secrets_v2`）双 SharedPreferences 镜像机制在崩溃中断、密文损坏、AndroidKeyStore 加密失败及 `commit()` IO 失败下的原子恢复与防越权回退保证。
 * - **调用链与依赖**：由 `AndroidJUnit4` 运行；通过自定义 `ContextWrapper` 将所有 `SharedPreferences` 名称重定向至随机 UUID 前缀夹具，下游调用 [SettingsPrefs]、[AccountPreferences] 与 [NuwaSecretVault]。
 * - **核心约束**：
 *   1. 已显式退登或失效的渠道在重启后必须保持锁定，严禁静默切回其他已保存的 API Key 或恢复旧隐私授权范围（`sponsoredSummaryScope` / `characterExtractionScope`）。
 *   2. 加密失败必须整体拒绝写入（严禁明文降级落盘）；`SharedPreferences.Editor.commit()` 失败必须回滚内存态并允许后续重试成功。
 */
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

    @Test fun autoQuotaConsentAndAllThreeLoginsSurviveRestartAndReturnToManualMode() {
        val prefs = SettingsPrefs(context)
        val login = prefs.load().copy(
            authMode = AuthMode.API_KEY, apiKey = "custom", dshToken = "account",
            rcUser = RankChordAccountUser("fixture"), rcAccessToken = "session", rcRankaiApiKey = "personal",
        )
        assertFalse(login.autoUseOtherQuotas)
        assertTrue(prefs.save(login, sync = true))
        assertEquals(AuthMode.API_KEY, SettingsPrefs(context).load().authMode)
        assertTrue(prefs.save(login.copy(autoUseOtherQuotas = true).withPreferredQuota(), sync = true))
        val afterRestart = SettingsPrefs(context)
        val auto = afterRestart.loadForLaunch()
        assertTrue(auto.autoUseOtherQuotas)
        assertEquals(AuthMode.RANKAI_FREE, auto.authMode)
        assertEquals(listOf(AuthMode.RANKAI_FREE, AuthMode.DEEPSEEK_ACCOUNT, AuthMode.API_KEY), auto.chatQuotaOrder())
        assertTrue(afterRestart.save(auto.copy(autoUseOtherQuotas = false, authMode = AuthMode.DEEPSEEK_ACCOUNT), sync = true))
        val manual = SettingsPrefs(context).loadForLaunch()
        assertFalse(manual.autoUseOtherQuotas)
        assertEquals(listOf(AuthMode.DEEPSEEK_ACCOUNT), manual.chatQuotaOrder())
        assertEquals("account", manual.effectiveSecret)
        assertEquals("custom", manual.apiKey)
        assertEquals("personal", manual.rcRankaiApiKey)
    }

    /** 清理本轮测试创建的所有带随机前缀的隔离 SharedPreferences 文件。 */
    @After
    fun cleanUp() {
        names.forEach { base.deleteSharedPreferences(it) }
    }

    @Test
    fun confirmedStyleSurvivesOtherEditsAndAppliesOnceAtLaunch() {
        val current = SettingsPrefs(context)
        val initial = current.loadForLaunch()
        assertEquals(UiStyle.MODERN, initial.uiStyle)
        assertTrue(current.saveUiStyleForRestart(UiStyle.CLASSIC))
        assertTrue(current.save(initial.copy(chatFontSize = 18f), sync = true))
        assertEquals(UiStyle.MODERN, current.load().uiStyle)

        val restarted = SettingsPrefs(context)
        val classic = restarted.loadForLaunch()
        assertEquals(UiStyle.CLASSIC, classic.uiStyle)
        assertEquals(18f, classic.chatFontSize, 0f)
        assertEquals(initial.rcDeviceId, classic.rcDeviceId)
        assertNull(restarted.activatePendingUiStyle())
        assertTrue(restarted.saveUiStyleForRestart(UiStyle.MODERN))
        assertEquals(UiStyle.MODERN, SettingsPrefs(context).loadForLaunch().uiStyle)
    }

    @Test
    fun failedStyleCommitDoesNotQueueASwitchOrPreventRetry() {
        val broken = object : SharedPreferences by general {
            override fun edit(): SharedPreferences.Editor {
                val real = general.edit()
                return object : SharedPreferences.Editor by real {
                    override fun commit(): Boolean {
                        real.commit() // Simulate a commit that updates the in-memory map but reports failure.
                        return false
                    }
                }
            }
        }
        val isolated = object : ContextWrapper(context) {
            override fun getApplicationContext(): Context = this
            override fun getSharedPreferences(name: String, mode: Int): SharedPreferences =
                if (name == "nuwa_native_settings_v2") broken else super.getSharedPreferences(name, mode)
        }
        assertFalse(SettingsPrefs(isolated).saveUiStyleForRestart(UiStyle.CLASSIC))
        val working = SettingsPrefs(context)
        assertEquals(UiStyle.MODERN, working.loadForLaunch().uiStyle)
        assertTrue(working.saveUiStyleForRestart(UiStyle.CLASSIC))
        assertEquals(UiStyle.CLASSIC, working.loadForLaunch().uiStyle)
    }

    @Test
    fun cancellingAPendingStylePreservesTheInstalledStyle() {
        val current = SettingsPrefs(context)
        assertTrue(current.save(AppSettings(uiStyle = UiStyle.CLASSIC), sync = true))
        assertTrue(current.saveUiStyleForRestart(UiStyle.MODERN))
        assertTrue(current.saveUiStyleForRestart(null))
        assertEquals(UiStyle.CLASSIC, SettingsPrefs(context).loadForLaunch().uiStyle)
        assertNull(current.activatePendingUiStyle())
    }

    /** 验证当所选渠道（如 DeepSeek 账号）凭据被清除后，冷重启依然保持该渠道的未授权锁定态，不会自动漂移到其他渠道密钥。 */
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
    fun deepSeekProfileEmailFollowsTheAccountAcrossRestartAndRemoval() {
        val prefs = SettingsPrefs(context)
        val login = prefs.load().copy(
            authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "local-only",
            dshAccountLabel = "小岛", dshAccountEmail = "island@example.com",
        )
        assertTrue(prefs.save(login, sync = true))
        val restarted = SettingsPrefs(context).load()
        assertEquals("小岛", restarted.dshAccountLabel)
        assertEquals("island@example.com", restarted.dshAccountEmail)
        assertTrue(prefs.save(login.copy(dshToken = "", dshAccountLabel = ""),
            sync = true, clear = setOf(AuthMode.DEEPSEEK_ACCOUNT)))
        assertEquals("", SettingsPrefs(context).load().dshAccountEmail)
    }

    /** 验证旧版无显式渠道选择器且包含损坏密文（`enc:v1:damaged`）时，加载态回退至 `AuthMode.UNSELECTED` 且不暴露其他渠道密钥作为有效凭据。 */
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

    /** 验证退登后若常规配置镜像写入中断（`nuwa.accountCommit` 滞后），重启恢复以凭据库为准，绝不复活已删除的登录态或旧授权同意记录。 */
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

    /** 验证旧版明文密钥按需升级为 `enc:v1:` 密文，未触碰的损坏字段在普通编辑时保留原样、仅在对应渠道显式登出时清空。 */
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

    /** 验证账号切换时若常规设置文件未能同步更新 `accountCommit` 与路由字段，重启后能从秘密库完整对齐新账号、Token 与 `apiBaseUrl`。 */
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

    /** 验证加密器返回 `null` 时拒绝整次配置变更且不落盘任何明文；同时确认用户输入形如 `enc:v1:` 前缀的密钥会被二次封装而不会混淆加解密标记。 */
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

    /** 验证底层 `Editor.commit()` 返回失败时，[AccountPreferences] 不会污染已持久化视图且在故障解除后可正常重试提交。 */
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
