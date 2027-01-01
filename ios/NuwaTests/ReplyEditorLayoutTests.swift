import SwiftUI
import UIKit
import XCTest
@testable import Nuwa

final class ReplyEditorLayoutTests: XCTestCase {
    @MainActor
    func testRotationWithKeyboardKeepsOrdinaryReply() throws {
        try rotate(character: false)
    }

    @MainActor
    func testRotationWithKeyboardKeepsCharacterReplyAndSelection() throws {
        try rotate(character: true)
    }

    @MainActor
    private func rotate(character: Bool) throws {
        let original = (1...36).map { $0 == 22 ? "会面地点在图书馆南门。" : "📘 第 \($0) 行" }
            .joined(separator: "\n")
        let target = ReplyEditDraft(id: UUID(), session: UUID(), text: original,
            edit: ReplyEdit(editedAt: 1, original: "最初的回答"), shared: true, fixed: true,
            character: character, obsoleteSummaries: [], descendants: [])
        var draft = original
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let content = ReplyEditorContent(target: target, locale: character ? .zhCN : .enUS,
            text: binding, failure: "", restore: { XCTFail("Rotation must never restore the original") })
        let host = UIHostingController(rootView: content)

        // Drive the actual SwiftUI form using the remaining space above a docked
        // keyboard. This is independent of the simulator's hardware keyboard flag.
        func resize(_ width: CGFloat, _ height: CGFloat) throws -> UITextView {
            let root = host.view!
            root.frame = CGRect(x: 0, y: 0, width: width, height: height)
            root.setNeedsLayout()
            root.layoutIfNeeded()
            let input = try XCTUnwrap(replyTextView(in: root))
            let frame = input.convert(input.bounds, to: root)
            XCTAssertTrue(root.bounds.insetBy(dx: -1, dy: -1).contains(frame), "Offscreen editor \(frame)")
            XCTAssertGreaterThan(frame.width, width * 0.55)
            XCTAssertGreaterThanOrEqual(frame.height, min(height - 10, 120))
            return input
        }

        let input = try resize(375, 324)
        XCTAssertEqual(input.text, original)
        let changed = original.replacingOccurrences(of: "南门", with: "1南门")
        input.text = changed
        input.delegate?.textViewDidChange?(input)
        XCTAssertEqual(draft, changed)
        let anchor = (changed as NSString).range(of: "南门")
        let selection = NSRange(location: anchor.location, length: character ? anchor.length : 0)
        input.selectedRange = selection
        for (width, height) in [(728, 104), (375, 324), (568, 76)] {
            let rotated = try resize(CGFloat(width), CGFloat(height))
            XCTAssertTrue(input === rotated)
            XCTAssertEqual(rotated.text, changed)
            XCTAssertEqual(rotated.selectedRange, selection)
        }
    }

    @MainActor
    private func replyTextView(in view: UIView) -> UITextView? {
        if let input = view as? UITextView, input.accessibilityIdentifier == "nuwa.replyEdit.text" {
            return input
        }
        for child in view.subviews {
            if let input = replyTextView(in: child) { return input }
        }
        return nil
    }
}
