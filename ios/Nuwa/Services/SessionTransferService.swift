import Foundation
import Intents
import LinkPresentation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 模块职责：统一负责单会话 `.nuwa` 归档包导出、系统分享面板通信意图捐赠（“用 Nuwa 对话”/“导入到 Nuwa”）、iOS 17+ 隔空投送“碰一碰”懒加载会话桥接以及外部传入 `.zip`/`.json` 文件的分流操作弹窗。
/// 调用链与依赖：上游由 `ChatView`、应用 URL/文档打开处理器及分享菜单调用；下游依赖 `DeepSeekZipExporter`、`NuwaShareGroup`、`AttachmentStore` 及系统 `Intents` / `LinkPresentation` / `UIActivityItemsConfiguration` 框架。
/// 核心约束：
/// 1. 懒加载归档生成：`ProximitySessionShareCoordinator` 仅在用户真正触发“碰一碰”或分享读取时才在后台调用 `loadSession` 并打包 `.nuwa` 临时文件，日常切换会话零磁盘开销；超过 10 分钟的临时导出目录自动回收。
/// 2. 跨线程快照同步：`UIActivityItemsConfigurationProviding.activityItemsConfiguration` 可能在非主线程被系统查询，通过内部 `NSLock` 保护的 `SessionSnapshotBox` 提供无竞态快照读取。
/// 3. 意图捐赠节流：默认双快捷圆标捐赠具有 600 秒冷却期（除非显式 `force: true`），避免频繁调用系统 `INInteraction.donate`。

/// Nuwa 会话归档 UTI 定义、安全文件名裁剪与临时分享/接收目录管理工具。
enum NuwaShareTypes {
    static let sessionUTI = "com.rankchord.nuwa.session"
    static let sessionExtension = "nuwa"

    static var sessionUTType: UTType {
        UTType(exportedAs: sessionUTI, conformingTo: .zip)
    }

    /// 过滤路径非法字符与首尾点号/空白，生成长度上限 48 字符的安全文件主干名（为空时回退 `"Nuwa_Chat"`）。
    static func sanitizedFileStem(for rawTitle: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/\\:?*\"<>|\n\r\t")
        let cleaned = trimmed
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = cleaned.isEmpty ? "Nuwa_Chat" : String(cleaned.prefix(48))
        return stem
    }

    static var shareTempRoot: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NuwaShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var incomingTempRoot: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NuwaIncoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Exports a single conversation into a `.nuwa` package (DeepSeek/Nuwa v3 ZIP format)
    /// for iOS proximity AirDrop ("碰一碰") and system share sheets.
    static func writeTemporarySessionArchive(for session: ChatSession) throws -> URL {
        cleanupStaleExports()
        let folder = shareTempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = sanitizedFileStem(for: session.title)
        let url = folder.appendingPathComponent("\(stem).\(sessionExtension)")
        try DeepSeekZipExporter.exportSessionsToZipFile(at: url, sessions: [session])
        return url
    }

    private static func cleanupStaleExports() {
        let cutoffTs = Date().addingTimeInterval(-600).timeIntervalSinceReferenceDate
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: shareTempRoot,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for item in items {
            let created = (try? item.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if created.timeIntervalSinceReferenceDate < cutoffTs {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }
}

/// 从微信、文件或 AirDrop 传入应用待用户确认用途（附加到当前对话 vs 增量导入历史）的暂存文件请求描述符。
struct IncomingFileRequest: Identifiable, Equatable {
    enum Kind: Equatable {
        case nuwaSession
        case zipArchive
        case jsonDocument
    }

    let id = UUID()
    let localURL: URL
    let tempDirectory: URL
    let fileName: String
    let fileSize: Int
    let kind: Kind
    let isLikelyBackup: Bool
    let backupSessionCount: Int
    let extractableFileCount: Int

    func cleanup() {
        let dir = tempDirectory
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

/// 可供“碰一碰”隔空投送分享的活跃会话轻量级元数据快照。
struct ShareableSessionDescriptor: Equatable, Sendable {
    let id: UUID
    let title: String
    let messageCount: Int
    let updatedAtTs: TimeInterval
}

/// 供系统非主线程查询 `UIActivityItemsConfiguration` 的线程安全会话快照容器。
private final class SessionSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: ShareableSessionDescriptor?
    private var eligible = false
    private var configuration: UIActivityItemsConfiguration?

    /// 更新当前窗口可隔空分享的会话描述符与懒加载闭包；当会话元数据键未变时直接复用缓存的 `UIActivityItemsConfiguration`。
    func update(descriptor: ShareableSessionDescriptor?, eligible: Bool, configuration: UIActivityItemsConfiguration?) {
        lock.lock()
        self.descriptor = eligible ? descriptor : nil
        self.eligible = eligible
        self.configuration = eligible ? configuration : nil
        lock.unlock()
    }

    func currentDescriptor() -> ShareableSessionDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        guard eligible, let descriptor, descriptor.messageCount > 0 else { return nil }
        return descriptor
    }

    func currentConfiguration() -> UIActivityItemsConfiguration? {
        lock.lock()
        defer { lock.unlock() }
        guard eligible, let descriptor, descriptor.messageCount > 0 else { return nil }
        return configuration
    }
}

/// 向系统捐赠两条 `INSendMessageIntent` 通信建议（“用 Nuwa 对话”与“导入到 Nuwa”），使系统分享面板顶栏直接展示双快捷动作图标。
enum ShareSuggestionDonor {
    private static var lastDefaultDonationAt: Date?

    @MainActor
    static func donateDefaultSuggestionsIfNeeded(force: Bool = false) {
        let now = Date()
        if !force, let last = lastDefaultDonationAt, now.timeIntervalSince(last) < 600 {
            return
        }
        lastDefaultDonationAt = now
        donate(
            conversationId: NuwaShareGroup.intentConversationImport,
            title: "导入到 Nuwa",
            symbolName: "square.and.arrow.down.on.square.fill",
            topColor: UIColor(red: 0.055, green: 0.647, blue: 0.914, alpha: 1),
            bottomColor: UIColor(red: 0.145, green: 0.388, blue: 0.922, alpha: 1),
            date: now.addingTimeInterval(-2)
        )
        donate(
            conversationId: NuwaShareGroup.intentConversationChat,
            title: "用 Nuwa 对话",
            symbolName: "bubble.left.and.text.bubble.right.fill",
            topColor: UIColor(red: 0.231, green: 0.510, blue: 0.965, alpha: 1),
            bottomColor: UIColor(red: 0.145, green: 0.388, blue: 0.922, alpha: 1),
            date: now
        )
    }

    @MainActor
    static func donateUsage(mode: NuwaShareGroup.ActionMode) {
        let now = Date()
        switch mode {
        case .chat:
            donate(
                conversationId: NuwaShareGroup.intentConversationChat,
                title: "用 Nuwa 对话",
                symbolName: "bubble.left.and.text.bubble.right.fill",
                topColor: UIColor(red: 0.231, green: 0.510, blue: 0.965, alpha: 1),
                bottomColor: UIColor(red: 0.145, green: 0.388, blue: 0.922, alpha: 1),
                date: now
            )
        case .import:
            donate(
                conversationId: NuwaShareGroup.intentConversationImport,
                title: "导入到 Nuwa",
                symbolName: "square.and.arrow.down.on.square.fill",
                topColor: UIColor(red: 0.055, green: 0.647, blue: 0.914, alpha: 1),
                bottomColor: UIColor(red: 0.145, green: 0.388, blue: 0.922, alpha: 1),
                date: now
            )
        case .ask:
            donateDefaultSuggestionsIfNeeded(force: true)
        }
    }

    private static func donate(
        conversationId: String,
        title: String,
        symbolName: String,
        topColor: UIColor,
        bottomColor: UIColor,
        date: Date
    ) {
        let iconImage = renderCircularBadge(symbolName: symbolName, topColor: topColor, bottomColor: bottomColor)
        let inImage = iconImage.pngData().map { INImage(imageData: $0) }

        let recipient = INPerson(
            personHandle: INPersonHandle(value: conversationId, type: .unknown),
            nameComponents: nil,
            displayName: title,
            image: inImage,
            contactIdentifier: nil,
            customIdentifier: conversationId
        )
        let intent = INSendMessageIntent(
            recipients: [recipient],
            outgoingMessageType: .outgoingMessageText,
            content: nil,
            speakableGroupName: INSpeakableString(spokenPhrase: title),
            conversationIdentifier: conversationId,
            serviceName: "Nuwa",
            sender: nil,
            attachments: nil
        )
        if let inImage {
            intent.setImage(inImage, forParameterNamed: \.speakableGroupName)
        }

        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = conversationId
        interaction.dateInterval = DateInterval(start: date, duration: 1)
        interaction.donate { _ in }
    }

    private static func renderCircularBadge(
        symbolName: String,
        topColor: UIColor,
        bottomColor: UIColor
    ) -> UIImage {
        let size = CGSize(width: 192, height: 192)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let path = UIBezierPath(ovalIn: rect)
            path.addClip()

            let colors = [topColor.cgColor, bottomColor.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: size.width * 0.2, y: 0),
                    end: CGPoint(x: size.width * 0.8, y: size.height),
                    options: []
                )
            } else {
                topColor.setFill()
                ctx.fill(rect)
            }

            let config = UIImage.SymbolConfiguration(pointSize: 78, weight: .semibold)
            if let symbol = UIImage(systemName: symbolName, withConfiguration: config)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let symSize = symbol.size
                let drawRect = CGRect(
                    x: (size.width - symSize.width) / 2,
                    y: (size.height - symSize.height) / 2,
                    width: symSize.width,
                    height: symSize.height
                )
                symbol.draw(in: drawRect)
            }
        }
    }
}

/// 将当前活跃非空对话桥接至 iOS 17+ 靠近隔空投送（“碰一碰”）与系统原生分享面板的主线程协调器。
@MainActor
final class ProximitySessionShareCoordinator: NSObject, UIActivityItemsConfigurationProviding {
    private let snapshotBox = SessionSnapshotBox()
    private var cachedKey: String?
    private var cachedConfiguration: UIActivityItemsConfiguration?

    nonisolated var activityItemsConfiguration: (any UIActivityItemsConfigurationReading)? {
        snapshotBox.currentConfiguration()
    }

    /// 更新当前窗口可隔空分享的会话描述符与懒加载闭包；当会话元数据键未变时直接复用缓存的 `UIActivityItemsConfiguration`。
    func update(
        descriptor: ShareableSessionDescriptor?,
        eligible: Bool,
        loadSession: @escaping @Sendable (UUID) async throws -> ChatSession
    ) {
        let shareable = eligible ? descriptor.flatMap { $0.messageCount > 0 ? $0 : nil } : nil
        let nextKey = shareable.map { "\($0.id.uuidString):\($0.title):\($0.messageCount):\($0.updatedAtTs)" }
        if nextKey == cachedKey {
            snapshotBox.update(descriptor: shareable, eligible: eligible, configuration: cachedConfiguration)
            attachToActiveScenes(configuration: eligible ? cachedConfiguration : nil)
            return
        }
        cachedKey = nextKey
        cachedConfiguration = shareable.map {
            Self.makeLazyConfiguration(descriptor: $0, snapshotBox: snapshotBox, loadSession: loadSession)
        }
        snapshotBox.update(descriptor: shareable, eligible: eligible, configuration: cachedConfiguration)
        attachToActiveScenes(configuration: cachedConfiguration)
    }

    /// 清空缓存的分享配置并从所有活跃 `UIWindowScene` 卸载靠近分享源（如进入空对话、设置页或未鉴权态时）。
    func purgeCachedConfiguration() {
        cachedKey = nil
        cachedConfiguration = nil
        snapshotBox.update(descriptor: nil, eligible: false, configuration: nil)
        attachToActiveScenes(configuration: nil)
    }

    private func attachToActiveScenes(configuration: UIActivityItemsConfiguration?) {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            windowScene.activityItemsConfigurationSource = self
            for window in windowScene.windows where window.isKeyWindow {
                window.rootViewController?.activityItemsConfiguration = configuration
            }
        }
    }

    private static func makeLazyConfiguration(
        descriptor: ShareableSessionDescriptor,
        snapshotBox: SessionSnapshotBox,
        loadSession: @escaping @Sendable (UUID) async throws -> ChatSession
    ) -> UIActivityItemsConfiguration {
        let displayTitle = descriptor.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Nuwa 对话"
            : descriptor.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = NuwaShareTypes.sanitizedFileStem(for: displayTitle)
        let fallbackId = descriptor.id

        let provider = NSItemProvider()
        provider.suggestedName = stem
        provider.registerFileRepresentation(
            forTypeIdentifier: NuwaShareTypes.sessionUTI,
            fileOptions: [],
            visibility: .all
        ) { completion in
            Task.detached(priority: .userInitiated) {
                do {
                    let targetId = snapshotBox.currentDescriptor()?.id ?? fallbackId
                    let session = try await loadSession(targetId)
                    let fileURL = try NuwaShareTypes.writeTemporarySessionArchive(for: session)
                    completion(fileURL, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }

        let config = UIActivityItemsConfiguration(itemProviders: [provider])
        config.metadataProvider = { key in
            switch key {
            case .title:
                return displayTitle
            case .messageBody:
                return "Nuwa 对话记录（\(descriptor.messageCount) 条消息）"
            default:
                return nil
            }
        }
        let iconImage = UIImage(named: "NuwaLogo")
        config.perItemMetadataProvider = { _, key in
            guard key == .linkPresentationMetadata else { return nil }
            let metadata = LPLinkMetadata()
            metadata.title = displayTitle
            metadata.originalURL = URL(fileURLWithPath: "/\(stem).\(NuwaShareTypes.sessionExtension)")
            if let iconImage {
                metadata.iconProvider = NSItemProvider(object: iconImage)
            }
            return metadata
        }
        return config
    }

    private static func makeConfiguration(
        for session: ChatSession
    ) -> UIActivityItemsConfiguration {
        let displayTitle = session.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Nuwa 对话"
            : session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = NuwaShareTypes.sanitizedFileStem(for: displayTitle)

        let provider = NSItemProvider()
        provider.suggestedName = stem
        provider.registerFileRepresentation(
            forTypeIdentifier: NuwaShareTypes.sessionUTI,
            fileOptions: [],
            visibility: .all
        ) { completion in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let fileURL = try NuwaShareTypes.writeTemporarySessionArchive(for: session)
                    completion(fileURL, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }

        let config = UIActivityItemsConfiguration(itemProviders: [provider])
        config.metadataProvider = { key in
            switch key {
            case .title:
                return displayTitle
            case .messageBody:
                return "Nuwa 对话记录（\(session.messages.count) 条消息）"
            default:
                return nil
            }
        }
        let iconImage = UIImage(named: "NuwaLogo")
        config.perItemMetadataProvider = { _, key in
            guard key == .linkPresentationMetadata else { return nil }
            let metadata = LPLinkMetadata()
            metadata.title = displayTitle
            metadata.originalURL = URL(fileURLWithPath: "/\(stem).\(NuwaShareTypes.sessionExtension)")
            if let iconImage {
                metadata.iconProvider = NSItemProvider(object: iconImage)
            }
            return metadata
        }
        return config
    }

    /// Opens the native iOS share sheet (supports AirDrop / 碰一碰 / WeChat / Files) for any conversation.
    static func presentShareSheet(for session: ChatSession) {
        let config = makeConfiguration(for: session)
        let activityVC = UIActivityViewController(activityItemsConfiguration: config)

        guard let topVC = topMostViewController() else { return }
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = topVC.view
            popover.sourceRect = CGRect(
                x: topVC.view.bounds.midX,
                y: topVC.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        topVC.present(activityVC, animated: true)
    }

    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? scenes.first?.windows.first
        var cursor = keyWindow?.rootViewController
        while let presented = cursor?.presentedViewController {
            cursor = presented
        }
        return cursor
    }
}

/// 外部打开 `.zip` 或 `.json` 文件时弹出的原生双动作选择半屏面板（“对话”解析附件 vs “导入”保护性合并历史）。
struct IncomingFileActionSheet: View {
    let request: IncomingFileRequest
    let locale: AppLocale
    let onChat: () -> Void
    let onImport: () -> Void
    let onCancel: () -> Void

    @Environment(\.nuwaFontScale) private var fontScale

    private var isEn: Bool { locale == .enUS }

    private var fileSubtitle: String {
        let sizeText = AttachmentStore.formatByteSize(request.fileSize)
        if request.isLikelyBackup {
            if request.backupSessionCount > 0 {
                return isEn
                    ? "\(sizeText) · Nuwa / DeepSeek backup (\(request.backupSessionCount) chats)"
                    : "\(sizeText) · 检测到 Nuwa / DeepSeek 对话备份（\(request.backupSessionCount) 个会话）"
            }
            return isEn
                ? "\(sizeText) · Nuwa / DeepSeek conversation backup"
                : "\(sizeText) · 检测到 Nuwa / DeepSeek 对话备份"
        }
        if request.kind == .zipArchive {
            if request.extractableFileCount > 0 {
                return isEn
                    ? "\(sizeText) · ZIP archive (\(request.extractableFileCount) files)"
                    : "\(sizeText) · 压缩包（含 \(request.extractableFileCount) 个文件）"
            }
            return isEn ? "\(sizeText) · ZIP archive" : "\(sizeText) · 压缩包文件"
        }
        return isEn ? "\(sizeText) · JSON file" : "\(sizeText) · JSON 文件"
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.nuwaBrand.opacity(0.14))
                        .frame(width: 48, height: 48)
                    Image(systemName: request.kind == .zipArchive ? "doc.zipper" : "doc.text.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Color.nuwaBrand)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(request.fileName)
                        .font(NuwaFont.bodyMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .lineLimit(2)
                    Text(fileSubtitle)
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(request.isLikelyBackup ? Color.nuwaBrandText : Color.nuwaLabelSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 8)

            VStack(spacing: 10) {
                actionRow(
                    title: isEn ? "Chat with File" : "对话",
                    subtitle: request.kind == .zipArchive
                        ? (isEn ? "Unpack readable files inside and attach to current chat" : "自动解压其中的文档、代码或图片并添加到当前对话")
                        : (isEn ? "Attach this file to the current conversation" : "将文件作为附件添加到当前对话"),
                    icon: "bubble.left.and.text.bubble.right.fill",
                    emphasized: !request.isLikelyBackup,
                    action: onChat
                )

                actionRow(
                    title: isEn ? "Import History" : "导入",
                    subtitle: isEn
                        ? "Merge into chat history (skips older, updates newer, branches conflicts)"
                        : "导入到对话历史（相同或较旧自动跳过，分叉保留双分支）",
                    icon: "square.and.arrow.down.on.square.fill",
                    emphasized: request.isLikelyBackup,
                    action: onImport
                )
            }

            Button(role: .cancel, action: onCancel) {
                Text(L10n.t("cancel", locale: locale))
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NuwaTactileButtonStyle())
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .nuwaPresentationDetents(height: min(440, max(336, 250 + 86 * fontScale)), includeMedium: true)
        .nuwaPresentationDragIndicatorVisible()
    }

    @ViewBuilder
    private func actionRow(
        title: String,
        subtitle: String,
        icon: String,
        emphasized: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(emphasized ? .white : Color.nuwaBrand)
                    .frame(width: 38, height: 38)
                    .background(
                        emphasized ? Color.nuwaBrand : Color.nuwaBrand.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(NuwaFont.bodyMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                    Text(subtitle)
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        emphasized ? Color.nuwaBrand.opacity(0.45) : Color.nuwaControlBorder,
                        lineWidth: emphasized ? 1.2 : 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.98))
    }
}
