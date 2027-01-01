import SwiftUI
import UIKit
import XCTest
@testable import Nuwa

final class ReplyEditorLayoutTests: XCTestCase {
    @MainActor
    func testRotationWithKeyboardKeepsOrdinaryReply() async throws {
        try await rotate(character: false)
    }

    @MainActor
    func testRotationWithKeyboardKeepsCharacterReplyAndSelection() async throws {
        try await rotate(character: true)
    }

    @MainActor
    private func rotate(character: Bool) async throws {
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
        // A detached UIHostingController can defer building UIViewRepresentable
        // until it enters a visible scene, even after layoutIfNeeded().
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        container.addChild(host)
        let root = try XCTUnwrap(host.view)
        container.view.addSubview(root)
        host.didMove(toParent: container)
        defer {
            host.willMove(toParent: nil)
            root.removeFromSuperview()
            host.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }

        // Drive the actual SwiftUI form using the remaining space above a docked
        // keyboard. This is independent of the simulator's hardware keyboard flag.
        @MainActor
        func resize(_ width: CGFloat, _ height: CGFloat) async throws -> UITextView {
            container.view.layoutIfNeeded()
            let safe = container.view.safeAreaLayoutGuide.layoutFrame
            // Fit a landscape viewport inside the portrait test window. Scaling
            // the container leaves SwiftUI's proposed size and our checks in points.
            let scale = min(1, safe.width / width, safe.height / height)
            root.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            root.center = CGPoint(x: safe.midX, y: safe.midY)
            root.transform = CGAffineTransform(scaleX: scale, y: scale)
            root.setNeedsLayout()
            var previousFrame: CGRect?
            var settled: UITextView?
            let deadline = Date().addingTimeInterval(5)
            repeat {
                root.layoutIfNeeded()
                if let field = replyTextView(in: root), field.window === window {
                    let frame = field.convert(field.bounds, to: root)
                    if !frame.isEmpty, frame == previousFrame,
                       root.bounds.insetBy(dx: -1, dy: -1).contains(frame),
                       frame.width > width * 0.55, frame.height >= min(height - 10, 120) {
                        settled = field
                        break
                    }
                    previousFrame = frame
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            } while Date() < deadline
            let input = try XCTUnwrap(settled, "Reply editor did not settle at \(root.bounds), last frame \(String(describing: previousFrame))")
            let frame = input.convert(input.bounds, to: root)
            XCTAssertTrue(root.bounds.insetBy(dx: -1, dy: -1).contains(frame), "Offscreen editor \(frame)")
            XCTAssertGreaterThan(frame.width, width * 0.55)
            XCTAssertGreaterThanOrEqual(frame.height, min(height - 10, 120))
            return input
        }

        let input = try await resize(375, 324)
        XCTAssertEqual(input.text, original)
        let changed = original.replacingOccurrences(of: "南门", with: "1南门")
        input.text = changed
        input.delegate?.textViewDidChange?(input)
        XCTAssertEqual(draft, changed)
        let anchor = (changed as NSString).range(of: "南门")
        let selection = NSRange(location: anchor.location, length: character ? anchor.length : 0)
        input.selectedRange = selection
        for (width, height) in [(728, 104), (375, 324), (568, 76)] {
            let rotated = try await resize(CGFloat(width), CGFloat(height))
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
