import SwiftUI
import UIKit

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

// MARK: - Message Partial / Crop Text Selection Sheet

/// 打开消息裁剪复制弹窗的标识载体。
struct TextSelectionSheetItem: Identifiable {
    let id = UUID()
    let text: String
}

/// 按段裁剪拆分后的段落集合与语义分隔符。
struct SelectableTextBlocks: Equatable {
    let items: [String]
    let separator: String
}

/// 消息选区裁剪与段落组合的纯算法工具（UTF-16 代理对安全，与 Android/HarmonyOS/Web 端语义 1:1 对齐）。
enum MessageTextSelectionHelper {
    /// 按 UTF-16 `[location, location + length)` 安全截取子串，自动规整越界并在代理对边界处向外取整。
    static func extractRange(source: String, location: Int, length: Int) -> String {
        guard !source.isEmpty else { return "" }
        let ns = source as NSString
        let total = ns.length
        guard total > 0 else { return "" }
        var lo = max(0, min(location, total))
        var hi = max(lo, min(location + max(0, length), total))
        guard lo < hi else { return "" }
        if lo > 0 {
            let cur = ns.character(at: lo)
            let prev = ns.character(at: lo - 1)
            if (0xDC00...0xDFFF).contains(cur) && (0xD800...0xDBFF).contains(prev) {
                lo -= 1
            }
        }
        if hi < total {
            let cur = ns.character(at: hi)
            let prev = ns.character(at: hi - 1)
            if (0xDC00...0xDFFF).contains(cur) && (0xD800...0xDBFF).contains(prev) {
                hi += 1
            }
        }
        return ns.substring(with: NSRange(location: lo, length: hi - lo))
    }

    /// 按 `[start, end)` 安全截取子串（自动规整 `start > end` 反向坐标）。
    static func extractRange(source: String, start: Int, end: Int) -> String {
        let lo = min(start, end)
        let hi = max(start, end)
        return extractRange(source: source, location: lo, length: hi - lo)
    }

    /// 统计人类可读字数（按 Swift 扩展字素簇计数）。
    static func characterCount(_ text: String) -> Int {
        text.count
    }

    /// 将文本拆分为可点选的段落/行块（优先空行分段，单段多行时退化为按行拆分）。
    static func splitSelectableBlocks(_ source: String) -> SelectableTextBlocks {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return SelectableTextBlocks(items: [], separator: "\n\n")
        }
        let rawLines = normalized.components(separatedBy: "\n")
        var paragraphs: [String] = []
        var buffer: [String] = []
        for line in rawLines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !buffer.isEmpty {
                    let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !joined.isEmpty { paragraphs.append(joined) }
                    buffer.removeAll(keepingCapacity: true)
                }
            } else {
                buffer.append(line)
            }
        }
        if !buffer.isEmpty {
            let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { paragraphs.append(joined) }
        }
        if paragraphs.count >= 2 {
            return SelectableTextBlocks(items: paragraphs, separator: "\n\n")
        }
        let nonEmptyLines = rawLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if nonEmptyLines.count >= 2 {
            return SelectableTextBlocks(items: nonEmptyLines, separator: "\n")
        }
        return SelectableTextBlocks(items: [normalized], separator: "\n\n")
    }

    /// 按原文顺序拼接勾选段落索引，自动过滤越界下标。
    static func joinSelectedBlocks(_ blocks: SelectableTextBlocks, selectedIndices: Set<Int>) -> String {
        guard !blocks.items.isEmpty, !selectedIndices.isEmpty else { return "" }
        let ordered = selectedIndices
            .filter { $0 >= 0 && $0 < blocks.items.count }
            .sorted()
        return ordered.map { blocks.items[$0] }.joined(separator: blocks.separator)
    }
}

/// `16x16` 归一化视口文本取景框线框矢量图标（四端视觉 1:1 对齐）。
struct SelectTextOutlineIcon: View {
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

            var brackets = Path()
            // Top-left
            brackets.move(to: CGPoint(x: 2.25 * sx, y: 5.25 * sy))
            brackets.addLine(to: CGPoint(x: 2.25 * sx, y: 3.25 * sy))
            brackets.addQuadCurve(to: CGPoint(x: 3.25 * sx, y: 2.25 * sy), control: CGPoint(x: 2.25 * sx, y: 2.25 * sy))
            brackets.addLine(to: CGPoint(x: 5.25 * sx, y: 2.25 * sy))
            // Top-right
            brackets.move(to: CGPoint(x: 10.75 * sx, y: 2.25 * sy))
            brackets.addLine(to: CGPoint(x: 12.75 * sx, y: 2.25 * sy))
            brackets.addQuadCurve(to: CGPoint(x: 13.75 * sx, y: 3.25 * sy), control: CGPoint(x: 13.75 * sx, y: 2.25 * sy))
            brackets.addLine(to: CGPoint(x: 13.75 * sx, y: 5.25 * sy))
            // Bottom-left
            brackets.move(to: CGPoint(x: 2.25 * sx, y: 10.75 * sy))
            brackets.addLine(to: CGPoint(x: 2.25 * sx, y: 12.75 * sy))
            brackets.addQuadCurve(to: CGPoint(x: 3.25 * sx, y: 13.75 * sy), control: CGPoint(x: 2.25 * sx, y: 13.75 * sy))
            brackets.addLine(to: CGPoint(x: 5.25 * sx, y: 13.75 * sy))
            // Bottom-right
            brackets.move(to: CGPoint(x: 10.75 * sx, y: 13.75 * sy))
            brackets.addLine(to: CGPoint(x: 12.75 * sx, y: 13.75 * sy))
            brackets.addQuadCurve(to: CGPoint(x: 13.75 * sx, y: 12.75 * sy), control: CGPoint(x: 13.75 * sx, y: 13.75 * sy))
            brackets.addLine(to: CGPoint(x: 13.75 * sx, y: 10.75 * sy))
            context.stroke(brackets, with: .color(tint), style: strokeStyle)

            var lines = Path()
            lines.move(to: CGPoint(x: 5.0 * sx, y: 5.75 * sy))
            lines.addLine(to: CGPoint(x: 11.0 * sx, y: 5.75 * sy))
            lines.move(to: CGPoint(x: 5.0 * sx, y: 8.0 * sy))
            lines.addLine(to: CGPoint(x: 11.0 * sx, y: 8.0 * sy))
            lines.move(to: CGPoint(x: 5.0 * sx, y: 10.25 * sy))
            lines.addLine(to: CGPoint(x: 8.75 * sx, y: 10.25 * sy))
            context.stroke(lines, with: .color(tint), style: strokeStyle)
        }
        .frame(width: size, height: size)
    }
}

/// 包装只读可选 `UITextView` 的桥接视图：支持 iOS 原生拖动水滴手柄、放大镜与全选/清空编程控制，不弹软键盘。
private struct SelectableMessageTextView: UIViewRepresentable {
    let text: String
    let fontSize: Double
    let isDark: Bool
    @Binding var selectedRange: NSRange
    let selectAllToken: Int
    let clearSelectionToken: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .clear
        tv.dataDetectorTypes = []
        tv.showsVerticalScrollIndicator = true
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainerInset = UIEdgeInsets(top: 14, left: 16, bottom: 24, right: 16)
        tv.delegate = context.coordinator
        applyStyledText(to: tv, coordinator: context.coordinator)
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastText != text ||
            abs(context.coordinator.lastFontSize - fontSize) > 0.1 ||
            context.coordinator.lastIsDark != isDark {
            let saved = uiView.selectedRange
            applyStyledText(to: uiView, coordinator: context.coordinator)
            let maxLen = (uiView.text as NSString).length
            if saved.location + saved.length <= maxLen {
                uiView.selectedRange = saved
            }
        }
        if context.coordinator.lastSelectAllToken != selectAllToken {
            context.coordinator.lastSelectAllToken = selectAllToken
            let fullLen = (uiView.text as NSString).length
            uiView.becomeFirstResponder()
            uiView.selectedRange = NSRange(location: 0, length: fullLen)
        }
        if context.coordinator.lastClearSelectionToken != clearSelectionToken {
            context.coordinator.lastClearSelectionToken = clearSelectionToken
            uiView.selectedRange = NSRange(location: 0, length: 0)
            uiView.resignFirstResponder()
        }
    }

    private func applyStyledText(to tv: UITextView, coordinator: Coordinator) {
        coordinator.lastText = text
        coordinator.lastFontSize = fontSize
        coordinator.lastIsDark = isDark
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 6
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: CGFloat(max(13.0, fontSize))),
            .foregroundColor: isDark
                ? UIColor(red: 245 / 255, green: 246 / 255, blue: 248 / 255, alpha: 1)
                : UIColor(red: 15 / 255, green: 17 / 255, blue: 21 / 255, alpha: 1),
            .paragraphStyle: paragraph
        ]
        tv.attributedText = NSAttributedString(string: text, attributes: attrs)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SelectableMessageTextView
        var lastText: String = ""
        var lastFontSize: Double = 0
        var lastIsDark: Bool = false
        var lastSelectAllToken: Int = 0
        var lastClearSelectionToken: Int = 0

        init(parent: SelectableMessageTextView) {
            self.parent = parent
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let range = textView.selectedRange
            if parent.selectedRange != range {
                DispatchQueue.main.async {
                    self.parent.selectedRange = range
                }
            }
        }
    }
}

/// 消息裁剪复制模态 Sheet（支持「自由选择」原生拖动手柄与「按段选取」一键点选合并，兼容 iOS 15–26）。
struct MessageTextSelectionSheetView: View {
    let text: String
    let fontSize: Double
    let locale: AppLocale
    let onCopied: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    private enum SelectionTab {
        case free
        case paragraphs
    }

    @State private var activeTab: SelectionTab = .free
    @State private var selectedRange: NSRange = NSRange(location: 0, length: 0)
    @State private var selectAllToken: Int = 0
    @State private var clearSelectionToken: Int = 0
    @State private var selectedBlockIndices: Set<Int> = []

    private var isEn: Bool { locale == .enUS }
    private var blocks: SelectableTextBlocks { MessageTextSelectionHelper.splitSelectableBlocks(text) }
    private var supportsParagraphs: Bool { blocks.items.count >= 2 }

    private var sheetBg: Color {
        colorScheme == .dark
            ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255)
            : Color(red: 245 / 255, green: 246 / 255, blue: 248 / 255)
    }

    private var cardBg: Color {
        colorScheme == .dark
            ? Color(red: 30 / 255, green: 31 / 255, blue: 35 / 255)
            : Color.white
    }

    private var selectedFreeText: String {
        MessageTextSelectionHelper.extractRange(
            source: text,
            location: selectedRange.location,
            length: selectedRange.length
        )
    }

    private var selectedBlockText: String {
        MessageTextSelectionHelper.joinSelectedBlocks(blocks, selectedIndices: selectedBlockIndices)
    }

    private var activeSelectedText: String {
        activeTab == .free ? selectedFreeText : selectedBlockText
    }

    private var selectedCharCount: Int {
        MessageTextSelectionHelper.characterCount(activeSelectedText)
    }

    private var isAllFreeSelected: Bool {
        activeTab == .free && !text.isEmpty && selectedRange.length >= (text as NSString).length
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                SelectTextOutlineIcon(tint: Color.nuwaLabelPrimary, size: 18)
                Text(L10n.t("selectText", locale: locale))
                    .font(NuwaFont.sized(16, weight: .semibold, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .frame(width: 30, height: 30)
                        .background(Color.nuwaControlFill, in: Circle())
                }
                .buttonStyle(NuwaTactileButtonStyle())
                .accessibilityLabel(L10n.t("close", locale: locale))
            }

            if supportsParagraphs {
                HStack(spacing: 4) {
                    modeTabButton(title: L10n.t("selectTextFree", locale: locale), tab: .free)
                    modeTabButton(title: L10n.t("selectTextParagraphs", locale: locale), tab: .paragraphs)
                }
                .padding(3)
                .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Text(statusHintText)
                .font(NuwaFont.sized(12.5, scale: fontScale))
                .foregroundStyle(selectedCharCount > 0 ? Color.nuwaBrandText : Color.nuwaLabelTertiary)
                .lineLimit(2)

            Group {
                if activeTab == .free || !supportsParagraphs {
                    SelectableMessageTextView(
                        text: text,
                        fontSize: fontSize,
                        isDark: colorScheme == .dark,
                        selectedRange: $selectedRange,
                        selectAllToken: selectAllToken,
                        clearSelectionToken: clearSelectionToken
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(blocks.items.enumerated()), id: \.offset) { idx, paragraph in
                                paragraphCard(index: idx, paragraph: paragraph)
                            }
                        }
                        .padding(12)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
            )

            HStack(spacing: 10) {
                Button {
                    handleSecondaryAction()
                } label: {
                    Text(secondaryButtonTitle)
                        .font(NuwaFont.sized(14.5, weight: .medium, scale: fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color.nuwaControlFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75))
                }
                .buttonStyle(NuwaTactileButtonStyle())

                Button {
                    let payload = activeSelectedText.isEmpty ? text : activeSelectedText
                    UIPasteboard.general.string = payload
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onCopied()
                    dismiss()
                } label: {
                    Text(primaryButtonTitle)
                        .font(NuwaFont.sized(14.5, weight: .semibold, scale: fontScale))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color.nuwaBrand, in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle())
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(sheetBg.ignoresSafeArea())
        .modifier(MessageTextSelectionDetentModifier())
    }

    private var statusHintText: String {
        if activeTab == .free {
            if selectedCharCount > 0 {
                return isEn ? "\(selectedCharCount) chars selected" : "已选 \(selectedCharCount) 字"
            }
            return L10n.t("selectTextHintFree", locale: locale)
        } else {
            if !selectedBlockIndices.isEmpty {
                return isEn
                    ? "\(selectedBlockIndices.count) selected · \(selectedCharCount) chars"
                    : "已选 \(selectedBlockIndices.count) 段 · \(selectedCharCount) 字"
            }
            return L10n.t("selectTextHintParagraphs", locale: locale)
        }
    }

    private var secondaryButtonTitle: String {
        let shouldClear = activeTab == .free ? isAllFreeSelected : !selectedBlockIndices.isEmpty
        return L10n.t(shouldClear ? "selectTextClear" : "selectTextAll", locale: locale)
    }

    private var primaryButtonTitle: String {
        guard !activeSelectedText.isEmpty else {
            return L10n.t("selectTextCopyAll", locale: locale)
        }
        let base = L10n.t("selectTextCopySelected", locale: locale)
        return isEn ? "\(base) (\(selectedCharCount))" : "\(base)（\(selectedCharCount) 字）"
    }

    private func handleSecondaryAction() {
        if activeTab == .free {
            if isAllFreeSelected {
                clearSelectionToken &+= 1
                selectedRange = NSRange(location: 0, length: 0)
            } else {
                selectAllToken &+= 1
            }
        } else {
            if selectedBlockIndices.isEmpty {
                selectedBlockIndices = Set(blocks.items.indices)
            } else {
                selectedBlockIndices.removeAll()
            }
        }
    }

    private func modeTabButton(title: String, tab: SelectionTab) -> some View {
        let selected = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            Text(title)
                .font(NuwaFont.sized(13.5, weight: selected ? .semibold : .medium, scale: fontScale))
                .foregroundStyle(selected ? Color.nuwaLabelPrimary : Color.nuwaLabelSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(
                    selected ? cardBg : Color.clear,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(selected ? Color.nuwaControlBorder : Color.clear, lineWidth: 0.6)
                )
        }
        .buttonStyle(.plain)
    }

    private func paragraphCard(index: Int, paragraph: String) -> some View {
        let selected = selectedBlockIndices.contains(index)
        let selectedFill = Color.nuwaBrand.opacity(colorScheme == .dark ? 0.18 : 0.08)
        let selectedStroke = Color.nuwaBrand.opacity(colorScheme == .dark ? 0.55 : 0.45)
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            if selected {
                selectedBlockIndices.remove(index)
            } else {
                selectedBlockIndices.insert(index)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    Circle()
                        .fill(selected ? Color.nuwaBrand : Color.clear)
                        .frame(width: 18, height: 18)
                    Circle()
                        .strokeBorder(
                            selected ? Color.nuwaBrand : Color.nuwaLabelTertiary.opacity(0.55),
                            lineWidth: 1.25
                        )
                        .frame(width: 18, height: 18)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.white)
                    }
                }
                .padding(.top, 3)

                Text(paragraph)
                    .font(NuwaFont.sized(14.5, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                selected ? selectedFill : sheetBg,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? selectedStroke : Color.nuwaControlBorder, lineWidth: selected ? 1 : 0.6)
            )
        }
        .buttonStyle(.plain)
    }
}

/// 为 iOS 16+ 自由选择弹窗启用全屏高度停靠档位，避免下滑拖拽手柄与半屏拖拽关闭手势冲突；iOS 15 保持标准模态卡片。
private struct MessageTextSelectionDetentModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
        } else {
            content
        }
    }
}
