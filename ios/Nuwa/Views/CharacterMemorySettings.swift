import SwiftUI

/// A new character owns an unsaved list. Once the character exists, edits commit
/// independently of its profile and only after the database acknowledges them.
struct CharacterMemorySettings: View {
    @ObservedObject var studio: CharacterStudioStore
    let owner: String
    let creating: Bool
    @Binding var local: [CharacterMemoryEntry]
    let canExtract: Bool
    let extract: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var editing: CharacterMemoryEntry?
    @State private var confirmExtract = false

    private var entries: [CharacterMemoryEntry] {
        (creating ? local : studio.characterById(owner)?.memories ?? []).filter { $0.characterId == owner }
    }

    private var filtered: [CharacterMemoryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return entries }
        return entries.filter {
            ([$0.category, $0.content, $0.slotKey] + $0.keywords).joined(separator: " ").localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        NavigationView {
            List {
                if !creating && canExtract {
                    Section {
                        Button { confirmExtract = true } label: {
                            HStack {
                                Label("从会话提炼", systemImage: "sparkles")
                                Spacer()
                                if studio.extractingMemoryCharacterId == owner { ProgressView() }
                            }
                        }
                        .disabled(studio.extractingMemoryCharacterId != nil)
                    } footer: {
                        Text("使用当前模型整理近期对话和角色资料，可能产生费用。")
                    }
                }
                Section {
                    if filtered.isEmpty {
                        Text(entries.isEmpty ? "还没有角色记忆。点右上角「新增」，记下重要的人或事。" : "没有匹配的记忆")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(filtered) { memory in
                        Button { editing = memory } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    Text(memory.category).foregroundStyle(Color.nuwaBrandText)
                                    if memory.isPinned { Label("常驻", systemImage: "pin.fill") }
                                    if !memory.slotKey.isEmpty { Text(memory.slotKey).lineLimit(1) }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                }
                                .font(.caption).foregroundStyle(.secondary)
                                Text(memory.content).foregroundStyle(Color.nuwaLabelPrimary)
                                if !memory.keywords.isEmpty {
                                    Text(memory.keywords.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 5).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("nuwa.characterMemory.entry")
                    }
                } header: { Text("记忆 · \(filtered.count)") }
            }
            .navigationTitle("角色记忆")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索内容、分类或关键词")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("新增") { editing = CharacterMemoryEntry(characterId: owner, content: "") }
                        .accessibilityIdentifier("nuwa.characterMemory.add")
                }
            }
            .alert("从会话提炼记忆？", isPresented: $confirmExtract) {
                Button("取消", role: .cancel) {}
                Button("开始提炼") { extract(owner) }
            } message: { Text("近期对话和角色资料会发给当前模型，可能产生费用。") }
            .sheet(item: $editing) { entry in
                CharacterMemoryEditor(
                    studio: studio, original: entry, newEntry: entry.content.isEmpty && !entries.contains(where: { $0.id == entry.id }),
                    creating: creating, local: $local
                )
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct CharacterMemoryEditor: View {
    @ObservedObject var studio: CharacterStudioStore
    let original: CharacterMemoryEntry
    let newEntry: Bool
    let creating: Bool
    @Binding var local: [CharacterMemoryEntry]
    @Environment(\.dismiss) private var dismiss
    @State private var draft: StudioMemoryDraft
    @State private var busy = false
    @State private var confirmDelete = false
    @State private var failure: String?

    init(studio: CharacterStudioStore, original: CharacterMemoryEntry, newEntry: Bool,
         creating: Bool, local: Binding<[CharacterMemoryEntry]>) {
        self.studio = studio
        self.original = original
        self.newEntry = newEntry
        self.creating = creating
        self._local = local
        self._draft = State(initialValue: StudioMemoryDraft(
            content: original.content, keywords: original.keywords.joined(separator: "、"),
            category: original.category, pinned: original.isPinned
        ))
    }

    var body: some View {
        NavigationView {
            Form {
                Section("记忆内容") {
                    TextEditor(text: $draft.content)
                        .frame(minHeight: 114)
                        .accessibilityIdentifier("nuwa.characterMemory.content")
                }
                Section("关键词") { TextField("用顿号或空格分开", text: $draft.keywords) }
                Section {
                    Picker("分类", selection: $draft.category) {
                        ForEach(CharacterMemoryEntry.categories, id: \.self) { Text($0).tag($0) }
                    }
                    if original.slotKey.isEmpty {
                        Toggle("常驻记忆", isOn: $draft.pinned)
                    } else {
                        Text("状态 · \(original.slotKey)").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(original.slotKey.isEmpty ? "开启后每次对话都带上这条记忆，关闭后按需召回。" : "这条状态会随对话更新，无需设为常驻。")
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                if !newEntry {
                    Button("删除记忆", role: .destructive) { confirmDelete = true }
                        .accessibilityIdentifier("nuwa.characterMemory.remove")
                }
            }
            .disabled(busy)
            .navigationTitle(newEntry ? "新增记忆" : "编辑记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { commit(deleting: false) }
                        .disabled(busy || draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("nuwa.characterMemory.save")
                }
            }
            .alert("删除这条记忆？", isPresented: $confirmDelete) {
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { commit(deleting: true) }
            } message: { Text(original.content).lineLimit(3) }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(busy)
    }

    private func commit(deleting: Bool) {
        guard !busy else { return }
        let current = creating ? local : studio.characterById(original.characterId)?.memories ?? []
        guard newEntry || current.first(where: { $0.id == original.id }) == original else {
            failure = "这条记忆已更新，请重新打开后再编辑。"
            return
        }
        var entry = original
        entry.content = draft.content.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.category = draft.category
        entry.keywords = draft.keywords.components(separatedBy: CharacterSet(charactersIn: "、,，/｜| \n\t"))
            .filter { !$0.isEmpty }
        entry.isPinned = original.slotKey.isEmpty && draft.pinned
        if creating {
            if deleting { local.removeAll { $0.id == entry.id } }
            else if let index = local.firstIndex(where: { $0.id == entry.id }) { local[index] = entry }
            else { local.insert(entry, at: 0) }
            dismiss()
            return
        }
        guard studio.characterById(original.characterId) != nil else {
            failure = "角色已删除。"
            return
        }
        busy = true
        let failed: @MainActor @Sendable () -> Void = {
            busy = false
            failure = "写入失败，请检查存储空间后重试。"
        }
        if deleting {
            studio.deleteCharacterMemory(characterId: original.characterId, memoryId: original.id, onFailure: failed) { dismiss() }
        } else {
            studio.saveCharacterMemory(entry, onFailure: failed) { dismiss() }
        }
    }
}
