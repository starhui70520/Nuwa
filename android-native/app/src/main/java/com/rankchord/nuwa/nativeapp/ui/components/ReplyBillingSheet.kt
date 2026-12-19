package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.service.BillingPeriod
import com.rankchord.nuwa.nativeapp.service.BillingTier
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import com.rankchord.nuwa.nativeapp.service.ReplyBillingEstimate
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale

/**
 * 模块职责：单轮助手回复 Token 用量计费明细半屏抽屉与三枚叠放硬币线框矢量图标组件。
 *
 * 状态流与事件调用链：
 * - 上游调用方：用户在助手消息底部操作栏点击计费额度徽标时，由 `ChatScreen` 计算 `ReplyBillingEstimate` 并弹出 [ReplyBillingSheet]。
 * - 展示维度：按高峰/空闲时段费率与模型档位（Pro / Flash），分项列出输入缓存命中、输入缓存未命中、输出三段单价、用量及金额，并展示截止本轮的上下文占用环形图。
 *
 * UI线程与排版约束：
 * - 子树包裹 [NuwaProvideFontScale] 同步应用内字号缩放；金额与 Token 数字启用 `fontFeatureSettings = "tnum"` 等宽表格数字特性对齐小数位。
 */

/** 16x16 视口三枚叠放硬币圆柱线框矢量图标（1:1 还原 Web 端 `IconCoinsOutline16`）。 */
@Composable
fun CoinsOutlineIcon(
    tint: Color,
    modifier: Modifier = Modifier.size(16.dp),
) {
    Canvas(modifier = modifier) {
        val sx = size.width / 16f
        val sy = size.height / 16f
        val stroke = Stroke(
            width = 1.35f * minOf(sx, sy),
            cap = StrokeCap.Round,
            join = StrokeJoin.Round,
        )

        // Top ellipse: cx=8, cy=4, rx=5.25, ry=2.1
        drawOval(
            color = tint,
            topLeft = Offset((8f - 5.25f) * sx, (4f - 2.1f) * sy),
            size = Size(10.5f * sx, 4.2f * sy),
            style = stroke,
        )

        // Middle coin wall: M2.75 4 V8 C2.75 9.16 5.1 10.1 8 10.1 C10.9 10.1 13.25 9.16 13.25 8 V4
        val midPath = Path().apply {
            moveTo(2.75f * sx, 4f * sy)
            lineTo(2.75f * sx, 8f * sy)
            cubicTo(2.75f * sx, 9.16f * sy, 5.1f * sx, 10.1f * sy, 8f * sx, 10.1f * sy)
            cubicTo(10.9f * sx, 10.1f * sy, 13.25f * sx, 9.16f * sy, 13.25f * sx, 8f * sy)
            lineTo(13.25f * sx, 4f * sy)
        }
        drawPath(path = midPath, color = tint, style = stroke)

        // Bottom coin wall: M2.75 8 V12 C2.75 13.16 5.1 14.1 8 14.1 C10.9 14.1 13.25 13.16 13.25 12 V8
        val botPath = Path().apply {
            moveTo(2.75f * sx, 8f * sy)
            lineTo(2.75f * sx, 12f * sy)
            cubicTo(2.75f * sx, 13.16f * sy, 5.1f * sx, 14.1f * sy, 8f * sx, 14.1f * sy)
            cubicTo(10.9f * sx, 14.1f * sy, 13.25f * sx, 13.16f * sy, 13.25f * sx, 12f * sy)
            lineTo(13.25f * sx, 8f * sy)
        }
        drawPath(path = botPath, color = tint, style = stroke)
    }
}

/** 单轮回复额度消耗与上下文占用估算详情半屏弹窗（1:1 对齐 Web 端 `ReplyBillingDrawer`）。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ReplyBillingSheet(
    estimate: ReplyBillingEstimate,
    locale: AppLocale,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val isEn = locale == AppLocale.EN_US

    val periodLabel = when (estimate.period) {
        BillingPeriod.PEAK -> if (isEn) "Peak" else "高峰时段"
        BillingPeriod.OFF_PEAK -> if (isEn) "Off-peak" else "空闲时段"
    }
    val tierLabel = if (estimate.tier == BillingTier.PRO) "deepseek-v4-pro" else "deepseek-v4.1-flash"
    val currencyUnit = if (isEn) "CNY" else "元"
    val perMillionUnit = if (isEn) "CNY / 1M tokens" else "元 / 百万 tokens"

    val cardFill = if (palette.isDark) palette.cardBg else Color(0x07000000)
    val freeBadgeBg = if (palette.isDark) Color(0x2E34D399) else Color(0x2410B981)
    val freeBadgeText = if (palette.isDark) Color(0xFF34D399) else Color(0xFF059669)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
        shape = RoundedCornerShape(topStart = 22.dp, topEnd = 22.dp),
    ) {
        NuwaProvideFontScale {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = 20.dp)
                    .padding(bottom = 22.dp),
            ) {
                // Header row: icon + title + optional Free badge | total CNY amount
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        modifier = Modifier.weight(1f, fill = false),
                    ) {
                        CoinsOutlineIcon(
                            tint = palette.labelPrimary,
                            modifier = Modifier.size(16.dp),
                        )
                        Text(
                            text = if (isEn) "Reply Cost" else "本轮消耗额度",
                            fontSize = 15.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                        )
                        if (estimate.isFree) {
                            Box(
                                modifier = Modifier
                                    .clip(RoundedCornerShape(5.dp))
                                    .background(freeBadgeBg)
                                    .padding(horizontal = 6.dp, vertical = 2.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = if (isEn) "Free" else "免费",
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = freeBadgeText,
                                    lineHeight = 13.sp,
                                )
                            }
                        }
                    }

                    Text(
                        text = "${ReplyBilling.formatCny(estimate.totalCost)} $currencyUnit",
                        fontSize = 17.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                        style = TextStyle(fontFeatureSettings = "tnum"),
                    )
                }

                Spacer(modifier = Modifier.height(6.dp))

                Text(
                    text = if (isEn) {
                        "Estimated at $periodLabel rate · $tierLabel"
                    } else {
                        "按「$periodLabel」价格估算 · $tierLabel"
                    },
                    fontSize = 12.sp,
                    color = palette.labelTertiary,
                )

                Spacer(modifier = Modifier.height(16.dp))

                // 3-section breakdown card
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(cardFill)
                        .border(0.75.dp, palette.controlBorder, RoundedCornerShape(14.dp))
                        .padding(horizontal = 14.dp, vertical = 6.dp),
                ) {
                    BillingBreakdownSection(
                        title = if (isEn) "Input" else "输入",
                        subtitle = if (isEn) "Cache hit" else "缓存命中",
                        unitPrice = "${ReplyBilling.formatUnitPrice(estimate.rates.cacheHit)} $perMillionUnit",
                        tokenCount = "${ReplyBilling.formatTokenCount(estimate.cacheHitTokens)} tokens",
                        costText = "${ReplyBilling.formatCny(estimate.cacheHitCost)} $currencyUnit",
                        isEn = isEn,
                    )

                    HorizontalDivider(thickness = 0.75.dp, color = palette.rowDivider)

                    BillingBreakdownSection(
                        title = if (isEn) "Input" else "输入",
                        subtitle = if (isEn) "Cache miss" else "缓存未命中",
                        unitPrice = "${ReplyBilling.formatUnitPrice(estimate.rates.cacheMiss)} $perMillionUnit",
                        tokenCount = "${ReplyBilling.formatTokenCount(estimate.cacheMissTokens)} tokens",
                        costText = "${ReplyBilling.formatCny(estimate.cacheMissCost)} $currencyUnit",
                        isEn = isEn,
                    )

                    HorizontalDivider(thickness = 0.75.dp, color = palette.rowDivider)

                    BillingBreakdownSection(
                        title = if (isEn) "Output" else "输出",
                        subtitle = null,
                        unitPrice = "${ReplyBilling.formatUnitPrice(estimate.rates.output)} $perMillionUnit",
                        tokenCount = "${ReplyBilling.formatTokenCount(estimate.outputTokens)} tokens",
                        costText = "${ReplyBilling.formatCny(estimate.outputCost)} $currencyUnit",
                        isEn = isEn,
                    )
                }

                Spacer(modifier = Modifier.height(16.dp))

                // Context window footer with mini progress ring
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
                ) {
                    val trackColor = palette.controlBorder
                    val fillColor = palette.brand
                    val fraction = (estimate.contextPercent / 100f).coerceIn(0.02f, 1f)
                    Canvas(modifier = Modifier.size(14.dp)) {
                        val strokePx = 1.6.dp.toPx()
                        val inset = strokePx / 2f
                        val arcSize = Size(size.width - strokePx, size.height - strokePx)
                        drawArc(
                            color = trackColor,
                            startAngle = 0f,
                            sweepAngle = 360f,
                            useCenter = false,
                            topLeft = Offset(inset, inset),
                            size = arcSize,
                            style = Stroke(width = strokePx),
                        )
                        drawArc(
                            color = fillColor,
                            startAngle = -90f,
                            sweepAngle = 360f * fraction,
                            useCenter = false,
                            topLeft = Offset(inset, inset),
                            size = arcSize,
                            style = Stroke(width = strokePx, cap = StrokeCap.Round),
                        )
                    }
                    Text(
                        text = if (isEn) {
                            "Context used up to this turn: ${estimate.contextPercent}%"
                        } else {
                            "截止到本轮，上下文已占用 ${estimate.contextPercent}%"
                        },
                        fontSize = 12.sp,
                        color = palette.labelTertiary,
                    )
                }
            }
        }
    }
}

@Composable
private fun BillingBreakdownSection(
    title: String,
    subtitle: String?,
    unitPrice: String,
    tokenCount: String,
    costText: String,
    isEn: Boolean,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 12.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Column(
            modifier = Modifier.widthIn(min = 72.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                fontSize = 14.sp,
                fontWeight = FontWeight.SemiBold,
                color = palette.labelPrimary,
            )
            if (!subtitle.isNullOrEmpty()) {
                Text(
                    text = subtitle,
                    fontSize = 12.sp,
                    color = palette.labelTertiary,
                )
            }
        }

        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            BillingMetricRow(
                label = if (isEn) "Rate" else "单价",
                value = unitPrice,
            )
            BillingMetricRow(
                label = if (isEn) "Usage" else "用量",
                value = tokenCount,
            )
            BillingMetricRow(
                label = if (isEn) "Cost" else "金额",
                value = costText,
            )
        }
    }
}

@Composable
private fun BillingMetricRow(
    label: String,
    value: String,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = label,
            fontSize = 13.sp,
            color = palette.labelTertiary,
        )
        Text(
            text = value,
            fontSize = 13.sp,
            color = palette.labelPrimary,
            textAlign = TextAlign.End,
            style = TextStyle(fontFeatureSettings = "tnum"),
            modifier = Modifier.padding(start = 10.dp),
        )
    }
}
