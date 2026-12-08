import SwiftUI
import UIKit

extension Color {
    /// Exact Nuwa theme colors matching chat-demo/src/app/theme.css
    static let nuwaBrand = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 86 / 255, green: 134 / 255, blue: 254 / 255, alpha: 1)   // --dsw-static-blue-450
            : UIColor(red: 57 / 255, green: 100 / 255, blue: 254 / 255, alpha: 1)   // --dsw-static-blue-500
    })

    static let nuwaBrandText = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 103 / 255, green: 158 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-400
            : UIColor(red: 57 / 255, green: 100 / 255, blue: 254 / 255, alpha: 1)   // --dsw-static-blue-500
    })

    static let nuwaBgBase = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 21 / 255, green: 21 / 255, blue: 23 / 255, alpha: 1)     // --dsw-static-neutral-bluish-950
            : UIColor(red: 255 / 255, green: 255 / 255, blue: 255 / 255, alpha: 1)  // --dsw-static-neutral-bluish-00
    })

    static let nuwaChatBackground = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 23 / 255, green: 23 / 255, blue: 26 / 255, alpha: 1)     // slightly elevated card surface over obsidian sidebar
            : .white
    })

    static let nuwaSidebarFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 15 / 255, green: 15 / 255, blue: 17 / 255, alpha: 1)     // deep obsidian matching Android 0.1.31 dark drawer
            : UIColor(red: 248 / 255, green: 249 / 255, blue: 251 / 255, alpha: 1)  // --dsw-static-neutral-bluish-50
    })

    static let nuwaSidebarActive = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 40 / 255, green: 49 / 255, blue: 68 / 255, alpha: 1)     // --dsw-static-blue-900 active navy pill
            : UIColor(red: 228 / 255, green: 237 / 255, blue: 253 / 255, alpha: 1)  // --dsw-static-blue-100
    })

    static let nuwaSidebarSearchFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor.white
    })

    static let nuwaDrawerCardFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 36 / 255, green: 37 / 255, blue: 40 / 255, alpha: 1)
            : UIColor(red: 255 / 255, green: 255 / 255, blue: 255 / 255, alpha: 1)
    })

    static let nuwaBubbleFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 44 / 255, green: 44 / 255, blue: 46 / 255, alpha: 1)     // --dsw-static-neutral-bluish-850
            : UIColor(red: 237 / 255, green: 243 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-50
    })

    static let nuwaLabelPrimary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 249 / 255, green: 250 / 255, blue: 251 / 255, alpha: 1)  // --dsw-static-neutral-bluish-50
            : UIColor(red: 15 / 255, green: 17 / 255, blue: 21 / 255, alpha: 1)     // --dsw-static-neutral-bluish-1000
    })

    static let nuwaLabelSecondary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 207 / 255, green: 211 / 255, blue: 214 / 255, alpha: 1)
            : UIColor(red: 97 / 255, green: 102 / 255, blue: 107 / 255, alpha: 1)
    })

    static let nuwaLabelTertiary = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 173 / 255, green: 178 / 255, blue: 184 / 255, alpha: 1)
            : UIColor(red: 129 / 255, green: 133 / 255, blue: 140 / 255, alpha: 1)
    })

    static let nuwaToggleActiveFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 40 / 255, green: 49 / 255, blue: 66 / 255, alpha: 1)     // --dsw-static-blue-900
            : UIColor(red: 237 / 255, green: 243 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-50
    })

    static let nuwaToggleActiveBorder = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 72 / 255, green: 104 / 255, blue: 178 / 255, alpha: 1)   // --dsw-static-blue-600
            : UIColor(red: 183 / 255, green: 200 / 255, blue: 254 / 255, alpha: 1)  // --dsw-static-blue-300
    })

    static let nuwaControlFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(red: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 0.05)
    })

    static let nuwaControlBorder = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.12)
            : UIColor(red: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 0.09)
    })

    static let nuwaCodeBlockFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 28 / 255, green: 29 / 255, blue: 34 / 255, alpha: 1)
            : UIColor(red: 245 / 255, green: 247 / 255, blue: 250 / 255, alpha: 1)
    })

    static let nuwaCodeBannerFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 37 / 255, green: 39 / 255, blue: 46 / 255, alpha: 1)
            : UIColor(red: 235 / 255, green: 240 / 255, blue: 247 / 255, alpha: 1)
    })

    static let nuwaInlineCodeFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 43 / 255, green: 45 / 255, blue: 53 / 255, alpha: 1)
            : UIColor(red: 234 / 255, green: 239 / 255, blue: 246 / 255, alpha: 1)
    })
}

private struct NuwaFontScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

private struct NuwaVisualTierKey: EnvironmentKey {
    static let defaultValue: NuwaVisualTier = ChatMemoryBudget.isConstrainedDevice ? .smooth : .visual
}

extension EnvironmentValues {
    /// Global app typography scale (`settings.chatFontSize / 16.0`), matching Android's root `rem` scaling (`e4ee844`).
    var nuwaFontScale: CGFloat {
        get { self[NuwaFontScaleKey.self] }
        set { self[NuwaFontScaleKey.self] = newValue }
    }

    /// Resolved rendering & motion tier (`自动` -> `.smooth` on ≤4GB/LowPower or `.visual` on ≥6GB; `流畅` -> `.smooth`; `视效` -> `.visual`).
    var nuwaVisualTier: NuwaVisualTier {
        get { self[NuwaVisualTierKey.self] }
        set { self[NuwaVisualTierKey.self] = newValue }
    }
}

/// Unified global typography scale matching Nuwa Android 0.1.31 `rem` proportions.
/// Every token scales proportionally with `nuwaFontScale` (`chatFontSize / 16.0`, 12px..22px).
enum NuwaFont {
    static func clampedScale(_ scale: CGFloat) -> CGFloat {
        min(1.5, max(0.75, scale))
    }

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

@MainActor
private final class TactilePressTracker: ObservableObject {
    @Published private(set) var visualPressed = false

    private var lastRawPressed = false
    private var pressBeganAt: CFTimeInterval = 0
    private var releaseGeneration: UInt64 = 0

    func observe(isPressed: Bool, reduceMotion: Bool, isRow: Bool) {
        guard isPressed != lastRawPressed else { return }
        lastRawPressed = isPressed

        if isPressed {
            releaseGeneration &+= 1
            pressBeganAt = CACurrentMediaTime()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.visualPressed {
                    var tx = Transaction(
                        animation: reduceMotion
                            ? nil
                            : .spring(response: 0.16, dampingFraction: isRow ? 0.78 : 0.68, blendDuration: 0)
                    )
                    tx.disablesAnimations = false
                    withTransaction(tx) {
                        self.visualPressed = true
                    }
                }
            }
        } else {
            let gen = releaseGeneration
            let began = pressBeganAt
            let elapsed = began > 0 ? (CACurrentMediaTime() - began) : 0
            let remaining = max(0.085, 0.105 - elapsed)
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                guard let self, self.releaseGeneration == gen else { return }
                var tx = Transaction(
                    animation: reduceMotion
                        ? nil
                        : .spring(
                            response: isRow ? 0.28 : 0.34,
                            dampingFraction: isRow ? 0.70 : 0.50,
                            blendDuration: 0
                        )
                )
                tx.disablesAnimations = false
                withTransaction(tx) {
                    self.visualPressed = false
                }
            }
        }
    }

    func resetImmediate() {
        releaseGeneration &+= 1
        lastRawPressed = false
        if visualPressed {
            visualPressed = false
        }
    }
}

/// Crisp, zero-latency elastic spring button style that reliably renders press & rebound physics
/// even on sub-50ms quick taps inside `ScrollView` / `UICollectionView` on iOS 15–27.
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
        @StateObject private var tracker = TactilePressTracker()

        private var isRow: Bool { pressedScale >= 0.975 }

        private var effectiveScale: CGFloat {
            isRow ? pressedScale : min(pressedScale, 0.90)
        }

        var body: some View {
            let _ = tracker.observe(isPressed: configuration.isPressed, reduceMotion: reduceMotion, isRow: isRow)
            let activePressed = tracker.visualPressed

            configuration.label
                .background {
                    if showHighlightFill && activePressed {
                        RoundedRectangle(cornerRadius: highlightCornerRadius, style: .continuous)
                            .fill(Color.primary.opacity(0.065))
                            .allowsHitTesting(false)
                    }
                }
                .scaleEffect(activePressed && !reduceMotion ? effectiveScale : 1.0)
                .opacity(activePressed ? pressedOpacity : 1.0)
                .onDisappear {
                    tracker.resetImmediate()
                }
        }
    }
}

/// Applies native iOS 26 Liquid Glass in `.visual` tier, or zero-offscreen high-FPS elevated surfaces in `.smooth` tier,
/// while keeping background/overlay strictly non-hit-testable so child controls on iOS 15 never lose touches.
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

/// Lightweight GPU-free pill surface for controls inside glass cards or scrolling lists (120Hz zero jank).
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

/// Disables iOS 26 automatic ScrollView edge tinting so sidebar & chat headers stay 100% color-uniform.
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
    func nuwaGlass<S: InsettableShape>(
        in shape: S = Capsule(),
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(NuwaGlassModifier(shape: shape, tint: tint, interactive: interactive))
    }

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

    func nuwaPillSurface(selected: Bool = false, destructive: Bool = false) -> some View {
        modifier(NuwaPillSurfaceModifier(selected: selected, destructive: destructive))
    }

    func nuwaNoScrollEdgeEffect() -> some View {
        modifier(NuwaNoScrollEdgeEffectModifier())
    }
}

/// Groups adjacent floating Liquid Glass chrome buttons on iOS 26 when `.visual` tier is active.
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

/// Smooth progressive frosted blur + soft background fade for chat top & bottom edges (iOS 15-25;
/// in `.smooth` tier uses a zero-offscreen pure gradient fade without backdrop blur).
struct ProgressiveEdgeBlur: View {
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
