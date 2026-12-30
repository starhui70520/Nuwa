import SwiftUI

struct EditReplyAction: View {
    let locale: AppLocale
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(locale == .enUS ? "Edit reply" : "编辑回复", systemImage: "pencil")
        }
        .accessibilityIdentifier("nuwa.replyEdit.open")
    }
}

struct EditedReplyLabel: View {
    let locale: AppLocale
    let action: (() -> Void)?

    var body: some View {
        Button(locale == .enUS ? "Edited" : "已编辑") { action?() }
            .disabled(action == nil)
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("nuwa.replyEdit.marker")
    }
}

struct ReplyEditor: View {
    let target: ReplyEditDraft
    @ObservedObject var store: ChatStore
    let locale: AppLocale
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var confirmation: Confirmation?
    @State private var failure = ""
    private var en: Bool { locale == .enUS }

    private enum Confirmation: Int, Identifiable {
        case restore, save
        var id: Int { rawValue }
    }

    init(target: ReplyEditDraft, store: ChatStore, locale: AppLocale) {
        self.target = target
        self.store = store
        self.locale = locale
        _text = State(initialValue: target.text)
    }

    var body: some View {
        NavigationView {
            Form {
                Section(footer: Text(scopeNotice)) {
                    TextEditor(text: $text)
                        .frame(minHeight: 200, idealHeight: 300)
                        .accessibilityIdentifier("nuwa.replyEdit.text")
                    HStack {
                        if !ReplyEdit.valid(text) {
                            Text(en ? "Enter a reply within the limit." : "请输入非空正文，长度不能超过上限。")
                        }
                        Spacer()
                        Text("\(text.utf16.count) / 32,768").monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(ReplyEdit.valid(text) ? Color.secondary : Color.red)
                }
                if target.shared || target.fixed || target.character {
                    notices
                }
                if let edit = target.edit {
                    Section {
                        if let original = edit.original {
                            DisclosureGroup(en ? "View original" : "查看原文") {
                                Text(verbatim: original).textSelection(.enabled)
                            }
                            Button(en ? "Restore original" : "恢复原文", role: .destructive) { confirmation = .restore }
                                .accessibilityIdentifier("nuwa.replyEdit.restore")
                        } else {
                            Text(en ? "The shared chat did not include the original reply." : "这份分享没有附带原文。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            }
            .navigationTitle(en ? "Edit reply" : "编辑回复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(en ? "Cancel" : "取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(en ? "Save" : "保存") {
                        if target.obsoleteSummaries.isEmpty { apply(.save) }
                        else { confirmation = .save }
                    }
                    .disabled(!ReplyEdit.valid(text) || text == target.text)
                    .accessibilityIdentifier("nuwa.replyEdit.save")
                }
            }
            .alert(item: $confirmation) { operation in
                let restoring = operation == .restore
                let title = restoring ? (en ? "Restore original reply?" : "恢复原始回复？")
                    : (en ? "Save this edit?" : "保存修改？")
                let detail = target.obsoleteSummaries.isEmpty
                    ? (en ? "This replaces your edits with the original reply." : "将用最初的回复替换当前修订稿。")
                    : (en ? "Disabled summaries covering this reply will be removed so they cannot bring back outdated text."
                            : "将移除覆盖这条回复的已停用摘要，避免再次启用时带回旧内容。")
                return Alert(title: Text(title), message: Text(detail),
                    primaryButton: .destructive(Text(restoring ? (en ? "Restore" : "恢复") : (en ? "Save" : "保存"))) {
                        apply(operation)
                    }, secondaryButton: .cancel(Text(en ? "Cancel" : "取消")))
            }
        }
        .navigationViewStyle(.stack)
        .tint(Color.nuwaBrand)
        .onChange(of: store.activeSessionId) { _ in dismiss() }
    }

    private var scopeNotice: String {
        if target.character {
            return en ? "Edit all bubbles in this reply together. Later replies stay unchanged."
                : "这里编辑本条回复的全部气泡，后续消息保持不变。"
        }
        return en ? "Future turns use this text. Saving does not regenerate any replies."
            : "后续对话将使用修订稿，保存不会重新生成回复。"
    }

    private var notices: some View {
        Section {
            if target.shared {
                Label(en ? "All branches sharing this reply will change." : "所有共用这条回复的分支都会同步修改。", systemImage: "arrow.triangle.branch")
            }
            if target.fixed {
                Label(en ? "Linked fixed memory stays unchanged. Review it in Fixed memory."
                    : "关联的固定记忆不会自动更新，可在「固定记忆」中查看和修改。", systemImage: "pin")
            }
            if target.character {
                Label(en ? "Existing character memories stay unchanged. Review them on the character card."
                    : "已有角色记忆不会随之改写，可在角色卡中查看和修改。", systemImage: "person.crop.circle")
            }
        }
        .font(.footnote).foregroundStyle(.secondary)
    }

    private func apply(_ operation: Confirmation) {
        do {
            try store.saveReplyEdit(target, replacement: operation == .restore ? nil : text)
            dismiss()
        } catch {
            failure = ((error as? ReplyEditError) ?? .changed).message(english: en)
        }
    }
}
