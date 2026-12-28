package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.KeyboardArrowUp
import androidx.compose.material.icons.rounded.SwapHoriz
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable

internal data class AccountChoice(
    val method: LoginMethod,
    val saved: Boolean,
    val current: Boolean,
    val title: String,
    val subtitle: String,
)

// DeepSeek API and a custom endpoint share one key slot. Only the account layer
// can change the preferred route, including when a login expires.
internal fun accountChoices(s: AppSettings): List<AccountChoice> {
    val saved = s.savedLogins()
    val key = saved.firstOrNull { it.mode == AuthMode.API_KEY } ?: LoginMethod.CUSTOM
    val en = s.locale == AppLocale.EN_US
    return listOf(LoginMethod.RANK, LoginMethod.HARNESS, key).map { method ->
        val available = method in saved
        val current = available && method.mode == s.authMode
        val name = method.name(en)
        val profile = when {
            !available -> null
            method == LoginMethod.RANK -> s.rcUser?.accountHeader(name)
            method == LoginMethod.HARNESS -> s.deepSeekHeader(name)
            else -> null
        }
        val title = profile?.title ?: name
        val subtitle = when {
            !available && method == LoginMethod.CUSTOM -> "OpenAI · Anthropic · Gemini"
            !available -> method.caption(en, saved = false)
            method.mode == AuthMode.API_KEY -> s.apiModel.trim().ifBlank { s.apiProtocol.label(s.locale) }
            profile != null && profile.subtitle != title -> profile.subtitle
            else -> if (en) "Signed in" else "已登录"
        }
        AccountChoice(method, available, current, title, subtitle)
    }
}

internal fun quotaOrderLabel(settings: AppSettings): String {
    if (!settings.autoUseOtherQuotas) return "RankChord → DeepSeek → API"
    val order = settings.chatQuotaOrder()
    if (order.size < 2) return if (settings.locale == AppLocale.EN_US) "No backup configured" else "暂无备用渠道"
    return order.joinToString(" → ") { mode ->
        when (mode) {
            AuthMode.RANKAI_FREE -> "RankChord"
            AuthMode.DEEPSEEK_ACCOUNT -> "DeepSeek"
            AuthMode.API_KEY -> "API"
            AuthMode.UNSELECTED -> error("A quota must have a configured channel")
        }
    }
}

@Composable
internal fun AccountSettingsSubpage(
    settings: AppSettings,
    split: Boolean,
    onOpenRankChordLogin: () -> Unit,
    onOpenRankChordProfile: () -> Unit,
    onLaunchDeepSeekOAuth: () -> Unit,
    onOpenApiEditor: () -> Unit,
    onSwitch: (AuthMode) -> Unit,
    onAutoQuotaChange: (Boolean) -> Unit,
    onSignOut: (AuthMode) -> Unit,
) {
    val en = settings.locale == AppLocale.EN_US
    val choices = accountChoices(settings)
    val active = choices.firstOrNull { it.current }
    val automatic = settings.autoUseOtherQuotas
    val quotaSwitch: @Composable () -> Unit = {
        Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
            SettingsGroupCard {
                SettingsSwitchRow(
                    icon = Icons.Rounded.SwapHoriz,
                    title = if (en) "Auto-switch quotas" else "允许自动使用其他配额",
                    subtitle = quotaOrderLabel(settings),
                    checked = automatic,
                    onCheckedChange = onAutoQuotaChange,
                )
            }
            SettingsNote(
                if (en) "If a service is unavailable or out of credit, this chat and its attachments may be sent to the next provider. Charges may apply."
                else "服务异常或配额不足时，本轮对话和附件会发给备用渠道，可能产生费用。",
            )
        }
    }
    var expanded by remember(settings.authMode, settings.rcUser?.id, settings.dshToken.isNotBlank()) {
        mutableStateOf<LoginMethod?>(null)
    }
    val group: @Composable (List<AccountChoice>) -> Unit = { items ->
        items.forEachIndexed { i, choice ->
            val method = choice.method
            if (i > 0) SettingsRowDivider(startPadding = 66)
            val open = expanded == method && choice.saved
            AccountChoiceRow(
                choice, settings, open,
                onClick = {
                    when {
                        method.mode == AuthMode.API_KEY -> onOpenApiEditor()
                        choice.saved -> expanded = if (open) null else method
                        method == LoginMethod.RANK -> onOpenRankChordLogin()
                        else -> onLaunchDeepSeekOAuth()
                    }
                },
                onSwitch = { onSwitch(method.mode) },
            )
            AnimatedVisibility(visible = open) {
                AccountActions(
                    settings, choice, onOpenRankChordProfile,
                    onSignOut = {
                        expanded = null
                        onSignOut(method.mode)
                    },
                )
            }
        }
    }
    SettingsPanes(
        split = split,
        first = {
            if (active != null) {
                val label = if (automatic) { if (en) "First choice" else "优先使用" }
                    else if (en) "In use" else "当前使用"
                SettingsSection(label) { group(listOf(active)) }
            } else {
                SettingsSection(if (en) "Accounts" else "平台账号") {
                    group(choices.filter { it.method.mode != AuthMode.API_KEY })
                }
            }
            if (split) quotaSwitch()
        },
        second = {
            val title = if (active != null) {
                if (en) "Other options" else "其他方式"
            } else if (en) "API key" else "API 密钥"
            SettingsSection(title) {
                group(if (active != null) choices.filterNot { it.current }
                else choices.filter { it.method.mode == AuthMode.API_KEY })
            }
            if (!split) quotaSwitch()
        },
    )
}

@Composable
private fun AccountChoiceRow(
    choice: AccountChoice,
    settings: AppSettings,
    expanded: Boolean,
    onClick: () -> Unit,
    onSwitch: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val en = settings.locale == AppLocale.EN_US
    val isKey = choice.method.mode == AuthMode.API_KEY
    val size = if (choice.current) 46.dp else 38.dp
    val manage = if (expanded) { if (en) "Hide" else "收起" } else if (en) "Manage" else "管理"
    val edit = if (en) "Edit" else "编辑"
    Row(
        Modifier.fillMaxWidth()
            .nuwaTactileClickable(pressedScale = .985f, role = Role.Button, onClick = onClick)
            .heightIn(min = if (choice.current) 80.dp else 70.dp)
            .padding(start = 16.dp, end = 14.dp, top = 10.dp, bottom = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (choice.method == LoginMethod.RANK && choice.saved) {
            RankChordAvatarImage(settings.rcUser?.avatarUrl, size)
        } else {
            LoginMark(choice.method, size = size)
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                Text(
                    choice.title, modifier = Modifier.weight(1f, fill = false),
                    fontSize = if (choice.current) 17.sp else 16.sp,
                    fontWeight = if (choice.current) FontWeight.SemiBold else FontWeight.Medium,
                    color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
                if (!choice.saved && choice.method == LoginMethod.RANK) RankChordRecommendation(en)
            }
            Text(
                choice.subtitle, fontSize = 13.sp, lineHeight = 18.sp, color = palette.labelSecondary,
                maxLines = if (expanded) Int.MAX_VALUE else 1, overflow = TextOverflow.Ellipsis,
            )
        }
        if (!choice.saved) {
            val label = if (isKey) { if (en) "Set up" else "配置" } else if (en) "Sign in" else "登录"
            Text(label, fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
        } else {
            if (choice.current) {
                Text(if (isKey) edit else manage, fontSize = 14.sp, color = palette.labelSecondary)
            } else if (settings.autoUseOtherQuotas) {
                Text(if (en) "Backup" else "备用", fontSize = 13.sp, color = palette.labelSecondary)
            } else {
                SettingsTextAction(if (en) "Switch" else "切换", onClick = onSwitch)
            }
            val indicator = when {
                isKey && choice.current -> ClassicWebViewIcons.ChevronRightOutline14
                isKey -> Icons.Rounded.Edit
                expanded -> Icons.Rounded.KeyboardArrowUp
                else -> Icons.Rounded.KeyboardArrowDown
            }
            Icon(
                indicator, contentDescription = when {
                    choice.current -> null
                    isKey -> edit
                    else -> manage
                },
                tint = palette.labelSecondary, modifier = Modifier.size(19.dp).padding(if (isKey) 2.dp else 0.dp),
            )
        }
    }
}

@Composable
private fun AccountActions(
    s: AppSettings,
    choice: AccountChoice,
    onEditProfile: () -> Unit,
    onSignOut: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val locale = s.locale
    val en = locale == AppLocale.EN_US
    val rank = choice.method == LoginMethod.RANK
    Column(Modifier.fillMaxWidth()) {
        SettingsRowDivider(startPadding = 16)
        Column(
            Modifier.padding(start = 16.dp, end = 16.dp, top = 12.dp),
            verticalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            if (rank) {
                val accountType = if (s.shouldShowRankAIGiftUi) "RankChord"
                    else if (en) "RankChord · Free" else "RankChord · 限时免费"
                Text(accountType, fontSize = 14.sp, color = palette.labelPrimary)
                if (choice.current && s.shouldShowRankAIGiftUi) {
                    s.cachedBalance?.let { balance ->
                        Text(
                            L10n.t("rankaiBalanceBreakdown", locale)
                                .replace("{granted}", balance.grantedBalance ?: "0")
                                .replace("{toppedUp}", balance.toppedUpBalance ?: "0"),
                            fontSize = 13.sp, color = palette.labelSecondary,
                        )
                        balance.grantedLots.firstOrNull {
                            !it.expiresAt.isNullOrBlank() && (it.remainingBalance.toDoubleOrNull() ?: 0.0) > 0.0
                        }?.let { lot ->
                            Text(
                                L10n.t("rankaiBalanceExpiringSoon", locale)
                                    .replace("{amount}", lot.remainingBalance)
                                    .replace("{time}", lot.expiresAt.orEmpty().take(16).replace('T', ' ')),
                                fontSize = 12.5.sp, lineHeight = 18.sp, color = palette.amber,
                            )
                        }
                    }
                }
            }
            Text(
                if (en) "Chats stay on this device. Back them up in Data Management before changing phones."
                else "聊天记录仅保存在本机，换机前请在「数据管理」备份。",
                fontSize = 12.5.sp, lineHeight = 18.sp, color = palette.labelSecondary,
            )
        }
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 12.dp),
            horizontalArrangement = if (rank) Arrangement.SpaceBetween else Arrangement.End,
        ) {
            if (rank) SettingsTextAction(L10n.t("rcAccountEditProfileButton", locale), onClick = onEditProfile)
            SettingsTextAction(if (en) "Sign out" else "退出该账号", destructive = true, onClick = onSignOut)
        }
    }
}
