import SwiftUI
import UIKit

/// 模块职责：将系统 `UIImagePickerController`（`.camera` 拍照模式）桥接为 SwiftUI 模态视图，并在后台线程按设备内存等级对拍摄原图进行等比降采样与 JPEG 编码。
/// 调用链与依赖：上游由 `ChatComposerView` / `InlineCameraTrayView` 全屏相机拍照入口展示；下游依赖 `ChatMemoryBudget`、`AttachmentStore.maxImageDimension` 与 `NuwaLegacyPickedImage`。
/// 核心约束：拍照完成后立即关闭模态控制器，将大图缩放与 JPEG 压缩放入 `Task.detached` + `autoreleasepool` 中执行（低内存受限设备最大边长限制为 3072px，常规设备遵循 `AttachmentStore.maxImageDimension`），编码完成后切回 `MainActor` 回调结果，避免阻塞 UI 动画或触发瞬时内存峰值崩溃。
struct CameraPickerView: UIViewControllerRepresentable {
    let onCapture: (NuwaLegacyPickedImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    /// 处理系统相机取消与拍摄完成回调，负责后台图像尺寸规整与主线程投递的协调器。
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPickerView

        init(_ parent: CameraPickerView) {
            self.parent = parent
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage
            let onCapture = parent.onCapture
            parent.dismiss()
            guard let capturedImage = image else { return }
            let maxSideLimit = CGFloat(ChatMemoryBudget.isConstrainedDevice ? 3072 : AttachmentStore.maxImageDimension)
            Task.detached(priority: .userInitiated) {
                let encoded: Data? = autoreleasepool {
                    let pixelW = capturedImage.size.width * capturedImage.scale
                    let pixelH = capturedImage.size.height * capturedImage.scale
                    let maxSide = max(pixelW, pixelH)
                    let targetSize: CGSize
                    if maxSide > maxSideLimit, maxSide > 0 {
                        let ratio = maxSideLimit / maxSide
                        targetSize = CGSize(
                            width: max(1, floor(pixelW * ratio)),
                            height: max(1, floor(pixelH * ratio))
                        )
                    } else {
                        targetSize = CGSize(width: max(1, floor(pixelW)), height: max(1, floor(pixelH)))
                    }
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    format.opaque = true
                    let downscaled = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                        capturedImage.draw(in: CGRect(origin: .zero, size: targetSize))
                    }
                    return downscaled.jpegData(compressionQuality: 0.88)
                }
                guard let data = encoded, !data.isEmpty else { return }
                let fileName = "camera_\(Int(Date().timeIntervalSince1970)).jpg"
                await MainActor.run {
                    onCapture(NuwaLegacyPickedImage(data: data, fileName: fileName))
                }
            }
        }
    }
}
