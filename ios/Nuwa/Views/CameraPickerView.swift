import SwiftUI
import UIKit

/// Native iOS camera capture sheet wrapping `UIImagePickerController` (`.camera`).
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
