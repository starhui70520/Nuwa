package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.PagerState
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AccountBalanceWallet
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.OpenInBrowser
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.network.RankAICreditJournalItem
import com.rankchord.nuwa.nativeapp.network.RankAIInvocationItem
import com.rankchord.nuwa.nativeapp.network.RankAIInvocationSummary
import com.rankchord.nuwa.nativeapp.network.RankAIModelPrice
import com.rankchord.nuwa.nativeapp.network.RankAISubscription
import com.rankchord.nuwa.nativeapp.network.RankAIWallet
import com.rankchord.nuwa.nativeapp.network.StatementRange
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import java.util.Locale
import kotlin.math.roundToInt
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/**
 * 模块职责：RankAI 个人账户钱包概览、订阅套餐与激活码兑换、账单流水、调用明细游标分页及模型实时阶梯价格表五大视图模块。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`SettingsSheet` 账户余额子页挂载 [RankAIBalanceSection]，侧边栏点击余额胶囊直达该页。
 * - 下游依赖：通过 `ChatViewModel.managedAccess.resolve` 按需兑换个人托管 Key，调用 `RankAIBalanceService` 拉取五大 Tab 数据及下载 PDF 对账单。
 *
 * 会话隔离与并发核心约束：
 * - 外层 [RankAIBalanceSection] 以 `(rcUser.id, rcSessionId)` 作为 `key(owner)` 锚点：一旦发生账号切换或重新登录，整棵子树的状态（钱包、流水、在途分页任务及 `RankRequest` 句柄）立即彻底销毁重建，绝不跨账号串数据。
 * - `LaunchedEffect(activeTab, refresh)` 单飞管控当前标签页网络请求：用户快速切换 Tab 时自动取消上一 Tab 的慢请求并取消在途调用记录“加载更多”任务（`pageJob`）；
 * - 调用记录分页（`BalanceTab.USAGE`）对返回条目按非空 `id` 去重，并在 `nextCursor == cursor` 时主动断路，防止服务端重复游标引发无限翻页死循环。
 */

private enum class BalanceTab(val label: String) {
    OVERVIEW("概览"),
    PLANS("套餐"),
    BILLING("账单"),
    USAGE("调用"),
    PRICING("价格"),
}

/** 绑定当前登录用户与会话 ID 的 RankAI 账户余额与账单管理入口组件。 */
@Composable
fun RankAIBalanceSection(
    viewModel: ChatViewModel,
    onOpenUrl: (String) -> Unit,
    onSharePdf: (String, ByteArray) -> Unit,
    onSavePdf: (String, ByteArray) -> Unit,
    split: Boolean,
    onActiveScroll: (() -> Int) -> Unit,
) {
    val owner by remember(viewModel) {
        viewModel.uiState.map { it.settings.rcUser?.id to it.settings.rcSessionId }.distinctUntilChanged()
    }.collectAsState(initial = null)
    if (owner == null) return
    key(owner) {
        AccountBalanceContent(viewModel, onOpenUrl, onSharePdf, onSavePdf, split, onActiveScroll)
    }
}
/** The tab strip is fixed. Each page owns its vertical scroll and reports it to the sheet drag handler. */
@Composable
private fun BalancePager(
    pager: PagerState,
    refreshing: Boolean,
    onActiveScroll: (() -> Int) -> Unit,
    content: @Composable ColumnScope.(BalanceTab) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()
    val tabs = BalanceTab.entries
    Column(Modifier.fillMaxSize()) {
        BoxWithConstraints(
            Modifier.fillMaxWidth().clip(SettingsCardShape).background(palette.cardBg).padding(4.dp),
        ) {
            val cellWidth = maxWidth / tabs.size
            val shape = RoundedCornerShape(12.dp)
            Box(
                Modifier.offset {
                    val progress = pager.currentPage + pager.currentPageOffsetFraction
                    IntOffset((progress * cellWidth.toPx()).roundToInt(), 0)
                }.width(cellWidth).height(44.dp).background(palette.brandText.copy(alpha = .11f), shape),
            )
            Row(Modifier.fillMaxWidth().selectableGroup()) {
                tabs.forEachIndexed { index, tab ->
                    val selected = pager.currentPage == index
                    Box(
                        Modifier.weight(1f).height(44.dp).clip(shape)
                            .selectable(selected = selected, role = Role.Tab) {
                                scope.launch { pager.animateScrollToPage(index) }
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            tab.label, fontSize = 13.5.sp, maxLines = 1,
                            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                            color = if (selected) palette.brandText else palette.labelSecondary,
                        )
                    }
                }
            }
        }
        Box(Modifier.fillMaxWidth().height(SettingsGroupGap), contentAlignment = Alignment.Center) {
            if (refreshing) LinearProgressIndicator(
                modifier = Modifier.fillMaxWidth().height(2.dp), color = palette.brand,
                trackColor = Color.Transparent,
            )
        }
        HorizontalPager(
            state = pager, modifier = Modifier.fillMaxWidth().weight(1f),
            pageSpacing = 16.dp, verticalAlignment = Alignment.Top,
        ) { index ->
            val scroll = rememberScrollState()
            if (pager.currentPage == index) {
                SideEffect { onActiveScroll { scroll.value } }
            }
            Column(
                Modifier.fillMaxSize().verticalScroll(scroll).padding(bottom = 32.dp),
                verticalArrangement = Arrangement.spacedBy(SettingsGroupGap),
            ) {
                content(tabs[index])
            }
        }
    }
}

@Composable
private fun AccountBalanceContent(
    viewModel: ChatViewModel,
    onOpenUrl: (String) -> Unit,
    onSharePdf: (String, ByteArray) -> Unit,
    onSavePdf: (String, ByteArray) -> Unit,
    split: Boolean,
    onActiveScroll: (() -> Int) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val scope = rememberCoroutineScope()

    val pager = rememberPagerState { BalanceTab.entries.size }
    // Drawing an adjacent page during a drag must never start a new wallet request.
    val activeTab by remember(pager) { derivedStateOf { BalanceTab.entries[pager.settledPage] } }
    var loadedTabs by remember { mutableStateOf(emptySet<BalanceTab>()) }
    var loading by remember { mutableStateOf(false) }
    var errorMsg by remember(activeTab) { mutableStateOf<String?>(null) }

    var wallet by remember { mutableStateOf<RankAIWallet?>(null) }
    var subscriptions by remember { mutableStateOf<List<RankAISubscription>>(emptyList()) }
    var journal by remember { mutableStateOf<List<RankAICreditJournalItem>>(emptyList()) }
    var invSummary by remember { mutableStateOf<RankAIInvocationSummary?>(null) }
    var invocations by remember { mutableStateOf<List<RankAIInvocationItem>>(emptyList()) }
    var invNextCursor by remember { mutableStateOf<String?>(null) }
    var prices by remember { mutableStateOf<List<RankAIModelPrice>>(emptyList()) }

    var redeemCode by remember { mutableStateOf("") }
    var redeeming by remember { mutableStateOf(false) }
    var priceQuery by remember { mutableStateOf("") }
    var pdfRange by remember { mutableStateOf(StatementRange.DAYS_30) }
    var exportingPdf by remember { mutableStateOf(false) }

    val owner = remember(viewModel) { viewModel.accounts.beginRankRequest() }
    val keyProvider: suspend (Boolean) -> String = { force -> viewModel.managedAccess.resolve(owner, force) }
    var refresh by remember { mutableStateOf(0) }
    var pageJob by remember { mutableStateOf<Job?>(null) }
    var checkingIn by remember { mutableStateOf(false) }
    var updatingOverage by remember { mutableStateOf(false) }

    fun loadTab(tab: BalanceTab) {
        if (activeTab == tab) refresh++
    }

    // The effect owns a single read. Switching tabs disposes the previous read even if its network call is late.
    LaunchedEffect(activeTab, refresh) {
        pageJob?.cancel()
        pageJob = null
        val tab = activeTab
        loading = true
        errorMsg = null
        try {
            when (tab) {
                BalanceTab.OVERVIEW -> {
                    val w = viewModel.balanceService.fetchWallet(keyProvider)
                    if (owner.updateIfActive { it.copy(rcDailyQuotaMode = w.billingMode) }) wallet = w
                }
                BalanceTab.PLANS -> {
                    val w = wallet ?: viewModel.balanceService.fetchWallet(keyProvider)
                    val plans = viewModel.balanceService.fetchSubscriptions(keyProvider)
                    owner.settings()
                    wallet = w
                    subscriptions = plans
                }
                BalanceTab.BILLING -> journal = viewModel.balanceService.fetchJournal(keyProvider)
                BalanceTab.USAGE -> {
                    val page = viewModel.balanceService.fetchInvocations(null, keyProvider)
                    invSummary = page.summary
                    invocations = page.items
                    invNextCursor = page.nextCursor
                }
                BalanceTab.PRICING -> prices = viewModel.balanceService.fetchModelPrices(keyProvider)
            }
            loadedTabs = loadedTabs + tab
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (e: Exception) {
            errorMsg = e.message ?: "加载失败"
        } finally {
            loading = false
        }
    }

    BalancePager(pager, loading && activeTab in loadedTabs, onActiveScroll) { tab ->
        val error = errorMsg?.takeIf { tab == activeTab }
        if (tab !in loadedTabs && error == null) {
            Box(modifier = Modifier.fillMaxWidth().padding(vertical = 38.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.brand)
            }
            return@BalancePager
        }
        error?.let { err ->
            SettingsGroupCard {
                SettingsLine(Icons.Outlined.ErrorOutline, "加载失败", subtitle = err) {
                    SettingsTextAction("重试") { loadTab(activeTab) }
                }
            }
        }

        when (tab) {
            BalanceTab.OVERVIEW -> {
                val w = wallet
                SettingsPanes(
                    split = split,
                    first = {
                        Column(
                            modifier = Modifier.fillMaxWidth().clip(SettingsCardShape).background(palette.cardBg).padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            val modeLabel = when (w?.billingMode) {
                                "daily_grant", "daily_random" -> "每日签到赠金模式"
                                "strict_billing" -> "按量计费模式"
                                else -> "RankAI 账号余额"
                            }
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                                Icon(Icons.Outlined.AccountBalanceWallet, null, Modifier.size(20.dp), tint = SettingsIconInk)
                                Text(modeLabel, Modifier.weight(1f), fontSize = 15.5.sp, lineHeight = 22.sp, color = palette.labelPrimary)
                                SettingsTextAction("刷新") { loadTab(BalanceTab.OVERVIEW) }
                            }
                            Text("总可用余额", fontSize = 12.5.sp, color = palette.labelSecondary)
                            Text(
                                text = if (w == null) "¥--" else "¥${formatCredits(w.availableCredits)}",
                                fontSize = 30.sp,
                                fontWeight = FontWeight.Bold,
                                color = palette.labelPrimary,
                                style = TextStyle(fontFeatureSettings = "tnum"),
                            )

                            HorizontalDivider(thickness = .75.dp, color = palette.rowDivider)

                            Row(modifier = Modifier.fillMaxWidth()) {
                                HeroMetric("充值余额", "¥${formatCredits(w?.cashAvailableCredits ?: "0")}", Modifier.weight(1f))
                                HeroMetric("赠金余额", "¥${formatCredits(w?.giftAvailableCredits ?: "0")}", Modifier.weight(1f))
                                HeroMetric("预扣中", "¥${formatCredits(w?.reservedCredits ?: "0")}", Modifier.weight(1f))
                            }

                            if (w?.billingMode in setOf("daily_grant", "daily_random")) {
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 48.dp)
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(SettingsIconInk.copy(alpha = .12f))
                                        .clickable(enabled = !checkingIn) {
                                            checkingIn = true
                                            scope.launch {
                                                try {
                                                    owner.settings()
                                                    viewModel.maybeRunDailyCheckin(forceToast = true)
                                                    loadTab(BalanceTab.OVERVIEW)
                                                } finally {
                                                    checkingIn = false
                                                }
                                            }
                                        }
                                        .padding(horizontal = 12.dp, vertical = 9.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text("立即签到领赠金", fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                                }
                            }
                        }

                        // Consumption Stat Tiles
                        if (w != null) {
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                w.todayConsumedCredits?.let { StatTile("今日消耗", "¥${formatCredits(it)}", Modifier.weight(1f)) }
                                StatTile("本月消耗", "¥${formatCredits(w.monthConsumedCredits)}", Modifier.weight(1f))
                                StatTile("累计消耗", "¥${formatCredits(w.lifetimeConsumedCredits)}", Modifier.weight(1f))
                            }
                        }
                    },
                    second = {
                        // Active Grant Lots
                        if (!w?.giftLots.isNullOrEmpty()) {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(SettingsCardShape)
                                    .background(palette.cardBg)
                                    .padding(16.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text("有效赠金批次", fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                                for (lot in w!!.giftLots) {
                                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                        Column {
                                            Text(lot.channelScope.ifBlank { "通用赠金" }, fontSize = 13.5.sp, color = palette.labelPrimary)
                                            Text(lot.expiresAt?.take(16)?.replace('T', ' ')?.let { "$it 到期" } ?: "长期有效", fontSize = 11.5.sp, color = palette.labelTertiary)
                                        }
                                        Text("¥${formatCredits(lot.remainingBalance)}", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = Color(0xFF22C55E))
                                    }
                                }
                            }
                        }

                        // Export PDF Usage Statement Card
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(SettingsCardShape)
                                .background(palette.cardBg)
                                .padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Text("导出 PDF 用量明细单", fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                for (r in StatementRange.entries) {
                                    Box(
                                        modifier = Modifier
                                            .nuwaPillSurface(palette, selected = pdfRange == r)
                                            .clickable { pdfRange = r }
                                            .padding(horizontal = 12.dp, vertical = 6.dp),
                                    ) {
                                        Text(r.zhLabel, fontSize = 12.5.sp, color = if (pdfRange == r) palette.brandText else palette.labelPrimary)
                                    }
                                }
                            }
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                Box(
                                    modifier = Modifier
                                        .weight(1f)
                                        .heightIn(min = 48.dp)
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(palette.brand)
                                        .clickable(enabled = !exportingPdf) {
                                            exportingPdf = true
                                            scope.launch {
                                                try {
                                                    val (name, bytes) = viewModel.balanceService.downloadUsageStatementPdf(pdfRange, keyProvider)
                                                    owner.settings()
                                                    onSavePdf(name, bytes)
                                                } catch (cancel: CancellationException) {
                                                    throw cancel
                                                } catch (e: Exception) {
                                                    viewModel.showToast(e.message ?: "导出 PDF 失败")
                                                } finally {
                                                    exportingPdf = false
                                                }
                                            }
                                        }
                                        .padding(horizontal = 10.dp, vertical = 9.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text(if (exportingPdf) "导出中..." else "保存 PDF", fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
                                }
                                Box(
                                    modifier = Modifier
                                        .weight(1f)
                                        .heightIn(min = 48.dp)
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(palette.controlFill)
                                        .clickable(enabled = !exportingPdf) {
                                            exportingPdf = true
                                            scope.launch {
                                                try {
                                                    val (name, bytes) = viewModel.balanceService.downloadUsageStatementPdf(pdfRange, keyProvider)
                                                    owner.settings()
                                                    onSharePdf(name, bytes)
                                                } catch (cancel: CancellationException) {
                                                    throw cancel
                                                } catch (e: Exception) {
                                                    viewModel.showToast(e.message ?: "导出 PDF 失败")
                                                } finally {
                                                    exportingPdf = false
                                                }
                                            }
                                        }
                                        .padding(horizontal = 10.dp, vertical = 9.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text("分享 PDF", fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1)
                                }
                            }
                        }
                    },
                )
            }

            BalanceTab.PLANS -> {
                SettingsPanes(
                    split = split,
                    first = {
                        // Redeem Code Card
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(SettingsCardShape)
                                .background(palette.cardBg)
                                .padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Text("激活码兑换套餐", fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                                BasicTextField(
                                    value = redeemCode,
                                    onValueChange = { redeemCode = it.uppercase() },
                                    singleLine = true,
                                    textStyle = TextStyle(color = palette.labelPrimary, fontSize = 14.sp),
                                    cursorBrush = SolidColor(palette.brand),
                                    modifier = Modifier
                                        .weight(1f)
                                        .heightIn(min = 48.dp)
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(palette.sheetBg)
                                        .padding(horizontal = 12.dp, vertical = 9.dp),
                                    decorationBox = { inner ->
                                        if (redeemCode.isEmpty()) Text("输入激活码，如 RANK-XXXX", fontSize = 13.5.sp, color = palette.labelTertiary)
                                        inner()
                                    },
                                )
                                Box(
                                    modifier = Modifier
                                        .heightIn(min = 48.dp)
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(if (redeemCode.isNotBlank() && !redeeming) palette.brand else palette.controlFill)
                                        .clickable(enabled = redeemCode.isNotBlank() && !redeeming) {
                                            redeeming = true
                                            scope.launch {
                                                try {
                                                    val msg = viewModel.balanceService.redeemCode(redeemCode, keyProvider)
                                        owner.settings()
                                                    redeemCode = ""
                                                    viewModel.showToast(msg)
                                                    viewModel.refreshBalance(force = true)
                                                    loadTab(BalanceTab.PLANS)
                                                } catch (cancel: CancellationException) {
                                                    throw cancel
                                                } catch (e: Exception) {
                                                    viewModel.showToast(e.message ?: "兑换失败")
                                                } finally {
                                                    redeeming = false
                                                }
                                            }
                                        }
                                        .padding(horizontal = 14.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text(if (redeeming) "兑换中" else "立即兑换", fontSize = 14.sp, fontWeight = FontWeight.Medium, color = if (redeemCode.isNotBlank() && !redeeming) Color.White else palette.labelSecondary)
                                }
                            }
                        }

                        SettingsGroupCard {
                            SettingsSwitchRow(
                                icon = Icons.Outlined.AccountBalanceWallet,
                                title = "套餐用尽后自动顺延扣余额",
                                subtitle = "当月套餐额度耗尽时，自动使用钱包余额继续调用。",
                                toggleFromRow = false,
                                checked = wallet?.planAllowOverage == true,
                                enabled = !updatingOverage,
                                onCheckedChange = { next ->
                                    updatingOverage = true
                                    scope.launch {
                                        try {
                                            val updated = viewModel.balanceService.setPlanAllowOverage(next, keyProvider)
                                            owner.settings()
                                            wallet = wallet?.copy(planAllowOverage = updated)
                                        } catch (cancel: CancellationException) {
                                            throw cancel
                                        } catch (e: Exception) {
                                            viewModel.showToast(e.message ?: "设置更新失败")
                                        } finally {
                                            updatingOverage = false
                                        }
                                    }
                                },
                            )
                        }
                    },
                    second = {
                        // Subscriptions List
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(SettingsCardShape)
                                .background(palette.cardBg)
                                .padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Text("我的订阅套餐", fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            if (subscriptions.isEmpty()) {
                                Text("暂无已生效的订阅套餐", fontSize = 13.sp, color = palette.labelTertiary)
                            } else {
                                for (sub in subscriptions) {
                                    val total = sub.monthlyCredits.toDoubleOrNull() ?: 0.0
                                    val remain = sub.remainingCredits.toDoubleOrNull() ?: 0.0
                                    val ratio = if (total > 0) (remain / total).toFloat().coerceIn(0f, 1f) else 0f
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(12.dp))
                                            .background(palette.controlFill)
                                            .padding(12.dp),
                                        verticalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                                Text(sub.name, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                                                if (sub.discountBps in 1..9999) {
                                                    Text(
                                                        text = "${String.format(Locale.US, "%.1f", sub.discountBps / 1000.0)} 折",
                                                        fontSize = 11.sp,
                                                        color = palette.brandText,
                                                    )
                                                }
                                            }
                                            val (stLabel, stColor) = when (sub.status) {
                                                "active" -> "生效中" to Color(0xFF22C55E)
                                                "cancelled" -> "已取消" to palette.error
                                                else -> "已过期" to palette.labelTertiary
                                            }
                                            Text(stLabel, fontSize = 11.5.sp, fontWeight = FontWeight.Medium, color = stColor)
                                        }
                                        if (sub.quotaDisplayMode != "hidden" && total > 0) {
                                            Text("剩余 ¥${formatCredits(sub.remainingCredits)} / ¥${formatCredits(sub.monthlyCredits)}", fontSize = 12.sp, color = palette.labelSecondary)
                                            Box(modifier = Modifier.fillMaxWidth().height(6.dp).clip(CircleShape).background(palette.controlBorder)) {
                                                Box(modifier = Modifier.fillMaxWidth(ratio).fillMaxHeight().clip(CircleShape).background(palette.brand))
                                            }
                                        }
                                        val endInfo = listOfNotNull(
                                            sub.currentCycleEndsAt?.take(10)?.let { "周期重置：$it" },
                                            sub.endsAt?.take(10)?.let { "到期：$it" },
                                        ).joinToString(" · ")
                                        if (endInfo.isNotEmpty()) Text(endInfo, fontSize = 11.5.sp, color = palette.labelTertiary)
                                    }
                                }
                            }
                        }
                    },
                )
            }

            BalanceTab.BILLING -> {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(SettingsCardShape)
                        .background(palette.cardBg)
                        .padding(16.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (journal.isEmpty()) {
                        Text("暂无账单流水", fontSize = 13.5.sp, color = palette.labelTertiary)
                    } else {
                        journal.forEachIndexed { idx, item ->
                            if (idx > 0) HorizontalDivider(thickness = 0.5.dp, color = palette.rowDivider)
                            val deltaVal = item.deltaCredits.toDoubleOrNull() ?: 0.0
                            val kindLabel = when (item.kind) {
                                "grant" -> "赠金/充值"
                                "reserve" -> "调用预扣"
                                "settle" -> "调用扣费"
                                "release" -> "预扣退还"
                                "reversal" -> "退款冲正"
                                "expire" -> "赠金过期"
                                else -> "余额调整"
                            }
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    Text(kindLabel, fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                                    val sub = listOfNotNull(item.modelSlug.takeIf { it.isNotBlank() }, item.reason.takeIf { it.isNotBlank() }).joinToString(" · ")
                                    if (sub.isNotEmpty()) Text(sub, fontSize = 12.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(item.createdAt.take(19).replace('T', ' '), fontSize = 11.sp, color = palette.labelTertiary)
                                }
                                Column(horizontalAlignment = Alignment.End) {
                                    Text(
                                        text = "${if (deltaVal >= 0) "+" else "-"}¥${formatCredits(kotlin.math.abs(deltaVal).toString())}",
                                        fontSize = 14.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        color = if (deltaVal >= 0) Color(0xFF22C55E) else palette.labelPrimary,
                                    )
                                    Text("余额 ¥${formatCredits(item.balanceAfterCredits)}", fontSize = 11.sp, color = palette.labelTertiary)
                                }
                            }
                        }
                    }
                }
            }

            BalanceTab.USAGE -> {
                invSummary?.let { s ->
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        StatTile("调用次数", s.invocationCount.toString(), Modifier.weight(1f))
                        StatTile("实扣费用", "¥${formatCredits(s.settledCredits)}", Modifier.weight(1f))
                    }
                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        StatTile("总 Token", "${(s.inputTokens + s.outputTokens) / 1000}k", Modifier.weight(1f))
                        StatTile("成功/失败", "${s.succeededCount} / ${s.failedCount}", Modifier.weight(1f))
                    }
                }
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(SettingsCardShape)
                        .background(palette.cardBg)
                        .padding(16.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (invocations.isEmpty()) {
                        Text("暂无调用记录", fontSize = 13.5.sp, color = palette.labelTertiary)
                    } else {
                        invocations.forEachIndexed { idx, inv ->
                            if (idx > 0) HorizontalDivider(thickness = 0.5.dp, color = palette.rowDivider)
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                        Text(inv.modelDisplayName, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        val ok = inv.status.equals("succeeded", true) || inv.status.equals("completed", true)
                                        Text(if (ok) "成功" else inv.status, fontSize = 11.sp, color = if (ok) Color(0xFF22C55E) else palette.error)
                                    }
                                    val sec = String.format(Locale.US, "%.1fs", inv.durationMs / 1000.0)
                                    Text("In ${inv.inputTokens} · Out ${inv.outputTokens} · Cache ${inv.cachedInputTokens} · $sec", fontSize = 11.5.sp, color = palette.labelSecondary)
                                    Text(listOfNotNull(inv.startedAt.take(19).replace('T', ' '), inv.errorCode).joinToString(" · "), fontSize = 11.sp, color = palette.labelTertiary)
                                }
                                Text("¥${formatCredits(inv.settledCredits)}", fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            }
                        }
                        if (invNextCursor != null) {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .nuwaPillSurface(palette)
                                    .clickable {
                                        val cursor = invNextCursor ?: return@clickable
                                        if (pageJob?.isActive == true || loading) return@clickable
                                        val revision = refresh
                                        pageJob = scope.launch {
                                            try {
                                                val page = viewModel.balanceService.fetchInvocations(cursor, keyProvider)
                                                owner.settings()
                                                if (revision == refresh && activeTab == BalanceTab.USAGE && invNextCursor == cursor) {
                                                    val ids = invocations.mapNotNullTo(hashSetOf()) { it.id.takeIf(String::isNotBlank) }
                                                    invocations = invocations + page.items.filter { it.id.isBlank() || ids.add(it.id) }
                                                    invNextCursor = page.nextCursor?.takeUnless { it == cursor }
                                                }
                                            } catch (cancel: CancellationException) {
                                                throw cancel
                                            } catch (_: Exception) {
                                                viewModel.showToast("加载账单失败，请重试")
                                            } finally {
                                                if (pageJob === coroutineContext[Job]) pageJob = null
                                            }
                                        }
                                        }
                                    .padding(vertical = 8.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(if (pageJob?.isActive == true) "加载中…" else "加载更多", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                            }
                        }
                    }
                }
            }

            BalanceTab.PRICING -> {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .clip(SettingsCardShape)
                        .background(palette.cardBg)
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(Icons.Rounded.Search, contentDescription = null, tint = palette.labelTertiary, modifier = Modifier.size(16.dp))
                    BasicTextField(
                        value = priceQuery,
                        onValueChange = { priceQuery = it },
                        singleLine = true,
                        textStyle = TextStyle(color = palette.labelPrimary, fontSize = 14.sp),
                        cursorBrush = SolidColor(palette.brand),
                        modifier = Modifier.weight(1f),
                        decorationBox = { inner ->
                            if (priceQuery.isEmpty()) Text("搜索模型名称或标识...", fontSize = 13.5.sp, color = palette.labelTertiary)
                            inner()
                        },
                    )
                }

                val filtered = remember(prices, priceQuery) {
                    val q = priceQuery.trim().lowercase()
                    if (q.isEmpty()) prices else prices.filter {
                        it.publicName.lowercase().contains(q) || it.slug.lowercase().contains(q)
                    }
                }
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    for (p in filtered) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(SettingsCardShape)
                                .background(palette.cardBg)
                                .padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Text(p.publicName, fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                                if (p.kind.isNotBlank()) Text(p.kind, fontSize = 11.sp, color = palette.brandText)
                            }
                            Text("${p.slug}${if (p.packageName.isNotBlank()) " · ${p.packageName}" else ""}", fontSize = 12.sp, color = palette.labelTertiary)
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                                Text("输入 ¥${p.inputTokenCredits}/1M", fontSize = 12.sp, color = palette.labelSecondary, modifier = Modifier.weight(1f))
                                Text("输出 ¥${p.outputTokenCredits}/1M", fontSize = 12.sp, color = palette.labelSecondary, modifier = Modifier.weight(1f))
                            }
                            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                                Text("缓存命中 ¥${p.cachedInputTokenCredits}/1M", fontSize = 12.sp, color = palette.labelSecondary, modifier = Modifier.weight(1f))
                                Text("思考 ¥${p.reasoningTokenCredits}/1M", fontSize = 12.sp, color = palette.labelSecondary, modifier = Modifier.weight(1f))
                            }
                            if (p.timePricingRules.isNotEmpty()) {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(8.dp))
                                        .background(palette.brand.copy(alpha = 0.08f))
                                        .padding(8.dp),
                                ) {
                                    Text("时段 / 节假日折扣", fontSize = 11.5.sp, fontWeight = FontWeight.Medium, color = palette.brandText)
                                    for (rule in p.timePricingRules) {
                                        Text("${rule.label} (${rule.startTime}-${rule.endTime}) ×${rule.multiplierBps / 10000.0}", fontSize = 11.5.sp, color = palette.labelSecondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        SettingsGroupCard {
            SettingsNavRow(
                icon = Icons.Outlined.OpenInBrowser, title = "RankAI 网页控制台",
                subtitle = "前往控制台充值、开具发票或管理账号。",
                external = true, onClick = { onOpenUrl(NuwaDefaults.RANKAI_CONSOLE_URL) },
            )
        }
    }
}

@Composable
private fun HeroMetric(label: String, value: String, modifier: Modifier) {
    val palette = LocalNuwaPalette.current
    Column(modifier = modifier, verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(label, fontSize = 12.5.sp, color = palette.labelSecondary)
        Text(value, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, style = TextStyle(fontFeatureSettings = "tnum"))
    }
}

@Composable
private fun StatTile(label: String, value: String, modifier: Modifier) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = modifier
            .clip(SettingsCardShape)
            .background(palette.cardBg)
            .padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(label, fontSize = 12.sp, color = palette.labelTertiary)
        Text(value, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, style = TextStyle(fontFeatureSettings = "tnum"))
    }
}

private fun formatCredits(raw: String): String {
    val v = raw.toDoubleOrNull() ?: return raw
    return if (v != 0.0 && kotlin.math.abs(v) < 0.01) {
        String.format(Locale.US, "%.4f", v).trimEnd('0').trimEnd('.')
    } else {
        String.format(Locale.US, "%.2f", v)
    }
}
