package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import com.rankchord.nuwa.nativeapp.model.AccountBalance
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.GrantedCreditLot
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.TtsVoice
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.UserLocation
import com.rankchord.nuwa.nativeapp.model.VisualEffectMode
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

class SettingsPrefs(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("nuwa_native_settings_v2", Context.MODE_PRIVATE)
    private val accounts = AccountPreferences(
        prefs, context.applicationContext.getSharedPreferences("nuwa_native_secrets_v2", Context.MODE_PRIVATE),
    )

    @Synchronized
    fun load(): AppSettings {
        val profile = accounts.source()
        var deviceId = profile.getString("nuwa.rcDeviceId", "").orEmpty()
        if (deviceId.isBlank()) {
            deviceId = UUID.randomUUID().toString().lowercase()
            prefs.edit().putString("nuwa.rcDeviceId", deviceId).apply()
        }

        val values = accounts.load()
        val apiKey = values.getValue("nuwa_api_key")
        val dshToken = values.getValue("nuwa_dsh_token")
        val rcAccessToken = values.getValue("nuwa_rc_access_token")
        val rcRefreshToken = values.getValue("nuwa_rc_refresh_token")
        val rcRankaiApiKey = values.getValue("nuwa_rc_rankai_api_key")
        val rcUser = decodeUser(profile.getString("nuwa.rcUser", null))
        val isRcSignedIn = (rcRefreshToken.isNotBlank() || rcAccessToken.isNotBlank()) && !rcUser?.id.isNullOrBlank()

        val storedAuthModeRaw = profile.getString("nuwa.authMode", null)
        // A stored selection remains authoritative even if its token expired or was removed.
        // Only pre-selector profiles have to infer their original route.
        val resolvedAuthMode = AuthMode.restore(
            storedAuthModeRaw,
            rank = rcUser != null || accounts.hasMaterial(AuthMode.RANKAI_FREE),
            deepSeek = accounts.hasMaterial(AuthMode.DEEPSEEK_ACCOUNT),
            custom = accounts.hasMaterial(AuthMode.API_KEY),
        )
        val authenticated = when (resolvedAuthMode) {
            AuthMode.RANKAI_FREE -> isRcSignedIn && rcRankaiApiKey.isNotBlank()
            AuthMode.DEEPSEEK_ACCOUNT -> dshToken.isNotBlank()
            AuthMode.API_KEY -> apiKey.isNotBlank()
            AuthMode.UNSELECTED -> false
        }

        val fontSize = prefs.getFloat("nuwa.chatFontSize", 16f).coerceIn(12f, 22f)

        return AppSettings(
            authMode = resolvedAuthMode,
            apiKey = apiKey,
            dshToken = dshToken,
            dshAccountLabel = profile.getString("nuwa.dshAccountLabel", "").orEmpty(),
            rcAccessToken = rcAccessToken,
            rcRefreshToken = rcRefreshToken,
            rcAccessExpiresAtSec = profile.getLong("nuwa.rcAccessExpiresAt", 0L),
            rcSessionId = profile.getString("nuwa.rcSessionId", "").orEmpty(),
            rcUser = rcUser,
            rcRankaiApiKey = rcRankaiApiKey,
            rcRankaiKeyId = profile.getString("nuwa.rcRankaiKeyId", "").orEmpty(),
            rcDailyQuotaMode = profile.getString("nuwa.rcDailyQuotaMode", "unlimited").orEmpty().ifBlank { "unlimited" },
            rcDeviceId = deviceId,
            apiProtocol = ApiProtocol.fromKey(profile.getString("nuwa.apiProtocol", ApiProtocol.ANTHROPIC.key)),
            apiBaseUrl = profile.getString("nuwa.apiBaseUrl", NuwaDefaults.DEEPSEEK_ORIGIN).orEmpty(),
            apiModel = profile.getString("nuwa.apiModel", NuwaDefaults.DEFAULT_ANTHROPIC_MODEL).orEmpty(),
            systemPrompt = prefs.getString("nuwa.systemPrompt", "").orEmpty(),
            migrationPromptHandled = prefs.getBoolean("nuwa.migrationPromptHandled", false),
            oneClickMigrationUsed = prefs.getBoolean("nuwa.oneClickMigrationUsed", false),
            thinkingEnabled = prefs.getBoolean("nuwa.thinkingEnabled", false),
            searchEnabled = prefs.getBoolean("nuwa.searchEnabled", false),
            ttsMuted = prefs.getBoolean("nuwa.ttsMuted", true),
            ttsVoice = TtsVoice.fromKey(prefs.getString("nuwa.ttsVoice", TtsVoice.STELLA.key)),
            speechEngine = SpeechEngine.fromKey(prefs.getString("nuwa.speechEngine", SpeechEngine.AUTO.key)),
            hapticFeedbackEnabled = prefs.getBoolean("nuwa.hapticFeedbackEnabled", false),
            autoCompactEnabled = prefs.getBoolean("nuwa.autoCompactEnabled", false),
            sponsoredSummaryScope = profile.getString("nuwa.sponsoredSummaryScope", null).orEmpty(),
            characterExtractionScope = profile.getString("nuwa.characterExtractionScope", null).orEmpty(),
            location = decodeLocation(prefs.getString("nuwa.location", null)),
            locale = AppLocale.fromKey(prefs.getString("nuwa.locale", AppLocale.ZH_CN.key)),
            themeMode = ThemeMode.fromKey(prefs.getString("nuwa.themePreference", ThemeMode.SYSTEM.key)),
            uiStyle = UiStyle.fromKey(prefs.getString("nuwa.uiStyle", UiStyle.MODERN.key)),
            visualEffectMode = VisualEffectMode.fromKey(prefs.getString("nuwa.visualEffectMode", VisualEffectMode.AUTO.key)),
            chatFontSize = fontSize,
            followSystemFontScale = prefs.getBoolean("nuwa.followSystemFontScale", false),
            useClassicTextViewForThemeFont = prefs.getBoolean("nuwa.useClassicTextViewV2", false),
            alwaysExpandThinking = prefs.getBoolean("nuwa.alwaysExpandThinking", false),
            pullUpNewChatEnabled = prefs.getBoolean("nuwa.pullUpNewChatEnabled", true),
            // A stale ordinary mirror may still hold the previous account’s balance.
            cachedBalance = if (authenticated) decodeBalance(profile.getString("nuwa.cachedBalance", null)) else null,
            legacyFreeNoticeDismissed = profile.getBoolean("nuwa.legacyFreeNoticeDismissed", false),
        ).also(accounts::loaded)
    }

    /** Never restore a signed-out account from a legacy web sandbox on a migration retry. */
    @Synchronized
    fun hasNativeAccountProfile(): Boolean = accounts.hasSavedCredentialsOrSelection()

    @Synchronized
    fun save(settings: AppSettings, sync: Boolean = false, clear: Set<AuthMode> = emptySet()): Boolean {
        val prefsEditor = prefs.edit()
            .putString("nuwa.systemPrompt", settings.systemPrompt)
            .putBoolean("nuwa.migrationPromptHandled", settings.migrationPromptHandled)
            .putBoolean("nuwa.oneClickMigrationUsed", settings.oneClickMigrationUsed)
            .putBoolean("nuwa.thinkingEnabled", settings.thinkingEnabled)
            .putBoolean("nuwa.searchEnabled", settings.searchEnabled)
            .putBoolean("nuwa.ttsMuted", settings.ttsMuted)
            .putString("nuwa.ttsVoice", settings.ttsVoice.key)
            .putString("nuwa.speechEngine", settings.speechEngine.key)
            .putBoolean("nuwa.hapticFeedbackEnabled", settings.hapticFeedbackEnabled)
            .putBoolean("nuwa.autoCompactEnabled", settings.autoCompactEnabled)
            .putString("nuwa.location", encodeLocation(settings.location))
            .putString("nuwa.locale", settings.locale.key)
            .putString("nuwa.themePreference", settings.themeMode.key)
            .putString("nuwa.uiStyle", settings.uiStyle.key)
            .putString("nuwa.visualEffectMode", settings.visualEffectMode.key)
            .putFloat("nuwa.chatFontSize", settings.chatFontSize)
            .putBoolean("nuwa.followSystemFontScale", settings.followSystemFontScale)
            .putBoolean("nuwa.useClassicTextViewV2", settings.useClassicTextViewForThemeFont)
            .putBoolean("nuwa.alwaysExpandThinking", settings.alwaysExpandThinking)
            .putBoolean("nuwa.pullUpNewChatEnabled", settings.pullUpNewChatEnabled)
            .putString("nuwa.cachedBalance", encodeBalance(settings.cachedBalance))
        if (!accounts.save(settings, prefsEditor, clear)) return false
        if (sync) return prefsEditor.commit()
        prefsEditor.apply()
        return true
    }

    fun getLastCheckinDate(userId: String): String =
        prefs.getString("rankai_checkin_$userId", "").orEmpty()

    fun setLastCheckinDate(userId: String, beijingDay: String) {
        prefs.edit().putString("rankai_checkin_$userId", beijingDay).apply()
    }

    fun loadRejectedHistoryImageIds(): List<String> {
        val raw = prefs.getString("nuwa_rejected_history_images", null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            List(arr.length()) { arr.optString(it) }.filter { it.isNotBlank() }
        }.getOrDefault(emptyList())
    }

    fun saveRejectedHistoryImageIds(ids: List<String>) {
        val arr = JSONArray()
        ids.takeLast(500).forEach { arr.put(it) }
        prefs.edit().putString("nuwa_rejected_history_images", arr.toString()).apply()
    }

    fun getDismissedUpdateVersion(): Pair<String, Long>? {
        val v = prefs.getString("nuwa_dismissed_update_ver", null) ?: return null
        val at = prefs.getLong("nuwa_dismissed_update_at", 0L)
        return v to at
    }

    fun setDismissedUpdateVersion(version: String, atMs: Long = System.currentTimeMillis()) {
        prefs.edit()
            .putString("nuwa_dismissed_update_ver", version)
            .putLong("nuwa_dismissed_update_at", atMs)
            .apply()
    }

    fun isLegacyWebViewMigrated(): Boolean = prefs.getBoolean(LEGACY_DONE, false)
    fun isLegacyWebViewOriginMigrated(): Boolean = prefs.getBoolean(LEGACY_ORIGIN, false)
    fun isLegacyVaultMigrated(): Boolean = prefs.getBoolean(LEGACY_VAULT, false)

    fun setLegacyWebViewMigrated(done: Boolean) = commitLegacyFlags(mapOf(LEGACY_DONE to done))
    fun setLegacyWebViewOriginMigrated(done: Boolean) = commitLegacyFlags(mapOf(LEGACY_ORIGIN to done))
    fun setLegacyVaultMigrated(done: Boolean) = commitLegacyFlags(mapOf(LEGACY_VAULT to done))

    fun setAllLegacyMigrationFlags(done: Boolean) =
        commitLegacyFlags(mapOf(LEGACY_ORIGIN to done, LEGACY_VAULT to done, LEGACY_DONE to done))

    @Synchronized
    private fun commitLegacyFlags(flags: Map<String, Boolean>) {
        val previous = flags.keys.associateWith { prefs.getBoolean(it, false) }
        val editor = prefs.edit()
        flags.forEach { (key, value) -> editor.putBoolean(key, value) }
        if (!editor.commit()) {
            // A failed SharedPreferences commit can still have changed the process-local view.
            val undo = prefs.edit()
            previous.forEach { (key, value) -> undo.putBoolean(key, value) }
            undo.apply()
            throw java.io.IOException("无法保存迁移进度")
        }
    }

    companion object {
        private const val LEGACY_DONE = "nuwa.legacyWebViewMigratedV1"
        private const val LEGACY_ORIGIN = "nuwa.legacyWebViewOriginMigratedV1"
        private const val LEGACY_VAULT = "nuwa.legacyVaultMigratedV1"

        fun encodeUser(u: RankChordAccountUser?): String? {
            if (u == null) return null
            return JSONObject().apply {
                put("id", u.id)
                put("username", u.username)
                put("can_change_username", u.canChangeUsername)
                put("nickname", u.nickname)
                if (u.avatarUrl != null) put("avatar_url", u.avatarUrl)
                put("primary_email", u.primaryEmail)
                if (u.gender != null) put("gender", u.gender)
                if (u.genderCustom != null) put("gender_custom", u.genderCustom)
                if (u.birthday != null) put("birthday", u.birthday)
                put("has_password", u.hasPassword)
                put("mfa_enabled", u.mfaEnabled)
                put("mfa_email_enabled", u.mfaEmailEnabled)
                put("totp_enabled", u.totpEnabled)
                put("status", u.status)
                if (u.createdAt != null) put("created_at", u.createdAt)
            }.toString()
        }

        fun decodeUser(raw: String?): RankChordAccountUser? {
            if (raw.isNullOrBlank()) return null
            return runCatching {
                val o = JSONObject(raw)
                val id = o.optString("id", "").trim()
                if (id.isEmpty()) return null
                RankChordAccountUser(
                    id = id,
                    username = o.optString("username", ""),
                    canChangeUsername = o.optBoolean("can_change_username", false),
                    nickname = o.optString("nickname", ""),
                    avatarUrl = o.optNullable("avatar_url"),
                    primaryEmail = o.optString("primary_email", ""),
                    gender = o.optNullable("gender"),
                    genderCustom = o.optNullable("gender_custom"),
                    birthday = o.optNullable("birthday"),
                    hasPassword = o.optBoolean("has_password", false),
                    mfaEnabled = o.optBoolean("mfa_enabled", false),
                    mfaEmailEnabled = o.optBoolean("mfa_email_enabled", false),
                    totpEnabled = o.optBoolean("totp_enabled", false),
                    status = o.optString("status", "active"),
                    createdAt = o.optNullable("created_at"),
                )
            }.getOrNull()
        }

        private fun encodeLocation(loc: UserLocation?): String? {
            if (loc == null) return null
            return JSONObject().apply {
                put("region", loc.region)
                if (loc.province != null) put("province", loc.province)
                if (loc.city != null) put("city", loc.city)
            }.toString()
        }

        private fun decodeLocation(raw: String?): UserLocation? {
            if (raw.isNullOrBlank()) return null
            return runCatching {
                val o = JSONObject(raw)
                val region = o.optString("region", "").trim()
                if (region.isEmpty()) return null
                UserLocation(
                    region = region,
                    province = o.optNullable("province"),
                    city = o.optNullable("city"),
                )
            }.getOrNull()
        }

        private fun encodeBalance(b: AccountBalance?): String? {
            if (b == null) return null
            return JSONObject().apply {
                put("currency", b.currency)
                put("totalBalance", b.totalBalance)
                put("formatted", b.formatted)
                put("isAvailable", b.isAvailable)
                if (b.grantedBalance != null) put("grantedBalance", b.grantedBalance)
                if (b.toppedUpBalance != null) put("toppedUpBalance", b.toppedUpBalance)
                if (b.dailyQuotaMode != null) put("dailyQuotaMode", b.dailyQuotaMode)
                if (b.unlimited != null) put("unlimited", b.unlimited)
                val lotsArr = JSONArray()
                for (lot in b.grantedLots) {
                    lotsArr.put(JSONObject().apply {
                        put("id", lot.id)
                        put("remainingBalance", lot.remainingBalance)
                        if (lot.expiresAt != null) put("expiresAt", lot.expiresAt)
                        put("channelScope", lot.channelScope)
                    })
                }
                put("grantedLots", lotsArr)
            }.toString()
        }

        private fun decodeBalance(raw: String?): AccountBalance? {
            if (raw.isNullOrBlank()) return null
            return runCatching {
                val o = JSONObject(raw)
                val formatted = o.optString("formatted", "")
                if (formatted.isEmpty()) return null
                val lotsArr = o.optJSONArray("grantedLots") ?: JSONArray()
                val lots = ArrayList<GrantedCreditLot>(lotsArr.length())
                for (i in 0 until lotsArr.length()) {
                    val lo = lotsArr.optJSONObject(i) ?: continue
                    lots.add(
                        GrantedCreditLot(
                            id = lo.optString("id", ""),
                            remainingBalance = lo.optString("remainingBalance", "0"),
                            expiresAt = lo.optNullable("expiresAt"),
                            channelScope = lo.optString("channelScope", ""),
                        )
                    )
                }
                AccountBalance(
                    currency = o.optString("currency", "CNY"),
                    totalBalance = o.optString("totalBalance", "0"),
                    formatted = formatted,
                    isAvailable = o.optBoolean("isAvailable", true),
                    grantedBalance = o.optNullable("grantedBalance"),
                    toppedUpBalance = o.optNullable("toppedUpBalance"),
                    grantedLots = lots,
                    dailyQuotaMode = o.optNullable("dailyQuotaMode"),
                    unlimited = if (o.has("unlimited") && !o.isNull("unlimited")) o.optBoolean("unlimited") else null,
                )
            }.getOrNull()
        }

        private fun JSONObject.optNullable(key: String): String? =
            if (!has(key) || isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }
    }
}
