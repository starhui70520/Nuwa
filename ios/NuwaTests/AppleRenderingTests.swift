//
//  AppleRenderingTests.swift
//  NuwaTests
//
//  模块职责：验证 Apple 平台宿主环境探测、LaTeX 行内转义定界符解析渲染以及 Windows ICO 位图图标解码。
//  调用链与依赖：AppleRenderingTests -> NuwaApp.isUnitTestHost / LatexParser.inlineAttributed / NuwaFaviconDecoder.decodeWindowsICO。
//  核心约束：单元测试宿主启动时必须识别 `isUnitTestHost == true` 以禁止拉起真实线上后台服务；
//           LaTeX `\left` / `\right` 必须完整消费紧随其后的转义定界符词素。
//

import XCTest
@testable import Nuwa

/// Apple 平台宿主隔离、LaTeX 行内公式定界符与 ICO 站点图标解码测试套件。
final class AppleRenderingTests: XCTestCase {
    /// 验证单元测试运行时宿主标记为真，确保 `NuwaApp` 不会启动在线轮询或实时通知等生产服务。
    @MainActor
    func testUnitTestHostDoesNotStartLiveAppServices() async {
        XCTAssertTrue(NuwaApp.isUnitTestHost)
    }

    /// 验证 `LatexParser` 处理 `\left` 与 `\right` 时完整吞并转义括号（如 `\{`、`\langle`、`\lbrace` 及空定界符 `.`）。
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

    /// 验证 `NuwaFaviconDecoder` 能将 32 位带 Alpha 通道的未压缩 DIB 位图 ICO 数据解码为 1x1 `CGImage`。
    func testBitmapIconProducesAnImage() {
        let bytes = RenderingIntegrityTests.icon(bits: 32, alpha: 128, masked: false)
        let image = NuwaFaviconDecoder.decodeWindowsICO(data: bytes)
        XCTAssertEqual(image?.cgImage?.width, 1)
        XCTAssertEqual(image?.cgImage?.height, 1)
    }
}
