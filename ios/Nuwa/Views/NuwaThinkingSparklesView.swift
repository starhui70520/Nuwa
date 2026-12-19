import SwiftUI

/// 模块职责：渲染 Nuwa 三星闪烁 AI 思考状态徽标（基于 SwiftUI `Canvas` 的二次贝塞尔四芒星矢量动画）。
/// 调用链与依赖：被 `ChatTimeline`（首字前“思考中...”占位）与 `ReplyProcessView`（思考过程折叠栏头部）复用；读取 `accessibilityReduceMotion` 与 `nuwaVisualTier` 环境值。
/// 核心约束：
/// 1. 动画相位统一锚定单调参考时钟 `Date.timeIntervalSinceReferenceDate`，确保从占位态切换到 `ReplyProcessView` 时呼吸与摆动相位无缝衔接、零跳帧。
/// 2. 当 `animating == false` 或系统开启“减弱动态效果”时退化为静态 `Canvas`，保持 0% 空闲 CPU/GPU 开销；流畅档（`.smooth`）自动降频至 24fps。

/// Nuwa 三星呼吸与微倾思考状态动画视图。
struct NuwaThinkingSparklesView: View {
    var size: CGFloat = 18
    var animating: Bool = true
    var muted: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nuwaVisualTier) private var visualTier

    /// 单颗四芒星在 `100x100` 归一化画布中的几何中心、半径与呼吸/摆动相位参数。
    private struct StarSpec {
        let cx: CGFloat      // viewBox x - 10
        let cy: CGFloat      // viewBox y - 12
        let radius: CGFloat
        let isSub: Bool
        let breatheDelay: Double
        let tiltDelay: Double
        let tiltStartDeg: Double
        let tiltPeakDeg: Double
    }

    private static let stars: [StarSpec] = [
        // 1. Main star (bottom-left large): translate(49, 67) -> (39, 55), r=31
        StarSpec(
            cx: 39, cy: 55, radius: 31, isSub: false,
            breatheDelay: 0.0, tiltDelay: 0.0,
            tiltStartDeg: -9.0, tiltPeakDeg: 9.0
        ),
        // 2. Sub star (top-right medium): translate(83, 41) -> (73, 29), r=18
        StarSpec(
            cx: 73, cy: 29, radius: 18, isSub: true,
            breatheDelay: -1.60, tiltDelay: -1.28,
            tiltStartDeg: 12.0, tiltPeakDeg: -12.0
        ),
        // 3. Companion star (bottom-right small): translate(85, 81) -> (75, 69), r=12
        StarSpec(
            cx: 75, cy: 69, radius: 12, isSub: false,
            breatheDelay: -0.99, tiltDelay: -2.50,
            tiltStartDeg: -14.0, tiltPeakDeg: 14.0
        ),
    ]

    private static let breatheDuration: Double = 2.24
    private static let tiltDuration: Double = 4.48
    private static let subSparkleColor = Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255) // #38bdf8

    var body: some View {
        Group {
            if animating && !reduceMotion {
                let interval: TimeInterval = visualTier == .smooth ? (1.0 / 24.0) : (1.0 / 60.0)
                TimelineView(.animation(minimumInterval: interval)) { timeline in
                    sparkleCanvas(time: timeline.date.timeIntervalSinceReferenceDate, animated: true)
                }
            } else {
                sparkleCanvas(time: 0, animated: false)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// 根据参考时间戳绘制静态或动态三星闪烁画布。
    private func sparkleCanvas(time: TimeInterval, animated: Bool) -> some View {
        let mainColor: Color = muted ? Color.nuwaLabelTertiary : Color.nuwaBrandText
        let subColor: Color = muted ? Color.nuwaLabelTertiary.opacity(0.82) : Self.subSparkleColor

        return Canvas { context, canvasSize in
            let scaleFactor = min(canvasSize.width, canvasSize.height) / 100.0
            let originX = (canvasSize.width - 100.0 * scaleFactor) * 0.5
            let originY = (canvasSize.height - 100.0 * scaleFactor) * 0.5

            for star in Self.stars {
                let starScale: Double
                let starOpacity: Double
                let angleDeg: Double

                if animated {
                    let bPhase = positivePhase(time: time, delay: star.breatheDelay, duration: Self.breatheDuration)
                    let bWave = symmetricEase(progress: bPhase, x1: 0.45, x2: 0.55)
                    starScale = 0.68 + (1.10 - 0.68) * bWave
                    starOpacity = 0.45 + (0.97 - 0.45) * bWave

                    let tPhase = positivePhase(time: time, delay: star.tiltDelay, duration: Self.tiltDuration)
                    let tWave = symmetricEase(progress: tPhase, x1: 0.42, x2: 0.58)
                    angleDeg = star.tiltStartDeg + (star.tiltPeakDeg - star.tiltStartDeg) * tWave
                } else {
                    starScale = 0.95
                    starOpacity = muted ? 0.85 : 0.94
                    angleDeg = 0.0
                }

                let cx = originX + star.cx * scaleFactor
                let cy = originY + star.cy * scaleFactor
                let r = star.radius * scaleFactor * CGFloat(starScale)
                let k = r * 0.21

                var starPath = Path()
                starPath.move(to: CGPoint(x: 0, y: -r))
                starPath.addQuadCurve(to: CGPoint(x: r, y: 0), control: CGPoint(x: k, y: -k))
                starPath.addQuadCurve(to: CGPoint(x: 0, y: r), control: CGPoint(x: k, y: k))
                starPath.addQuadCurve(to: CGPoint(x: -r, y: 0), control: CGPoint(x: -k, y: k))
                starPath.addQuadCurve(to: CGPoint(x: 0, y: -r), control: CGPoint(x: -k, y: -k))
                starPath.closeSubpath()

                var transform = CGAffineTransform(translationX: cx, y: cy)
                if abs(angleDeg) > 0.01 {
                    transform = transform.rotated(by: CGFloat(angleDeg * .pi / 180.0))
                }
                let placed = starPath.applying(transform)
                let fill = (star.isSub ? subColor : mainColor).opacity(starOpacity)
                context.fill(placed, with: .color(fill))
            }
        }
    }

    /// 将任意参考时间与相位延迟映射为 `[0, 1)` 区间内的非负归一化周期进度。
    private func positivePhase(time: TimeInterval, delay: Double, duration: Double) -> Double {
        let shifted = (time - delay).truncatingRemainder(dividingBy: duration)
        let normalized = shifted < 0 ? (shifted + duration) : shifted
        return normalized / duration
    }

    /// 计算基于三次贝塞尔 `(x1, 0, x2, 1)` 的对称 `0 -> 1 -> 0` 往复缓动波形。
    private func symmetricEase(progress: Double, x1: Double, x2: Double) -> Double {
        let half = progress <= 0.5 ? (progress * 2.0) : ((1.0 - progress) * 2.0)
        return cubicBezierY(t: half, x1: x1, x2: x2)
    }

    /// 使用 4 次牛顿-拉夫逊迭代求解归一化横坐标 `x`（`[0, 1]`）对应的三次贝塞尔纵坐标。
    private func cubicBezierY(t x: Double, x1: Double, x2: Double) -> Double {
        let clampedX = min(1.0, max(0.0, x))
        var u = clampedX
        // 4 Newton-Raphson iterations converge to <1e-5 for monotonic S-curves.
        for _ in 0..<4 {
            let inv = 1.0 - u
            let bx = 3.0 * inv * inv * u * x1 + 3.0 * inv * u * u * x2 + u * u * u
            let dbx = 3.0 * inv * inv * x1 + 6.0 * inv * u * (x2 - x1) + 3.0 * u * u * (1.0 - x2)
            if abs(dbx) < 1e-6 { break }
            u = min(1.0, max(0.0, u - (bx - clampedX) / dbx))
        }
        let inv = 1.0 - u
        return 3.0 * inv * u * u + u * u * u
    }
}
