import SwiftUI

/// 模块职责：渲染单轮助手回复的 Token 计费明细半屏抽屉（`ReplyBillingSheetView`）以及三层叠放硬币线框矢量图标（`CoinsOutlineIcon`）。
/// 调用链与依赖：由 `ChatTimeline` / `ChatView` 在点击助手消息底部硬币账单入口时以 Sheet 呈现；消费 `ReplyBilling` 产出的 `ReplyBillingEstimate` 模型与格式化工具方法。
/// 核心约束：
/// 1. 视觉与口径对齐：严格按输入缓存命中、输入缓存未命中、输出三段展示单价（元 / 百万 tokens）、用量与金额，并在底部用环形进度指示截至本轮的上下文窗口占用百分比。
/// 2. 系统版本兼容：通过 `ReplyBillingSheetDetentModifier` 在 iOS 16+ 启用 `380pt` / `.medium` 半屏高度档位，iOS 15 自动降级为标准模态卡片。

/// `16x16` 归一化视口的三层叠放硬币柱线框矢量图标（复刻 Web 端 `IconCoinsOutline16` 与 Android 端 `CoinsOutlineIcon`）。
struct CoinsOutlineIcon: View {
    let tint: Color
    var size: CGFloat = 16

    var body: some View {
        Canvas { context, canvasSize in
            let sx = canvasSize.width / 16.0
            let sy = canvasSize.height / 16.0
            let strokeStyle = StrokeStyle(
                lineWidth: 1.35 * min(sx, sy),
                lineCap: .round,
                lineJoin: .round
            )

            // Top ellipse: cx=8, cy=4, rx=5.25, ry=2.1
            let topRect = CGRect(
                x: (8.0 - 5.25) * sx,
                y: (4.0 - 2.1) * sy,
                width: 10.5 * sx,
                height: 4.2 * sy
            )
            context.stroke(Path(ellipseIn: topRect), with: .color(tint), style: strokeStyle)

            // Middle coin wall: M2.75 4 V8 C2.75 9.16 5.1 10.1 8 10.1 C10.9 10.1 13.25 9.16 13.25 8 V4
            var midPath = Path()
            midPath.move(to: CGPoint(x: 2.75 * sx, y: 4.0 * sy))
            midPath.addLine(to: CGPoint(x: 2.75 * sx, y: 8.0 * sy))
            midPath.addCurve(
                to: CGPoint(x: 8.0 * sx, y: 10.1 * sy),
                control1: CGPoint(x: 2.75 * sx, y: 9.16 * sy),
                control2: CGPoint(x: 5.1 * sx, y: 10.1 * sy)
            )
            midPath.addCurve(
                to: CGPoint(x: 13.25 * sx, y: 8.0 * sy),
                control1: CGPoint(x: 10.9 * sx, y: 10.1 * sy),
                control2: CGPoint(x: 13.25 * sx, y: 9.16 * sy)
            )
            midPath.addLine(to: CGPoint(x: 13.25 * sx, y: 4.0 * sy))
            context.stroke(midPath, with: .color(tint), style: strokeStyle)

            // Bottom coin wall: M2.75 8 V12 C2.75 13.16 5.1 14.1 8 14.1 C10.9 14.1 13.25 13.16 13.25 12 V8
            var botPath = Path()
            botPath.move(to: CGPoint(x: 2.75 * sx, y: 8.0 * sy))
            botPath.addLine(to: CGPoint(x: 2.75 * sx, y: 12.0 * sy))
            botPath.addCurve(
                to: CGPoint(x: 8.0 * sx, y: 14.1 * sy),
                control1: CGPoint(x: 2.75 * sx, y: 13.16 * sy),
                control2: CGPoint(x: 5.1 * sx, y: 14.1 * sy)
            )
            botPath.addCurve(
                to: CGPoint(x: 13.25 * sx, y: 12.0 * sy),
                control1: CGPoint(x: 10.9 * sx, y: 14.1 * sy),
                control2: CGPoint(x: 13.25 * sx, y: 13.16 * sy)
            )
            botPath.addLine(to: CGPoint(x: 13.25 * sx, y: 8.0 * sy))
            context.stroke(botPath, with: .color(tint), style: strokeStyle)
        }
        .frame(width: size, height: size)
    }
}

/// 单轮助手回复消耗额度明细半屏 Sheet，展示免费标签、峰谷时段档位、三段输入/输出费用拆解及上下文占用率。
struct ReplyBillingSheetView: View {
    let estimate: ReplyBillingEstimate
    let locale: AppLocale

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    private var isEn: Bool { locale == .enUS }

    private var rowDividerColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05)
    }

    private var sheetBg: Color {
        colorScheme == .dark
            ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255)
            : Color(red: 245 / 255, green: 246 / 255, blue: 248 / 255)
    }

    private var cardFill: Color {
        colorScheme == .dark
            ? Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255)
            : Color.black.opacity(0.028)
    }

    private var freeBadgeBg: Color {
        colorScheme == .dark
            ? Color(red: 52 / 255, green: 211 / 255, blue: 153 / 255).opacity(0.18)
            : Color(red: 16 / 255, green: 185 / 255, blue: 129 / 255).opacity(0.14)
    }

    private var freeBadgeText: Color {
        colorScheme == .dark
            ? Color(red: 52 / 255, green: 211 / 255, blue: 153 / 255)
            : Color(red: 5 / 255, green: 150 / 255, blue: 105 / 255)
    }

    var body: some View {
        let periodLabel: String = {
            switch estimate.period {
            case .peak: return isEn ? "Peak" : "高峰时段"
            case .offPeak: return isEn ? "Off-peak" : "空闲时段"
            }
        }()
        let tierLabel = estimate.tier == .pro ? "deepseek-v4-pro" : "deepseek-v4.1-flash"
        let currencyUnit = isEn ? "CNY" : "元"
        let perMillionUnit = isEn ? "CNY / 1M tokens" : "元 / 百万 tokens"

        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                // Header row: icon + title + optional Free badge | total CNY amount
                HStack(alignment: .center, spacing: 8) {
                    HStack(spacing: 6) {
                        CoinsOutlineIcon(tint: Color.nuwaLabelPrimary, size: 16)
                        Text(isEn ? "Reply Cost" : "本轮消耗额度")
                            .font(NuwaFont.sized(15, weight: .semibold, scale: fontScale))
                            .foregroundStyle(Color.nuwaLabelPrimary)
                        if estimate.isFree {
                            Text(isEn ? "Free" : "免费")
                                .font(NuwaFont.sized(11, weight: .semibold, scale: fontScale))
                                .foregroundStyle(freeBadgeText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(freeBadgeBg, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }

                    Spacer(minLength: 8)

                    Text("\(ReplyBilling.formatCny(estimate.totalCost)) \(currencyUnit)")
                        .font(NuwaFont.sized(17, weight: .semibold, scale: fontScale).monospacedDigit())
                        .foregroundStyle(Color.nuwaLabelPrimary)
                }

                Text(
                    isEn
                        ? "Estimated at \(periodLabel) rate · \(tierLabel)"
                        : "按「\(periodLabel)」价格估算 · \(tierLabel)"
                )
                .font(NuwaFont.sized(12, scale: fontScale))
                .foregroundStyle(Color.nuwaLabelTertiary)
                .padding(.top, 6)

                // 3-section breakdown card
                VStack(spacing: 0) {
                    breakdownSection(
                        title: isEn ? "Input" : "输入",
                        subtitle: isEn ? "Cache hit" : "缓存命中",
                        unitPrice: "\(ReplyBilling.formatUnitPrice(estimate.rates.cacheHit)) \(perMillionUnit)",
                        tokenCount: "\(ReplyBilling.formatTokenCount(estimate.cacheHitTokens)) tokens",
                        costText: "\(ReplyBilling.formatCny(estimate.cacheHitCost)) \(currencyUnit)"
                    )

                    Rectangle()
                        .fill(rowDividerColor)
                        .frame(height: 0.75)

                    breakdownSection(
                        title: isEn ? "Input" : "输入",
                        subtitle: isEn ? "Cache miss" : "缓存未命中",
                        unitPrice: "\(ReplyBilling.formatUnitPrice(estimate.rates.cacheMiss)) \(perMillionUnit)",
                        tokenCount: "\(ReplyBilling.formatTokenCount(estimate.cacheMissTokens)) tokens",
                        costText: "\(ReplyBilling.formatCny(estimate.cacheMissCost)) \(currencyUnit)"
                    )

                    Rectangle()
                        .fill(rowDividerColor)
                        .frame(height: 0.75)

                    breakdownSection(
                        title: isEn ? "Output" : "输出",
                        subtitle: nil,
                        unitPrice: "\(ReplyBilling.formatUnitPrice(estimate.rates.output)) \(perMillionUnit)",
                        tokenCount: "\(ReplyBilling.formatTokenCount(estimate.outputTokens)) tokens",
                        costText: "\(ReplyBilling.formatCny(estimate.outputCost)) \(currencyUnit)"
                    )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
                )
                .padding(.top, 16)

                // Context window footer with mini progress ring
                HStack(spacing: 6) {
                    let fraction = max(0.02, min(1.0, Double(estimate.contextPercent) / 100.0))
                    ZStack {
                        Circle()
                            .stroke(Color.nuwaControlBorder, lineWidth: 1.6)
                        Circle()
                            .trim(from: 0, to: CGFloat(fraction))
                            .stroke(Color.nuwaBrand, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 14, height: 14)

                    Text(
                        isEn
                            ? "Context used up to this turn: \(estimate.contextPercent)%"
                            : "截止到本轮，上下文已占用 \(estimate.contextPercent)%"
                    )
                    .font(NuwaFont.sized(12, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 16)
            }
            .padding(.horizontal, 20)
            .padding(.top, 22)
            .padding(.bottom, 24)
        }
        .background(sheetBg.ignoresSafeArea())
        .modifier(ReplyBillingSheetDetentModifier())
    }

    /// 渲染单段计费拆解行组（左侧分类主副标题 + 右侧单价/用量/金额三行指标）。
    private func breakdownSection(
        title: String,
        subtitle: String?,
        unitPrice: String,
        tokenCount: String,
        costText: String
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(NuwaFont.sized(14, weight: .semibold, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(NuwaFont.sized(12, scale: fontScale))
                        .foregroundStyle(Color.nuwaLabelTertiary)
                }
            }
            .frame(minWidth: 72, alignment: .leading)

            VStack(spacing: 6) {
                metricRow(label: isEn ? "Rate" : "单价", value: unitPrice)
                metricRow(label: isEn ? "Usage" : "用量", value: tokenCount)
                metricRow(label: isEn ? "Cost" : "金额", value: costText)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 12)
    }

    /// 渲染等宽数字对齐的右对齐指标键值行。
    private func metricRow(label: String, value: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(NuwaFont.sized(13, scale: fontScale))
                .foregroundStyle(Color.nuwaLabelTertiary)
            Spacer(minLength: 4)
            Text(value)
                .font(NuwaFont.sized(13, scale: fontScale).monospacedDigit())
                .foregroundStyle(Color.nuwaLabelPrimary)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// 为 iOS 16+ 半屏账单面板附加固定 `380pt` 与 `.medium` 停靠档位及顶部拖拽指示条的兼容修饰器。
private struct ReplyBillingSheetDetentModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .presentationDetents([.height(380), .medium])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}
