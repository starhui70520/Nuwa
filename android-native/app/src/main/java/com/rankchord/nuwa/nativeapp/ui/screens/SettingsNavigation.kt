package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.ProviderEndpoints

enum class SettingsPage {
    ROOT, ACCOUNT, API_EDITOR, BALANCE, DATA, LOCATION, CHANGELOG, FEEDBACK,
    CHAT, INTERFACE, VOICE, ABOUT, SEARCH_TOOLS;

    val parent: SettingsPage?
        get() = when (this) {
            ROOT -> null
            API_EDITOR -> ACCOUNT
            LOCATION -> CHAT
            CHANGELOG -> ABOUT
            else -> ROOT
        }
}

internal enum class SettingsAvatar { WELCOME, RANKCHORD, DEEPSEEK }

internal data class SettingsAccountHeader(
    val title: String,
    val subtitle: String,
    val avatar: SettingsAvatar,
    val avatarUrl: String? = null,
)

// Older profiles may have stored the login address as their only display label.
private fun String.emailLabel(): String = takeIf {
    it.indexOf('@') in 1 until it.lastIndex && it.none(Char::isWhitespace)
}.orEmpty()

internal fun RankChordAccountUser.accountHeader(fallback: String): SettingsAccountHeader {
    val handle = username.trim()
    val email = primaryEmail.trim().ifBlank { handle.emailLabel() }
    val title = nickname.trim().ifBlank { handle }
        .takeUnless { it.isBlank() || it.equals(email, ignoreCase = true) } ?: "RankChord"
    val identifier = email.ifEmpty {
        if (handle.isNotEmpty() && handle != title) "@" + handle.removePrefix("@") else fallback
    }
    return SettingsAccountHeader(title, identifier, SettingsAvatar.RANKCHORD, avatarUrl)
}

internal fun AppSettings.deepSeekHeader(fallback: String): SettingsAccountHeader {
    val label = dshAccountLabel.trim()
    val email = dshAccountEmail.trim().ifBlank { label.emailLabel() }
    val title = label.takeUnless { it.isBlank() || it.equals(email, ignoreCase = true) } ?: "DeepSeek Harness"
    return SettingsAccountHeader(title, email.ifEmpty { fallback }, SettingsAvatar.DEEPSEEK)
}

internal fun settingsAccountHeader(settings: AppSettings): SettingsAccountHeader {
    val label = SettingsPage.ACCOUNT.title(settings.locale)
    // Switching to a custom key doesn't sign out either account.
    val user = settings.rcUser?.takeIf { settings.isRankChordSignedIn }
    return when {
        settings.isUsingDeepSeekAccount || (user == null && settings.dshToken.isNotBlank()) ->
            settings.deepSeekHeader(label)
        user != null -> user.accountHeader(label)
        else -> SettingsAccountHeader(
            label,
            when {
                settings.hasActiveCredential -> settings.profileDisplayName
                settings.locale == AppLocale.EN_US -> "Not signed in"
                else -> "未登录"
            },
            SettingsAvatar.WELCOME,
        )
    }
}

internal enum class SettingsBilling { RANK_AI, DEEPSEEK, EXTERNAL }

// The top-up link belongs to DeepSeek, not to every OpenAI-compatible service.
internal fun settingsBilling(settings: AppSettings): SettingsBilling = when {
    settings.isUsingRankAIFree -> SettingsBilling.RANK_AI
    settings.isUsingDeepSeekAccount -> SettingsBilling.DEEPSEEK
    settings.authMode == AuthMode.API_KEY && settings.hasActiveCredential &&
        ProviderEndpoints.isDeepSeekHost(settings.effectiveBaseUrl) -> SettingsBilling.DEEPSEEK
    else -> SettingsBilling.EXTERNAL
}

internal fun useTwoSettingsColumns(widthDp: Float, fontScale: Float): Boolean =
    widthDp >= 700f && widthDp >= 640f * fontScale

// A section and its navigation entry always use the same wording.
internal fun SettingsPage.title(locale: AppLocale): String {
    val english = locale == AppLocale.EN_US
    return when (this) {
        SettingsPage.ROOT -> L10n.t("settings", locale)
        SettingsPage.ACCOUNT -> if (english) "Account & API" else "账号与 API"
        SettingsPage.API_EDITOR -> if (english) "API settings" else "API 设置"
        SettingsPage.BALANCE -> L10n.t("apiBalance", locale)
        SettingsPage.DATA -> L10n.t("dataManage", locale)
        SettingsPage.LOCATION -> L10n.t("location", locale)
        SettingsPage.CHANGELOG -> L10n.t("releaseNotes", locale)
        SettingsPage.FEEDBACK -> if (english) "Feedback" else "问题反馈"
        SettingsPage.CHAT -> if (english) "Chat & memory" else "对话与记忆"
        SettingsPage.SEARCH_TOOLS -> if (english) "Search & tools" else "搜索与工具"
        SettingsPage.INTERFACE -> if (english) "Interface & gestures" else "界面与交互"
        SettingsPage.VOICE -> if (english) "Speech & voice" else "语音与朗读"
        SettingsPage.ABOUT -> if (english) "About Nuwa" else "关于 Nuwa"
    }
}

// Forms and preference pairs split only when both columns have room for their
// labels. Keep sequential content (release notes, location) readable.
internal fun SettingsPage.canSplit(): Boolean = when (this) {
    SettingsPage.ROOT, SettingsPage.ACCOUNT, SettingsPage.API_EDITOR, SettingsPage.BALANCE, SettingsPage.DATA, SettingsPage.CHAT,
    SettingsPage.INTERFACE, SettingsPage.VOICE, SettingsPage.FEEDBACK, SettingsPage.SEARCH_TOOLS -> true
    SettingsPage.ABOUT, SettingsPage.CHANGELOG, SettingsPage.LOCATION -> false
}
