import SwiftUI
import UIKit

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
            ReplyEditorContent(target: target, locale: locale, text: $text, failure: failure) {
                confirmation = .restore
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

    private func apply(_ operation: Confirmation) {
        do {
            try store.saveReplyEdit(target, replacement: operation == .restore ? nil : text)
            dismiss()
        } catch {
            failure = ((error as? ReplyEditError) ?? .changed).message(english: en)
        }
    }
}

struct ReplyEditorContent: View {
    let target: ReplyEditDraft
    let locale: AppLocale
    @Binding var text: String
    let failure: String
    let restore: () -> Void
    private var en: Bool { locale == .enUS }

    var body: some View {
        // SwiftUI has already removed the navigation bar, safe areas and keyboard.
        // Move only the frames, so rotation never re-creates the first responder.
        GeometryReader { proxy in
            let size = proxy.size
            let split = size.width >= 460 && size.height < 400
            let sidebar = split ? min(300, size.width * 0.35) : 0
            let height = split ? size.height : min(320, size.height * 0.58)
            ZStack {
                ReplyDraftField(text: $text, label: en ? "Reply text" : "回复正文")
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, split ? 8 : 16)
                    .padding(.vertical, split ? 4 : 10)
                    .frame(width: size.width - sidebar, height: height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                ScrollView {
                    details
                        .padding(.horizontal, split ? 8 : 16)
                        .padding(.vertical, 6)
                }
                .frame(width: split ? sidebar : size.width, height: split ? height : size.height - height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            if !ReplyEdit.valid(text) {
                Text(en ? "Enter a reply within the limit." : "请输入非空正文，长度不能超过上限。")
                    .font(.caption).foregroundStyle(.red)
            }
            Text("\(text.utf16.count) / 32,768").monospacedDigit()
                .font(.caption).foregroundStyle(.secondary)
            if let edit = target.edit {
                if let original = edit.original {
                    Button(en ? "Restore original" : "恢复原文", role: .destructive, action: restore)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("nuwa.replyEdit.restore")
                    DisclosureGroup(en ? "View original" : "查看原文") {
                        Text(verbatim: original).textSelection(.enabled)
                    }
                } else {
                    Text(en ? "The shared chat did not include the original reply." : "这份分享没有附带原文。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Text(scopeNotice).font(.footnote).foregroundStyle(.secondary)
            if target.shared || target.fixed || target.character { notices }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        VStack(alignment: .leading, spacing: 10) {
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

}

private struct ReplyDraftField: UIViewRepresentable {
    @Binding var text: String
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> Input {
        let input = Input()
        input.accessibilityIdentifier = "nuwa.replyEdit.text"
        input.accessibilityLabel = label
        input.backgroundColor = .clear
        input.textColor = .label
        input.font = .preferredFont(forTextStyle: .body)
        input.adjustsFontForContentSizeCategory = true
        input.textContainerInset = UIEdgeInsets(top: 8, left: 7, bottom: 8, right: 7)
        input.delegate = context.coordinator
        return input
    }

    func updateUIView(_ input: Input, context: Context) {
        context.coordinator.text = $text
        input.accessibilityLabel = label
        // Reassigning text during layout resets selection and discards marked CJK input.
        if input.markedTextRange == nil, input.text != text { input.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ textView: UITextView) {
            text.wrappedValue = textView.text
        }
    }

    final class Input: UITextView {
        private var previousSize = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !bounds.isEmpty, previousSize != bounds.size else { return }
            previousSize = bounds.size
            guard isFirstResponder, markedTextRange == nil, let selection = selectedTextRange else { return }
            let caret = caretRect(for: selection.end)
            if !bounds.contains(caret) {
                scrollRectToVisible(caret.insetBy(dx: 0, dy: -2), animated: false)
            }
        }
    }
}
