import XCTest
@testable import Nuwa

final class RenderingIntegrityTests: XCTestCase {
    func testMentioningThreeBackticksNeverConsumesFollowingText() {
        for first in ["使用 ``` 来标注代码", "示例：```swift", "inline ```swift", "请键入 ```"] {
            XCTAssertNil(MarkdownFence.afterIntro(first, lines: [first, "下一段", "正文"], index: 0))
        }
        XCTAssertNil(MarkdownFence.afterIntro("示例：````", lines: ["示例：````", "字", "```"], index: 0))
    }

    func testCompleteFenceAfterIntroductionAndStreamingStandardFence() {
        let lines = ["示例代码：```python", "print(1)", "```", "正文"]
        let result = MarkdownFence.afterIntro(lines[0], lines: lines, index: 0)
        XCTAssertEqual(result?.prefix, "示例代码：")
        XCTAssertEqual(result?.fence.language, "python")
        XCTAssertEqual(MarkdownFence.opening("```swift")?.language, "swift")
        XCTAssertEqual(MarkdownFence.opening("~~~~c++")?.count, 4)
        XCTAssertEqual(MarkdownFence.afterIntro("Code: ```swift print(1) ```", lines: [], index: 0)?.fence.singleLineCode, "print(1)")
    }

    static func icon(bits: UInt8, alpha: UInt8, masked: Bool) -> Data {
        var bytes = [UInt8](repeating: 0, count: 70)
        bytes[2] = 1
        bytes[4] = 1
        bytes[6] = 1
        bytes[7] = 1
        bytes[10] = 1
        bytes[12] = bits
        bytes[14] = 48
        bytes[18] = 22
        bytes[22] = 40
        bytes[26] = 1
        bytes[30] = 2
        bytes[34] = 1
        bytes[36] = bits
        bytes[62] = 3
        bytes[63] = 4
        bytes[64] = 200
        bytes[65] = alpha
        bytes[66] = masked ? 128 : 0
        return Data(bytes)
    }

    func testBitmapIconStraightAlphaAndLegacyMask() {
        for (depth, alpha, mask, expected) in [(32, 128, true, 128), (32, 0, false, 255), (24, 0, true, 0)] {
            let bytes = Self.icon(bits: UInt8(depth), alpha: UInt8(alpha), masked: mask)
            guard case .rgba(let width, let height, let pixels) = WindowsIcon.decode(bytes) else {
                return XCTFail("Missing bitmap")
            }
            XCTAssertEqual(width, 1)
            XCTAssertEqual(height, 1)
            XCTAssertEqual(pixels, Data([200, 4, 3, UInt8(expected)]))
        }
    }
}
