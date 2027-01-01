import SwiftUI

struct FixedMemoryDraft: Identifiable {
    let session: UUID
    let entry: FixedMemory
    let original: FixedMemory?
    var id: String { entry.id }

    init(session: UUID, entry: FixedMemory, existing: [FixedMemory]) {
        self.session = session
        let saved = existing.first { !$0.removed && ($0.id == entry.id || $0.sharesSource(with: entry)) }
        original = saved
        self.entry = saved ?? entry
    }
}

struct FixedMemoryAction: View {
    let locale: AppLocale
    let saved: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(locale == .enUS ? (saved ? "Edit memory" : "Always remember") : (saved ? "编辑固定记忆" : "必须记住"),
                  systemImage: saved ? "pencil" : "pin")
        }
        .accessibilityIdentifier("nuwa.fixedMemory.pin")
    }
}

private extension FixedMemory.Kind {
    func label(_ en: Bool) -> String {
        switch self {
        case .rule: return en ? "Extracted rules" : "附件规则"
        case .message: return en ? "Message" : "消息"
        case .summary: return en ? "Summary" : "压缩摘要"
        case .manual: return en ? "Note" : "手动添加"
        }
    }
}

struct FixedMemorySection: View {
    @ObservedObject var store: ChatStore
    @ObservedObject var settings: SettingsStore
    @ObservedObject var controller: FixedRuleController
    let session: UUID?
    @State private var expanded = false
    @State private var draft: FixedMemoryDraft?
    private struct Approval: Identifiable { let id: String }
    @State private var approval: Approval?
    @State private var picking = false
    @State private var errorText = ""
    @State private var grants: (key: String, allowed: Set<String>)?
    private var en: Bool { settings.locale == .enUS }
    private var chat: ChatSession? { session.flatMap { store.session(withId: $0) } }
    private var grantKey: String {
        let stamp = chat?.fixedMemoriesUpdatedAt ?? 0
        let leaf = store.activeTimeline?.messages.last?.id.uuidString ?? ""
        return "\(session?.uuidString ?? "")-\(settings.providerGeneration)-\(stamp)-\(leaf)"
    }
    private var entries: [FixedMemory] {
        guard let chat, let all = chat.fixedMemories else { return [] }
        let path = chat.id == store.activeSessionId ? store.activeTimeline?.messages ?? [] : chat.visibleMessages()
        let approved = grants?.key == grantKey ? grants?.allowed : nil
        return FixedMemory.onPath(all, messages: path).filter {
            $0.kind != .rule || approved?.contains($0.id) == true
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        let rows = entries
        let count = rows.filter(\.enabled).count
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "pin.fill").foregroundStyle(Color.nuwaBrandText)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(en ? "Fixed memory" : "固定记忆").font(.body.weight(.medium))
                        Text(en ? "\(count) active · Add, edit or extract rules" : "已启用 \(count) 条 · 添加、编辑或提炼规则")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 180 : 0)).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("nuwa.fixedMemory.expand")
            if expanded {
                Divider()
                Text(en ? "Active entries are sent with every reply in this chat, even after summarizing. Your latest instructions take priority. Long-press a message or summary to pin it."
                        : "已启用的内容会随本会话每轮发送，压缩后仍保留，以本轮要求为准。长按消息或摘要可选择「必须记住」。")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let session, chat?.hasLoadedMessages == true {
                    ForEach(rows) { entry in
                        row(entry, session: session)
                        Divider()
                    }
                    Button {
                        draft = FixedMemoryDraft(session: session, entry: FixedMemory(kind: .manual, text: ""), existing: [])
                    } label: {
                        Label(en ? "Add memory" : "添加固定记忆", systemImage: "plus.circle")
                    }
                    .accessibilityIdentifier("nuwa.fixedMemory.add")
                    .disabled(store.importingHistory)
                } else {
                    Text(en ? "Open a chat to add memories." : "打开会话后可添加固定记忆。").font(.footnote).foregroundStyle(.secondary)
                }
                Divider()
                extractionControls
                if !errorText.isEmpty { Text(errorText).font(.footnote).foregroundStyle(.red) }
            }
        }
        .padding(16)
        .tint(Color.nuwaBrand)
        .sheet(item: $draft) { value in FixedMemoryEditor(target: value, store: store, settings: settings) }
        .sheet(isPresented: $picking) {
            if let session { FixedRulePicker(session: session, store: store, settings: settings) }
        }
        .task(id: grantKey) {
            let key = grantKey
            guard let chat, let all = chat.fixedMemories, all.contains(where: { $0.kind == .rule && !$0.removed }) else { return }
            let path = chat.visibleMessages()
            // Show an image-derived rule only to the same owner allowed to send it.
            guard let catalog = try? await store.imageCatalog(session: chat.id, history: path, settings: settings,
                includeShared: false, checkAvailability: false), !Task.isCancelled else { return }
            let safe = ImageMemoryPlan.excluding(catalog.blocked, from: path)
            grants = (key, Set(FixedMemory.onPath(all, messages: safe).map(\.id)))
        }
        .alert(item: $approval) { consent in
            let detail = en ? "In all chats on this account, provider and model, eligible images and documents may be sent again after a reply. Extra charges may apply. Rules are saved only in their original chat."
                            : "适用于当前账号、渠道和模型下的所有会话。回复完成后，会将符合条件的新图片和文档再次发送给模型，可能额外计费。提炼的规则只保存在原会话中。"
            return Alert(title: Text(en ? "Extract rules automatically?" : "开启自动提炼规则？"),
                message: Text(detail), primaryButton: .default(Text(en ? "Enable" : "开启")) {
                    if consent.id == settings.imageDescriptionScope { settings.setAutomaticRuleExtraction(true) }
                }, secondaryButton: .cancel(Text(en ? "Cancel" : "取消")))
        }
        .onChange(of: settings.providerGeneration) { _ in approval = nil; picking = false }
        .onChange(of: session) { _ in draft = nil; picking = false; expanded = false }
    }

    private func row(_ entry: FixedMemory, session: UUID) -> some View {
        HStack(spacing: 10) {
            Button {
                draft = FixedMemoryDraft(session: session, entry: entry, existing: [entry])
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Text(entry.kind.label(en))
                        if entry.edited { Text(en ? "· Edited" : "· 已编辑") }
                        Image(systemName: "pencil")
                    }.font(.caption).foregroundStyle(Color.nuwaBrandText)
                    Text(verbatim: entry.text).font(.subheadline).lineLimit(4)
                        .foregroundStyle(entry.enabled ? Color.primary : Color.secondary)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("nuwa.fixedMemory.edit")
            Toggle(en ? "Use every turn" : "每轮使用", isOn: Binding(get: { entry.enabled }, set: { enabled in
                var copy = entry
                copy.enabled = enabled
                do {
                    try store.saveFixedMemory(copy, session: session, replacing: entry)
                    errorText = ""
                } catch { errorText = ((error as? FixedMemoryError) ?? .changed).message(english: en) }
            }))
            .labelsHidden()
            .accessibilityIdentifier("nuwa.fixedMemory.enabled")
        }
        .disabled(store.importingHistory)
    }

    @ViewBuilder private var extractionControls: some View {
        Toggle(isOn: Binding(get: { settings.automaticRuleExtraction }, set: { enabled in
            if enabled { approval = Approval(id: settings.imageDescriptionScope) }
            else { settings.setAutomaticRuleExtraction(false); controller.cancel() }
        })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(en ? "Auto-extract rules" : "自动提炼规则")
                Text(en ? "New images and documents · Extra model usage" : "从新图片和文档提炼，额外消耗模型额度")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(!settings.hasActiveCredential || settings.imageDescriptionScope.isEmpty)
        .accessibilityIdentifier("nuwa.fixedMemory.automatic")
        if let session, chat?.hasLoadedMessages == true {
            if controller.running.contains(session) {
                HStack {
                    ProgressView()
                    Text(en ? "Extracting rules…" : "正在提炼规则…").font(.footnote)
                    Spacer()
                    Button(en ? "Stop" : "停止") { controller.cancel(session) }
                }
            } else {
                Button { picking = true } label: {
                    Label(en ? "Extract from earlier files" : "提炼已有规则", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(!settings.hasActiveCredential || settings.imageDescriptionScope.isEmpty || store.importingHistory)
                .accessibilityIdentifier("nuwa.fixedMemory.extract")
            }
            if let notice = controller.notices[session] {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

struct FixedMemoryEditor: View {
    let target: FixedMemoryDraft
    @ObservedObject var store: ChatStore
    @ObservedObject var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var enabled: Bool
    @State private var confirmRemoval = false
    @State private var errorText = ""
    private var en: Bool { settings.locale == .enUS }

    init(target: FixedMemoryDraft, store: ChatStore, settings: SettingsStore) {
        self.target = target
        self.store = store
        self.settings = settings
        _text = State(initialValue: target.entry.text)
        _enabled = State(initialValue: target.entry.enabled)
    }

    var body: some View {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let length = clean.utf16.count
        NavigationView {
            Form {
                Section(header: Text(target.entry.kind.label(en))) {
                    TextEditor(text: $text)
                        .frame(minHeight: 160, idealHeight: 250)
                        .accessibilityIdentifier("nuwa.fixedMemory.text")
                    HStack {
                        if length > FixedMemory.maxText {
                            Text(en ? "Shorten the text to save." : "请精简内容后再保存。")
                        }
                        Spacer()
                        Text("\(length) / 2,000").monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(length > FixedMemory.maxText ? Color.red : Color.secondary)
                }
                Section {
                    Toggle(en ? "Include every turn" : "每轮使用", isOn: $enabled)
                    Text(en ? "Saved only in this chat and its private backups. Edits override the original. Your latest request takes priority."
                            : "保存在本会话和私有备份中。编辑后的内容优先于原资料，本轮明确要求优先。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if target.original != nil {
                    Section {
                        Button(en ? "Delete fixed memory" : "删除固定记忆", role: .destructive) { confirmRemoval = true }
                            .accessibilityIdentifier("nuwa.fixedMemory.delete")
                    }
                }
                if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            }
            .navigationTitle(target.original == nil ? (en ? "Always remember" : "必须记住") : (en ? "Edit memory" : "编辑固定记忆"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(en ? "Cancel" : "取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(en ? "Save" : "保存") {
                        var entry = target.entry
                        entry.text = clean
                        entry.enabled = enabled
                        entry.edited = clean != target.entry.text
                        apply { try store.saveFixedMemory(entry, session: target.session, replacing: target.original) }
                    }
                    .disabled(clean.isEmpty || length > FixedMemory.maxText || store.importingHistory)
                    .accessibilityIdentifier("nuwa.fixedMemory.save")
                }
            }
            .alert(en ? "Delete this memory?" : "删除这条固定记忆？", isPresented: $confirmRemoval) {
                Button(en ? "Delete" : "删除", role: .destructive) {
                    apply { try store.removeFixedMemory(target.entry, session: target.session) }
                }
                Button(en ? "Cancel" : "取消", role: .cancel) {}
            } message: {
                Text(en ? "The source messages and summaries will stay in this chat." : "原消息和压缩摘要会保留。")
            }
        }
        .navigationViewStyle(.stack)
        .tint(Color.nuwaBrand)
        .onChange(of: store.activeSessionId) { _ in dismiss() }
        .onChange(of: settings.providerGeneration) { _ in dismiss() }
    }

    private func apply(_ action: () throws -> Void) {
        do {
            guard target.session == store.activeSessionId else { throw FixedMemoryError.changed }
            try action()
            dismiss()
        } catch { errorText = ((error as? FixedMemoryError) ?? .changed).message(english: en) }
    }
}

private struct FixedRulePicker: View {
    let session: UUID
    @ObservedObject var store: ChatStore
    @ObservedObject var settings: SettingsStore
    @State private var sources: [FixedRuleSource]?
    @State private var selected: FixedRuleSource?
    @State private var search = ""
    @State private var scope = ""
    @Environment(\.dismiss) private var dismiss
    private var en: Bool { settings.locale == .enUS }

    var body: some View {
        NavigationView {
            List {
                Text(en ? "Choose one upload or confirmed group from this branch, including earlier summarized turns. Nothing is sent until you confirm."
                        : "从当前分支选择一次上传或一组已确认的资料，包含压缩前的轮次。确认后才会发送。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let sources {
                    if sources.isEmpty {
                        Text(en ? "No eligible attachments left in this branch." : "当前分支暂无可提炼的附件。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sources.filter { matches($0) }) { source in
                        Button { selected = source } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(en ? "Turn \(source.round)" : "第 \(source.round) 轮")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: names(source)).font(.subheadline.weight(.medium)).lineLimit(3)
                                if let caption = source.captions.last, !caption.isEmpty {
                                    Text(verbatim: caption).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }.multilineTextAlignment(.leading)
                        }
                        .accessibilityIdentifier("nuwa.fixedMemory.source")
                    }
                } else { ProgressView() }
            }
            .searchable(text: $search, prompt: en ? "Filename, caption or turn" : "文件名、说明或轮次")
            .navigationTitle(en ? "Extract rules" : "提炼已有规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(en ? "Cancel" : "取消") { dismiss() } }
            }
            .alert(item: $selected) { source in
                let title = en ? "Extract rules from these files?" : "从这些附件中提炼规则？"
                let detail = en ? "Only these files will go to the current model once. Extra charges may apply."
                                : "仅本次将这组附件发送给当前模型，可能额外计费。"
                return Alert(title: Text(title), message: Text(names(source) + "\n\n" + detail),
                    primaryButton: .default(Text(en ? "Extract" : "提炼")) {
                        guard scope == settings.imageDescriptionScope, store.activeSessionId == session else { return }
                        store.fixedRules.schedule(session: session, question: source.id, selected: source,
                            route: ChatQuotaRoute(settings: settings, mode: settings.authMode), store: store, settings: settings)
                        dismiss()
                    }, secondaryButton: .cancel(Text(en ? "Cancel" : "取消")))
            }
        }
        .navigationViewStyle(.stack)
        .tint(Color.nuwaBrand)
        .task {
            scope = settings.imageDescriptionScope
            sources = (try? await store.ruleSources(session: session, settings: settings)) ?? []
        }
        .onChange(of: settings.providerGeneration) { _ in dismiss() }
        .onChange(of: store.activeSessionId) { _ in dismiss() }
    }

    private func names(_ source: FixedRuleSource) -> String { source.files.map(\.name).joined(separator: en ? ", " : "、") }
    private func matches(_ source: FixedRuleSource) -> Bool {
        search.isEmpty || String(source.round).contains(search) || names(source).localizedCaseInsensitiveContains(search) ||
            source.captions.contains { $0.localizedCaseInsensitiveContains(search) }
    }
}
