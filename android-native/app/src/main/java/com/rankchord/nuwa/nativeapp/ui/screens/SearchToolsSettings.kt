package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.data.WebSearchSetup
import com.rankchord.nuwa.nativeapp.data.WebSearchStore
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.service.WebSearchException
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun SearchToolsSettings(store: WebSearchStore, locale: AppLocale, split: Boolean) {
    val en = locale == AppLocale.EN_US
    val active by store.selected.collectAsState()
    val focus = LocalFocusManager.current
    var provider by remember(store) { mutableStateOf(store.takeSetup()) }
    var configured by remember(store) { mutableStateOf(WebSearchProvider.entries.filter(store::isConfigured).toSet()) }
    var busy by remember { mutableStateOf(false) }

    SettingsPanes(
        split = split,
        first = {
            SettingsSection(
                title = if (en) "Search provider" else "搜索来源",
                note = if (en) "Applies to regular and character chats. Long-press smart search to switch."
                else "长按「智能搜索」可切换来源。选择独立服务后，在需要搜索的会话中轻点开启。",
            ) {
                SearchProviderChoices(locale, provider, active, configured, !busy) {
                    focus.clearFocus()
                    provider = it
                }
            }
        },
        second = {
            // Switching providers must discard the draft key and the previous text input session.
            key(provider) {
                SearchProviderForm(
                    store, provider, locale, active == provider, provider in configured, busy,
                    onBusy = { busy = it },
                    onChanged = { configured = WebSearchProvider.entries.filter(store::isConfigured).toSet() },
                )
            }
        },
    )
}

@Composable
private fun SearchProviderForm(
    store: WebSearchStore,
    provider: WebSearchProvider,
    locale: AppLocale,
    active: Boolean,
    configured: Boolean,
    busy: Boolean,
    onBusy: (Boolean) -> Unit,
    onChanged: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val en = locale == AppLocale.EN_US
    val custom = provider == WebSearchProvider.CUSTOM
    val scope = rememberCoroutineScope()
    val focus = LocalFocusManager.current
    var setup by remember { mutableStateOf(WebSearchSetup()) }
    var loading by remember { mutableStateOf(provider.isIndependent && configured) }
    var endpoint by remember { mutableStateOf("") }
    // Keep drafts out of saved instance state. A stored key is never put back in the text field.
    var keyInput by remember { mutableStateOf("") }
    var discardedKey by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<WebSearchException?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(store, provider) {
        if (loading) {
            try {
                setup = withContext(Dispatchers.IO) { store.setup(provider) }
                endpoint = setup.endpoint
            } catch (failure: WebSearchException) {
                error = failure
            } finally {
                loading = false
            }
        }
    }

    val sameEndpoint = endpoint.trim() == setup.endpoint
    val keepKey = setup.hasKey && sameEndpoint
    val canSave = when {
        !provider.isIndependent -> !active
        custom -> endpoint.isNotBlank()
        else -> keyInput.isNotBlank() || keepKey
    }

    fun update(delete: Boolean) {
        if (busy || loading) return
        focus.clearFocus()
        onBusy(true)
        notice = null
        error = null
        val target = endpoint.trim()
        val input = keyInput
        scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    if (delete) store.forget(provider) else store.save(provider, target, input)
                }
                setup = if (delete) WebSearchSetup() else WebSearchSetup(target, keepKey || input.isNotBlank())
                keyInput = ""
                endpoint = setup.endpoint
                discardedKey = false
                notice = if (delete) {
                    if (en) "Configuration deleted" else "已删除配置"
                } else {
                    if (en) "Saved" else "已保存"
                }
                onChanged()
            } catch (failure: WebSearchException) {
                error = failure
            } finally {
                onBusy(false)
            }
        }
    }

    SettingsSection(
        title = provider.title(locale),
        note = if (!provider.isIndependent) null
        else if (en) "The key is encrypted on this device and is separate from chat credentials. Saving runs no search."
        else "搜索密钥仅在本机加密保存，与聊天密钥分开。保存时不会发起搜索。",
    ) {
        Column(
            Modifier.fillMaxWidth().padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (!provider.isIndependent) {
                SearchFormHint(
                    if (en) "Use the current channel’s built-in search when available. No extra key is needed."
                    else "使用当前渠道自带的搜索能力。是否支持搜索由渠道决定，无需单独配置密钥。",
                )
            } else if (!loading) {
                if (custom) {
                    SettingsFormField(
                        label = if (en) "Full HTTPS URL" else "完整 HTTPS 地址",
                        value = endpoint,
                        onValueChange = { next ->
                            if (!busy && endpoint != next) {
                                if (next.trim() != endpoint.trim()) {
                                    discardedKey = discardedKey || keyInput.isNotEmpty()
                                    keyInput = ""
                                }
                                endpoint = next
                                notice = null
                                error = null
                            }
                        },
                        placeholder = "https://example.com/search",
                    )
                    SearchFormHint(
                        if (en) "POST JSON with query and max_results. Return results with title, url and snippet."
                        else "以 POST 发送 JSON 字段 query、max_results。返回的 results 数组应包含 title、url、snippet。",
                    )
                }
                SettingsFormField(
                    label = if (!custom) "API Key" else if (en) "API Key (optional Bearer)" else "API Key（可选 Bearer）",
                    value = keyInput,
                    onValueChange = {
                        if (!busy) {
                            keyInput = it
                            notice = null
                            error = null
                            discardedKey = false
                        }
                    },
                    placeholder = when {
                        keepKey -> if (en) "Leave blank to keep saved key" else "已保存，留空沿用原密钥"
                        en -> "Enter the search provider’s key"
                        else -> "填写此搜索服务的密钥"
                    },
                    isSecret = true,
                )
                if (custom && (discardedKey || (setup.hasKey && !sameEndpoint)) && keyInput.isBlank()) {
                    SearchFormHint(
                        if (en) "The URL changed. Leave blank to search without a key or enter a new one."
                        else "地址已更换，旧密钥不会沿用。留空将不带密钥搜索。",
                    )
                }
                SearchFormHint(searchDisclosure(locale))
            }

            error?.let {
                Text(it.userMessage(locale), color = palette.error, fontSize = 13.sp, lineHeight = 18.sp)
            }
            notice?.let {
                Text(
                    it, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    color = palette.brandText, fontSize = 13.sp, lineHeight = 18.sp,
                )
            }
            if (provider.isIndependent || !active) {
                SettingsSubmitButton(
                    label = when {
                        loading -> if (en) "Loading…" else "正在读取…"
                        busy -> if (en) "Updating…" else "正在更新…"
                        active -> if (en) "Save" else "保存"
                        else -> if (en) "Save and use" else "保存并使用"
                    },
                    enabled = canSave && !busy && !loading,
                    loading = busy || loading,
                    onClick = { update(false) },
                )
            }
            if (provider.isIndependent && configured && !busy && !loading) {
                SettingsTextAction(if (en) "Delete configuration" else "删除此配置", destructive = true) {
                    confirmDelete = true
                }
            }
        }
    }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            containerColor = palette.cardBg,
            title = { Text(if (en) "Delete this configuration?" else "删除此配置？", color = palette.labelPrimary) },
            text = {
                val providerTitle = provider.title(locale)
                val detail = if (en) {
                    "Remove the saved settings and key for $providerTitle from this device." +
                        if (active) " Search will use the current channel." else ""
                } else {
                    "将从本机删除 $providerTitle 的搜索配置和密钥。" +
                        if (active) "搜索来源会恢复为「跟随当前渠道」。" else ""
                }
                Text(detail, color = palette.labelSecondary)
            },
            dismissButton = { SettingsTextAction(if (en) "Cancel" else "取消") { confirmDelete = false } },
            confirmButton = {
                SettingsTextAction(if (en) "Delete" else "删除", destructive = true) {
                    confirmDelete = false
                    update(true)
                }
            },
        )
    }
}

@Composable
private fun SearchFormHint(text: String) {
    Text(text, fontSize = 13.sp, lineHeight = 19.sp, color = LocalNuwaPalette.current.labelSecondary)
}
