import Photos
import PhotosUI
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// 模块职责：实现聊天底部主输入栏（`ChatComposerView`），集成多行自适应输入框、待发附件缩略图状态条、深度思考/联网搜索胶囊开关、附件抽屉（含近期相册横向速选条）、内嵌实时相机托盘及双入口“按住说话”手势状态机。
/// 调用链与依赖：上游由 `ChatView` 底部安全区/悬浮层挂载；下游依赖 `RecentPhotosStore`、`InlineCameraTrayView` / `InlineCameraSessionController`、`CameraPickerView`、`AttachmentThumbnail`、`CameraSendIntent` 及自定义非拦截手势探针 `ComposerPressRecognizer`。
/// 核心约束：
/// 1. 编辑器触控零干扰：玻璃卡片按压缩放仅作用于 `allowsHitTesting(false)` 背景层，文本输入区通过 `ComposerTouchProbeOverlay` 在宿主根视图挂载 `cancelsTouchesInView = false` 的旁路手势识别器，保证原生光标拖拽与文本选区几何位置完全静止；仅在未聚焦且输入为空时长按满 0.21s 才接管为按住说话。
/// 2. 互斥抽屉与内存回收：键盘聚焦、附件面板（`isAttachmentPanelOpen`）与内嵌相机（`isInlineCameraOpen`）三者严格互斥。未点「使用照片」或发送就收起加号/相机托盘时丢弃未确认拍照，并取消在途 iCloud 原图请求；附件槽位已满时不启动原图下载。
/// 3. 拍照自动发送安全绑定：仅显式使用照片或点击发送才提交预览。直接发送时构造绑定 `(photo, sessionID, providerID, draftSnapshot)` 的 `CameraSendIntent`，会话或渠道中途切换立即调用 `cancelCameraSend()` 阻断跨会话误发。
struct ChatComposerView: View {
    @Binding var text: String
    let attachments: [DraftAttachment]
    let sessionID: UUID?
    let providerID: UUID
    @Binding var thinkingEnabled: Bool
    let searchEnabled: Bool
    let searchProvider: WebSearchProvider
    let onToggleSearch: () -> Void
    let onSelectSearch: (WebSearchProvider) -> Void
    let onSearchSettings: () -> Void
    @Binding var isAttachmentPanelOpen: Bool
    @Binding var isInlineCameraOpen: Bool
    let locale: AppLocale
    let hasActiveCredential: Bool
    let canSend: Bool
    let isGenerating: Bool
    let isRecording: Bool
    let isTranscribing: Bool
    let isHoldToTalk: Bool
    let hapticFeedbackEnabled: Bool
    let allowPressEffect: Bool
    let isBusyNow: () -> Bool
    let onSend: () -> Void
    let onStop: () -> Void
    let onStartHoldVoice: () -> Void
    let onHoldCancelChange: (Bool) -> Void
    let onReleaseHoldVoice: () -> Void
    let beginPhotoSelection: @MainActor () -> PhotoSelection
    let onPickFiles: () -> Void
    let onRetryAttachment: (String) -> Void
    let onRemoveAttachment: (String) -> Void
    let onRequireCredential: () -> Void
    let onToast: (String) -> Void

    @FocusState private var isFocused: Bool
    @State private var legacyFocused = false
    @State private var pressing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale
    @State private var showPhotoPicker = false
    @State private var showCameraPicker = false
    @StateObject private var recentPhotos = RecentPhotosStore()
    @StateObject private var inlineCameraController = InlineCameraSessionController()
    @State private var pendingCapturedPhoto: InlineCapturedPhoto?
    @State private var autoSend: CameraSendIntent?
    @State private var pickingPhotoIds: Set<String> = []
    @State private var voiceBtnHoldWorkItem: DispatchWorkItem?
    @State private var voiceBtnHolding = false
    @State private var voiceBtnLastCancel = false
    @State private var voiceBtnTouchActive = false
    @State private var isHoldBarMode = false
    @State private var holdBarPressing = false
    @State private var holdBarLastCancel = false

    private static let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)

    private var isHoldOverlayActive: Bool {
        isHoldToTalk && (isRecording || isTranscribing)
    }

    private var effectiveCanSend: Bool {
        if canSend { return true }
        guard pendingCapturedPhoto != nil,
              !isGenerating,
              hasActiveCredential,
              attachments.allSatisfy({ $0.status == .done })
        else { return false }
        return true
    }

    private var hasTextContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasAttachmentOrPendingPhoto: Bool {
        !attachments.isEmpty || pendingCapturedPhoto != nil
    }

    var body: some View {
        VStack(spacing: 8) {
            VStack(spacing: 0) {
                // Draft attachments strip (cached thumbnails + status/retry/remove)
                if !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachments) { item in
                                draftAttachmentChip(item)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                    }
                }

                // Dedicated "按住说话" bar mode OR TextField
                if isHoldBarMode && !hasAttachmentOrPendingPhoto && !hasTextContent {
                    holdToTalkBar
                    Rectangle()
                        .fill(Color.nuwaControlBorder)
                        .frame(height: 0.6)
                        .frame(maxWidth: .infinity)
                } else if #available(iOS 16.0, *) {
                    let canHoldInput = allowPressEffect && !isFocused && text.isEmpty && !isGenerating && !isRecording && !isTranscribing
                    TextField(L10n.t("placeholder", locale: locale), text: $text, axis: .vertical)
                        .focused($isFocused)
                        .accessibilityIdentifier("nuwa.composer.input")
                        .lineLimit(1...6)
                        .font(NuwaFont.body(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .submitLabel(.return)
                        .frame(minHeight: max(36, 20 + 16 * fontScale), alignment: .topLeading)
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                        .background {
                            ComposerTouchProbeOverlay(
                                isEnabled: allowPressEffect,
                                enableHoldToTalk: canHoldInput,
                                hapticEnabled: hapticFeedbackEnabled,
                                canStartHoldTalk: { !isBusyNow() },
                                onPressChange: { pressing = $0 },
                                onTapFocus: {
                                    if !isFocused { isFocused = true }
                                },
                                onStartHoldTalk: {
                                    beginHoldVoiceFromComposer()
                                },
                                onHoldCancelChange: onHoldCancelChange,
                                onReleaseHoldTalk: onReleaseHoldVoice
                            )
                        }
                } else {
                    let canHoldLegacy = allowPressEffect && !legacyFocused && text.isEmpty && !isGenerating && !isRecording && !isTranscribing
                    NuwaLegacyMultilineTextField(
                        placeholder: L10n.t("placeholder", locale: locale),
                        text: $text,
                        uiFont: UIFont.systemFont(ofSize: 16 * fontScale),
                        minLines: 1,
                        maxLines: 6,
                        isFocused: $legacyFocused
                    )
                    .frame(minHeight: max(36, 20 + 16 * fontScale), alignment: .topLeading)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .background {
                        ComposerTouchProbeOverlay(
                            isEnabled: allowPressEffect,
                            enableHoldToTalk: canHoldLegacy,
                            hapticEnabled: hapticFeedbackEnabled,
                            canStartHoldTalk: { !isBusyNow() },
                            onPressChange: { pressing = $0 },
                            onTapFocus: {
                                if !legacyFocused { legacyFocused = true }
                            },
                            onStartHoldTalk: {
                                beginHoldVoiceFromComposer()
                            },
                            onHoldCancelChange: onHoldCancelChange,
                            onReleaseHoldTalk: onReleaseHoldVoice
                        )
                    }
                }

                // Keep the 31 pt pills flexible and reserve two independent 44 pt hit targets.
                HStack(spacing: 0) {
                    HStack(spacing: 8) {
                        togglePill(
                            title: L10n.t("thinking", locale: locale),
                            systemImage: "atom",
                            selected: thinkingEnabled
                        ) {
                            if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                            withAnimation(.easeInOut(duration: 0.16)) {
                                thinkingEnabled.toggle()
                            }
                        }
                        .accessibilityIdentifier("nuwa.composer.thinkingToggle")

                        togglePill(
                            title: searchEnabled && searchProvider != .native
                                ? searchProvider.label(english: locale == .enUS) : L10n.t("search", locale: locale),
                            systemImage: "globe",
                            selected: searchEnabled
                        ) {
                            if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                            onToggleSearch()
                        }
                        .contextMenu {
                            ForEach(WebSearchProvider.allCases) { provider in
                                Button { onSelectSearch(provider) } label: {
                                    Label(provider.label(english: locale == .enUS),
                                          systemImage: provider == searchProvider ? "checkmark" : "globe")
                                }
                            }
                            Divider()
                            Button(action: onSearchSettings) {
                                Label(locale == .enUS ? "Search & tools" : "搜索与工具", systemImage: "gearshape")
                            }
                        }
                        .accessibilityHint(searchProvider.label(english: locale == .enUS))
                        .accessibilityIdentifier("nuwa.composer.searchToggle")
                    }

                    Spacer(minLength: 10)

                    // One trailing action slot. A selected image also counts as a sendable draft.
                    let hasPayload = hasTextContent || hasAttachmentOrPendingPhoto
                    HStack(spacing: 4) {
                        attachmentMenuButton
                        Group {
                            if isGenerating { stopButton }
                            else if hasPayload { sendButton }
                            else { voiceOrKeyboardButton }
                        }
                        .transition(.identity)
                    }
                    .fixedSize()
                    .transaction { transaction in transaction.animation = nil }
                }
                // The larger targets use the old padding. Keep the row height and trailing glyph center.
                .padding(.leading, 12)
                .padding(.trailing, 5)
                .padding(.top, isHoldBarMode ? 3.5 : 1.5)
                .padding(.bottom, 5.5)
            }
            .background {
                // The card is decorative. On iOS 26 a contentShape on the whole stack
                // becomes the attachment button's accessibility frame when the action changes.
                // Keep the text editor's hit area and selection geometry stationary.
                Color.clear
                    .nuwaGlassCard(cornerRadius: 24, tint: colorScheme == .dark ? .white.opacity(0.08) : nil)
                    .scaleEffect(pressing && !reduceMotion ? 0.968 : 1)
                    .animation(
                        pressing
                            ? .spring(response: 0.16, dampingFraction: 0.72)
                            : .spring(response: 0.32, dampingFraction: 0.58),
                        value: pressing
                    )
                    .allowsHitTesting(false)
            }

            if isInlineCameraOpen {
                InlineCameraTrayView(
                    controller: inlineCameraController,
                    capturedPhoto: $pendingCapturedPhoto,
                    locale: locale,
                    hapticFeedbackEnabled: hapticFeedbackEnabled,
                    onUsePhoto: { captured in
                        commitCapturedPhoto(captured, autoSendAfterReady: false)
                    },
                    onClose: {
                        discardUnconfirmedCapture()
                    },
                    onOpenSystemCamera: {
                        pendingCapturedPhoto = nil
                        isInlineCameraOpen = false
                        if UIImagePickerController.isSourceTypeAvailable(.camera) {
                            showCameraPicker = true
                        }
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if isAttachmentPanelOpen {
                attachmentDrawerPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .opacity(isHoldOverlayActive ? 0 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isHoldOverlayActive)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: isAttachmentPanelOpen)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86), value: isInlineCameraOpen)
        .nuwaOnChange(of: allowPressEffect && !isRecording) { enabled in
            if !enabled { pressing = false }
        }
        .nuwaOnChange(of: isFocused) { focused in
            if focused {
                handleEditorFocused()
            }
        }
        .nuwaOnChange(of: legacyFocused) { focused in
            if focused {
                handleEditorFocused()
            }
        }
        .nuwaOnChange(of: isAttachmentPanelOpen) { open in
            if open {
                isFocused = false
                legacyFocused = false
                if isInlineCameraOpen {
                    isInlineCameraOpen = false
                }
                let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                if status == .authorized || status == .limited {
                    recentPhotos.loadRecentPhotos(limit: 16)
                }
            } else {
                pickingPhotoIds.removeAll()
                recentPhotos.cancelAllFullImages()
                recentPhotos.purgeThumbnails()
            }
        }
        .nuwaOnChange(of: isInlineCameraOpen) { open in
            if open {
                isFocused = false
                legacyFocused = false
                if isAttachmentPanelOpen {
                    isAttachmentPanelOpen = false
                }
            } else {
                pendingCapturedPhoto = nil
                recentPhotos.cancelAllFullImages()
                inlineCameraController.stopSession()
            }
        }
        .nuwaOnChange(of: canSend) { _ in
            checkAutoSendAfterPhotoReady()
        }
        .nuwaOnChange(of: attachments) { _ in checkAutoSendAfterPhotoReady() }
        .nuwaOnChange(of: text) { _ in checkAutoSendAfterPhotoReady() }
        .nuwaOnChange(of: sessionID) { _ in cancelCameraSend() }
        .nuwaOnChange(of: providerID) { _ in cancelCameraSend() }
        .onDisappear { cancelCameraSend() }
        .nuwaOnChange(of: isGenerating) { generating in
            if generating {
                voiceBtnHoldWorkItem?.cancel()
                voiceBtnHoldWorkItem = nil
                voiceBtnHolding = false
            }
            checkAutoSendAfterPhotoReady()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            recentPhotos.purgeThumbnails()
        }
        .modifier(ComposerPhotoPickerModifier(isPresented: $showPhotoPicker, beginSelection: beginPhotoSelection))
        .fullScreenCover(isPresented: $showCameraPicker) {
            CameraPickerView { captured in
                acceptCameraPhoto(captured)
            }
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private func draftAttachmentChip(_ item: DraftAttachment) -> some View {
        ZStack(alignment: .topTrailing) {
            AttachmentThumbnail(file: item.file, pointSize: 56) { image in
                if let uiImg = image {
                    Image(uiImage: uiImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(Color.nuwaBrandText)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.file.name)
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(Color.nuwaLabelPrimary)
                                .lineLimit(1)
                            Text(statusSubtitle(item))
                                .font(NuwaFont.sized(10, scale: fontScale))
                                .foregroundStyle(isFailed(item.status) ? .red : Color.nuwaLabelTertiary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 56)
                    .frame(maxWidth: 160)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .overlay {
                if item.status == .uploading {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black.opacity(0.35))
                        .overlay(ProgressView().tint(.white).controlSize(.small))
                } else if isFailed(item.status) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.red.opacity(0.28))
                        .overlay {
                            Button {
                                onRetryAttachment(item.id)
                            } label: {
                                Image(systemName: "arrow.clockwise.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                        }
                }
            }

            Button {
                onRemoveAttachment(item.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white, Color.black.opacity(0.65))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.86))
            .offset(x: 6, y: -6)
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
    }

    private func isFailed(_ status: DraftUploadStatus) -> Bool {
        if case .failed = status { return true }
        return false
    }

    private func statusSubtitle(_ item: DraftAttachment) -> String {
        switch item.status {
        case .uploading: return "上传中..."
        case .done: return AttachmentStore.formatByteSize(item.file.size)
        case .failed: return "失败，点击重试"
        }
    }

    @ViewBuilder
    private func togglePill(
        title: String,
        systemImage: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let fillColor: Color = selected ? Color.nuwaToggleActiveFill : Color.clear
        let borderColor: Color = selected
            ? Color.nuwaToggleActiveBorder
            : (colorScheme == .dark
                ? Color.white.opacity(0.15)
                : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.11))
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(NuwaFont.sized(13.5, weight: .medium, scale: fontScale))
                Text(title)
                    .font(NuwaFont.sized(13, weight: .medium, scale: fontScale))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
            .padding(.horizontal, fontScale > 1.2 ? 8 : 10.5)
            .frame(height: 31)
            .background(fillColor, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(borderColor, lineWidth: 0.9)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.95))
        .accessibilityValue(selected ? "on" : "off")
    }

    private var holdToTalkBar: some View {
        Text(locale == .enUS ? "Hold to Talk" : "按住说话")
            .font(.system(size: 16 * fontScale, weight: .medium))
            .foregroundStyle(isGenerating ? Color.nuwaLabelTertiary : Color.nuwaLabelPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(holdBarPressing ? Color.nuwaControlFill : Color.clear)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        guard !isGenerating && !isRecording && !isTranscribing && !isBusyNow() else { return }
                        if !holdBarPressing {
                            holdBarPressing = true
                            holdBarLastCancel = false
                            if hapticFeedbackEnabled { Self.mediumImpact.impactOccurred() }
                            beginHoldVoiceFromComposer()
                        } else {
                            let cancelNow = value.translation.height < -62
                            if cancelNow != holdBarLastCancel {
                                holdBarLastCancel = cancelNow
                                if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                                onHoldCancelChange(cancelNow)
                            }
                        }
                    }
                    .onEnded { _ in
                        guard holdBarPressing else { return }
                        holdBarPressing = false
                        onReleaseHoldVoice()
                    }
            )
    }

    private var attachmentMenuButton: some View {
        Button {
            guard hasActiveCredential else {
                isAttachmentPanelOpen = false
                isInlineCameraOpen = false
                onRequireCredential()
                return
            }
            if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
            if isInlineCameraOpen {
                discardUnconfirmedCapture()
                dismissEditorKeyboard()
                isAttachmentPanelOpen = true
                return
            }
            if !isAttachmentPanelOpen {
                dismissEditorKeyboard()
            }
            isAttachmentPanelOpen.toggle()
        } label: {
            NuwaCircledComposerGlyph(
                kind: .plus,
                color: isAttachmentPanelOpen ? Color.nuwaBrandText : Color.nuwaLabelPrimary
            )
            .rotationEffect(.degrees(isAttachmentPanelOpen ? 45 : 0))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isAttachmentPanelOpen)
            .frame(width: 30, height: 30)
            .composerActionTarget()
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
        .accessibilityIdentifier("nuwa.composer.attachmentButton")
        .accessibilityLabel("上传文件")
    }

    private var attachmentDrawerPanel: some View {
        VStack(spacing: 10) {
            if !recentPhotos.isLoading && PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                Button {
                    recentPhotos.loadRecentPhotos(limit: 16)
                } label: {
                    Label(locale == .enUS ? "Show recent photos" : "显示最近照片", systemImage: "photo.stack")
                        .font(.subheadline).frame(maxWidth: .infinity, minHeight: 42)
                }
                .accessibilityIdentifier("nuwa.composer.recentPhotos")
            }
            if recentPhotos.isLoading || !recentPhotos.items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if recentPhotos.isLoading && recentPhotos.items.isEmpty {
                            ForEach(0..<4, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.nuwaControlFill)
                                    .frame(width: 72, height: 72)
                            }
                        } else {
                            ForEach(recentPhotos.items) { photo in
                                recentPhotoTile(photo)
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                }
            }

            HStack(spacing: 10) {
                attachmentActionCard(
                    title: L10n.t("uploadCamera", locale: locale),
                    systemImage: "camera"
                ) {
                    isAttachmentPanelOpen = false
                    guard hasActiveCredential else {
                        onRequireCredential()
                        return
                    }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        dismissEditorKeyboard()
                        pendingCapturedPhoto = nil
                        isInlineCameraOpen = true
                    } else {
                        onToast(locale == .enUS ? "Camera is not available on this device" : "当前设备不支持拍照")
                    }
                }

                attachmentActionCard(
                    title: L10n.t("uploadGallery", locale: locale),
                    systemImage: "photo.on.rectangle"
                ) {
                    isAttachmentPanelOpen = false
                    guard hasActiveCredential else {
                        onRequireCredential()
                        return
                    }
                    showPhotoPicker = true
                }
                .accessibilityIdentifier("nuwa.composer.gallery")

                attachmentActionCard(
                    title: L10n.t("uploadDocument", locale: locale),
                    systemImage: "paperclip"
                ) {
                    isAttachmentPanelOpen = false
                    guard hasActiveCredential else {
                        onRequireCredential()
                        return
                    }
                    onPickFiles()
                }
                .accessibilityIdentifier("nuwa.composer.documents")
            }
        }
        .padding(12)
        .background {
            Color.clear
                .nuwaGlassCard(cornerRadius: 24, tint: colorScheme == .dark ? .white.opacity(0.06) : nil)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func recentPhotoTile(_ photo: RecentPhotoAsset) -> some View {
        let matchedAttachment = attachments.first(where: { $0.sourcePhotoAssetId == photo.id })
        let picked = matchedAttachment != nil
        let picking = pickingPhotoIds.contains(photo.id)

        Button {
            if picking {
                recentPhotos.cancelFullImage(assetId: photo.id)
                pickingPhotoIds.remove(photo.id)
                return
            }
            if let existing = matchedAttachment {
                if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                onRemoveAttachment(existing.id)
                return
            }
            guard hasActiveCredential else {
                isAttachmentPanelOpen = false
                onRequireCredential()
                return
            }
            guard RecentPhotosStore.canStartOriginalLoad(
                existingAttachments: attachments.count,
                inFlight: pickingPhotoIds.count
            ) else {
                onToast(locale == .enUS
                    ? "Up to \(AttachmentStore.maxCount) files"
                    : "上传文件最多支持 \(AttachmentStore.maxCount) 个")
                return
            }
            if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
            let assetId = photo.id
            pickingPhotoIds.insert(assetId)
            let batch = beginPhotoSelection()
            Task { @MainActor in
                let loaded = await recentPhotos.loadFullImageData(assetId: assetId)
                defer { batch.finish(); pickingPhotoIds.remove(assetId) }
                guard pickingPhotoIds.contains(assetId) else { return }
                switch loaded {
                case .ready(let data, let fileName):
                    await batch.receive(data, fileName, assetId)
                case .failed:
                    batch.failed("最近照片")
                case .cancelled:
                    break
                }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumb = recentPhotos.thumbnails[photo.id] {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.nuwaControlFill
                    }
                }
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .opacity(picking ? 0.55 : 1)

                if picking {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                        .frame(width: 72, height: 72)
                }

                ZStack {
                    Circle()
                        .fill(picked ? Color.nuwaBrand : Color.black.opacity(0.32))
                        .frame(width: 22, height: 22)
                    Circle()
                        .strokeBorder(Color.white.opacity(0.92), lineWidth: 1.4)
                        .frame(width: 22, height: 22)
                    if picked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .padding(5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.95))
        .accessibilityLabel(photo.fileName)
    }

    @ViewBuilder
    private func attachmentActionCard(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Text(title)
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 76)
            .background(Color.nuwaControlFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.96))
    }

    private func handleEditorFocused() {
        if isAttachmentPanelOpen {
            isAttachmentPanelOpen = false
        }
        if isInlineCameraOpen {
            discardUnconfirmedCapture()
        }
    }

    /// 收起加号或相机托盘时丢掉未确认预览，并取消尚未写入草稿的 iCloud 原图任务。
    private func discardUnconfirmedCapture() {
        pendingCapturedPhoto = nil
        pickingPhotoIds.removeAll()
        recentPhotos.cancelAllFullImages()
        if isInlineCameraOpen {
            isInlineCameraOpen = false
        }
    }

    private func commitCapturedPhoto(_ captured: InlineCapturedPhoto, autoSendAfterReady: Bool) {
        pendingCapturedPhoto = nil
        isInlineCameraOpen = false
        let identifier = "camera_\(captured.id.uuidString)"
        autoSend = autoSendAfterReady ? CameraSendIntent(
            photo: identifier, session: sessionID, provider: providerID,
            draft: DraftEntry(text: text, attachments: attachments)
        ) : nil
        acceptCameraPhoto(NuwaLegacyPickedImage(data: captured.jpegData, fileName: captured.fileName), source: identifier)
    }

    private func cancelCameraSend() {
        autoSend = nil
        pendingCapturedPhoto = nil
        isInlineCameraOpen = false
        inlineCameraController.stopSession()
    }

    private func acceptCameraPhoto(_ image: NuwaLegacyPickedImage, source: String? = nil) {
        let batch = beginPhotoSelection()
        Task { @MainActor in
            defer { batch.finish() }
            await batch.receive(image.data, image.fileName, source)
        }
    }

    private func checkAutoSendAfterPhotoReady() {
        guard let intent = autoSend else { return }
        let action = intent.check(
            session: sessionID, provider: providerID, current: DraftEntry(text: text, attachments: attachments),
            canSend: canSend, busy: isGenerating
        )
        guard action != .wait else { return }
        autoSend = nil
        if action == .send { onSend() }
    }

    private func beginHoldVoiceFromComposer() {
        guard !isBusyNow() else { return }
        dismissEditorKeyboard()
        isAttachmentPanelOpen = false
        if isInlineCameraOpen {
            discardUnconfirmedCapture()
        }
        onStartHoldVoice()
    }

    private func dismissEditorKeyboard() {
        isFocused = false
        legacyFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    @ViewBuilder
    private var voiceOrKeyboardButton: some View {
        if isHoldBarMode {
            Button {
                if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                isHoldBarMode = false
                DispatchQueue.main.async {
                    if #available(iOS 16.0, *) {
                        isFocused = true
                    } else {
                        legacyFocused = true
                    }
                }
            } label: {
                NuwaCircledComposerGlyph(kind: .keyboard, color: Color.nuwaLabelPrimary)
                    .frame(width: 30, height: 30)
                    .composerActionTarget()
            }
            .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
            .accessibilityLabel(locale == .enUS ? "Switch to keyboard" : "切换键盘输入")
            .accessibilityIdentifier("nuwa.composer.keyboardButton")
        } else {
            NuwaCircledComposerGlyph(
                kind: .voice,
                color: isGenerating ? Color.nuwaLabelSecondary : Color.nuwaLabelPrimary
            )
            .frame(width: 30, height: 30)
            .scaleEffect(voiceBtnTouchActive && !reduceMotion ? 0.90 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.72), value: voiceBtnTouchActive)
            .composerActionTarget()
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        if !voiceBtnTouchActive {
                            voiceBtnTouchActive = true
                            voiceBtnHolding = false
                            voiceBtnLastCancel = false
                            if !isGenerating && !isRecording && !isTranscribing && !isBusyNow() {
                                let busyCheck = isBusyNow
                                let work = DispatchWorkItem {
                                    guard voiceBtnTouchActive, !busyCheck() else {
                                        voiceBtnHolding = false
                                        voiceBtnHoldWorkItem = nil
                                        return
                                    }
                                    voiceBtnHolding = true
                                    if hapticFeedbackEnabled { Self.mediumImpact.impactOccurred() }
                                    beginHoldVoiceFromComposer()
                                }
                                voiceBtnHoldWorkItem?.cancel()
                                voiceBtnHoldWorkItem = work
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.185, execute: work)
                            }
                        } else if voiceBtnHolding {
                            let cancelNow = value.translation.height < -62
                            if cancelNow != voiceBtnLastCancel {
                                voiceBtnLastCancel = cancelNow
                                if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                                onHoldCancelChange(cancelNow)
                            }
                        } else if hypot(value.translation.width, value.translation.height) > 22 {
                            voiceBtnHoldWorkItem?.cancel()
                            voiceBtnHoldWorkItem = nil
                        }
                    }
                    .onEnded { value in
                        let wasActive = voiceBtnTouchActive
                        let wasHolding = voiceBtnHolding
                        voiceBtnTouchActive = false
                        voiceBtnHolding = false
                        voiceBtnHoldWorkItem?.cancel()
                        voiceBtnHoldWorkItem = nil
                        guard wasActive else { return }
                        if wasHolding {
                            onReleaseHoldVoice()
                        } else if hypot(value.translation.width, value.translation.height) <= 24 {
                            // Single-tap: dismiss keyboard and switch to "按住说话" bar mode
                            if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                            dismissEditorKeyboard()
                            isAttachmentPanelOpen = false
                            if isInlineCameraOpen {
                                discardUnconfirmedCapture()
                            }
                            isHoldBarMode = true
                        }
                    }
            )
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(locale == .enUS ? "Voice input. Tap to switch modes or hold to speak." : "语音输入，单击切换按住说话，长按直接说话发送")
            .accessibilityIdentifier("nuwa.composer.voiceButton")
        }
    }

    private var sendButton: some View {
        Button {
            dismissEditorKeyboard()
            isAttachmentPanelOpen = false
            if let captured = pendingCapturedPhoto {
                commitCapturedPhoto(captured, autoSendAfterReady: true)
            } else {
                isInlineCameraOpen = false
                onSend()
            }
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background((effectiveCanSend && !isRecording && !isTranscribing) ? Color.nuwaBrand : Color.nuwaBrand.opacity(0.35), in: Circle())
                .composerActionTarget()
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
        .disabled(!effectiveCanSend || isRecording || isTranscribing)
        .accessibilityIdentifier("nuwa.composer.sendButton")
        .accessibilityLabel("发送")
    }

    private var stopButton: some View {
        Button(action: onStop) {
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(Color.white)
                .frame(width: 10.5, height: 10.5)
                .frame(width: 30, height: 30)
                .background(Color.nuwaBrand, in: Circle())
                .composerActionTarget()
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
        .accessibilityIdentifier("nuwa.composer.stopButton")
        .accessibilityLabel("停止生成")
    }
}

private extension View {
    /// Keep transforms on the glyph inside a stable target, including the voice drag gesture.
    func composerActionTarget() -> some View {
        frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

/// 使用 `Canvas` 矢量绘制输入栏右侧圆形线框功能图标（加号附件、声波语音、点阵键盘）。
private struct NuwaCircledComposerGlyph: View {
    enum Kind {
        case plus
        case voice
        case keyboard
    }

    let kind: Kind
    let color: Color

    var body: some View {
        Canvas { context, size in
            let stroke: CGFloat = 1.65
            let ringDiameter = min(min(size.width, size.height), 23.5)
            let r = (ringDiameter - stroke) / 2.0
            let cx = size.width / 2.0
            let cy = size.height / 2.0
            let circleRect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
            context.stroke(Path(ellipseIn: circleRect), with: .color(color), lineWidth: stroke)

            switch kind {
            case .plus:
                let arm = r * 0.43
                var hPath = Path()
                hPath.move(to: CGPoint(x: cx - arm, y: cy))
                hPath.addLine(to: CGPoint(x: cx + arm, y: cy))
                hPath.move(to: CGPoint(x: cx, y: cy - arm))
                hPath.addLine(to: CGPoint(x: cx, y: cy + arm))
                context.stroke(hPath, with: .color(color), style: StrokeStyle(lineWidth: stroke, lineCap: .round))

            case .voice:
                let originX = cx - r * 0.34
                let dotR = stroke * 0.60
                context.fill(
                    Path(ellipseIn: CGRect(x: originX - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)),
                    with: .color(color)
                )
                var arc1 = Path()
                arc1.addArc(
                    center: CGPoint(x: originX, y: cy),
                    radius: r * 0.36,
                    startAngle: .degrees(-42),
                    endAngle: .degrees(42),
                    clockwise: false
                )
                context.stroke(arc1, with: .color(color), style: StrokeStyle(lineWidth: stroke * 0.90, lineCap: .round))

                var arc2 = Path()
                arc2.addArc(
                    center: CGPoint(x: originX, y: cy),
                    radius: r * 0.66,
                    startAngle: .degrees(-44),
                    endAngle: .degrees(44),
                    clockwise: false
                )
                context.stroke(arc2, with: .color(color), style: StrokeStyle(lineWidth: stroke * 0.90, lineCap: .round))

            case .keyboard:
                let keyR: CGFloat = 0.95
                let colStep = r * 0.28
                let row1Y = cy - r * 0.24
                let row2Y = cy + r * 0.02
                for col in 0..<4 {
                    let kx = cx + (CGFloat(col) - 1.5) * colStep
                    context.fill(
                        Path(ellipseIn: CGRect(x: kx - keyR, y: row1Y - keyR, width: keyR * 2, height: keyR * 2)),
                        with: .color(color)
                    )
                    context.fill(
                        Path(ellipseIn: CGRect(x: kx - keyR, y: row2Y - keyR, width: keyR * 2, height: keyR * 2)),
                        with: .color(color)
                    )
                }
                let barHalfW = r * 0.34
                let barY = cy + r * 0.31
                var barPath = Path()
                barPath.move(to: CGPoint(x: cx - barHalfW, y: barY))
                barPath.addLine(to: CGPoint(x: cx + barHalfW, y: barY))
                context.stroke(barPath, with: .color(color), style: StrokeStyle(lineWidth: stroke * 0.88, lineCap: .round))
            }
        }
    }
}

/// 在不拦截 `TextField`/`UITextView` 原生点击与选词手势的前提下，旁路监听按压回弹与空框长按说话的桥接层。
private struct ComposerTouchProbeOverlay: UIViewRepresentable {
    let isEnabled: Bool
    var enableHoldToTalk: Bool = false
    var hapticEnabled: Bool = true
    var canStartHoldTalk: (() -> Bool)? = nil
    let onPressChange: (Bool) -> Void
    let onTapFocus: () -> Void
    var onStartHoldTalk: (() -> Void)?
    var onHoldCancelChange: ((Bool) -> Void)?
    var onReleaseHoldTalk: (() -> Void)?

    func makeUIView(context: Context) -> ComposerTouchProbeView {
        let view = ComposerTouchProbeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.update(
            isEnabled: isEnabled,
            enableHoldToTalk: enableHoldToTalk,
            hapticEnabled: hapticEnabled,
            canStartHoldTalk: canStartHoldTalk,
            onPressChange: onPressChange,
            onTapFocus: onTapFocus,
            onStartHoldTalk: onStartHoldTalk,
            onHoldCancelChange: onHoldCancelChange,
            onReleaseHoldTalk: onReleaseHoldTalk
        )
        return view
    }

    func updateUIView(_ uiView: ComposerTouchProbeView, context: Context) {
        uiView.update(
            isEnabled: isEnabled,
            enableHoldToTalk: enableHoldToTalk,
            hapticEnabled: hapticEnabled,
            canStartHoldTalk: canStartHoldTalk,
            onPressChange: onPressChange,
            onTapFocus: onTapFocus,
            onStartHoldTalk: onStartHoldTalk,
            onHoldCancelChange: onHoldCancelChange,
            onReleaseHoldTalk: onReleaseHoldTalk
        )
    }

    static func dismantleUIView(_ uiView: ComposerTouchProbeView, coordinator: ()) {
        uiView.detachRecognizer()
    }
}

/// 负责向上查找所属宿主根视图并挂载/卸载 `ComposerPressRecognizer` 的零交互探测视图。
private final class ComposerTouchProbeView: UIView {
    private let recognizer = ComposerPressRecognizer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        recognizer.targetView = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        isEnabled: Bool,
        enableHoldToTalk: Bool,
        hapticEnabled: Bool,
        canStartHoldTalk: (() -> Bool)?,
        onPressChange: @escaping (Bool) -> Void,
        onTapFocus: @escaping () -> Void,
        onStartHoldTalk: (() -> Void)?,
        onHoldCancelChange: ((Bool) -> Void)?,
        onReleaseHoldTalk: (() -> Void)?
    ) {
        recognizer.isProbeEnabled = isEnabled
        recognizer.enableHoldToTalk = enableHoldToTalk
        recognizer.hapticEnabled = hapticEnabled
        recognizer.canStartHoldTalk = canStartHoldTalk
        if !enableHoldToTalk {
            recognizer.cancelPendingHoldTimer()
        }
        recognizer.onPressChange = onPressChange
        recognizer.onTapFocus = onTapFocus
        recognizer.onStartHoldTalk = onStartHoldTalk
        recognizer.onHoldCancelChange = onHoldCancelChange
        recognizer.onReleaseHoldTalk = onReleaseHoldTalk
    }

    func detachRecognizer() {
        recognizer.cancelPendingRelease()
        recognizer.view?.removeGestureRecognizer(recognizer)
    }

    private func resolveHostingRootView() -> UIView? {
        var responder: UIResponder? = superview
        var topVC: UIViewController?
        while let current = responder {
            if let vc = current as? UIViewController, vc.view.window != nil {
                topVC = vc
            }
            responder = current.next
        }
        return topVC?.view ?? window
    }

    private func attachRecognizerIfNeeded() {
        guard window != nil, let host = resolveHostingRootView() else { return }
        if recognizer.view !== host {
            recognizer.view?.removeGestureRecognizer(recognizer)
            host.addGestureRecognizer(recognizer)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detachRecognizer()
        } else {
            attachRecognizerIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil && recognizer.view == nil {
            attachRecognizerIfNeeded()
        }
    }
}

/// 自定义非阻塞触摸识别器：短按保障至少 85ms 弹簧按压视觉反馈并辅助聚焦，空框长按超过 210ms 切换为独占的按住说话与上滑 62pt 取消手势。
private final class ComposerPressRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    weak var targetView: UIView?
    var isProbeEnabled = true
    var enableHoldToTalk = false
    var hapticEnabled = true
    var canStartHoldTalk: (() -> Bool)?
    var onPressChange: ((Bool) -> Void)?
    var onTapFocus: (() -> Void)?
    var onStartHoldTalk: (() -> Void)?
    var onHoldCancelChange: ((Bool) -> Void)?
    var onReleaseHoldTalk: (() -> Void)?

    private var startWindowPoint: CGPoint = .zero
    private var pressStartTime: CFTimeInterval = 0
    private var activeTouch: UITouch?
    private var releaseWorkItem: DispatchWorkItem?
    private var holdTimerWorkItem: DispatchWorkItem?
    private var isHoldingTalk = false
    private var lastHoldCancel = false
    private static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private static let lightImpact = UIImpactFeedbackGenerator(style: .light)

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func cancelPendingHoldTimer() {
        holdTimerWorkItem?.cancel()
        holdTimerWorkItem = nil
    }

    func cancelPendingRelease() {
        releaseWorkItem?.cancel()
        releaseWorkItem = nil
        cancelPendingHoldTimer()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        isHoldingTalk
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        !isHoldingTalk
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard activeTouch == nil else { return }
        guard isProbeEnabled,
              let targetView,
              targetView.window != nil,
              !targetView.isHidden,
              targetView.alpha > 0.01,
              touches.count == 1,
              let touch = touches.first,
              targetView.bounds.contains(touch.location(in: targetView))
        else {
            state = .failed
            return
        }

        cancelPendingRelease()
        activeTouch = touch
        isHoldingTalk = false
        lastHoldCancel = false
        cancelsTouchesInView = false
        startWindowPoint = touch.location(in: nil)
        pressStartTime = CACurrentMediaTime()
        onPressChange?(true)

        if enableHoldToTalk && (canStartHoldTalk?() ?? true) {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard self.activeTouch != nil,
                      self.isProbeEnabled,
                      self.enableHoldToTalk,
                      self.canStartHoldTalk?() ?? true else {
                    self.isHoldingTalk = false
                    self.holdTimerWorkItem = nil
                    return
                }
                self.isHoldingTalk = true
                self.cancelsTouchesInView = true
                self.state = .began
                self.onPressChange?(false)
                if self.hapticEnabled { Self.mediumImpact.impactOccurred() }
                self.onStartHoldTalk?()
            }
            holdTimerWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.21, execute: work)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        let current = touch.location(in: nil)
        if isHoldingTalk {
            let dy = current.y - startWindowPoint.y
            let cancelNow = dy < -62
            if cancelNow != lastHoldCancel {
                lastHoldCancel = cancelNow
                if hapticEnabled { Self.lightImpact.impactOccurred() }
                onHoldCancelChange?(cancelNow)
            }
            state = .changed
            return
        }
        if hypot(current.x - startWindowPoint.x, current.y - startWindowPoint.y) > 16 {
            endPress(immediately: true, focus: false)
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        if isHoldingTalk {
            isHoldingTalk = false
            cancelsTouchesInView = false
            activeTouch = nil
            cancelPendingRelease()
            onReleaseHoldTalk?()
            state = .ended
            return
        }
        endPress(immediately: false, focus: isProbeEnabled)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        if isHoldingTalk {
            isHoldingTalk = false
            cancelsTouchesInView = false
            activeTouch = nil
            cancelPendingRelease()
            onReleaseHoldTalk?()
            state = .cancelled
            return
        }
        endPress(immediately: true, focus: false)
        state = .failed
    }

    override func reset() {
        super.reset()
        if activeTouch != nil {
            endPress(immediately: true, focus: false)
        }
    }

    private func endPress(immediately: Bool, focus: Bool) {
        activeTouch = nil
        cancelPendingRelease()

        if focus {
            onTapFocus?()
        }

        if immediately {
            onPressChange?(false)
            return
        }

        let elapsed = CACurrentMediaTime() - pressStartTime
        let remaining = max(0, 0.085 - elapsed)
        if remaining <= 0.004 {
            onPressChange?(false)
        } else {
            let item = DispatchWorkItem { [weak self] in
                self?.releaseWorkItem = nil
                self?.onPressChange?(false)
            }
            releaseWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: item)
        }
    }
}

/// 兼容 iOS 15（`NuwaLegacyPhotoPicker`）与 iOS 16+（原生 `PhotosPicker`）的多图选择视图修饰器（单次上限 9 张）。
private struct ComposerPhotoPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let beginSelection: @MainActor () -> PhotoSelection

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.modifier(ModernPhotoPickerModifier(isPresented: $isPresented, beginSelection: beginSelection))
        } else {
            content.sheet(isPresented: $isPresented) {
                NuwaLegacyPhotoPicker(selectionLimit: 9, beginSelection: beginSelection)
            }
        }
    }
}

/// 基于 iOS 16+ `PhotosPicker` 的异步 `Transferable` 图片数据批量读取与 `PhotoSelection` 投递修饰器。
@available(iOS 16.0, *)
private struct ModernPhotoPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let beginSelection: @MainActor () -> PhotoSelection
    @State private var selectedPhotoItems: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPresented,
                selection: $selectedPhotoItems,
                maxSelectionCount: 9,
                matching: .images
            )
            .nuwaOnChange(of: selectedPhotoItems) { items in
                guard !items.isEmpty else { return }
                let batch = items
                let selection = beginSelection()
                selectedPhotoItems = []
                Task(priority: .userInitiated) { @MainActor in
                    defer { selection.finish() }
                    for (idx, item) in batch.enumerated() {
                        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                        let name = "photo_\(Int(Date().timeIntervalSince1970))_\(idx).\(ext)"
                        if let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty {
                            await selection.receive(data, name, nil)
                        } else {
                            selection.failed(name)
                        }
                    }
                }
            }
    }
}
