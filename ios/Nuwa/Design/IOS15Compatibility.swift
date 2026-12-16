import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct LegacyGridColumnWidths: PreferenceKey {
    static var defaultValue: [Int: CGFloat] { [:] }

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: max)
    }
}

struct NuwaLegacyGrid<Content: View>: View {
    let verticalSpacing: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var columnWidths: [Int: CGFloat] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: verticalSpacing, content: content)
            .environment(\.legacyGridColumnWidths, columnWidths)
            .onPreferenceChange(LegacyGridColumnWidths.self) { columnWidths = $0 }
            .transformPreference(LegacyGridColumnWidths.self) { $0.removeAll() }
    }
}

private struct LegacyGridColumnWidthsKey: EnvironmentKey {
    static let defaultValue: [Int: CGFloat] = [:]
}

private extension EnvironmentValues {
    var legacyGridColumnWidths: [Int: CGFloat] {
        get { self[LegacyGridColumnWidthsKey.self] }
        set { self[LegacyGridColumnWidthsKey.self] = newValue }
    }
}

struct NuwaLegacyGridCell<Content: View>: View {
    let column: Int
    var alignment: Alignment = .leading
    @ViewBuilder let content: () -> Content
    @Environment(\.legacyGridColumnWidths) private var columnWidths

    var body: some View {
        content()
            .fixedSize(horizontal: true, vertical: false)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: LegacyGridColumnWidths.self, value: [column: geometry.size.width])
                }
            }
            .frame(minWidth: columnWidths[column], alignment: alignment)
    }
}

// MARK: - onChange compatibility (iOS 15 - 26)

private struct LegacyOnChangeWithOldModifier<Value: Equatable>: ViewModifier {
    let value: Value
    let action: (Value, Value) -> Void
    @State private var previous: Value

    init(value: Value, action: @escaping (Value, Value) -> Void) {
        self.value = value
        self.action = action
        self._previous = State(initialValue: value)
    }

    func body(content: Content) -> some View {
        content.onChange(of: value) { newValue in
            let oldValue = previous
            previous = newValue
            action(oldValue, newValue)
        }
    }
}

extension View {
    @ViewBuilder
    func nuwaOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }

    @ViewBuilder
    func nuwaOnChange<V: Equatable>(of value: V, perform action: @escaping (V, V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value) { oldValue, newValue in
                action(oldValue, newValue)
            }
        } else {
            self.modifier(LegacyOnChangeWithOldModifier(value: value, action: action))
        }
    }

    @ViewBuilder
    func nuwaPresentationDetents(height: CGFloat, includeMedium: Bool = false) -> some View {
        if #available(iOS 16.0, *) {
            if includeMedium {
                self.presentationDetents([.height(height), .medium])
            } else {
                self.presentationDetents([.height(height)])
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func nuwaPresentationDragIndicatorVisible() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDragIndicator(.visible)
        } else {
            self
        }
    }

    @ViewBuilder
    func nuwaScrollDismissesKeyboardInteractively() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }

    @ViewBuilder
    func nuwaGeometryGroup() -> some View {
        if #available(iOS 17.0, *) {
            self.geometryGroup()
        } else {
            self
        }
    }
}

// MARK: - UnevenRoundedRectangle compatibility (iOS 15+)

struct NuwaUnevenRoundedRectangle: Shape {
    var topLeadingRadius: CGFloat = 0
    var bottomLeadingRadius: CGFloat = 0
    var bottomTrailingRadius: CGFloat = 0
    var topTrailingRadius: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let tl = min(min(topLeadingRadius, h / 2), w / 2)
        let tr = min(min(topTrailingRadius, h / 2), w / 2)
        let bl = min(min(bottomLeadingRadius, h / 2), w / 2)
        let br = min(min(bottomTrailingRadius, h / 2), w / 2)

        var path = Path()
        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        path.addArc(
            center: CGPoint(x: rect.maxX - br, y: rect.maxY - br),
            radius: br,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        path.addArc(
            center: CGPoint(x: rect.minX + bl, y: rect.maxY - bl),
            radius: bl,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        path.addArc(
            center: CGPoint(x: rect.minX + tl, y: rect.minY + tl),
            radius: tl,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

// MARK: - iOS 15 Multi-line Auto-Growing TextView (fallback for TextField(..., axis: .vertical))

struct NuwaLegacyMultilineTextField: View {
    let placeholder: String
    @Binding var text: String
    var uiFont: UIFont
    var minLines: Int = 1
    var maxLines: Int = 6
    var isFocused: Binding<Bool>? = nil

    @State private var measuredHeight: CGFloat = 24

    private var lineHeight: CGFloat { max(18, ceil(uiFont.lineHeight)) }
    private var minHeight: CGFloat { max(24, CGFloat(minLines) * lineHeight + 4) }
    private var maxHeight: CGFloat { max(minHeight, CGFloat(maxLines) * lineHeight + 8) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(Font(uiFont))
                    .foregroundStyle(Color.nuwaLabelTertiary)
                    .padding(.top, 2)
                    .padding(.leading, 1)
                    .allowsHitTesting(false)
            }
            NuwaLegacyTextViewRepresentable(
                text: $text,
                measuredHeight: $measuredHeight,
                uiFont: uiFont,
                maxHeight: maxHeight,
                isFocused: isFocused
            )
            .frame(height: min(maxHeight, max(minHeight, measuredHeight)))
        }
    }
}

private final class NuwaAutoSizingUITextView: UITextView {
    var onLayoutWidthChanged: (() -> Void)?
    var onMovedToWindow: (() -> Void)?
    private var lastLayoutWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            onLayoutWidthChanged?()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onMovedToWindow?()
        }
    }
}

private struct NuwaLegacyTextViewRepresentable: UIViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let uiFont: UIFont
    let maxHeight: CGFloat
    let isFocused: Binding<Bool>?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> NuwaAutoSizingUITextView {
        let tv = NuwaAutoSizingUITextView()
        let coordinator = context.coordinator
        tv.delegate = coordinator
        tv.backgroundColor = .clear
        tv.font = uiFont
        tv.textColor = UIColor.label
        tv.textContainerInset = UIEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.onLayoutWidthChanged = { [weak tv, weak coordinator] in
            guard let tv, let coordinator else { return }
            coordinator.parent.recalcHeight(tv, coordinator: coordinator)
        }
        tv.onMovedToWindow = { [weak tv, weak coordinator] in
            guard let tv, let coordinator else { return }
            if coordinator.lastDrivenFocus && !tv.isFirstResponder && tv.window != nil {
                DispatchQueue.main.async {
                    if coordinator.lastDrivenFocus && !tv.isFirstResponder && tv.window != nil {
                        tv.becomeFirstResponder()
                    }
                }
            }
        }
        return tv
    }

    func updateUIView(_ uiView: NuwaAutoSizingUITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if uiView.font != uiFont {
            uiView.font = uiFont
        }
        // Preserve active CJK marked-text composition while typing unless externally cleared.
        if uiView.text != text && (uiView.markedTextRange == nil || text.isEmpty) {
            uiView.text = text
        }
        if let focusBinding = isFocused {
            let wantsFocus = focusBinding.wrappedValue
            // Only drive UIKit responder changes when SwiftUI explicitly changed `isFocused`
            // (`wantsFocus != coordinator.lastDrivenFocus`). Never counteract UIKit's own
            // synchronous keyboard safe-area layout pass during user tap / endEditing!
            if wantsFocus != coordinator.lastDrivenFocus {
                coordinator.lastDrivenFocus = wantsFocus
                if wantsFocus && !uiView.isFirstResponder {
                    DispatchQueue.main.async { [weak uiView, weak coordinator] in
                        guard let uiView, let coordinator,
                              coordinator.lastDrivenFocus,
                              !uiView.isFirstResponder,
                              uiView.window != nil
                        else { return }
                        uiView.becomeFirstResponder()
                    }
                } else if !wantsFocus && uiView.isFirstResponder {
                    DispatchQueue.main.async { [weak uiView, weak coordinator] in
                        guard let uiView, let coordinator,
                              !coordinator.lastDrivenFocus,
                              uiView.isFirstResponder
                        else { return }
                        uiView.resignFirstResponder()
                    }
                }
            }
        }
        recalcHeight(uiView, coordinator: coordinator)
    }

    fileprivate func recalcHeight(_ tv: UITextView, coordinator: Coordinator) {
        let width = tv.bounds.width
        guard width > 1 else { return }
        let fitted = tv.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let clamped = min(maxHeight, max(24, ceil(fitted)))
        let shouldScroll = fitted > maxHeight + 1
        if tv.isScrollEnabled != shouldScroll {
            tv.isScrollEnabled = shouldScroll
        }
        if abs(measuredHeight - clamped) > 0.5 && abs(coordinator.lastReportedHeight - clamped) > 0.5 {
            coordinator.lastReportedHeight = clamped
            DispatchQueue.main.async {
                if abs(self.measuredHeight - clamped) > 0.5 {
                    self.measuredHeight = clamped
                }
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: NuwaLegacyTextViewRepresentable
        var lastDrivenFocus: Bool
        var lastReportedHeight: CGFloat = 0

        init(_ parent: NuwaLegacyTextViewRepresentable) {
            self.parent = parent
            self.lastDrivenFocus = parent.isFocused?.wrappedValue ?? false
        }

        func textViewDidChange(_ textView: UITextView) {
            let newText = textView.text ?? ""
            if parent.text != newText {
                parent.text = newText
            }
            parent.recalcHeight(textView, coordinator: self)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            lastDrivenFocus = true
            if let focus = parent.isFocused, !focus.wrappedValue {
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView, textView.isFirstResponder else { return }
                    self.lastDrivenFocus = true
                    if self.parent.isFocused?.wrappedValue == false {
                        self.parent.isFocused?.wrappedValue = true
                    }
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            lastDrivenFocus = false
            if let focus = parent.isFocused, focus.wrappedValue {
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView, !textView.isFirstResponder else { return }
                    self.lastDrivenFocus = false
                    if self.parent.isFocused?.wrappedValue == true {
                        self.parent.isFocused?.wrappedValue = false
                    }
                }
            }
        }
    }
}

// MARK: - iOS 15 PHPickerViewController wrapper (fallback for PhotosPicker)

struct NuwaLegacyPickedImage: Sendable {
    let data: Data
    let fileName: String
}

struct NuwaLegacyPhotoPicker: UIViewControllerRepresentable {
    let selectionLimit: Int
    let beginSelection: @MainActor () -> PhotoSelection
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = selectionLimit
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: NuwaLegacyPhotoPicker

        init(_ parent: NuwaLegacyPhotoPicker) {
            self.parent = parent
        }

        @MainActor func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let selection = results.isEmpty ? nil : parent.beginSelection()
            parent.dismiss()
            guard let selection else { return }

            // Stream and normalize picked photos sequentially from disk representations so 9 selected
            // camera photos never sit simultaneously as uncompressed Data/UIImage buffers in 4GB RAM.
            Task.detached(priority: .userInitiated) {
                for (index, result) in results.enumerated() {
                    let provider = result.itemProvider
                    let suggested = provider.suggestedName ?? "photo_\(Int(Date().timeIntervalSince1970))_\(index)"
                    if let single = await Self.loadSingleNormalizedImage(from: provider, suggested: suggested) {
                        await selection.receive(single.data, single.fileName, nil)
                    } else {
                        await selection.failed(suggested)
                    }
                }
                await selection.finish()
            }
        }

        private static func loadSingleNormalizedImage(
            from provider: NSItemProvider,
            suggested: String
        ) async -> NuwaLegacyPickedImage? {
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                return await withCheckedContinuation { continuation in
                    provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { tempURL, _ in
                        guard let tempURL else {
                            continuation.resume(returning: nil)
                            return
                        }
                        let picked: NuwaLegacyPickedImage? = autoreleasepool {
                            guard let rawData = try? Data(contentsOf: tempURL, options: [.mappedIfSafe]),
                                  !rawData.isEmpty
                            else { return nil }
                            let ext = guessExtension(rawData)
                            let rawName = suggested.contains(".") ? suggested : "\(suggested).\(ext)"
                            let normalized = AttachmentStore.normalizeImageForUpload(data: rawData, fileName: rawName)
                            return NuwaLegacyPickedImage(data: normalized.data, fileName: normalized.fileName)
                        }
                        continuation.resume(returning: picked)
                    }
                }
            }
            if provider.canLoadObject(ofClass: UIImage.self) {
                return await withCheckedContinuation { continuation in
                    provider.loadObject(ofClass: UIImage.self) { obj, _ in
                        let picked: NuwaLegacyPickedImage? = autoreleasepool {
                            guard let image = obj as? UIImage,
                                  let jpeg = image.jpegData(compressionQuality: 0.88),
                                  !jpeg.isEmpty
                            else { return nil }
                            let normalized = AttachmentStore.normalizeImageForUpload(data: jpeg, fileName: "\(suggested).jpg")
                            return NuwaLegacyPickedImage(data: normalized.data, fileName: normalized.fileName)
                        }
                        continuation.resume(returning: picked)
                    }
                }
            }
            return nil
        }

        private static func guessExtension(_ data: Data) -> String {
            let b = [UInt8](data.prefix(12))
            if b.count >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "png" }
            if b.count >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return "gif" }
            if b.count >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 && b[8] == 0x57 { return "webp" }
            return "jpg"
        }
    }
}
