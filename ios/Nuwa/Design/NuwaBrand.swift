import SwiftUI

/// The same source curves and light/dark wordmark variants as the Android client.
struct NuwaLumen: View {
    let width: CGFloat
    var body: some View {
        Image("NuwaLumen")
            .resizable().scaledToFit()
            .frame(width: width, height: width * 789 / 2559)
            .accessibilityLabel("Nuwa")
    }
}

struct NuwaWelcomeProfile: View {
    let size: CGFloat
    var body: some View {
        LinearGradient(gradient: Gradient(stops: [
            .init(color: Color(red: 0.52, green: 0.81, blue: 1), location: 0),
            .init(color: Color(red: 0.32, green: 0.65, blue: 0.97), location: 0.55),
            .init(color: Color(red: 0.26, green: 0.54, blue: 0.95), location: 1)
        ]), startPoint: .topLeading, endPoint: .bottomTrailing)
        .frame(width: size, height: size)
        .mask(Image("NuwaProfile").resizable().scaledToFit())
        .background(RadialGradient(colors: [Color.cyan.opacity(0.09), Color.clear],
                                   center: .center, startRadius: 0, endRadius: size)
                        .frame(width: size * 2, height: size * 2))
        .accessibilityLabel("Nuwa")
    }
}

private struct NuwaBrandDestination: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

extension View {
    func nuwaBrandDestination() -> some View {
        anchorPreference(key: NuwaBrandDestination.self, value: .bounds) { $0 }
    }

    func nuwaLaunchTransition(signedIn: Bool) -> some View {
        modifier(NuwaLaunchTransition(signedIn: signedIn))
    }
}

private struct NuwaLaunchTransition: ViewModifier {
    let signedIn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presenting = !NuwaUITestMode.isStressTestEnabled
    @State private var reveal = false
    @State private var dock = false
    @State private var loginCover = false

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(NuwaBrandDestination.self) { anchor in
                if presenting {
                    GeometryReader { proxy in
                        let target = anchor.map { proxy[$0] }
                        splash(proxy.size, target: target)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .overlay {
                if loginCover {
                    Color.nuwaChatBackground.ignoresSafeArea()
                        .overlay(NuwaWelcomeProfile(size: 72))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .task {
                guard presenting else { return }
                guard !reduceMotion else { presenting = false; return }
                do {
                    try await Task.sleep(nanoseconds: 70_000_000)
                    withAnimation(.easeOut(duration: 0.30)) { reveal = true }
                    try await Task.sleep(nanoseconds: 280_000_000)
                    withAnimation(.easeInOut(duration: 0.39)) { dock = true }
                    try await Task.sleep(nanoseconds: 390_000_000)
                    presenting = false
                } catch { presenting = false }
            }
            .nuwaOnChange(of: signedIn) { _ in
                guard !presenting, !reduceMotion, !NuwaUITestMode.isStressTestEnabled else { return }
                loginCover = true
                withAnimation(.easeOut(duration: 0.38).delay(0.06)) { loginCover = false }
            }
    }

    private func splash(_ size: CGSize, target: CGRect?) -> some View {
        let side = min(138, max(74, min(size.width, size.height) * 0.32))
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let end = target ?? CGRect(x: center.x - 34, y: center.y - 34, width: 68, height: 68)
        let x = dock ? end.midX : center.x
        let y = dock ? end.midY : center.y - 34
        return ZStack {
            Color("NuwaLaunchBackground").opacity(dock ? 0 : 1)
            Image("NuwaLaunchStar").resizable().frame(width: 50, height: 50)
                .scaleEffect(reveal ? 0.42 : 1)
                .rotationEffect(.degrees(reveal ? 90 : 0))
                .opacity(reveal ? 0 : 1)
                .position(x: center.x, y: reveal ? center.y - side * 0.48 : center.y)
            NuwaWelcomeProfile(size: side)
                .scaleEffect(dock ? end.width / side : (reveal ? 1 : 0.68))
                .opacity(reveal && !(dock && (!signedIn || target == nil)) ? 1 : 0)
                .position(x: x, y: y)
            if !signedIn {
                Image("NuwaLogo").resizable().scaledToFill().frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: side * 0.24, style: .continuous))
                    .scaleEffect(dock ? end.width / side : 1)
                    .opacity(dock && target != nil ? 1 : 0)
                    .position(x: x, y: y)
            }
            NuwaLumen(width: 90).opacity(reveal && !dock ? 1 : 0)
                .position(x: center.x, y: center.y + side * 0.46)
        }
    }
}

struct RankChordRecommendation: View {
    let english: Bool
    var onBlue = false
    var body: some View {
        Text(english ? "Recommended" : "推荐")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(onBlue ? Color.white : Color.nuwaBrandText)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background((onBlue ? Color.white : Color.nuwaBrand).opacity(onBlue ? 0.21 : 0.11), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }
}

struct NuwaChatWelcome: View {
    let locale: AppLocale
    let scale: CGFloat
    @Environment(\.colorScheme) private var scheme

    private var label: some View {
        Text(L10n.t("welcome", locale: locale))
            .font(.system(size: 17 * scale, weight: .medium, design: .rounded))
            .tracking(locale == .zhCN ? 0.76 * scale : 0)
            .foregroundStyle(scheme == .dark ? Color(red: 0.835, green: 0.906, blue: 0.98)
                                             : Color(red: 0.16, green: 0.26, blue: 0.37))
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.88)
    }

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            Group {
                if height >= 92 * scale {
                    VStack(spacing: 10) {
                        NuwaWelcomeProfile(size: min(62, max(40, height - 44 * scale))).nuwaBrandDestination()
                        label
                    }
                } else if height >= 46, proxy.size.width > 300 * scale {
                    HStack(spacing: 8) {
                        NuwaWelcomeProfile(size: 38).nuwaBrandDestination()
                        label
                    }
                } else if height > 28 * scale { label }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
