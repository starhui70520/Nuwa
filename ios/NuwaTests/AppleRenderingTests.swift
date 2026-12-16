import XCTest
@testable import Nuwa

final class AppleRenderingTests: XCTestCase {
    @MainActor
    func testUnitTestHostDoesNotStartLiveAppServices() async {
        XCTAssertTrue(NuwaApp.isUnitTestHost)
    }

    func testLeftRightConsumesAnEntireEscapedDelimiter() {
        for (formula, expected) in [
            (#"\left\{x\right\}"#, "{x}"),
            (#"\left\langle x\right\rangle"#, "⟨x⟩"),
            (#"\left\lbrace x\right\rbrace"#, "{x}"),
            (#"\left(x\right)"#, "(x)"),
            (#"\left.x\right|"#, "x|")
        ] {
            let rendered = LatexParser.inlineAttributed(from: formula, darkMode: false)
            XCTAssertEqual(String(rendered.characters).filter { !$0.isWhitespace }, expected)
        }
    }

    func testBitmapIconProducesAnImage() {
        let bytes = RenderingIntegrityTests.icon(bits: 32, alpha: 128, masked: false)
        let image = NuwaFaviconDecoder.decodeWindowsICO(data: bytes)
        XCTAssertEqual(image?.cgImage?.width, 1)
        XCTAssertEqual(image?.cgImage?.height, 1)
    }
}
