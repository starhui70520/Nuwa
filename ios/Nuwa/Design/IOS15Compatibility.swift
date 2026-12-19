/// 模块职责：提供 iOS 15 至 iOS 26 跨代际 SwiftUI / UIKit 兼容层（表格列宽对齐网格、`onChange` 双参数修饰器、不规则圆角矩形、支持 CJK 组合态的自动增高多行输入框及流式降采样 `PHPickerViewController` 封装）。
/// 调用链与依赖：供聊天输入栏、Markdown 表格渲染、弹窗面板及图片附件选择器调用；相册归一化复用 `AttachmentStore.normalizeImageForUpload`。
/// 核心约束与不变量：`NuwaLegacyTextViewRepresentable` 必须在 `markedTextRange != nil` 期间跳过外部文本回写以保护中文拼音输入态，且焦点变更仅在 `wantsFocus != coordinator.lastDrivenFocus` 时异步派发以避免与 UIKit 键盘布局死循环；相册多图加载必须逐张在 `autoreleasepool` 中串行落盘归一化以防 4GB 设备 OOM。

import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 收集同一 `NuwaLegacyGrid` 内各列最大测量宽度的 `PreferenceKey`。
private struct LegacyGridColumnWidths: PreferenceKey {
    static var defaultValue: [Int: CGFloat] { [:] }

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: max)
    }
}

/// 兼容 iOS 15 的自适应列宽对齐网格容器（替代 iOS 16+ `Grid`，并在自身边界清空向上冒泡的列宽偏好以支持嵌套）。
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

/// 承载 `NuwaLegacyGrid` 各列对齐宽度的环境键。
private struct LegacyGridColumnWidthsKey: EnvironmentKey {
    static let defaultValue: [Int: CGFloat] = [:]
}

private extension EnvironmentValues {
    var legacyGridColumnWidths: [Int: CGFloat] {
        get { self[LegacyGridColumnWidthsKey.self] }
        set { self[LegacyGridColumnWidthsKey.self] = newValue }
    }
}

/// `NuwaLegacyGrid` 的单元格包装器：测量自身自然宽度上报给所属列，并以该列最大宽度作为 `minWidth` 实现跨行对齐。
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

/// 在 iOS 15/16 上通过 `@State` 缓存上一帧旧值，模拟 iOS 17+ `(oldValue, newValue)` 双参数 `onChange` 语义。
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
    /// 跨 iOS 15-26 统一无弃用警告的单参数 `onChange` 监听修饰器。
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

    /// 跨 iOS 15-26 统一提供 `(oldValue, newValue)` 回调的 `onChange` 监听修饰器。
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

    /// 在 iOS 16+ 配置半屏 Sheet 停靠高度（`presentationDetents`），iOS 15 保持默认卡片模态展示。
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

    /// 在 iOS 16+ 显式展示模态面板顶部拖拽指示条。
    @ViewBuilder
    func nuwaPresentationDragIndicatorVisible() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDragIndicator(.visible)
        } else {
            self
        }
    }

    /// 在 iOS 16+ 启用跟手下滑收起软键盘行为。
    @ViewBuilder
    func nuwaScrollDismissesKeyboardInteractively() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }

    /// 在 iOS 17+ 隔离父容器几何变换动画，避免子视图布局抖动。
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

/// 兼容 iOS 15+ 的四角独立圆角矩形 `Shape`（替代 iOS 16+ `UnevenRoundedRectangle`，自动按宽高一半钳制半径避免路径交叉）。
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

/// 兼容 iOS 15 的多行自适应高度文本输入框（替代 iOS 16+ `TextField(..., axis: .vertical)`，超过 `maxLines` 后自动切换为内部可滚动）。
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

/// 监听自身宽度变化与挂载入窗口时机的定制 `UITextView`，用于精确触发多行高度重算与延迟首响应者激活。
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

/// 将 `NuwaAutoSizingUITextView` 桥接至 SwiftUI 的包装器，负责维护双向焦点同步、CJK 拼音预编辑保护与防抖高度回传。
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

    /// 根据当前容器宽度计算文本排版高度，切换 `isScrollEnabled` 并在变化超过 0.5pt 时异步同步至 SwiftUI `@State`。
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

    /// `UITextView` 代理协调器，跟踪上一次由 SwiftUI 驱动的焦点状态与已上报高度以消除双向更新震荡。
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

/// 相册单张图片在后台归一化完成后的内存传输载体。
struct NuwaLegacyPickedImage: Sendable {
    let data: Data
    let fileName: String
}

/// 兼容 iOS 15 的 `PHPickerViewController` 包装器（替代 iOS 16+ `PhotosPicker`），支持多选照片后台串行流式降采样。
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

        /// 从单个 `NSItemProvider` 优先通过磁盘文件表示（`loadFileRepresentation` + 内存映射）读取并调用 `AttachmentStore.normalizeImageForUpload` 降采样，失败时回退至 `UIImage` 对象加载。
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

        /// 根据图像头部魔数（PNG / GIF / RIFF-WebP）推断文件扩展名，其余回退为 `jpg`。
        private static func guessExtension(_ data: Data) -> String {
            let b = [UInt8](data.prefix(12))
            if b.count >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "png" }
            if b.count >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return "gif" }
            if b.count >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 && b[8] == 0x57 { return "webp" }
            return "jpg"
        }
    }
}
