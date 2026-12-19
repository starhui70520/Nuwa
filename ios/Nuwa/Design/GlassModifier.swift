/// 模块职责：定义 Nuwa iOS 全局视觉设计令牌（颜色、动态字号比例、弹性触感按钮、iOS 26 Liquid Glass 与 iOS 15-25 毛玻璃/流畅层降级修饰器）。
/// 调用链与依赖：由 `NuwaApp` 注入 `nuwaFontScale` 与 `nuwaVisualTier` 环境值，供全局聊天页、侧边栏、弹窗及控件调用；依赖 `ChatMemoryBudget.isConstrainedDevice` 决定默认视觉档位。
/// 核心约束与不变量：所有玻璃背景与渐隐遮罩必须保持 `.allowsHitTesting(false)`，防止 iOS 15 下吞噬子控件点击事件；`.smooth` 档位严格禁用离屏模糊（offscreen backdrop blur）以保障 4GB 内存设备帧率。

import SwiftUI
import UIKit

/// Nuwa 全局语义化动态颜色扩展，严格对齐 Web/Android 端 `theme.css` 明暗色板。
extension Color {
    /// 品牌主色（暗黑模式对应 `--dsw-static-blue-450`，浅色模式对应 `--dsw-static-blue-500`）。
    static let nuwaBrand = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 86 / 255, green: 134 / 255, blue: 254 / 255, alpha: 1)   // --dsw-static-blue-450
            : UIColor(red: 57 / 255, green: 100 / 255, blue: 254 / 255, alpha: 1)   // --dsw-static-blue-500
    })

    /// 品牌强调文本色（暗黑模式下提亮以提高对比度）。
    static let nuwaBrandText = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 103 / 255, green: 158 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-400
            : UIColor(red: 57 / 255, green: 100 / 255, blue: 254 / 255, alpha: 1)   // --dsw-static-blue-500
    })

    /// 页面底层基础背景色。
    static let nuwaBgBase = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 21 / 255, green: 21 / 255, blue: 23 / 255, alpha: 1)     // --dsw-static-neutral-bluish-950
            : UIColor(red: 255 / 255, green: 255 / 255, blue: 255 / 255, alpha: 1)  // --dsw-static-neutral-bluish-00
    })

    /// 聊天主画布背景色（暗黑模式下略高于曜石黑侧边栏以区分层级）。
    static let nuwaChatBackground = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 23 / 255, green: 23 / 255, blue: 26 / 255, alpha: 1)     // slightly elevated card surface over obsidian sidebar
            : .white
    })

    /// 侧边栏抽屉填充底色（对齐 Android 0.1.31 曜石黑与浅灰蓝侧栏）。
    static let nuwaSidebarFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 15 / 255, green: 15 / 255, blue: 17 / 255, alpha: 1)     // deep obsidian matching Android 0.1.31 dark drawer
            : UIColor(red: 248 / 255, green: 249 / 255, blue: 251 / 255, alpha: 1)  // --dsw-static-neutral-bluish-50
    })

    /// 侧边栏当前选中会话胶囊高亮背景色。
    static let nuwaSidebarActive = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 40 / 255, green: 49 / 255, blue: 68 / 255, alpha: 1)     // --dsw-static-blue-900 active navy pill
            : UIColor(red: 228 / 255, green: 237 / 255, blue: 253 / 255, alpha: 1)  // --dsw-static-blue-100
    })

    /// 侧边栏搜索输入框底色。
    static let nuwaSidebarSearchFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor.white
    })

    /// 抽屉内浮层卡片底色。
    static let nuwaDrawerCardFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 36 / 255, green: 37 / 255, blue: 40 / 255, alpha: 1)
            : UIColor(red: 255 / 255, green: 255 / 255, blue: 255 / 255, alpha: 1)
    })

    /// 用户消息气泡填充色。
    static let nuwaBubbleFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 44 / 255, green: 44 / 255, blue: 46 / 255, alpha: 1)     // --dsw-static-neutral-bluish-850
            : UIColor(red: 237 / 255, green: 243 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-50
    })

    /// 一级正文文本颜色。
    static let nuwaLabelPrimary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 249 / 255, green: 250 / 255, blue: 251 / 255, alpha: 1)  // --dsw-static-neutral-bluish-50
            : UIColor(red: 15 / 255, green: 17 / 255, blue: 21 / 255, alpha: 1)     // --dsw-static-neutral-bluish-1000
    })

    /// 二级辅助文本颜色。
    static let nuwaLabelSecondary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 207 / 255, green: 211 / 255, blue: 214 / 255, alpha: 1)
            : UIColor(red: 97 / 255, green: 102 / 255, blue: 107 / 255, alpha: 1)
    })

    /// 三级弱化提示与占位符文本颜色。
    static let nuwaLabelTertiary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 173 / 255, green: 178 / 255, blue: 184 / 255, alpha: 1)
            : UIColor(red: 129 / 255, green: 133 / 255, blue: 140 / 255, alpha: 1)
    })

    /// 开关/胶囊按钮激活态填充色。
    static let nuwaToggleActiveFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 40 / 255, green: 49 / 255, blue: 66 / 255, alpha: 1)     // --dsw-static-blue-900
            : UIColor(red: 237 / 255, green: 243 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-50
    })

    /// 开关/胶囊按钮激活态描边色。
    static let nuwaToggleActiveBorder = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 72 / 255, green: 104 / 255, blue: 178 / 255, alpha: 1)   // --dsw-static-blue-600
            : UIColor(red: 183 / 255, green: 200 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-300
    })

    /// 默认次级控件填充色。
    static let nuwaControlFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(red: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 0.05)
    })

    /// 默认次级控件描边色。
    static let nuwaControlBorder = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.12)
            : UIColor(red: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 0.09)
    })

    /// Markdown 围栏代码块主体底色。
    static let nuwaCodeBlockFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 28 / 255, green: 29 / 255, blue: 34 / 255, alpha: 1)
            : UIColor(red: 245 / 255, green: 247 / 255, blue: 250 / 255, alpha: 1)
    })

    /// Markdown 代码块顶部语言栏底色。
    static let nuwaCodeBannerFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 37 / 255, green: 39 / 255, blue: 46 / 255, alpha: 1)
            : UIColor(red: 235 / 255, green: 240 / 255, blue: 247 / 255, alpha: 1)
    })

    /// Markdown 行内代码标签底色。
    static let nuwaInlineCodeFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 43 / 255, green: 45 / 255, blue: 53 / 255, alpha: 1)
            : UIColor(red: 234 / 255, green: 239 / 255, blue: 246 / 255, alpha: 1)
    })
}

/// SwiftUI 环境键：承载全局字体缩放比例（默认 1.0）。
private struct NuwaFontScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

/// SwiftUI 环境键：承载全局视觉渲染档位（低内存设备默认 `.smooth`，高配设备默认 `.visual`）。
private struct NuwaVisualTierKey: EnvironmentKey {
    static let defaultValue: NuwaVisualTier = ChatMemoryBudget.isConstrainedDevice ? .smooth : .visual
}

extension EnvironmentValues {
    /// 全局排版字号缩放比例（`settings.chatFontSize / 16.0`），对齐 Android 端根 `rem` 比例体系。
    var nuwaFontScale: CGFloat {
        get { self[NuwaFontScaleKey.self] }
        set { self[NuwaFontScaleKey.self] = newValue }
    }

    /// 当前解析后的视觉与动效档位（自动模式下 ≤4GB 或低电量回退 `.smooth`，≥6GB 使用 `.visual`）。
    var nuwaVisualTier: NuwaVisualTier {
        get { self[NuwaVisualTierKey.self] }
        set { self[NuwaVisualTierKey.self] = newValue }
    }
}

/// 统一全局字体梯度工厂，按 `nuwaFontScale` 等比缩放所有排版语义字号（对齐 Android 0.1.31 `rem` 比例）。
enum NuwaFont {
    /// 将字号缩放比例钳制在 `[0.75, 1.5]` 安全区间内，防止极端比例破坏布局。
    static func clampedScale(_ scale: CGFloat) -> CGFloat {
        min(1.5, max(0.75, scale))
    }

    /// 按基准字号、字重、字体设计与缩放系数构造系统字体。
    static func sized(
        _ base: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        scale: CGFloat = 1.0
    ) -> Font {
        .system(size: base * clampedScale(scale), weight: weight, design: design)
    }

    static func navTitle(_ scale: CGFloat = 1.0) -> Font { .system(size: 17 * clampedScale(scale), weight: .semibold) }
    static func body(_ scale: CGFloat = 1.0) -> Font { .system(size: 16 * clampedScale(scale), weight: .regular) }
    static func bodyMedium(_ scale: CGFloat = 1.0) -> Font { .system(size: 16 * clampedScale(scale), weight: .medium) }
    static func rowTitle(_ scale: CGFloat = 1.0) -> Font { .system(size: 16 * clampedScale(scale), weight: .regular) }
    static func rowTitleMedium(_ scale: CGFloat = 1.0) -> Font { .system(size: 16 * clampedScale(scale), weight: .medium) }
    static func control(_ scale: CGFloat = 1.0) -> Font { .system(size: 15 * clampedScale(scale), weight: .regular) }
    static func controlMedium(_ scale: CGFloat = 1.0) -> Font { .system(size: 15 * clampedScale(scale), weight: .medium) }
    static func pill(_ scale: CGFloat = 1.0) -> Font { .system(size: 14 * clampedScale(scale), weight: .medium) }
    static func sublabel(_ scale: CGFloat = 1.0) -> Font { .system(size: 14 * clampedScale(scale), weight: .regular) }
    static func sectionHeader(_ scale: CGFloat = 1.0) -> Font { .system(size: 13 * clampedScale(scale), weight: .medium) }
    static func caption(_ scale: CGFloat = 1.0) -> Font { .system(size: 13 * clampedScale(scale), weight: .regular) }
    static func captionMedium(_ scale: CGFloat = 1.0) -> Font { .system(size: 13 * clampedScale(scale), weight: .medium) }
    static func badge(_ scale: CGFloat = 1.0) -> Font { .system(size: 12 * clampedScale(scale), weight: .medium) }
}

/// 零延迟弹性按压反馈按钮样式：在 `ScrollView` / `UICollectionView` 内的亚 50ms 快速点按场景下仍能可靠呈现下压与回弹物理动效。
/// 仅使用值类型 `@State` 追踪按压代数，滚动期间无 `ObservableObject` / Combine 堆分配开销。
struct NuwaTactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.90
    var pressedOpacity: Double = 0.80
    var showHighlightFill: Bool = false
    var highlightCornerRadius: CGFloat = 12

    func makeBody(configuration: Configuration) -> some View {
        TactileButtonBody(
            configuration: configuration,
            pressedScale: pressedScale,
            pressedOpacity: pressedOpacity,
            showHighlightFill: showHighlightFill,
            highlightCornerRadius: highlightCornerRadius
        )
    }

    private struct TactileButtonBody: View {
        let configuration: Configuration
        let pressedScale: CGFloat
        let pressedOpacity: Double
        let showHighlightFill: Bool
        let highlightCornerRadius: CGFloat

        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var visualPressed = false
        @State private var pressBeganAt: CFTimeInterval = 0
        @State private var releaseGeneration: UInt64 = 0

        private var isRow: Bool { pressedScale >= 0.975 }

        private var effectiveScale: CGFloat {
            isRow ? pressedScale : min(pressedScale, 0.90)
        }

        /// 处理按压态切换：按下时立即触发弹簧缩放，抬起时保证至少完成最小下压驻留时间后再执行回弹，并用 `releaseGeneration` 防止快速连点竞态。
        private func handlePressedChange(_ isPressed: Bool) {
            if isPressed {
                releaseGeneration &+= 1
                pressBeganAt = CACurrentMediaTime()
                if !visualPressed {
                    var tx = Transaction(
                        animation: reduceMotion
                            ? nil
                            : .spring(response: 0.16, dampingFraction: isRow ? 0.78 : 0.68, blendDuration: 0)
                    )
                    tx.disablesAnimations = false
                    withTransaction(tx) {
                        visualPressed = true
                    }
                }
            } else {
                let gen = releaseGeneration
                let began = pressBeganAt
                let elapsed = began > 0 ? (CACurrentMediaTime() - began) : 0
                let remaining = max(0.085, 0.105 - elapsed)
                let noMotion = reduceMotion
                let rowStyle = isRow
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining) {
                    guard releaseGeneration == gen else { return }
                    var tx = Transaction(
                        animation: noMotion
                            ? nil
                            : .spring(
                                response: rowStyle ? 0.28 : 0.34,
                                dampingFraction: rowStyle ? 0.70 : 0.50,
                                blendDuration: 0
                            )
                    )
                    tx.disablesAnimations = false
                    withTransaction(tx) {
                        visualPressed = false
                    }
                }
            }
        }

        var body: some View {
            configuration.label
                .background {
                    if showHighlightFill && visualPressed {
                        RoundedRectangle(cornerRadius: highlightCornerRadius, style: .continuous)
                            .fill(Color.primary.opacity(0.065))
                            .allowsHitTesting(false)
                    }
                }
                .scaleEffect(visualPressed && !reduceMotion ? effectiveScale : 1.0)
                .opacity(visualPressed ? pressedOpacity : 1.0)
                .nuwaOnChange(of: configuration.isPressed) { isPressed in
                    handlePressedChange(isPressed)
                }
                .onDisappear {
                    releaseGeneration &+= 1
                    if visualPressed {
                        visualPressed = false
                    }
                }
        }
    }
}

/// 跨版本玻璃表面修饰器：在 `.visual` 档位下于 iOS 26+ 启用原生 Liquid Glass、于 iOS 15-25 回退至 `ultraThinMaterial` 毛玻璃；
/// 在 `.smooth` 档位下退化为零离屏渲染的高帧率不透明叠层，且始终保持装饰层 `.allowsHitTesting(false)` 以免拦截 iOS 15 子视图点击。
struct NuwaGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaVisualTier) private var visualTier

    func body(content: Content) -> some View {
        if visualTier == .smooth {
            smoothView(content: content)
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                content
                    .glassEffect(glassStyle, in: shape)
            } else {
                fallbackView(content: content)
            }
            #else
            fallbackView(content: content)
            #endif
        }
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var glassStyle: Glass {
        var style: Glass = .regular
        if let tint {
            style = style.tint(tint)
        }
        if interactive {
            style = style.interactive()
        }
        return style
    }
    #endif

    @ViewBuilder
    private func smoothView(content: Content) -> some View {
        let baseFill = colorScheme == .dark
            ? Color(red: 36 / 255, green: 37 / 255, blue: 42 / 255).opacity(0.96)
            : Color(red: 250 / 255, green: 251 / 255, blue: 253 / 255).opacity(0.96)
        content
            .background {
                ZStack {
                    shape.fill(baseFill)
                    if let tint {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.20 : 0.12))
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay {
                shape.strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private func fallbackView(content: Content) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.22 : 0.14))
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay {
                shape.strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.05),
                radius: 8,
                x: 0,
                y: 2
            )
    }
}

/// 轻量级零离屏渲染胶囊表面修饰器，适用于玻璃卡片内部或 120Hz 滚动列表中的高频交互按钮。
struct NuwaPillSurfaceModifier: ViewModifier {
    let selected: Bool
    let destructive: Bool

    func body(content: Content) -> some View {
        content
            .background(fillColor, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(borderColor, lineWidth: selected ? 1.0 : 0.75)
            )
    }

    private var fillColor: Color {
        if destructive { return Color.red.opacity(0.09) }
        return selected ? Color.nuwaToggleActiveFill : Color.nuwaControlFill
    }

    private var borderColor: Color {
        if destructive { return Color.red.opacity(0.28) }
        return selected ? Color.nuwaToggleActiveBorder : Color.nuwaControlBorder
    }
}

/// 关闭 iOS 26 `ScrollView` 默认边缘自动染色效果，确保侧边栏与聊天顶栏底色完全一致。
struct NuwaNoScrollEdgeEffectModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    /// 为任意 `InsettableShape` 应用 Nuwa 自适应玻璃效果。
    func nuwaGlass<S: InsettableShape>(
        in shape: S = Capsule(),
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(NuwaGlassModifier(shape: shape, tint: tint, interactive: interactive))
    }

    /// 为连续圆角矩形卡片应用 Nuwa 自适应玻璃效果。
    func nuwaGlassCard(
        cornerRadius: CGFloat = 24,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(
            NuwaGlassModifier(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                tint: tint,
                interactive: interactive
            )
        )
    }

    /// 应用轻量胶囊表面样式（支持激活态与危险操作态着色）。
    func nuwaPillSurface(selected: Bool = false, destructive: Bool = false) -> some View {
        modifier(NuwaPillSurfaceModifier(selected: selected, destructive: destructive))
    }

    /// 隐藏 iOS 26+ 滚动边缘渐变特效。
    func nuwaNoScrollEdgeEffect() -> some View {
        modifier(NuwaNoScrollEdgeEffectModifier())
    }
}

/// 在 iOS 26 `.visual` 档位下使用 `GlassEffectContainer` 聚合相邻悬浮玻璃按钮，实现流体融合动效。
struct NuwaGlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content
    @Environment(\.nuwaVisualTier) private var visualTier

    init(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if visualTier == .smooth {
            content()
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: spacing) {
                    content()
                }
            } else {
                content()
            }
            #else
            content()
            #endif
        }
    }
}

/// 聊天消息流顶/底边缘渐进式柔化遮罩：`.visual` 档位采用渐变蒙版毛玻璃叠加底色过渡，`.smooth` 档位仅绘制纯线性颜色渐隐以避免离屏合成。
struct ProgressiveEdgeBlur: View {
    /// 渐隐遮罩贴附的屏幕边缘方向。
    enum EdgePosition {
        case top
        case bottom
    }

    let edge: EdgePosition
    let baseColor: Color

    @Environment(\.nuwaVisualTier) private var visualTier

    private var startPoint: UnitPoint { edge == .top ? .top : .bottom }
    private var endPoint: UnitPoint { edge == .top ? .bottom : .top }

    var body: some View {
        Group {
            if visualTier == .smooth {
                LinearGradient(
                    stops: smoothFadeStops,
                    startPoint: startPoint,
                    endPoint: endPoint
                )
            } else {
                ZStack {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .mask {
                            LinearGradient(
                                stops: outerBlurMaskStops,
                                startPoint: startPoint,
                                endPoint: endPoint
                            )
                        }

                    LinearGradient(
                        stops: tintFadeStops,
                        startPoint: startPoint,
                        endPoint: endPoint
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var smoothFadeStops: [Gradient.Stop] {
        [
            .init(color: baseColor.opacity(0.95), location: 0.0),
            .init(color: baseColor.opacity(0.72), location: 0.45),
            .init(color: baseColor.opacity(0.22), location: 0.80),
            .init(color: baseColor.opacity(0.0), location: 1.0),
        ]
    }

    private var outerBlurMaskStops: [Gradient.Stop] {
        [
            .init(color: .black, location: 0.0),
            .init(color: .black.opacity(0.92), location: 0.50),
            .init(color: .black.opacity(0.55), location: 0.74),
            .init(color: .black.opacity(0.18), location: 0.90),
            .init(color: .black.opacity(0.0), location: 1.0),
        ]
    }

    private var tintFadeStops: [Gradient.Stop] {
        [
            .init(color: baseColor.opacity(0.68), location: 0.0),
            .init(color: baseColor.opacity(0.36), location: 0.45),
            .init(color: baseColor.opacity(0.08), location: 0.76),
            .init(color: baseColor.opacity(0.0), location: 1.0),
        ]
    }
}
