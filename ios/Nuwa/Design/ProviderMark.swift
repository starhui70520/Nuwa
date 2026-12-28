import CoreImage
import SwiftUI
import UIKit

/// Both DeepSeek channels ship the same original. The account mark maps its red
/// channel from 77...255 to 0...255, preserving the antialiasing around the eye.
struct NuwaProviderMark: View {
    let mode: AuthMode
    let size: CGFloat
    var officialAPI = false
    @Environment(\.colorScheme) private var scheme

    private static let harness: UIImage? = {
        guard let original = UIImage(named: "DeepSeekLogo"),
              let input = CIImage(image: original) else { return nil }
        let channel = CIVector(x: 255.0 / 178, y: 0, z: 0, w: 0)
        let offset: CGFloat = -77.0 / 178
        let image = input.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": channel, "inputGVector": channel, "inputBVector": channel,
            "inputBiasVector": CIVector(x: offset, y: offset, z: offset, w: 0)
        ])
        let renderer = CIContext(options: [.workingColorSpace: NSNull()])
        guard let rendered = renderer.createCGImage(image, from: input.extent) else { return nil }
        return UIImage(cgImage: rendered, scale: original.scale, orientation: original.imageOrientation)
    }()

    var body: some View {
        Group {
            if mode == .rankaiFree {
                let dark = scheme == .dark
                let ink = Color(red: 10.0/255, green: 10.0/255, blue: 11.0/255)
                Image("RankChordMark").resizable().scaledToFit()
                    .foregroundStyle(dark ? ink : .white)
                    .padding(size * (12 / 64))
                    .background(dark ? Color.white : ink, in: RoundedRectangle(cornerRadius: size * (14 / 64)))
            } else if mode == .deepseekAccount || (mode == .apiKey && officialAPI) {
                Group {
                    if mode == .deepseekAccount, let mark = Self.harness {
                        Image(uiImage: mark).resizable().scaledToFit()
                    } else {
                        Image("DeepSeekLogo").resizable().scaledToFit()
                            .saturation(mode == .deepseekAccount ? 0 : 1)
                    }
                }
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: size * (scheme == .dark ? 0.29 : 0.5)))
            } else {
                Image(systemName: "link").resizable().scaledToFit()
                    .foregroundStyle(Color.nuwaBrandText).padding(size * 0.16)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
