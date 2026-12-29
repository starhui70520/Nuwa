import SwiftUI

struct ImageMemorySection: View {
    @ObservedObject var store: ChatStore
    @ObservedObject var settings: SettingsStore
    @ObservedObject var controller: ImageMemoryController
    let session: UUID?
    @State private var expanded = false
    @State private var rows: [ImageMemoryRow]?
    @State private var loadFailed = false
    @State private var selected: ImageMemoryRow?
    @State private var confirmAuto = false
    @State private var filter = ImageFilter.all
    @State private var search = ""
    @State private var page = 0
    private let pageSize = 12
    private var en: Bool { settings.locale == .enUS }

    private enum ImageFilter: String, CaseIterable {
        case all, local, shared, off
        func title(_ en: Bool) -> String {
            switch self {
            case .all: return en ? "All" : "全部"
            case .local: return en ? "This chat" : "本会话"
            case .shared: return en ? "Shared" : "共享"
            case .off: return en ? "Disabled" : "停用"
            }
        }
    }

    private var filtered: [ImageMemoryRow] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = settings.imageMemoryOwner
        return (rows ?? []).filter { row in
            guard row.owner == owner, row.external || row.id.session == session else { return false }
            switch filter {
            case .local: if row.external { return false }
            case .shared: if !row.visibility.shared { return false }
            case .off: if row.active { return false }
            case .all: break
            }
            return query.isEmpty || [row.alias, row.file.name, row.caption, row.description].contains {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled").foregroundStyle(Color.nuwaBrandText)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(en ? "Image memory" : "图片记忆").font(.body.weight(.medium))
                        Text(en ? "Names, descriptions & sharing" : "管理别名、描述和共享范围")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 180 : 0)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("nuwa.imageMemory.expand")
            if expanded {
                Divider()
                Toggle(isOn: Binding(get: { settings.automaticImageDescriptions }, set: { value in
                    if value { confirmAuto = true }
                    else { settings.setAutomaticImageDescriptions(false); controller.cancel() }
                })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(en ? "Auto-describe new images" : "自动描述新图片")
                        Text(en ? "Additional model requests may cost extra." : "额外调用模型，可能产生费用。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .tint(Color.nuwaBrand)
                .accessibilityIdentifier("nuwa.imageMemory.autoDescribe")
                .disabled(!settings.hasActiveCredential || settings.imageMemoryOwner.isEmpty)
                if loadFailed {
                    Text(en ? "Unable to read images. Reopen to retry." : "读取图片失败，请重新展开后重试。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if let rows {
                    if rows.isEmpty {
                        Text(en ? "No images in this chat yet." : "当前会话还没有图片。").font(.footnote).foregroundStyle(.secondary)
                    } else { imageList }
                } else { ProgressView() }
            }
        }
        .padding(16)
        .task(id: "\(session?.uuidString ?? "")-\(expanded)-\(controller.revision)-\(settings.providerGeneration)") {
            guard expanded else { rows = nil; return }
            loadFailed = false
            guard let session else { rows = []; return }
            do {
                let loaded = try await store.imageRows(session: session, settings: settings)
                if !Task.isCancelled { rows = loaded }
            } catch {
                if !Task.isCancelled { rows = nil; loadFailed = true }
            }
        }
        .onChange(of: settings.providerGeneration) { _ in reset() }
        .onChange(of: session) { _ in reset() }
        .onChange(of: filter) { _ in page = 0 }
        .onChange(of: search) { _ in page = 0 }
        .sheet(item: $selected) { row in
            ImageMemoryEditor(row: row, store: store, settings: settings, controller: controller)
        }
        .alert(en ? "Auto-describe new images?" : "自动描述新图片？", isPresented: $confirmAuto) {
            Button(en ? "Enable" : "开启") { settings.setAutomaticImageDescriptions(true) }
            Button(en ? "Cancel" : "取消", role: .cancel) {}
        } message: {
            Text(en ? "After a successful reply, each new image will be sent once more to this account, provider and model. Extra charges may apply. Descriptions stay on this device."
                 : "当前账号、渠道和模型下，所有会话成功回复后，每张新图会再发送给模型一次，可能额外计费。描述只保存在本机，用于检索。")
        }
    }

    private func reset() {
        selected = nil
        confirmAuto = false
        rows = nil
        search = ""
        filter = .all
        page = 0
    }

    private var imageList: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(en ? "Search names or descriptions" : "搜索别名、文件名或描述", text: $search)
                .textFieldStyle(.roundedBorder)
            Picker(en ? "Filter" : "筛选", selection: $filter) {
                ForEach(ImageFilter.allCases, id: \.self) { choice in Text(choice.title(en)).tag(choice) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("nuwa.imageMemory.filter")
            let visible = filtered
            let last = max(0, visible.count - 1) / pageSize
            let current = min(page, last)
            Text(en ? "\(visible.count) images · Tap to edit. Private to each chat by default."
                    : "\(visible.count) 张 · 点击编辑，默认仅原会话可用。")
                .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90, maximum: 145), spacing: 10)], spacing: 12) {
                ForEach(Array(visible.dropFirst(current * pageSize).prefix(pageSize))) { row in
                    Button { selected = row } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            MemoryPhoto(row: row, size: 220)
                                .frame(height: 78).clipShape(RoundedRectangle(cornerRadius: 12))
                            Text(row.alias.isEmpty ? row.file.name : row.alias)
                                .font(.caption.weight(.medium)).lineLimit(1)
                            Text(status(row)).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("nuwa.imageMemory.row.\(row.file.id)")
                }
            }
            if last > 0 {
                HStack {
                    Button(en ? "Previous" : "上一页") { page = current - 1 }.disabled(current == 0)
                    Spacer()
                    Text("\(current + 1) / \(last + 1)").monospacedDigit()
                    Spacer()
                    Button(en ? "Next" : "下一页") { page = current + 1 }.disabled(current == last)
                }
                .font(.subheadline)
            }
        }
    }

    private func status(_ row: ImageMemoryRow) -> String {
        if !row.active { return en ? "Disabled" : "已停用" }
        if !row.available { return en ? "Original missing" : "原图缺失" }
        if controller.jobs.contains(row.id) { return en ? "Describing…" : "描述中…" }
        if row.external { return en ? "Shared image" : "共享图片" }
        if row.visibility.shared { return row.visibility.label(english: en) }
        let caption = row.description.isEmpty ? (en ? "No description" : "暂无描述") : (en ? "Described" : "已有描述")
        guard row.round > 0 else { return caption }
        return en ? "Turn \(row.round) · \(caption)" : "第 \(row.round) 轮 · \(caption)"
    }
}

private struct MemoryPhoto: View {
    let row: ImageMemoryRow
    let size: Int
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Color.secondary.opacity(0.09)
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: row.id) {
            let thumbnail = await AttachmentStore.thumbnail(for: row.file, maxPixels: size)
            if !Task.isCancelled { image = thumbnail }
        }
        .accessibilityHidden(true)
    }
}

private struct ImageMemoryEditor: View {
    @State private var row: ImageMemoryRow
    @ObservedObject var store: ChatStore
    @ObservedObject var settings: SettingsStore
    @ObservedObject var controller: ImageMemoryController
    @Environment(\.dismiss) private var dismiss
    @State private var alias: String
    @State private var scope: ImageVisibility
    @State private var action: Decision?
    @State private var saving = false
    @State private var errorText = ""
    private var en: Bool { settings.locale == .enUS }
    private enum Decision: String, Identifiable {
        case share, describe, remove
        var id: String { rawValue }
    }

    init(row: ImageMemoryRow, store: ChatStore, settings: SettingsStore, controller: ImageMemoryController) {
        _row = State(initialValue: row)
        self.store = store
        self.settings = settings
        self.controller = controller
        _alias = State(initialValue: row.alias)
        _scope = State(initialValue: row.external ? .session : row.visibility)
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    MemoryPhoto(row: row, size: 1000).frame(height: 200)
                    if !row.caption.isEmpty { Text(row.caption).font(.footnote).foregroundStyle(.secondary).lineLimit(5) }
                    if !row.external {
                        TextField(en ? "Image name" : "图片别名", text: $alias)
                            .disabled(scope == .off || row.excluded)
                    } else {
                        Text(row.alias)
                    }
                }
                Section {
                    if row.excluded {
                        Text(en ? "Excluded from memory. Re-enable in the source message first." : "原消息已排除此图，请先在原消息中恢复记忆。")
                    } else {
                        Picker(en ? "Visibility" : "共享范围", selection: $scope) {
                            ForEach(ImageVisibility.allCases.filter { choice in
                                if row.external { return !choice.shared }
                                return choice != .character || row.character?.isEmpty == false
                            }, id: \.self) { choice in
                                Text(choice.label(english: en)).tag(choice)
                            }
                        }
                        .pickerStyle(.inline)
                        Text(scopeHint).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !row.external, row.active, scope != .off {
                    Section(header: Text(en ? "Local description" : "本地描述")) {
                        if !row.description.isEmpty { Text(row.description).textSelection(.enabled) }
                        else if controller.jobs.contains(row.id) { ProgressView() }
                        else {
                            Button(en ? "Describe once · May cost extra" : "生成这张图片的描述 · 可能计费") { action = .describe }
                                .disabled(!row.available || !settings.hasActiveCredential)
                        }
                    }
                }
                if !row.external {
                    Section {
                        Button(en ? "Delete original from this message" : "从本条消息删除原图", role: .destructive) { action = .remove }
                            .disabled(store.isGenerating || store.importingHistory)
                    }
                }
                if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            }
            .navigationTitle(en ? "Image memory" : "图片记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(en ? "Cancel" : "取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(en ? "Save" : "保存") {
                        if scope.shared && (scope != row.visibility || alias != row.alias) { action = .share }
                        else { save() }
                    }
                    .disabled(saving || row.excluded || store.isGenerating || store.importingHistory ||
                              (scope.shared && alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .alert(item: $action) { choice in
                let cancel = Alert.Button.cancel(Text(en ? "Cancel" : "取消"))
                switch choice {
                case .share:
                    return Alert(title: Text(en ? "Allow image sharing?" : "允许共享这张图片？"),
                        message: Text(scopeHint), primaryButton: .default(Text(en ? "Allow" : "允许"), action: save),
                        secondaryButton: cancel)
                case .describe:
                    return Alert(title: Text(en ? "Describe this image?" : "生成这张图片的描述？"),
                        message: Text(en ? "This image will be sent to the current model one more time. Extra charges may apply. Only this image is authorized."
                                        : "仅本次授权将这张图片再发给当前模型，可能额外计费。描述只保存在本机。"),
                        primaryButton: .default(Text(en ? "Describe" : "生成")) {
                            controller.describe(row, settings: settings, store: store, manual: true)
                            dismiss()
                        }, secondaryButton: cancel)
                case .remove:
                    return Alert(title: Text(en ? "Delete the original?" : "删除原图？"),
                        message: Text(en ? "This removes the image, its sharing permissions and fixed rules extracted from it. Other copies and existing summaries will remain."
                                        : "这会移除本条消息的图片、共享权限和由此图提炼的固定规则。其他副本和现有摘要将保留。"),
                        primaryButton: .destructive(Text(en ? "Delete" : "删除")) {
                            if store.removeImage(row, settings: settings) { dismiss() }
                            else { errorText = ImageMemoryError.changed.localizedDescription }
                        }, secondaryButton: cancel)
                }
            }
        }
        .navigationViewStyle(.stack)
        .onChange(of: settings.providerGeneration) { _ in dismiss() }
        .onChange(of: controller.revision) { _ in
            guard !saving, let session = store.activeSessionId else { return }
            Task {
                guard let updated = try? await store.imageRows(session: session, settings: settings),
                      let fresh = updated.first(where: { $0.id == row.id && $0.owner == row.owner }),
                      fresh.file.localFileName == row.file.localFileName, fresh.excluded == row.excluded,
                      fresh.visibility == row.visibility, fresh.alias == row.alias else {
                    dismiss()
                    return
                }
                row = fresh
            }
        }
    }

    private var scopeHint: String {
        if scope == .off {
            return en ? "Clears the name, description and fixed rules from this image. The original stays in this chat."
                      : "清除别名、描述和由此图提炼的固定规则，所有会话将停止召回。原图仍保留在原消息中。"
        }
        if row.external {
            return en ? "Save to stop sharing. Rename the image in its original chat." : "保存即可停止共享。修改别名请前往原会话。"
        }
        if scope.shared {
            return en ? "When asked in \(scope.label(english: true)), the model may receive the name and original image. Source chat text stays private."
                      : "授权范围为「\(scope.label(english: false))」。问起这张图片时，模型可能收到别名和原图，原会话文字不会一同发送。"
        }
        return en ? "Available in the source chat only." : "仅原会话可以使用这张图。"
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.saveImageMemory(row, alias: alias, visibility: scope, settings: settings)
                dismiss()
            } catch { errorText = error.localizedDescription }
        }
    }
}
