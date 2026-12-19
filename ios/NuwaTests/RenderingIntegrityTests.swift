//
//  RenderingIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证 Markdown 代码围栏（`MarkdownFence`）在正文引导语后的识别边界与防误吞规则，以及 Windows ICO 位图（`WindowsIcon`）直通 Alpha 与传统掩码解码。
//  调用链与依赖：RenderingIntegrityTests -> MarkdownFence / WindowsIcon（同时为 `AppleRenderingTests` 提供合成 ICO 字节生成辅助方法）。
//  核心约束：
//  1. 行内提及三个反引号或闭合围栏长度不足时严禁把后续普通段落吞入代码块；合法引导前缀后的闭合代码块及波浪线围栏（`~~~~`）须准确拆分前缀、语言与代码体；
//  2. Windows ICO 解码须正确还原 BGRA 到 RGBA 通道映射，区分 32 位显式 Alpha、32 位全零 Alpha 不透明回退及 24 位 AND 掩码透明像素。
//

import XCTest
@testable import Nuwa

/// Markdown 围栏引导语边界解析与 Windows ICO 位图 Alpha/掩码通道解码测试套件。
final class RenderingIntegrityTests: XCTestCase {
    /// 验证正文中穿插提及三反引号或缺少等长闭合围栏时，`MarkdownFence.afterIntro` 不会误将后续段落识别为代码块。
    func testMentioningThreeBackticksNeverConsumesFollowingText() {
        for first in ["使用 ``` 来标注代码", "示例：```swift", "inline ```swift", "请键入 ```"] {
            XCTAssertNil(MarkdownFence.afterIntro(first, lines: [first, "下一段", "正文"], index: 0))
        }
        XCTAssertNil(MarkdownFence.afterIntro("示例：````", lines: ["示例：````", "字", "```"], index: 0))
    }

    /// 验证带引导语前缀的多行与单行代码围栏以及 4 波浪线 `~~~~c++` 开场围栏的语言标识与代码提取准确性。
    func testCompleteFenceAfterIntroductionAndStreamingStandardFence() {
        let lines = ["示例代码：```python", "print(1)", "```", "正文"]
        let result = MarkdownFence.afterIntro(lines[0], lines: lines, index: 0)
        XCTAssertEqual(result?.prefix, "示例代码：")
        XCTAssertEqual(result?.fence.language, "python")
        XCTAssertEqual(MarkdownFence.opening("```swift")?.language, "swift")
        XCTAssertEqual(MarkdownFence.opening("~~~~c++")?.count, 4)
        XCTAssertEqual(MarkdownFence.afterIntro("Code: ```swift print(1) ```", lines: [], index: 0)?.fence.singleLineCode, "print(1)")
    }

    /// 构造 70 字节的 1x1 像素合成 Windows ICO 二进制夹具，支持指定色深（24/32 位）、Alpha 字节与 AND 掩码位。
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

    /// 验证 32 位直通 Alpha、32 位零 Alpha 不透明兼容回退以及 24 位传统掩码透明像素均能精确解码为预期 RGBA 字节。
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

    /// 验证 Markdown 表格行拆分正确处理独立货币 `$12` / `$100 | $200`、转义 `\$` 以及 `$...$` / `$$...$$` / `\(...\)` / `\[...\]` / 行内代码中的竖线而不吞列。
    func testTableRowSplittingPreservesCurrencyAndMathSpans() {
        XCTAssertEqual(MarkdownMessageView.splitTableRow("| Item | $12 | Qty |"), ["Item", "$12", "Qty"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow("| $100 | $200 |"), ["$100", "$200"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow("|$100|$200|"), ["$100", "$200"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow(#"| \$12 | Qty |"#), [#"\$12"#, "Qty"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow(#"|$a \| b$| c |"#), [#"$a \| b$"#, "c"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow("|$a | b$| c |"), ["$a | b$", "c"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow(#"|\(a | b\)| c |"#), [#"\(a | b\)"#, "c"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow(#"|\[a | b\]| c |"#), [#"\["# + "a | b" + #"\]"#, "c"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow("| $$a | b$$ | c |"), ["$$a | b$$", "c"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow("| $$ | Qty |"), ["$$", "Qty"])
        XCTAssertEqual(MarkdownMessageView.splitTableRow("| `$a | b$` | c |"), ["`$a | b$`", "c"])
    }
}
