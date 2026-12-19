import AVFoundation
import ImageIO
import SwiftUI
import UIKit

/// 模块职责：实现停靠于聊天输入栏下方的圆角实时取景相机与拍后预览确认卡片（`InlineCameraTrayView`）及其后台串行会话控制器（`InlineCameraSessionController`）。
/// 调用链与依赖：上游由 `ChatComposerView` 在点击拍照按钮时展开；下游依赖系统 `AVFoundation`、`ImageIO`（`CGImageSource` 低内存缩略图直出）、`CameraCapture` 与 `ChatMemoryBudget`。
/// 核心约束：
/// 1. 线程与队列严格分离：`AVCaptureSession` 的配置、启停、前后置镜头切换、对焦及拍照委托同步全部串行运行在专用 `sessionQueue` 上；`@Published` UI 状态与拍照票据（`activePhoto` / `permissionRequest`）仅在主队列读写。
/// 2. 48MP 峰值内存免疫：禁用高分辨率直出并在后台 `autoreleasepool` 中通过 `CGImageSourceCreateThumbnailAtIndex`（`kCGImageSourceShouldCache: false`）直接按设备内存档位解码出上传图（2048/2560px）与预览图（1080/1440px），彻底规避 `UIImage(data:)` 全尺寸位图解压引发的瞬时内存暴涨。
/// 3. 生命周期联动节能：拍得照片进入预览态、视图消失或应用退至非活跃场景（`scenePhase != .active`）时立即停止 `AVCaptureSession` 释放摄像头硬件。

/// 内嵌相机拍后待确认的图像载荷（含上传用压缩 JPEG 数据与低开销预览 `UIImage`）。
struct InlineCapturedPhoto: Equatable {
    let id: UUID
    let jpegData: Data
    let previewImage: UIImage
    let fileName: String

    static func == (lhs: InlineCapturedPhoto, rhs: InlineCapturedPhoto) -> Bool {
        lhs.id == rhs.id
    }
}

/// 管理 `AVCaptureSession` 串行硬件生命周期、权限请求、前后摄切换、闪光灯循环、点按测光对焦与 `ImageIO` 降采样成像的控制器。
final class InlineCameraSessionController: NSObject, ObservableObject {
    enum PermissionState: Equatable {
        case checking
        case authorized
        case denied
        case unavailable
    }

    @Published fileprivate(set) var permissionState: PermissionState = .checking
    @Published fileprivate(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published fileprivate(set) var flashMode: AVCaptureDevice.FlashMode = .off
    @Published fileprivate(set) var isCapturing = false
    @Published fileprivate(set) var shutterFlashVisible = false
    @Published fileprivate(set) var hasMultipleCameras = false
    @Published fileprivate(set) var isFlashSupported = false

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.rankchord.nuwa.inlineCameraQueue", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private var videoDeviceInput: AVCaptureDeviceInput?
    private var isConfigured = false
    private var shouldBeRunning = false
    private var capture = CameraCapture() // sessionQueue only
    // Presentation, permission and ticket state are main-queue only.
    private var supportsAutoFlash = false
    private var permissionRequest = UUID()
    private var activePhoto: (ticket: UUID, handler: (InlineCapturedPhoto?) -> Void)?

    override init() {
        super.init()
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified
        )
        hasMultipleCameras = Set(discovery.devices.map(\.position)).count > 1
    }

    /// 校验硬件可用性与视频授权状态，授权通过后自动在后台会话队列配置并启动取景流。
    func prepareAndStart() {
        let request = UUID()
        permissionRequest = request
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            DispatchQueue.main.async {
                self.permissionState = .unavailable
            }
            return
        }

        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            DispatchQueue.main.async {
                self.permissionState = .authorized
            }
            startSession()
        case .notDetermined:
            DispatchQueue.main.async {
                self.permissionState = .checking
            }
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                DispatchQueue.main.async {
                    guard self.permissionRequest == request else { return }
                    self.permissionState = granted ? .authorized : .denied
                    if granted { self.startSession() }
                }
            }
        case .denied, .restricted:
            DispatchQueue.main.async {
                self.permissionState = .denied
            }
        @unknown default:
            DispatchQueue.main.async {
                self.permissionState = .denied
            }
        }
    }

    /// 异步启动相机预览会话（首次调用时自动完成输入输出绑定）。
    func startSession() {
        let position = cameraPosition
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.shouldBeRunning = true
            if !self.isConfigured {
                self.configureSessionLocked(position: position)
            }
            guard self.isConfigured else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    /// 立即作废在途权限与拍照票据，并在会话队列异步取消挂起拍摄、停止 `AVCaptureSession`。
    func stopSession() {
        permissionRequest = UUID()
        activePhoto = nil
        isCapturing = false
        shutterFlashVisible = false
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.capture.cancel()
            self.shouldBeRunning = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    /// 在前后置广角摄像头之间切换输入源，并同步更新镜像方向与闪光灯支持能力。
    func toggleCameraPosition() {
        let nextPosition: AVCaptureDevice.Position = (cameraPosition == .back) ? .front : .back
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = Self.selectDevice(for: nextPosition),
                  let newInput = try? AVCaptureDeviceInput(device: device)
            else { return }

            self.session.beginConfiguration()
            if let currentInput = self.videoDeviceInput {
                self.session.removeInput(currentInput)
            }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoDeviceInput = newInput
            } else if let currentInput = self.videoDeviceInput, self.session.canAddInput(currentInput) {
                self.session.addInput(currentInput)
            }
            self.updatePhotoConnectionLocked(position: nextPosition)
            self.session.commitConfiguration()

            let flashAvail = device.isFlashAvailable && self.photoOutput.supportedFlashModes.contains(.on)
            let supportsAuto = self.photoOutput.supportedFlashModes.contains(.auto)
            DispatchQueue.main.async {
                self.supportsAutoFlash = supportsAuto
                self.cameraPosition = nextPosition
                self.isFlashSupported = flashAvail
                if !flashAvail {
                    self.flashMode = .off
                }
            }
        }
    }

    /// 在“关闭 -> 自动（若支持） -> 开启 -> 关闭”之间循环切换闪光灯模式。
    func cycleFlashMode() {
        guard isFlashSupported else {
            flashMode = .off
            return
        }
        let next: AVCaptureDevice.FlashMode
        switch flashMode {
        case .off:
            next = supportsAutoFlash ? .auto : .on
        case .auto:
            next = .on
        case .on:
            next = .off
        @unknown default:
            next = .off
        }
        flashMode = next
    }

    /// 触发一次单飞静态照片拍摄，展示 120ms 快门白闪反馈并在完成后回调降采样后的 `InlineCapturedPhoto`。
    func capturePhoto(completion: @escaping (InlineCapturedPhoto?) -> Void) {
        guard !isCapturing else { return }
        let ticket = UUID()
        activePhoto = (ticket, completion)
        isCapturing = true
        shutterFlashVisible = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard self?.activePhoto?.ticket == ticket else { return }
            self?.shutterFlashVisible = false
        }

        let requestedFlash = flashMode
        let currentPos = cameraPosition
        let interfaceOrientation = Self.currentInterfaceOrientation()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.shouldBeRunning, self.session.isRunning else {
                DispatchQueue.main.async { self.finishPhoto(ticket: ticket, photo: nil) }
                return
            }

            self.updatePhotoConnectionLocked(position: currentPos, interfaceOrientation: interfaceOrientation)

            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.jpeg) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            } else {
                settings = AVCapturePhotoSettings()
            }
            if self.photoOutput.supportedFlashModes.contains(requestedFlash) {
                settings.flashMode = requestedFlash
            }
            self.capture.begin(id: settings.uniqueID, ticket: ticket)
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    /// 将归一化设备坐标点设置为连续自动对焦与连续自动曝光中心。
    func focus(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let device = self?.videoDeviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {
                // Ignore focus lock errors on unsupported lenses.
            }
        }
    }

    private func configureSessionLocked(position: AVCaptureDevice.Position) {
        guard let device = Self.selectDevice(for: position) ?? Self.selectDevice(for: .back) ?? Self.selectDevice(for: .front),
              let input = try? AVCaptureDeviceInput(device: device)
        else {
            DispatchQueue.main.async {
                self.permissionState = .unavailable
            }
            return
        }

        session.beginConfiguration()
        // `.photo` delivers crisp stills while ImageIO downsamples safely without 48MP uncompressed spikes.
        if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        } else if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        if session.canAddInput(input) {
            session.addInput(input)
            videoDeviceInput = input
        }
        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.isHighResolutionCaptureEnabled = false
        }
        let actualPosition = device.position
        updatePhotoConnectionLocked(position: actualPosition)
        session.commitConfiguration()
        isConfigured = true

        let flashAvail = device.isFlashAvailable && photoOutput.supportedFlashModes.contains(.on)
        let supportsAuto = photoOutput.supportedFlashModes.contains(.auto)
        DispatchQueue.main.async {
            self.supportsAutoFlash = supportsAuto
            self.cameraPosition = actualPosition
            self.isFlashSupported = flashAvail
            if !flashAvail {
                self.flashMode = .off
            }
        }
    }

    private func updatePhotoConnectionLocked(
        position: AVCaptureDevice.Position,
        interfaceOrientation: UIInterfaceOrientation? = nil
    ) {
        guard let connection = photoOutput.connection(with: .video) else { return }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = (position == .front)
        }
        let orientation = interfaceOrientation ?? .portrait
        Self.applyOrientation(orientation, to: connection)
    }

    fileprivate static func applyOrientation(_ orientation: UIInterfaceOrientation, to connection: AVCaptureConnection) {
        if #available(iOS 17.0, *) {
            let angle: CGFloat
            switch orientation {
            case .landscapeRight: angle = 0
            case .landscapeLeft: angle = 180
            case .portraitUpsideDown: angle = 270
            default: angle = 90
            }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else if connection.isVideoOrientationSupported {
            switch orientation {
            case .landscapeRight: connection.videoOrientation = .landscapeRight
            case .landscapeLeft: connection.videoOrientation = .landscapeLeft
            case .portraitUpsideDown: connection.videoOrientation = .portraitUpsideDown
            default: connection.videoOrientation = .portrait
            }
        }
    }

    fileprivate static func currentInterfaceOrientation() -> UIInterfaceOrientation {
        if Thread.isMainThread {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.first(where: { $0.activationState == .foregroundActive })?.interfaceOrientation
                ?? scenes.first?.interfaceOrientation
                ?? .portrait
        }
        var result: UIInterfaceOrientation = .portrait
        DispatchQueue.main.sync {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            result = scenes.first(where: { $0.activationState == .foregroundActive })?.interfaceOrientation
                ?? scenes.first?.interfaceOrientation
                ?? .portrait
        }
        return result
    }

    private static func selectDevice(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) {
            return wide
        }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: position
        ).devices.first
    }
}

extension InlineCameraSessionController: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let id = photo.resolvedSettings.uniqueID
        let data = error == nil ? photo.fileDataRepresentation() : nil
        sessionQueue.async { self.capture.receive(id: id, data: data) }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        let id = resolvedSettings.uniqueID
        sessionQueue.async { [weak self] in
            guard let self, let result = self.capture.finish(id: id, failed: error != nil) else { return }
            guard let data = result.data, !data.isEmpty else {
                DispatchQueue.main.async { self.finishPhoto(ticket: result.ticket, photo: nil) }
                return
            }
            self.preparePreview(data, ticket: result.ticket)
        }
    }

    private func finishPhoto(ticket: UUID, photo: InlineCapturedPhoto?) {
        guard let pending = activePhoto, pending.ticket == ticket else { return }
        activePhoto = nil
        isCapturing = false
        shutterFlashVisible = false
        if photo != nil { stopSession() }
        pending.handler(photo)
    }

    private func preparePreview(_ rawData: Data, ticket: UUID) {
        let uploadMaxPixel = ChatMemoryBudget.isConstrainedDevice ? 2048 : 2560
        let previewMaxPixel = ChatMemoryBudget.isConstrainedDevice ? 1080 : 1440

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let processed: InlineCapturedPhoto? = autoreleasepool {
                guard let source = CGImageSourceCreateWithData(rawData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                    return nil
                }
                let uploadOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: uploadMaxPixel
                ]
                guard let uploadCG = CGImageSourceCreateThumbnailAtIndex(source, 0, uploadOptions as CFDictionary) else {
                    return nil
                }
                let uploadUIImage = UIImage(cgImage: uploadCG)
                guard let jpegData = uploadUIImage.jpegData(compressionQuality: 0.86), !jpegData.isEmpty else {
                    return nil
                }

                let previewOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: previewMaxPixel
                ]
                let previewImage: UIImage
                if let previewCG = CGImageSourceCreateThumbnailAtIndex(source, 0, previewOptions as CFDictionary) {
                    previewImage = UIImage(cgImage: previewCG)
                } else {
                    previewImage = uploadUIImage
                }

                let fileName = "camera_\(Int(Date().timeIntervalSince1970 * 1000)).jpg"
                return InlineCapturedPhoto(
                    id: UUID(),
                    jpegData: jpegData,
                    previewImage: previewImage,
                    fileName: fileName
                )
            }

            DispatchQueue.main.async { [weak self] in
                self?.finishPhoto(ticket: ticket, photo: processed)
            }
        }
    }
}

// MARK: - Preview Layer Representable

/// 将 `AVCaptureVideoPreviewLayer` 桥接至 SwiftUI 并转换点击对焦坐标的预览表面。
private struct InlineCameraPreviewSurface: UIViewRepresentable {
    let session: AVCaptureSession
    let onTapFocus: (CGPoint, CGPoint) -> Void

    func makeUIView(context: Context) -> CameraPreviewContainerView {
        let view = CameraPreviewContainerView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onTapFocus = onTapFocus
        return view
    }

    func updateUIView(_ uiView: CameraPreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.onTapFocus = onTapFocus
        uiView.syncPreviewOrientation()
    }
}

/// 底层图层直接采用 `AVCaptureVideoPreviewLayer` 的 UIKit 容器视图，负责跟随窗口界面方向同步视频旋转角与点按坐标换算。
private final class CameraPreviewContainerView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var onTapFocus: ((CGPoint, CGPoint) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncPreviewOrientation()
    }

    func syncPreviewOrientation() {
        guard let connection = previewLayer.connection else { return }
        let orientation = window?.windowScene?.interfaceOrientation ?? InlineCameraSessionController.currentInterfaceOrientation()
        InlineCameraSessionController.applyOrientation(orientation, to: connection)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        let viewPoint = recognizer.location(in: self)
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: viewPoint)
        onTapFocus?(viewPoint, devicePoint)
    }
}

// MARK: - Inline Docked Rounded Camera & Photo Review Card

/// 内嵌于聊天输入区下方的圆角实时相机取景与拍后审核（重拍 / 使用照片）托盘视图，支持顶部抓手下滑关闭与一键跳转全屏系统相机。
struct InlineCameraTrayView: View {
    @ObservedObject var controller: InlineCameraSessionController
    @Binding var capturedPhoto: InlineCapturedPhoto?
    let locale: AppLocale
    let hapticFeedbackEnabled: Bool
    let onUsePhoto: (InlineCapturedPhoto) -> Void
    let onClose: () -> Void
    let onOpenSystemCamera: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nuwaFontScale) private var fontScale

    @State private var dragOffsetY: CGFloat = 0
    @State private var focusIndicatorPoint: CGPoint?
    @State private var focusClearWorkItem: DispatchWorkItem?

    private static let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)

    private var cardHeight: CGFloat {
        let screenH = UIScreen.main.bounds.height
        return min(376, max(284, round(screenH * 0.43)))
    }

    private var smokedControlFill: Color {
        Color(red: 0.13, green: 0.10, blue: 0.09).opacity(0.64)
    }

    var body: some View {
        ZStack {
            Color.black

            if let captured = capturedPhoto {
                capturedPhotoReviewContent(captured)
            } else {
                liveCameraContent
            }

            if controller.shutterFlashVisible {
                Color.white.opacity(0.55)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            topChromeOverlay
        }
        .frame(maxWidth: .infinity)
        .frame(height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 18, x: 0, y: 8)
        .offset(y: max(0, dragOffsetY))
        .onAppear {
            if capturedPhoto == nil {
                controller.prepareAndStart()
            }
        }
        .onDisappear {
            focusClearWorkItem?.cancel()
            controller.stopSession()
        }
        .nuwaOnChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                if capturedPhoto == nil { controller.prepareAndStart() }
            } else {
                controller.stopSession()
            }
        }
    }

    // MARK: - Top Grab Bar + Close + Options Menu

    private var topChromeOverlay: some View {
        VStack(spacing: 0) {
            ZStack {
                // Top-center translucent white grab handle (supports drag-down to dismiss)
                Capsule()
                    .fill(Color.white.opacity(0.86))
                    .frame(width: 38, height: 4.5)
                    .shadow(color: Color.black.opacity(0.25), radius: 2, x: 0, y: 1)
                    .padding(.top, 10)
                    .padding(.bottom, 22)
                    .padding(.horizontal, 44)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 6, coordinateSpace: .global)
                            .onChanged { value in
                                if value.translation.height > 0 {
                                    dragOffsetY = value.translation.height * 0.78
                                } else {
                                    dragOffsetY = 0
                                }
                            }
                            .onEnded { value in
                                if value.translation.height > 72 || value.predictedEndTranslation.height > 140 {
                                    if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                                    dragOffsetY = 0
                                    onClose()
                                } else {
                                    withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82)) {
                                        dragOffsetY = 0
                                    }
                                }
                            }
                    )
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .overlay(alignment: .topLeading) {
                Button {
                    if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(smokedControlFill, in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                        .contentShape(Circle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
                .padding(.top, 14)
                .padding(.leading, 14)
                .accessibilityLabel(locale == .enUS ? "Close camera" : "关闭相机")
            }
            .overlay(alignment: .topTrailing) {
                if capturedPhoto == nil && controller.permissionState == .authorized {
                    optionsMenuButton
                        .padding(.top, 14)
                        .padding(.trailing, 14)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private var optionsMenuButton: some View {
        Menu {
            if controller.hasMultipleCameras {
                Button {
                    if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                    controller.toggleCameraPosition()
                } label: {
                    Label(
                        locale == .enUS
                            ? (controller.cameraPosition == .back ? "Switch to Front Camera" : "Switch to Back Camera")
                            : (controller.cameraPosition == .back ? "切换前置镜头" : "切换后置镜头"),
                        systemImage: "arrow.triangle.2.circlepath.camera"
                    )
                }
            }

            if controller.isFlashSupported {
                Button {
                    if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                    controller.cycleFlashMode()
                } label: {
                    Label(flashMenuTitle, systemImage: flashMenuIcon)
                }
            }

            Button {
                if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                onOpenSystemCamera()
            } label: {
                Label(
                    locale == .enUS ? "Full-Screen System Camera" : "使用全屏系统相机",
                    systemImage: "camera.viewfinder"
                )
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(smokedControlFill, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .accessibilityLabel(locale == .enUS ? "Camera options" : "相机更多选项")
    }

    private var flashMenuTitle: String {
        switch controller.flashMode {
        case .off:
            return locale == .enUS ? "Flash: Off" : "闪光灯：已关闭"
        case .auto:
            return locale == .enUS ? "Flash: Auto" : "闪光灯：自动"
        case .on:
            return locale == .enUS ? "Flash: On" : "闪光灯：已开启"
        @unknown default:
            return locale == .enUS ? "Flash: Off" : "闪光灯：已关闭"
        }
    }

    private var flashMenuIcon: String {
        switch controller.flashMode {
        case .off: return "bolt.slash.fill"
        case .auto: return "bolt.badge.a.fill"
        case .on: return "bolt.fill"
        @unknown default: return "bolt.slash.fill"
        }
    }

    // MARK: - State 1: Live Camera Preview + Iconic Shutter

    @ViewBuilder
    private var liveCameraContent: some View {
        switch controller.permissionState {
        case .authorized:
            ZStack {
                InlineCameraPreviewSurface(session: controller.session) { viewPoint, devicePoint in
                    controller.focus(at: devicePoint)
                    showFocusReticle(at: viewPoint)
                }

                if let pt = focusIndicatorPoint {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5)
                        .frame(width: 52, height: 52)
                        .position(pt)
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 1.25).combined(with: .opacity))
                }

                VStack {
                    Spacer()
                    shutterButton
                        .padding(.bottom, 20)
                }
            }

        case .checking:
            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                Text(locale == .enUS ? "Starting camera…" : "正在启动相机…")
                    .font(NuwaFont.captionMedium(fontScale))
                    .foregroundStyle(Color.white.opacity(0.75))
            }

        case .denied:
            VStack(spacing: 14) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.8))
                Text(locale == .enUS ? "Allow camera access to take photos inline" : "需要相机权限以在此处实时取景拍照")
                    .font(NuwaFont.body(fontScale))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text(locale == .enUS ? "Open Settings" : "前往系统设置开启")
                        .font(NuwaFont.sized(14, weight: .semibold, scale: fontScale))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
            }

        case .unavailable:
            VStack(spacing: 12) {
                Image(systemName: "camera.metering.unknown")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.8))
                Text(locale == .enUS ? "Camera is not available on this device" : "当前设备不支持相机取景")
                    .font(NuwaFont.body(fontScale))
                    .foregroundStyle(Color.white.opacity(0.85))
            }
        }
    }

    private var shutterButton: some View {
        Button {
            guard !controller.isCapturing else { return }
            if hapticFeedbackEnabled { Self.mediumImpact.impactOccurred() }
            controller.capturePhoto { result in
                guard let result else { return }
                withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86)) {
                    capturedPhoto = result
                }
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.28))
                    .frame(width: 74, height: 74)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.52), lineWidth: 1.5)
                    )
                    .shadow(color: Color.black.opacity(0.24), radius: 8, x: 0, y: 3)

                Circle()
                    .fill(Color.white)
                    .frame(width: 58, height: 58)
                    .shadow(color: Color.black.opacity(0.14), radius: 3, x: 0, y: 1)
            }
            .contentShape(Circle())
        }
        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.90))
        .disabled(controller.isCapturing)
        .accessibilityLabel(locale == .enUS ? "Take photo" : "拍照")
    }

    // MARK: - State 2: Captured Photo Review (Retake / Use Photo)

    private func capturedPhotoReviewContent(_ captured: InlineCapturedPhoto) -> some View {
        GeometryReader { geo in
            ZStack {
                Image(uiImage: captured.previewImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()

                // Subtle bottom legibility gradient so "重拍" / "使用照片" pop cleanly over bright backgrounds
                VStack {
                    Spacer()
                    LinearGradient(
                        colors: [Color.black.opacity(0), Color.black.opacity(0.32)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 96)
                    .allowsHitTesting(false)
                }

                VStack {
                    Spacer()
                    HStack {
                        Button {
                            if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                capturedPhoto = nil
                            }
                            controller.startSession()
                        } label: {
                            Text(locale == .enUS ? "Retake" : "重拍")
                                .font(NuwaFont.sized(16, weight: .medium, scale: fontScale))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 24)
                                .frame(height: 46)
                                .background(
                                    Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.72),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.93))

                        Spacer()

                        Button {
                            if hapticFeedbackEnabled { Self.lightImpact.impactOccurred() }
                            onUsePhoto(captured)
                        } label: {
                            Text(locale == .enUS ? "Use Photo" : "使用照片")
                                .font(NuwaFont.sized(16, weight: .semibold, scale: fontScale))
                                .foregroundStyle(Color(white: 0.08))
                                .padding(.horizontal, 24)
                                .frame(height: 46)
                                .background(Color.white, in: Capsule())
                                .shadow(color: Color.black.opacity(0.20), radius: 10, x: 0, y: 4)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.93))
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
                }
            }
        }
    }

    private func showFocusReticle(at point: CGPoint) {
        focusClearWorkItem?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            focusIndicatorPoint = point
        }
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.2)) {
                focusIndicatorPoint = nil
            }
        }
        focusClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }
}
