import SwiftUI
import UIKit

/// 模块职责：提供统一的导出目标选择半屏弹窗（`ExportActionSheetView`：发送给其他应用 vs 保存到本机文件 vs 可选完整私密备份，Markdown 模式下附「包含深度思考 / 包含消息时间」两个持久化开关），以及规避 SwiftUI 嵌套弹窗冲突的原生 UIKit 分享/文件导出呈现器（`ExportPresenter`）。
/// 调用链与依赖：上游由 `ChatView`、`SettingsView` 与 `SelectiveRoundsExportSheetView` 调用，Markdown 开关以 `Binding<Bool>` 绑定到 `SettingsStore`；下游驱动系统 `UIActivityViewController` 与 `UIDocumentPickerViewController`。
/// 核心约束：
/// 1. 模态退场竞态防护：`ExportPresenter.presentAfterSheetDismissal` 轮询等待正在关闭的 SwiftUI 半屏弹窗彻底完成转场动画（最多 30×45ms）后再从顶层控制器弹出系统分享或文档选择器，防止低内存设备上出现新弹窗被静默吞掉的竞态。
/// 2. 临时导出文件自动回收：凡位于 `FileManager.default.temporaryDirectory` 下的临时归档文件，在分享或导出回调结束（或找不到宿主控制器）时均异步从磁盘删除。
/// 3. 弹窗高度为固定公式（`nuwaPresentationDetents`）：Markdown 模式新增两行开关时必须同步累加高度，zip 模式高度保持不变。

/// 导出目标动作枚举：调用系统分享面板（`.share`）或调用系统文件选择器另存到本机/iCloud（`.save`）。
enum ExportDestination: Equatable {
    case share
    case save
}

/// 原生导出方式选择面板（与 Web 端 `ExportActionModal.tsx` 对齐），支持加载态防重入与可选的完整私密备份第三选项。
struct ExportActionSheetView: View {
    let title: String
    let subtitle: String?
    let locale: AppLocale
    let busyMode: ExportDestination?
    let onSelect: (ExportDestination) -> Void
    let onCancel: () -> Void
    var onSavePrivateBackup: (() -> Void)? = nil
    var supportsMarkdown: Bool = false
    var markdownSubtitle: String? = nil
    var onSelectMarkdown: ((ExportDestination) -> Void)? = nil
    /// Markdown 导出选项绑定：包含深度思考折叠块（初始值由调用方从设置传入，切换即写回持久化）。
    var markdownIncludeThinking: Binding<Bool> = .constant(MarkdownExportOptions().includeThinking)
    /// Markdown 导出选项绑定：包含用户消息发送时间（初始值由调用方从设置传入，切换即写回持久化）。
    var markdownIncludeTimestamps: Binding<Bool> = .constant(MarkdownExportOptions().includeTimestamps)
    @State private var savingPrivateBackup = false
    @State private var exportFormat: String = "zip"

    @Environment(\.nuwaFontScale) private var fontScale

    private var isBusy: Bool { busyMode != nil }
    private var isMarkdown: Bool { supportsMarkdown && exportFormat == "md" }

    var body: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(NuwaFont.navTitle(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                let shownSubtitle: String? = isMarkdown
                    ? (markdownSubtitle ?? (locale == .enUS
                        ? "Export conversation as a readable Markdown (.md) document."
                        : "将对话导出为易阅读的 Markdown (.md) 文档。"))
                    : subtitle
                if let shownSubtitle, !shownSubtitle.isEmpty {
                    Text(shownSubtitle)
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)

            if supportsMarkdown {
                Picker("", selection: $exportFormat) {
                    Text(locale == .enUS ? "Backup (.zip)" : "Nuwa 备份 (.zip)").tag("zip")
                    Text(locale == .enUS ? "Markdown (.md)" : "Markdown 文档 (.md)").tag("md")
                }
                .pickerStyle(.segmented)
                .disabled(isBusy)
            }

            if isMarkdown {
                markdownOptions
            }

            VStack(spacing: 10) {
                optionRow(
                    mode: .share,
                    title: L10n.t("exportOptionShare", locale: locale),
                    subtitle: isMarkdown
                        ? (locale == .enUS ? "Share the .md document with another app" : "将 .md 文档发送给其他应用")
                        : L10n.t("exportOptionShareDesc", locale: locale),
                    icon: "square.and.arrow.up",
                    action: isMarkdown ? { onSelectMarkdown?(.share) } : nil
                )
                optionRow(
                    mode: .save,
                    title: L10n.t("exportOptionSave", locale: locale),
                    subtitle: isMarkdown
                        ? (locale == .enUS ? "Save the .md document to Files" : "将 .md 文档保存到文件")
                        : L10n.t("exportOptionSaveDesc", locale: locale),
                    icon: "folder.badge.plus",
                    action: isMarkdown ? { onSelectMarkdown?(.save) } : nil
                )
                if let onSavePrivateBackup, !isMarkdown {
                    optionRow(
                        mode: .save,
                        title: locale == .enUS ? "Save complete backup to Files" : "保存完整备份到文件",
                        subtitle: locale == .enUS
                            ? "Includes available originals, summaries and pinned memories. Choose a private location."
                            : "包含可用的原件、摘要和固定记忆，请选择私密位置保存。",
                        icon: "lock.doc",
                        action: onSavePrivateBackup,
                        isPrivateBackup: true
                    )
                }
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
            .disabled(isBusy)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 12)
        // 基础高度 + 完整备份第三行（仅 zip）+ 格式切换器（支持 Markdown 时）+ Markdown 选项两行开关（仅 md 模式）
        .nuwaPresentationDetents(
            height: min(440, max(300, 224 + 78 * fontScale))
                + (onSavePrivateBackup == nil || isMarkdown ? 0 : 100)
                + (supportsMarkdown ? 48 : 0)
                + (isMarkdown ? 96 : 0),
            includeMedium: true
        )
        .nuwaPresentationDragIndicatorVisible()
    }

    /// Markdown 模式专属的两行导出选项开关（包含深度思考 / 包含消息时间），绑定到调用方传入的设置值，切换即持久化；导出进行中禁用。
    private var markdownOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: markdownIncludeThinking) {
                Text(locale == .enUS ? "Include deep thinking" : "包含深度思考")
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
            }
            .tint(Color.nuwaBrand)
            .accessibilityIdentifier("nuwa.export.toggle.markdownIncludeThinking")
            Toggle(isOn: markdownIncludeTimestamps) {
                Text(locale == .enUS ? "Include message time" : "包含消息时间")
                    .font(NuwaFont.controlMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
            }
            .tint(Color.nuwaBrand)
            .accessibilityIdentifier("nuwa.export.toggle.markdownIncludeTimestamps")
        }
        .padding(.horizontal, 14)
        .disabled(isBusy)
    }

    @ViewBuilder
    private func optionRow(
        mode: ExportDestination,
        title: String,
        subtitle: String,
        icon: String,
        action: (() -> Void)? = nil,
        isPrivateBackup: Bool = false
    ) -> some View {
        let isActive = busyMode == mode && savingPrivateBackup == isPrivateBackup
        Button {
            savingPrivateBackup = isPrivateBackup
            if let action { action() } else { onSelect(mode) }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.nuwaBrand.opacity(0.14))
                        .frame(width: 38, height: 38)
                    if isActive {
                        ProgressView()
                            .controlSize(.small)
                            .tint(Color.nuwaBrand)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color.nuwaBrand)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(isActive ? L10n.t("exporting", locale: locale) : title)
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
                    .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.98))
        .disabled(isBusy)
    }
}

/// 在主线程安全查找当前活跃窗口顶层控制器并弹出 `UIActivityViewController` 或 `UIDocumentPickerViewController` 的无状态呈现器。
@MainActor
enum ExportPresenter {
    private static var activeDocumentDelegate: DocumentExportDelegate?

    /// Waits until any currently-dismissing SwiftUI modal sheet finishes transitioning before presenting
    /// `UIActivityViewController` or `UIDocumentPickerViewController`, preventing silent drop races on 4GB devices.
    static func presentAfterSheetDismissal(
        fileURL: URL,
        destination: ExportDestination,
        onFinished: @escaping (_ completed: Bool) -> Void
    ) {
        Task { @MainActor in
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 45_000_000)
                if let top = topMostViewController(skipDismissing: false),
                   !top.isBeingDismissed,
                   !top.isBeingPresented,
                   top.transitionCoordinator == nil {
                    break
                }
            }
            present(fileURL: fileURL, destination: destination, onFinished: onFinished)
        }
    }

    static func present(
        fileURL: URL,
        destination: ExportDestination,
        onFinished: @escaping (_ completed: Bool) -> Void
    ) {
        let cleanupTempFile = {
            let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
            let file = fileURL.standardizedFileURL
            let rootPrefix = tempRoot.path.hasSuffix("/") ? tempRoot.path : tempRoot.path + "/"
            guard file.path.hasPrefix(rootPrefix) else { return }
            DispatchQueue.global(qos: .utility).async {
                try? FileManager.default.removeItem(at: file)
                let parent = file.deletingLastPathComponent().standardizedFileURL
                let parentIsDirectChild = parent.deletingLastPathComponent().standardizedFileURL.path == tempRoot.path
                guard parent.path != tempRoot.path, parentIsDirectChild else { return }
                let leftover = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? ["kept"]
                if leftover.isEmpty {
                    try? FileManager.default.removeItem(at: parent)
                }
            }
        }
        guard let presenter = topMostViewController(skipDismissing: true) else {
            cleanupTempFile()
            onFinished(false)
            return
        }
        switch destination {
        case .share:
            let activityVC = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
            activityVC.completionWithItemsHandler = { _, completed, _, _ in
                cleanupTempFile()
                onFinished(completed)
            }
            if let popover = activityVC.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(
                    x: presenter.view.bounds.midX,
                    y: presenter.view.bounds.midY,
                    width: 1,
                    height: 1
                )
                popover.permittedArrowDirections = []
            }
            presenter.present(activityVC, animated: true)

        case .save:
            let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
            let delegate = DocumentExportDelegate { completed in
                activeDocumentDelegate = nil
                cleanupTempFile()
                onFinished(completed)
            }
            activeDocumentDelegate = delegate
            picker.delegate = delegate
            picker.presentationController?.delegate = delegate
            if let popover = picker.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(
                    x: presenter.view.bounds.midX,
                    y: presenter.view.bounds.midY,
                    width: 1,
                    height: 1
                )
                popover.permittedArrowDirections = []
            }
            presenter.present(picker, animated: true)
            if picker.presentingViewController == nil && presenter.presentedViewController == nil {
                activeDocumentDelegate = nil
            }
        }
    }

    private static func topMostViewController(skipDismissing: Bool = true) -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? scenes.first?.windows.first
        var cursor = keyWindow?.rootViewController
        while let presented = cursor?.presentedViewController {
            if skipDismissing && presented.isBeingDismissed {
                break
            }
            cursor = presented
        }
        return cursor
    }

    private final class DocumentExportDelegate: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private let onFinished: (Bool) -> Void
        private var didFinish = false

        init(onFinished: @escaping (Bool) -> Void) {
            self.onFinished = onFinished
        }

        private func finish(_ completed: Bool) {
            guard !didFinish else { return }
            didFinish = true
            onFinished(completed)
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(!urls.isEmpty)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(false)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            finish(false)
        }
    }
}
