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
import com.rankchord.nuwa.nativeapp.model.UserLocation
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

class SettingsPrefs(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("nuwa_native_settings_v2", Context.MODE_PRIVATE)
    private val secrets = context.applicationContext.getSharedPreferences("nuwa_native_secrets_v2", Context.MODE_PRIVATE)

    fun load(): AppSettings {
        var deviceId = prefs.getString("nuwa.rcDeviceId", "").orEmpty()
        if (deviceId.isBlank()) {
            deviceId = UUID.randomUUID().toString().lowercase()
            prefs.edit().putString("nuwa.rcDeviceId", deviceId).apply()
        }

        val apiKey = secrets.getString("nuwa_api_key", "").orEmpty()
        val dshToken = secrets.getString("nuwa_dsh_token", "").orEmpty()
        val rcAccessToken = secrets.getString("nuwa_rc_access_token", "").orEmpty()
        val rcRefreshToken = secrets.getString("nuwa_rc_refresh_token", "").orEmpty()
        val rcRankaiApiKey = secrets.getString("nuwa_rc_rankai_api_key", "").orEmpty()
        val rcUser = decodeUser(prefs.getString("nuwa.rcUser", null))
        val isRcSignedIn = (rcRefreshToken.isNotBlank() || rcAccessToken.isNotBlank()) && !rcUser?.id.isNullOrBlank()

        val storedAuthModeRaw = prefs.getString("nuwa.authMode", null)
        val storedAuthMode = storedAuthModeRaw?.let { AuthMode.fromKey(it) }
        val resolvedAuthMode = when {
            storedAuthMode == AuthMode.RANKAI_FREE && isRcSignedIn -> AuthMode.RANKAI_FREE
            storedAuthMode == AuthMode.DEEPSEEK_ACCOUNT && dshToken.isNotBlank() -> AuthMode.DEEPSEEK_ACCOUNT
            storedAuthMode == AuthMode.API_KEY && apiKey.isNotBlank() -> AuthMode.API_KEY
            storedAuthMode == AuthMode.RANKAI_FREE && !isRcSignedIn -> AuthMode.RANKAI_FREE // preserves legacy upgrade prompt
            isRcSignedIn -> AuthMode.RANKAI_FREE
            dshToken.isNotBlank() -> AuthMode.DEEPSEEK_ACCOUNT
            else -> AuthMode.API_KEY
        }

        val fontSize = prefs.getFloat("nuwa.chatFontSize", 16f).coerceIn(12f, 22f)

        return AppSettings(
            authMode = resolvedAuthMode,
            apiKey = apiKey,
            dshToken = dshToken,
            dshAccountLabel = prefs.getString("nuwa.dshAccountLabel", "").orEmpty(),
            rcAccessToken = rcAccessToken,
            rcRefreshToken = rcRefreshToken,
            rcAccessExpiresAtSec = prefs.getLong("nuwa.rcAccessExpiresAt", 0L),
            rcSessionId = prefs.getString("nuwa.rcSessionId", "").orEmpty(),
            rcUser = rcUser,
            rcRankaiApiKey = rcRankaiApiKey,
            rcRankaiKeyId = prefs.getString("nuwa.rcRankaiKeyId", "").orEmpty(),
            rcDailyQuotaMode = prefs.getString("nuwa.rcDailyQuotaMode", "unlimited").orEmpty().ifBlank { "unlimited" },
            rcDeviceId = deviceId,
            apiProtocol = ApiProtocol.fromKey(prefs.getString("nuwa.apiProtocol", ApiProtocol.ANTHROPIC.key)),
            apiBaseUrl = prefs.getString("nuwa.apiBaseUrl", NuwaDefaults.DEEPSEEK_ORIGIN).orEmpty(),
            apiModel = prefs.getString("nuwa.apiModel", NuwaDefaults.DEFAULT_ANTHROPIC_MODEL).orEmpty(),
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
            location = decodeLocation(prefs.getString("nuwa.location", null)),
            locale = AppLocale.fromKey(prefs.getString("nuwa.locale", AppLocale.ZH_CN.key)),
            themeMode = ThemeMode.fromKey(prefs.getString("nuwa.themePreference", ThemeMode.SYSTEM.key)),
            chatFontSize = fontSize,
            followSystemFontScale = prefs.getBoolean("nuwa.followSystemFontScale", false),
            useClassicTextViewForThemeFont = prefs.getBoolean("nuwa.useClassicTextViewV2", false),
            cachedBalance = decodeBalance(prefs.getString("nuwa.cachedBalance", null)),
            legacyFreeNoticeDismissed = prefs.getBoolean("nuwa.legacyFreeNoticeDismissed", false),
        )
    }

    fun save(settings: AppSettings) {
        secrets.edit()
            .putString("nuwa_api_key", settings.apiKey)
            .putString("nuwa_dsh_token", settings.dshToken)
            .putString("nuwa_rc_access_token", settings.rcAccessToken)
            .putString("nuwa_rc_refresh_token", settings.rcRefreshToken)
            .putString("nuwa_rc_rankai_api_key", settings.rcRankaiApiKey)
            .apply()

        prefs.edit()
            .putString("nuwa.authMode", settings.authMode.key)
            .putString("nuwa.dshAccountLabel", settings.dshAccountLabel)
            .putLong("nuwa.rcAccessExpiresAt", settings.rcAccessExpiresAtSec)
            .putString("nuwa.rcSessionId", settings.rcSessionId)
            .putString("nuwa.rcUser", encodeUser(settings.rcUser))
            .putString("nuwa.rcRankaiKeyId", settings.rcRankaiKeyId)
            .putString("nuwa.rcDailyQuotaMode", settings.rcDailyQuotaMode)
            .putString("nuwa.rcDeviceId", settings.rcDeviceId)
            .putString("nuwa.apiProtocol", settings.apiProtocol.key)
            .putString("nuwa.apiBaseUrl", settings.apiBaseUrl)
            .putString("nuwa.apiModel", settings.apiModel)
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
            .putFloat("nuwa.chatFontSize", settings.chatFontSize)
            .putBoolean("nuwa.followSystemFontScale", settings.followSystemFontScale)
            .putBoolean("nuwa.useClassicTextViewV2", settings.useClassicTextViewForThemeFont)
            .putString("nuwa.cachedBalance", encodeBalance(settings.cachedBalance))
            .putBoolean("nuwa.legacyFreeNoticeDismissed", settings.legacyFreeNoticeDismissed)
            .apply()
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

    companion object {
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
