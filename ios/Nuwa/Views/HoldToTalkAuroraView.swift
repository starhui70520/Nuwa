import SwiftUI

/// 模块职责：渲染“按住说话（Hold-to-Talk）”激活期间覆盖在屏幕底部的全宽极光渐变与 41 柱对称动态声波浮层（`HoldToTalkAuroraOverlayView`）。
/// 调用链与依赖：上游由 `ChatView` 底部浮层挂载；局部独立订阅 `SpeechService` 状态与 `SpeechMeterStore` 实时音频电平。
/// 核心约束：
/// 1. 零手势拦截：浮层固定设置 `.allowsHitTesting(false)`，绝不打断底层输入栏或语音按钮正在持续追踪的按住与上滑取消触摸序列。
/// 2. 30FPS 轻量绘制：通过 `TimelineView(.animation(minimumInterval: 1.0 / 30.0))` + 单一 `Canvas` 绘制高斯包络对称声波柱（正常录音态为宝蓝极光随音量跳动，上滑取消态切为警示绯红极光，松手转写态切为平稳行波微光）。
struct HoldToTalkAuroraOverlayView: View {
    @ObservedObject var speech: SpeechService
    @ObservedObject var meter: SpeechMeterStore
    let locale: AppLocale
    let bottomSafeInset: CGFloat

    private var isVisible: Bool {
        speech.isHoldToTalk && (speech.isRecording || speech.isTranscribing)
    }

    private var isCanceling: Bool {
        speech.isHoldCanceling && speech.isRecording
    }

    private var captionText: String {
        if speech.isTranscribing {
            return locale == .enUS ? "Recognizing…" : "识别中"
        }
        if isCanceling {
            return locale == .enUS ? "Release to cancel" : "松开手指，取消发送"
        }
        return locale == .enUS ? "Release to send, slide up to cancel" : "松手发送，上滑取消"
    }

    var body: some View {
        if isVisible {
            let coreColor = isCanceling
                ? Color(red: 0.88, green: 0.21, blue: 0.23)
                : Color(red: 0.13, green: 0.38, blue: 1.00)
            let midColor = isCanceling
                ? Color(red: 0.56, green: 0.11, blue: 0.14).opacity(0.82)
                : Color(red: 0.05, green: 0.22, blue: 0.66).opacity(0.86)
            let deepColor = isCanceling
                ? Color(red: 0.23, green: 0.04, blue: 0.06).opacity(0.42)
                : Color(red: 0.02, green: 0.09, blue: 0.30).opacity(0.46)

            ZStack(alignment: .bottom) {
                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let h = max(1, geo.size.height)
                    let level = CGFloat(speech.isTranscribing ? 0.16 : max(0.12, min(1.0, meter.audioLevel)))

                    ZStack {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.00),
                                .init(color: Color(red: 0.02, green: 0.07, blue: 0.21).opacity(0.12), location: 0.32),
                                .init(color: deepColor, location: 0.58),
                                .init(color: midColor, location: 0.82),
                                .init(color: coreColor, location: 1.00)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        RadialGradient(
                            gradient: Gradient(colors: [
                                coreColor.opacity(0.86),
                                midColor.opacity(0.42),
                                .clear
                            ]),
                            center: UnitPoint(x: 0.54, y: 0.98),
                            startRadius: 4,
                            endRadius: w * (0.86 + 0.14 * level)
                        )
                    }
                    .frame(width: w, height: h)
                }

                VStack(spacing: 26) {
                    Text(captionText)
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(
                            isCanceling
                                ? Color(red: 1.0, green: 0.85, blue: 0.85)
                                : Color.white.opacity(0.78)
                        )

                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                        let t = timeline.date.timeIntervalSinceReferenceDate
                        AuroraSymmetricWaveformCanvas(
                            time: t,
                            level: Double(speech.isTranscribing ? 0.16 : max(0.12, min(1.0, meter.audioLevel))),
                            transcribing: speech.isTranscribing
                        )
                        .frame(height: 36)
                    }
                }
                .padding(.bottom, max(24, bottomSafeInset) + 38)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 340 + bottomSafeInset)
            .allowsHitTesting(false)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

/// 基于高斯空间包络与双频正余弦相位合成的 41 柱对称圆角声波 `Canvas` 渲染组件。
private struct AuroraSymmetricWaveformCanvas: View {
    let time: TimeInterval
    let level: Double
    let transcribing: Bool

    var body: some View {
        Canvas { context, size in
            let barCount = 41
            let barW: CGFloat = 2.3
            let gap: CGFloat = 3.6
            let totalW = CGFloat(barCount) * barW + CGFloat(barCount - 1) * gap
            let startX = (size.width - totalW) / 2.0
            let centerY = size.height / 2.0
            let minH: CGFloat = 3.2
            let maxH: CGFloat = 32.0
            let half = Double(barCount - 1) / 2.0

            let phase1 = time * 6.8
            let phase2 = time * 4.3

            for i in 0..<barCount {
                let normDist = abs(Double(i) - half) / half
                let envelope = exp(-2.6 * normDist * normDist)
                let edgeAlpha = max(0.18, min(0.95, 1.0 - normDist * 0.78))

                let barH: CGFloat
                if transcribing {
                    let shimmer = 0.5 + 0.5 * sin(phase1 * 0.75 - Double(i) * 0.32)
                    barH = minH + 8.0 * CGFloat(envelope * shimmer)
                } else {
                    let w1 = abs(sin(phase1 + Double(i) * 0.48))
                    let w2 = abs(cos(phase2 - Double(i) * 0.31))
                    let combined = 0.58 * w1 + 0.42 * w2
                    let dyn = (0.22 + 0.78 * level) * combined
                    barH = min(maxH, minH + (maxH - minH) * CGFloat(envelope * dyn))
                }

                let x = startX + CGFloat(i) * (barW + gap)
                let rect = CGRect(x: x, y: centerY - barH / 2.0, width: barW, height: barH)
                let path = Path(roundedRect: rect, cornerRadius: barW / 2.0)
                context.fill(path, with: .color(Color.white.opacity(edgeAlpha)))
            }
        }
    }
}
