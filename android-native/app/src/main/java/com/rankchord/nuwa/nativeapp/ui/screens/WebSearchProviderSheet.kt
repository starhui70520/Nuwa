package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Tune
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.RadioButton
import androidx.compose.material3.RadioButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.data.WebSearchStore
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.service.WebSearchException
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal fun searchDisclosure(locale: AppLocale): String = if (locale == AppLocale.EN_US) {
    "With smart search on, the separate search provider gets only this turn’s text. " +
        "History, character cards and attachments stay out of the search. " +
        "Results go to your chat model. Extra charges may apply."
} else {
    "开启智能搜索后，独立搜索服务只会收到本轮文字，不会收到历史消息、角色卡或附件。网页摘要会交给聊天模型，搜索服务可能另行收费。"
}

@Composable
internal fun SearchProviderChoices(
    locale: AppLocale,
    selected: WebSearchProvider,
    active: WebSearchProvider,
    configured: Set<WebSearchProvider>,
    enabled: Boolean,
    onSelect: (WebSearchProvider) -> Unit,
) {
    val en = locale == AppLocale.EN_US
    val palette = LocalNuwaPalette.current
    Column(Modifier.selectableGroup()) {
        WebSearchProvider.entries.forEachIndexed { index, provider ->
            if (index > 0) SettingsRowDivider()
            val checked = selected == provider
            val status = when {
                provider == active -> if (en) "In use" else "使用中"
                !provider.isIndependent -> null
                provider in configured -> if (en) "Configured" else "已配置"
                else -> if (en) "Set up" else "待配置"
            }
            SettingsLine(
                icon = Icons.Outlined.Search,
                title = provider.title(locale),
                value = status,
                valueColor = if (provider == active) palette.brandText else palette.labelSecondary,
                modifier = Modifier.selectable(checked, enabled = enabled, role = Role.RadioButton) {
                    onSelect(provider)
                },
                leading = {
                    RadioButton(
                        selected = checked, onClick = null, enabled = enabled,
                        colors = RadioButtonDefaults.colors(
                            selectedColor = palette.brand, unselectedColor = palette.labelTertiary,
                        ),
                    )
                },
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun WebSearchProviderSheet(
    store: WebSearchStore,
    locale: AppLocale,
    onDismiss: () -> Unit,
    onOpenSettings: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val en = locale == AppLocale.EN_US
    val active by store.selected.collectAsState()
    val configured = remember(store, active) { WebSearchProvider.entries.filter(store::isConfigured).toSet() }
    val scope = rememberCoroutineScope()
    var switching by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<WebSearchException?>(null) }

    fun open(provider: WebSearchProvider) {
        store.requestSetup(provider)
        onDismiss()
        onOpenSettings()
    }

    ModalBottomSheet(
        onDismissRequest = { if (!switching) onDismiss() },
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
    ) {
        NuwaProvideFontScale {
            Column(
                Modifier.fillMaxWidth().navigationBarsPadding().verticalScroll(rememberScrollState())
                    .padding(horizontal = 16.dp).padding(bottom = 20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text(
                    if (en) "Search provider" else "搜索来源",
                    Modifier.padding(horizontal = 12.dp),
                    color = palette.labelPrimary, fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                )
                SettingsNote(
                    if (en) "Both modes share the provider. Turn search on separately in each chat."
                    else "普通聊天和角色扮演共用搜索来源。独立搜索需在当前会话手动开启。",
                )
                SettingsGroupCard {
                    SearchProviderChoices(locale, active, active, configured, !switching) { provider ->
                        when {
                            provider !in configured -> open(provider)
                            provider == active -> onDismiss()
                            else -> {
                                switching = true
                                scope.launch {
                                    try {
                                        withContext(Dispatchers.IO) { store.select(provider) }
                                        onDismiss()
                                    } catch (error: WebSearchException) {
                                        failure = error
                                    } finally {
                                        switching = false
                                    }
                                }
                            }
                        }
                    }
                }
                SettingsNote(searchDisclosure(locale))
                failure?.let {
                    Text(it.userMessage(locale), color = palette.error, fontSize = 13.sp)
                }
                SettingsGroupCard {
                    SettingsNavRow(
                        icon = Icons.Outlined.Tune,
                        title = if (en) "Search & tools" else "搜索与工具",
                        enabled = !switching,
                        onClick = { open(active) },
                    )
                }
            }
        }
    }
}
