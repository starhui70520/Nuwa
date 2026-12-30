import SwiftUI

/// The small leading corners connect successive parts of a role's reply.
enum ChatBubbleStyle {
    static let maxWidth: CGFloat = 500
    static let horizontalPadding: CGFloat = 15
    static let verticalPadding: CGFloat = 10
    static let sent = NuwaUnevenRoundedRectangle(
        topLeadingRadius: 18, bottomLeadingRadius: 18,
        bottomTrailingRadius: 18, topTrailingRadius: 9
    )

    static func received(first: Bool, last: Bool) -> NuwaUnevenRoundedRectangle {
        NuwaUnevenRoundedRectangle(
            topLeadingRadius: first ? 9 : 6, bottomLeadingRadius: last ? 18 : 6,
            bottomTrailingRadius: 18, topTrailingRadius: 18
        )
    }
}

/// Use the native long-press menu with a selectable, unformatted copy of the entire reply.
/// Code blocks and links keep their own inline actions.
struct NuwaMessageActions: ViewModifier {
    let text: String
    let locale: AppLocale
    let onCopy: (String) -> Void
    let onSelect: (String) -> Void
    var pinned = false
    var onPin: (() -> Void)? = nil
    var onEditReply: (() -> Void)? = nil

    func body(content: Content) -> some View {
        content.contextMenu {
            Button { onCopy(text) } label: {
                Label(L10n.t("copy", locale: locale), systemImage: "doc.on.doc")
            }
            Button { onSelect(text) } label: {
                Label(L10n.t("selectText", locale: locale), systemImage: "selection.pin.in.out")
            }
            if let onEditReply { EditReplyAction(locale: locale, action: onEditReply) }
            if let onPin { FixedMemoryAction(locale: locale, saved: pinned, action: onPin) }
        }
    }
}
