package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import com.rankchord.nuwa.nativeapp.model.AccountBalance
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.GrantedCreditLot
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.TtsVoice
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.model.UserLocation
import com.rankchord.nuwa.nativeapp.model.VisualEffectMode
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * 模块职责：应用全局设置与账号状态的本地持久化门面，统一编排普通偏好表（`nuwa_native_settings_v2`）与加密凭据库（`nuwa_native_secrets_v2`）。
 * 调用链与依赖：被 `ChatViewModel` 与旧版 WebView 无损迁移器调用，内部委托 [AccountPreferences] 与 [AccountProfileCodec] 保证账号路由和密钥的一致性。
 * 核心约束：
 * 1. `load()` 与 `save()` 均通过 `@Synchronized` 串行化；仅当当前生效路由确实持有合法认证凭据时才恢复 `cachedBalance`，避免展示已退登旧账号的残留余额。
 * 2. 旧版 WebView 数据迁移完成标记（[commitLegacyFlags]）必须使用同步 `commit()` 并在失败时回滚进程内 `SharedPreferences` 缓存且抛出 `IOException`，绝不允许出现“磁盘未落盘但内存误以为已迁移完成”的状态分裂。
 */
class SettingsPrefs(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("nuwa_native_settings_v2", Context.MODE_PRIVATE)
    private val accounts = AccountPreferences(
        prefs, context.applicationContext.getSharedPreferences("nuwa_native_secrets_v2", Context.MODE_PRIVATE),
    )

    /** Only a fresh chat owner or an explicit interface restart may adopt the saved choice. */
    @Synchronized
    internal fun activatePendingUiStyle(): UiStyle? {
        val key = prefs.getString(NEXT_UI_STYLE, null) ?: return null
        val target = UiStyle.entries.firstOrNull { it.key == key }
        // Both keys change together. An interrupted write leaves a replayable choice.
        val editor = prefs.edit().remove(NEXT_UI_STYLE)
        if (target != null) editor.putString(UI_STYLE, target.key)
        editor.apply()
        return target
    }

    @Synchronized
    internal fun loadForLaunch(): AppSettings {
        activatePendingUiStyle()
        return load()
    }

    /** Ordinary account/settings saves only touch the live style. Null cancels a pending switch. */
    @Synchronized
    internal fun saveUiStyleForRestart(target: UiStyle?): Boolean {
        val previous = prefs.getString(NEXT_UI_STYLE, null)
        if (previous == target?.key) return true
        val editor = prefs.edit()
        editor.putString(NEXT_UI_STYLE, target?.key)
        if (editor.commit()) return true
        // commit() can fail after changing SharedPreferences' in-process cache.
        prefs.edit().putString(NEXT_UI_STYLE, previous).apply()
        return false
    }

    /** 线程安全地读取并组装完整的 [AppSettings] 快照，必要时初始化持久化设备标识 `rcDeviceId`。 */
    @Synchronized
    fun load(): AppSettings {
        val profile = accounts.source()
        val storedDeviceId = profile.getString("nuwa.rcDeviceId", "").orEmpty()
        var deviceId = storedDeviceId.ifBlank { prefs.getString("nuwa.rcDeviceId", "").orEmpty() }
        if (deviceId.isBlank()) {
            deviceId = UUID.randomUUID().toString().lowercase()
        }
        if (storedDeviceId.isBlank()) {
            accounts.persistDeviceId(deviceId)
        }

        val values = accounts.load()
        val apiKey = values.getValue("nuwa_api_key")
        val dshToken = values.getValue("nuwa_dsh_token")
        val rcAccessToken = values.getValue("nuwa_rc_access_token")
        val rcRefreshToken = values.getValue("nuwa_rc_refresh_token")
        val rcRankaiApiKey = values.getValue("nuwa_rc_rankai_api_key")
        val rcUser = AccountProfileCodec.decodeUser(profile.getString("nuwa.rcUser", null))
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
            autoUseOtherQuotas = profile.getBoolean("nuwa.autoUseOtherQuotas", false),
            apiKey = apiKey,
            dshToken = dshToken,
            dshAccountLabel = profile.getString("nuwa.dshAccountLabel", "").orEmpty(),
            dshAccountEmail = if (dshToken.isBlank()) "" else profile.getString("nuwa.dshAccountEmail", "").orEmpty(),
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
            uiStyle = UiStyle.fromKey(prefs.getString(UI_STYLE, UiStyle.MODERN.key)),
            visualEffectMode = VisualEffectMode.fromKey(prefs.getString("nuwa.visualEffectMode", VisualEffectMode.AUTO.key)),
            chatFontSize = fontSize,
            followSystemFontScale = prefs.getBoolean("nuwa.followSystemFontScale", false),
            useClassicTextViewForThemeFont = prefs.getBoolean("nuwa.useClassicTextViewV2", false),
            alwaysExpandThinking = prefs.getBoolean("nuwa.alwaysExpandThinking", false),
            pullUpNewChatEnabled = prefs.getBoolean("nuwa.pullUpNewChatEnabled", true),
            autoGenerateTitle = if (prefs.contains("nuwa.autoGenerateTitle")) {
                prefs.getBoolean("nuwa.autoGenerateTitle", false)
            } else null,
            includeTimeContext = prefs.getBoolean("nuwa.includeTimeContext", true),
            // Markdown 导出选项：旧配置缺少对应键时由 getBoolean 的默认参数回落到契约默认值（包含思考 / 不含时间）。
            markdownExportIncludeThinking = prefs.getBoolean("nuwa.markdownExportIncludeThinking", true),
            markdownExportIncludeTimestamps = prefs.getBoolean("nuwa.markdownExportIncludeTimestamps", false),
            maxOutputTokens = if (prefs.contains("nuwa.maxOutputTokens")) {
                prefs.getInt("nuwa.maxOutputTokens", 0).takeIf { it in 256..131_072 }
            } else null,
            // A stale ordinary mirror may still hold the previous account’s balance.
            cachedBalance = if (authenticated) decodeBalance(profile.getString("nuwa.cachedBalance", null)) else null,
            legacyFreeNoticeDismissed = profile.getBoolean("nuwa.legacyFreeNoticeDismissed", false),
        ).withPreferredQuota().also(accounts::loaded)
    }

    /** Never restore a signed-out account from a legacy web sandbox on a migration retry. */
    @Synchronized
    fun hasNativeAccountProfile(): Boolean = accounts.hasSavedCredentialsOrSelection()

    /**
     * 持久化 [AppSettings]：先通过 [AccountPreferences.save] 原子提交密钥与路由元数据，再将界面偏好写入普通偏好表。
     * @param sync 为 `true` 时对普通偏好表也执行同步 `commit()`；@param clear 显式指定需要清空密文的退登鉴权通道。
     */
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
            .putString(UI_STYLE, settings.uiStyle.key)
            .putString("nuwa.visualEffectMode", settings.visualEffectMode.key)
            .putFloat("nuwa.chatFontSize", settings.chatFontSize)
            .putBoolean("nuwa.followSystemFontScale", settings.followSystemFontScale)
            .putBoolean("nuwa.useClassicTextViewV2", settings.useClassicTextViewForThemeFont)
            .putBoolean("nuwa.alwaysExpandThinking", settings.alwaysExpandThinking)
            .putBoolean("nuwa.pullUpNewChatEnabled", settings.pullUpNewChatEnabled)
            .apply {
                settings.autoGenerateTitle?.let { putBoolean("nuwa.autoGenerateTitle", it) }
                    ?: remove("nuwa.autoGenerateTitle")
                putBoolean("nuwa.includeTimeContext", settings.includeTimeContext)
                putBoolean("nuwa.markdownExportIncludeThinking", settings.markdownExportIncludeThinking)
                putBoolean("nuwa.markdownExportIncludeTimestamps", settings.markdownExportIncludeTimestamps)
                settings.maxOutputTokens?.takeIf { it in 256..131_072 }
                    ?.let { putInt("nuwa.maxOutputTokens", it) }
                    ?: remove("nuwa.maxOutputTokens")
            }
            .putString("nuwa.cachedBalance", encodeBalance(settings.cachedBalance))
        if (!accounts.save(settings, prefsEditor, clear)) return false
        if (sync) return prefsEditor.commit()
        prefsEditor.apply()
        return true
    }

    /** 读取指定用户上次触发 RankAI 每日签到赠金的北京时间日期字符串（`yyyy-MM-dd`）。 */
    fun getLastCheckinDate(userId: String): String =
        prefs.getString("rankai_checkin_$userId", "").orEmpty()

    /** 记录指定用户已完成 RankAI 每日签到的北京时间日期字符串。 */
    fun setLastCheckinDate(userId: String, beijingDay: String) {
        prefs.edit().putString("rankai_checkin_$userId", beijingDay).apply()
    }

    /** 加载曾被上游渠道明确拒收的历史损坏/不支持图片附件 ID 黑名单。 */
    fun loadRejectedHistoryImageIds(): List<String> {
        val raw = prefs.getString("nuwa_rejected_history_images", null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            List(arr.length()) { arr.optNullableString(it).orEmpty() }.filter { it.isNotBlank() }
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

    /** 同步提交旧版 WebView 升级迁移阶段标记；磁盘 `commit()` 失败时原地回滚内存键值并抛出 `IOException`。 */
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
        private const val UI_STYLE = "nuwa.uiStyle"
        private const val NEXT_UI_STYLE = "nuwa.pendingUiStyle"
        private const val LEGACY_DONE = "nuwa.legacyWebViewMigratedV1"
        private const val LEGACY_ORIGIN = "nuwa.legacyWebViewOriginMigratedV1"
        private const val LEGACY_VAULT = "nuwa.legacyVaultMigratedV1"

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
                val region = o.optNullable("region")?.trim().orEmpty()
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
                val formatted = o.optNullable("formatted").orEmpty()
                if (formatted.isEmpty()) return null
                val lotsArr = o.optJSONArray("grantedLots") ?: JSONArray()
                val lots = ArrayList<GrantedCreditLot>(lotsArr.length())
                for (i in 0 until lotsArr.length()) {
                    val lo = lotsArr.optJSONObject(i) ?: continue
                    lots.add(
                        GrantedCreditLot(
                            id = lo.optNullable("id").orEmpty(),
                            remainingBalance = lo.optNullable("remainingBalance") ?: "0",
                            expiresAt = lo.optNullable("expiresAt"),
                            channelScope = lo.optNullable("channelScope").orEmpty(),
                        )
                    )
                }
                AccountBalance(
                    currency = o.optNullable("currency") ?: "CNY",
                    totalBalance = o.optNullable("totalBalance") ?: "0",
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
    }
}
