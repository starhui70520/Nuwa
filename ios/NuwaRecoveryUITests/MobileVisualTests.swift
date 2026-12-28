#if targetEnvironment(simulator)
import XCTest
import UIKit

/// Run in a freshly installed, signed-out simulator. The onboarding tour uses the
/// normal app launch. The second tour only navigates the existing offline fixture.
final class MobileVisualTests: XCTestCase {
    @MainActor func test01ChineseLogin() throws { try Tour(self, english: false).run(offline: false) }
    @MainActor func test02EnglishLogin() throws { try Tour(self, english: true).run(offline: false) }
    @MainActor func test03ChineseOfflineChat() throws { try Tour(self, english: false).run(offline: true) }
    @MainActor func test04EnglishOfflineChat() throws { try Tour(self, english: true).run(offline: true) }

    @MainActor
    private final class Tour {
        private let test: XCTestCase
        private let en: Bool
        private let app = XCUIApplication()
        private var captured = Set<String>()

        init(_ test: XCTestCase, english: Bool) {
            self.test = test
            self.en = english
        }

        func run(offline: Bool) throws {
            test.continueAfterFailure = false
            let device = XCUIDevice.shared
            device.orientation = .portrait
            defer {
                app.terminate()
                device.orientation = .portrait
            }
            // Nuwa reads its own locale preference in addition to iOS localization.
            app.launchArguments = [
                "-AppleLanguages", en ? "(en)" : "(zh-Hans)",
                "-AppleLocale", en ? "en_US" : "zh_CN",
                "-nuwa.locale", en ? "en-US" : "zh-CN"
            ]
            if offline { app.launchArguments.append("-NUWA_UI_TEST_STRESS") }
            app.launch()
            try wait("App did not reach the foreground", timeout: 30) { self.app.state == .runningForeground }
            if offline { try chatAndSettings() } else { try onboarding() }
            XCTAssertEqual(captured.count, offline ? 10 : 5)
        }

        private func onboarding() throws {
            let primary = app.buttons["nuwa.onboarding.primary"]
            let more = app.buttons["nuwa.onboarding.more"]
            try ready(primary, timeout: 25)
            try ready(more)
            // Do not proceed if this simulator offers a saved account instead.
            guard more.label == (en ? "Other sign-in options" : "其他登录方式"),
                  primary.label.contains("RankChord") else { throw failure("Expected a new, signed-out profile in the requested language") }
            XCTAssertFalse(primary.frame.intersects(more.frame))
            // The underlying buttons become accessible while the launch star is moving.
            settle(0.95)
            try capture("login-portrait")
            try rotate(landscape: true, anchor: more)
            try ready(primary)
            XCTAssertFalse(primary.frame.intersects(more.frame))
            try capture("login-landscape", landscape: true)
            try rotate(landscape: false, anchor: primary)

            primary.tap()
            let back = app.buttons[en ? "Back" : "返回"].firstMatch
            try ready(back)
            try exists(app.textFields.firstMatch, "Missing RankChord email form")
            try exists(app.buttons[en ? "Nuwa Privacy Policy" : "Nuwa 隐私政策"].firstMatch,
                       "The application and account privacy policies must be distinguishable")
            try capture("rankchord-empty")
            back.tap()
            try ready(more)
            more.tap()
            let custom = app.buttons["nuwa.onboarding.customApi"]
            try ready(custom)
            for name in ["DeepSeek Harness", "DeepSeek API"] {
                let method = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
                try exists(method, "Missing sign-in method \(name)")
            }
            try capture("login-options")
            custom.tap()
            try exists(app.staticTexts[en ? "Protocol" : "接口协议"].firstMatch, "Missing API protocol selector")
            try exists(app.secureTextFields.firstMatch, "Missing API key field")
            let verify = app.buttons[en ? "Verify and continue" : "验证并继续"].firstMatch
            try exists(verify, "Missing API verification action")
            XCTAssertFalse(verify.isEnabled, "A blank API key must not be submitted")
            try capture("custom-api-empty")
            for name in en ? ["OpenAI compatible", "Anthropic compatible", "Google Gemini"] : ["OpenAI 兼容", "Anthropic 兼容", "Google Gemini"] {
                try exists(app.buttons[name].firstMatch, "Missing localized protocol \(name)")
            }
        }

        private func chatAndSettings() throws {
            let timeline = app.collectionViews["nuwa.timeline.collectionView"]
            try exists(timeline, "Offline history did not load", timeout: 120)
            let title = app.staticTexts["nuwa.header.title"].firstMatch
            try exists(title, "Missing offline timeline title")
            guard title.label.contains("潮汐钟楼") else { throw failure("Expected the synthetic 1,200-turn history") }
            let attachment = app.buttons["nuwa.composer.attachmentButton"]
            try ready(attachment)
            try checkComposer(last: "voiceButton")
            try capture("chat-portrait")
            try rotate(landscape: true, anchor: attachment)
            XCTAssertTrue(timeline.frame.intersects(app.frame))
            try checkComposer(last: "voiceButton")
            try capture("chat-landscape", landscape: true)
            try tap("nuwa.composer.voiceButton")
            try checkComposer(last: "keyboardButton")
            try rotate(landscape: false, anchor: attachment)
            try checkComposer(last: "keyboardButton")
            try tap("nuwa.composer.keyboardButton")
            try checkComposer(last: "voiceButton")
            try tap("nuwa.composer.attachmentButton")
            try ready(app.buttons["nuwa.composer.documents"])
            try tap("nuwa.composer.attachmentButton")
            try wait("Attachment panel did not close") { !self.app.buttons["nuwa.composer.documents"].exists }

            try tap("nuwa.header.contextButton")
            let close = app.buttons["nuwa.contextSheet.closeButton"]
            try ready(close)
            try exists(app.staticTexts[en ? "Chat Settings" : "会话设置"].firstMatch, "Missing chat settings title")
            try exists(app.buttons["nuwa.imageMemory.expand"], "Missing image memory controls")
            try capture("chat-settings")
            close.tap()
            try wait("Chat settings did not close") { !close.exists }

            let settings = app.buttons["nuwa.drawer.settingsButton"]
            if !hittable(settings) { try tap("nuwa.header.drawerButton") }
            try ready(settings)
            try capture("drawer")
            settings.tap()
            try ready(app.buttons["nuwa.settings.closeButton"])
            let account = app.buttons["nuwa.settings.row.account"]
            try ready(account)
            try capture("settings")
            account.tap()
            try ready(app.buttons["nuwa.settings.backButton"])
            try exists(app.staticTexts[en ? "Account & API" : "账号与 API"].firstMatch, "Missing account page")
            try exists(app.switches["nuwa.settings.autoQuotas"].firstMatch, "Missing automatic quota switch")
            try capture("account-api")
            let settingsBack = app.buttons["nuwa.settings.backButton"]
            try rotate(landscape: true, anchor: settingsBack)
            try capture("account-landscape", landscape: true)
            try rotate(landscape: false, anchor: settingsBack)

            try revealAndTap("nuwa.settings.connect.api-key")
            try exists(app.staticTexts[en ? "API settings" : "API 设置"].firstMatch, "Missing API settings")
            try exists(app.secureTextFields.firstMatch, "Missing API key editor")
            try capture("api-editor")
            for label in en ? ["Base URL", "Model"] : ["API 地址 (Base URL)", "模型名称"] {
                try exists(app.staticTexts[label].firstMatch, "Missing API field \(label)")
            }
            try tap("nuwa.settings.backButton")
            try exists(app.switches["nuwa.settings.autoQuotas"].firstMatch, "API editor did not return to account settings")
            try tap("nuwa.settings.backButton")
            try ready(account)
            try revealAndTap("nuwa.settings.row.about")
            try exists(app.staticTexts[en ? "About Nuwa" : "关于 Nuwa"].firstMatch, "Missing About page")
            try exists(app.descendants(matching: .any).matching(identifier: "nuwa.settings.about.brand").firstMatch,
                       "Missing Nuwa version and brand")
            try capture("about")
            try rotate(landscape: true, anchor: settingsBack)
            try capture("about-landscape", landscape: true)
            try rotate(landscape: false, anchor: settingsBack)
        }

        private func capture(_ slug: String, landscape: Bool = false) throws {
            let name = "nuwa060-\(en ? "en" : "zh")-\(slug)"
            try wait("Unexpected orientation or keyboard for \(name)") {
                self.app.state == .runningForeground && self.oriented(landscape) && !self.app.keyboards.firstMatch.exists
            }
            settle(0.45)
            XCTAssertTrue(captured.insert(name).inserted, "Duplicate screenshot \(name)")
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            test.add(attachment)
        }

        private func rotate(landscape: Bool, anchor: XCUIElement) throws {
            XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
            var previous = CGRect.null
            try wait("Simulator did not finish rotating", timeout: 12) {
                guard self.oriented(landscape), anchor.exists else {
                    previous = .null
                    return false
                }
                let rect = anchor.frame
                let centered = self.app.frame.contains(CGPoint(x: rect.midX, y: rect.midY))
                guard !rect.isEmpty && centered else {
                    previous = .null
                    return false
                }
                defer { previous = rect }
                return previous == rect && anchor.isHittable
            }
            settle(0.4)
        }

        private func oriented(_ landscape: Bool) -> Bool {
            let rect = app.frame
            return !rect.isEmpty && (landscape ? rect.width > rect.height : rect.height > rect.width)
        }

        private func revealAndTap(_ id: String) throws {
            let control = app.buttons[id]
            settle(0.3)
            for _ in 0..<5 {
                if hittable(control) { break }
                app.swipeUp()
            }
            try ready(control)
            control.tap()
        }

        private func tap(_ id: String) throws {
            let control = app.buttons[id]
            try ready(control)
            control.tap()
        }

        private func checkComposer(last: String) throws {
            let ids = ["thinkingToggle", "searchToggle", "attachmentButton", last]
            let controls = ids.map { app.buttons["nuwa.composer." + $0] }
            try ready(controls[3])
            for action in controls { try ready(action) }
            let frames = controls.map { $0.frame }
            print("NUWA_SLOTS \(en ? "en" : "zh") \(app.frame) \(last) \(frames)")
            for (a, b) in zip(frames, frames.dropFirst()) { XCTAssertLessThan(a.maxX, b.minX) }
            for f in frames.suffix(2) {
                XCTAssertGreaterThanOrEqual(min(f.width, f.height), 44)
                XCTAssertTrue(app.frame.contains(f))
            }
        }

        private func hittable(_ element: XCUIElement) -> Bool {
            guard element.exists else { return false }
            let rect = element.frame
            guard !rect.isEmpty, app.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) else { return false }
            return element.isHittable
        }

        private func ready(_ element: XCUIElement, timeout: TimeInterval = 10) throws {
            try wait("Expected a visible interactive control", timeout: timeout) { self.hittable(element) }
        }

        private func exists(_ element: XCUIElement, _ reason: String, timeout: TimeInterval = 10) throws {
            guard element.waitForExistence(timeout: timeout) else { throw failure(reason) }
        }

        private func wait(_ reason: String, timeout: TimeInterval = 10, until condition: () -> Bool) throws {
            let end = ProcessInfo.processInfo.systemUptime + timeout
            repeat {
                if condition() { return }
                settle(0.12)
            } while ProcessInfo.processInfo.systemUptime < end
            throw failure(reason)
        }

        private func settle(_ duration: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(duration))
        }

        private func failure(_ reason: String) -> NSError {
            NSError(domain: "MobileVisualTests", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
    }
}
#endif
