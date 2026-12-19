/// 模块职责：无网络依赖的本地角色卡源文件嗅探与首帧像素清洗器（`CharacterCardSource`），负责区分内嵌角色卡的 PNG/CHARX/JSON 与需转交可选视觉识图的普通图片。
/// 调用链与依赖：由 `CharacterCardImporter.select` 在后台脱离任务中调用 `read(from:)`，内部委托 `CharacterCardImageCodec` 解析结构化元数据并通过 `ImageIO` 重绘纯像素帧。
/// 核心约束与不变量：本层绝不持有任何模型渠道凭据或发起网络请求；当文件不含内嵌角色卡而回退为 `.image(Data)` 时，必须通过 `firstFrame(_:)` 重新栅格化首帧为干净的 ≤4096px PNG 字节流，彻底剥离原文件名、GIF/APNG 多余帧、GPS/EXIF 位置隐私及畸形私有块后才允许进入后续可选识图链路。

import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The card reader has no provider configuration. Only a decoded image, never
/// a user-selected path or the original file, can move on to optional vision.
enum CharacterCardSource: Sendable {
    case local(ImportedCharacterDraft, avatar: Data?)
    case image(Data)
    case failure(String)

    /// 在安全作用域资源保护下内存映射读取本地 URL，并交由 `inspect(_:)` 分类解析。
    static func read(from url: URL) -> Self {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), !data.isEmpty else {
            return .failure("无法读取所选文件，请重试")
        }
        return inspect(data)
    }

    /// 依次按 PNG 块角色卡 -> CHARX 压缩包 -> UTF-8 JSON 角色卡 -> 重绘首帧静态图的优先级嗅探输入字节流。
    static func inspect(_ data: Data) -> Self {
        if CharacterCardImageCodec.isPngBytes(data),
           let draft = CharacterCardImageCodec.parsePngCardBytes(data) {
            return .local(draft, avatar: data)
        }
        if CharacterCardImageCodec.isZipBytes(data),
           let draft = CharacterCardImageCodec.parseCharxBytes(data) {
            return .local(draft, avatar: draft.avatarImageBytes)
        }
        if let raw = String(data: data, encoding: .utf8),
           let draft = CharacterCardImageCodec.parseCharacterCardJson(raw) {
            return .local(draft, avatar: nil)
        }
        guard let picture = firstFrame(data) else {
            return .failure("未识别到有效的 PNG / CHARX / JSON 角色卡或图片内容")
        }
        return .image(picture)
    }

    /// 提取任意受支持图像格式的第 0 帧并按 `AttachmentStore.maxImageDimension` 上限重编码为不含 EXIF/私有块元数据的纯净 PNG。
    private static func firstFrame(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: AttachmentStore.maxImageDimension,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, frame, nil)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return output as Data
    }
}
