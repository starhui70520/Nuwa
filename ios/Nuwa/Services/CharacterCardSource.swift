import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The card reader has no provider configuration. Only a decoded image, never
/// a user-selected path or the original file, can move on to optional vision.
enum CharacterCardSource: Sendable {
    case local(ImportedCharacterDraft, avatar: Data?)
    case image(Data)
    case failure(String)

    static func read(from url: URL) -> Self {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), !data.isEmpty else {
            return .failure("无法读取所选文件，请重试")
        }
        return inspect(data)
    }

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

    // Render fresh pixels to avoid attaching the original name, extra frames,
    // source location metadata, or undecodable embedded character-card chunks.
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
