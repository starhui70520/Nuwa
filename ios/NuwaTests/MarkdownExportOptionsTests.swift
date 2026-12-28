//
//  MarkdownExportOptionsTests.swift
//  NuwaTests
//
//  模块职责：验证 Markdown 导出选项契约（四端统一，仅影响 `.md` 输出）：默认输出 = 统一轮次结构（思考块位于 `**助手：**` 之后）+ 文档头一行、
//           `includeThinking == false` 时完全省略深度思考折叠块、`includeTimestamps == true` 时仅用户消息在 `**用户：**` 后输出发送时间行、
//           时间戳本地时区 24 小时制补零与占位时间跳过、附件名清单位于时间行之后正文之前、自选轮次导出文档头轮数，以及设置持久化默认值。
//  调用链与依赖：MarkdownExportOptionsTests -> DeepSeekZipExporter（writeTemporaryMarkdownFile / markdownDocument / markdownExportTimeStamp）、
//              SettingsStore.markdownExportOptions、ContextCompaction.contextRounds。
//  核心约束：
//  1. 文档头固定为 `> 导出时间：YYYY-MM-dd HH:mm · 共 N 轮对话`，N 为该会话可见链中 `role == .user` 的数量（自选轮次导出为选中轮数）；
//  2. 每轮顺序固定为 `**用户：**` → 发送时间行 `*YYYY-MM-dd HH:mm*`（仅用户消息）→ `> 附件：…` → 用户正文 → `**助手：**` → 思考块 → 助手正文 → `---`；
//  3. 思考块 `<details>` 固定位于 `**助手：**` 之后、助手正文之前（四端统一顺序）；
//  4. `createdAt` 不晚于 1970-01-01 00:00:00 UTC（`<= 0`）视为占位/缺失时间，跳过时间行；`.zip` 备份导出逻辑不在本套件范围内且不受选项影响。
//

import Foundation
import XCTest
@testable import Nuwa

/// Markdown 导出选项、文档头格式与设置持久化契约测试套件。
final class MarkdownExportOptionsTests: XCTestCase {
    // MARK: - Fixtures

    /// 构造两轮完整问答会话：第 1 轮助手含思考内容，第 2 轮用户携带附件；消息时间均为远离纪元的固定值以便断言时间行。
    private func makeSession(title: String = "江南夜雨") -> ChatSession {
        var u1 = ChatMessage(role: .user, content: "请写一段开场白", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        var a1 = ChatMessage(
            parentId: u1.id, role: .assistant,
            content: "雨落青瓦，长街灯火初明。", reasoning: "构思江南意象",
            createdAt: Date(timeIntervalSince1970: 1_700_000_030)
        )
        u1.selectedChildId = a1.id
        let ref = FileAttachment(name: "参考图.png", size: 10, isImage: true, localFileName: "ref.png")
        var u2 = ChatMessage(
            parentId: a1.id, role: .user, content: "继续写下去", files: [ref],
            createdAt: Date(timeIntervalSince1970: 1_700_000_060)
        )
        let a2 = ChatMessage(
            parentId: u2.id, role: .assistant, content: "她撑伞走过石桥。",
            createdAt: Date(timeIntervalSince1970: 1_700_000_090)
        )
        a1.selectedChildId = u2.id
        u2.selectedChildId = a2.id
        return ChatSession(title: title, rootMessageId: u1.id, messages: [u1, a1, u2, a2])
    }

    /// 以指定选项流式写出会话 Markdown 临时文件并读取为字符串，文件名带随机后缀避免并行用例冲突，调用方负责清理。
    private func exportText(
        _ sessions: [ChatSession],
        fileName: String = "nuwa-test-\(UUID().uuidString).md",
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) throws -> (url: URL, text: String) {
        let url = try DeepSeekZipExporter.writeTemporaryMarkdownFile(fileName: fileName, sessions: sessions, options: options)
        let text = try String(contentsOf: url, encoding: .utf8)
        return (url, text)
    }

    /// 判断单行是否为 Markdown 导出发送时间行 `*YYYY-MM-dd HH:mm*`。
    private func isTimeStampLine(_ line: String) -> Bool {
        let match = line.range(of: #"^\*\d{4}-\d{2}-\d{2} \d{2}:\d{2}\*$"#, options: .regularExpression)
        return match == line.startIndex..<line.endIndex
    }

    /// 返回 Markdown 文档中所有发送时间行（按出现顺序）。
    private func timeStampLines(_ md: String) -> [String] {
        md.components(separatedBy: "\n").filter { self.isTimeStampLine($0) }
    }

    /// 断言 `text` 整体匹配正则（基于 `NSRegularExpression` 语义，兼容 iOS 15 测试目标，不使用 iOS 16+ `Regex`）。
    private func assertWholeMatch(_ text: String, _ pattern: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(text.range(of: pattern, options: .regularExpression), text.startIndex..<text.endIndex, "“\(text)” 不匹配 \(pattern)", file: file, line: line)
    }

    /// 提取 Markdown 文档中所有文档头行（以 `> 导出时间：` 开头）。
    private func headerLines(_ md: String) -> [String] {
        md.components(separatedBy: "\n").filter { $0.hasPrefix("> 导出时间：") }
    }

    // MARK: - Default options

    /// 验证默认选项输出 = 统一结构（`## 第 k 轮` → `**用户：**` → 用户正文 → `**助手：**` → `<details>` → 助手正文 → `---`）+ 文档头一行，且不输出任何时间行。
    func testDefaultOptionsKeepLegacyStructureAndAddDocumentHeader() throws {
        let session = makeSession()
        let result = try exportText([session], fileName: DeepSeekZipExporter.markdownFileName(singleTitle: session.title))
        defer { try? FileManager.default.removeItem(at: result.url) }
        let md = result.text

        let lines = md.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "# 江南夜雨")
        XCTAssertEqual(lines[1], "")
        XCTAssertTrue(lines[2].hasPrefix("> 导出时间："), lines[2])
        XCTAssertTrue(lines[2].hasSuffix(" · 共 2 轮对话"), lines[2])
        let stamp = lines[2]
            .replacingOccurrences(of: "> 导出时间：", with: "")
            .replacingOccurrences(of: " · 共 2 轮对话", with: "")
        assertWholeMatch(stamp, #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$"#)
        XCTAssertEqual(lines[3], "")
        XCTAssertEqual(lines[4], "## 第 1 轮")

        XCTAssertTrue(md.contains("## 第 1 轮\n\n**用户：**\n\n请写一段开场白\n\n"))
        // 思考块位于 `**助手：**` 之后、助手正文之前
        XCTAssertTrue(md.contains("**助手：**\n\n<details><summary>深度思考</summary>\n\n构思江南意象\n\n</details>\n\n雨落青瓦，长街灯火初明。\n\n---\n\n"))
        XCTAssertFalse(md.contains("</details>\n\n**助手：**"))
        XCTAssertTrue(md.contains("## 第 2 轮\n\n**用户：**\n\n> 附件：参考图.png\n\n继续写下去\n\n"))
        XCTAssertTrue(md.hasSuffix("**助手：**\n\n她撑伞走过石桥。\n\n---\n\n"))
        XCTAssertTrue(timeStampLines(md).isEmpty)
        XCTAssertEqual(headerLines(md).count, 1)

        // 契约默认值
        XCTAssertEqual(MarkdownExportOptions(), MarkdownExportOptions(includeThinking: true, includeTimestamps: false))
        XCTAssertNotEqual(MarkdownExportOptions(), MarkdownExportOptions(includeThinking: false))
        XCTAssertNotEqual(MarkdownExportOptions(), MarkdownExportOptions(includeTimestamps: true))
    }

    /// 验证多会话导出时每个会话各自输出文档头（轮数独立计数），且同一文档内所有文档头共用同一导出时刻。
    func testMultiSessionDocumentWritesOneHeaderPerSessionWithSharedExportTime() throws {
        let result = try exportText([makeSession(title: "甲会话"), makeSession(title: "乙会话")])
        defer { try? FileManager.default.removeItem(at: result.url) }
        let md = result.text

        XCTAssertTrue(md.contains("# 甲会话\n\n> 导出时间："))
        XCTAssertTrue(md.contains("\n---\n\n# 乙会话\n\n> 导出时间："))
        let headers = headerLines(md)
        XCTAssertEqual(headers.count, 2)
        guard headers.count == 2 else { return }
        XCTAssertTrue(headers.allSatisfy { $0.hasSuffix(" · 共 2 轮对话") })
        XCTAssertEqual(headers[0], headers[1])
    }

    // MARK: - includeThinking

    /// 验证 `includeThinking == false` 时完全不输出 `<details>` 折叠块与思考正文，`**助手：**` 后直接接助手正文，文档头保持不变。
    func testIncludeThinkingFalseOmitsDetailsBlocks() throws {
        let result = try exportText([makeSession()], options: MarkdownExportOptions(includeThinking: false))
        defer { try? FileManager.default.removeItem(at: result.url) }
        let md = result.text

        XCTAssertFalse(md.contains("<details>"))
        XCTAssertFalse(md.contains("</details>"))
        XCTAssertFalse(md.contains("深度思考"))
        XCTAssertFalse(md.contains("构思江南意象"))
        XCTAssertTrue(md.contains("## 第 1 轮\n\n**用户：**\n\n请写一段开场白\n\n**助手：**\n\n雨落青瓦，长街灯火初明。\n\n---\n\n"))
        XCTAssertTrue(md.contains(" · 共 2 轮对话\n\n## 第 1 轮\n\n"))
        XCTAssertEqual(headerLines(md).count, 1)
    }

    // MARK: - includeTimestamps

    /// 验证 `includeTimestamps == true` 时仅用户消息在 `**用户：**` 后输出发送时间行，且位于附件/正文之前；助手消息无时间行。
    func testIncludeTimestampsAddsUserTimeOnlyBeforeAttachmentsAndBody() throws {
        let session = makeSession()
        let result = try exportText([session], options: MarkdownExportOptions(includeTimestamps: true))
        defer { try? FileManager.default.removeItem(at: result.url) }
        let md = result.text

        let u1Time = DeepSeekZipExporter.markdownExportTimeStamp(Date(timeIntervalSince1970: 1_700_000_000))
        let u2Time = DeepSeekZipExporter.markdownExportTimeStamp(Date(timeIntervalSince1970: 1_700_000_060))
        XCTAssertTrue(md.contains("## 第 1 轮\n\n**用户：**\n\n*\(u1Time)*\n\n请写一段开场白\n\n"))
        XCTAssertTrue(md.contains("## 第 2 轮\n\n**用户：**\n\n*\(u2Time)*\n\n> 附件：参考图.png\n\n继续写下去\n\n"))
        // 助手标签后直接是正文/思考块，绝不输出时间行
        XCTAssertFalse(md.contains("**助手：**\n\n*"))
        XCTAssertEqual(timeStampLines(md), ["*\(u1Time)*", "*\(u2Time)*"])
        // 深度思考块默认仍输出，且位于 `**助手：**` 之后、助手正文之前
        XCTAssertTrue(md.contains("**助手：**\n\n<details><summary>深度思考</summary>\n\n构思江南意象\n\n</details>\n\n雨落青瓦，长街灯火初明。\n\n---\n\n"))
    }

    /// 验证用户消息 `createdAt` 不晚于纪元（占位/缺失时间）时跳过时间行，且空正文仅附件的消息结构保持 `**用户：**` → `> 附件：`。
    func testNonPositiveCreatedAtSkipsTimeStampLine() throws {
        let note = FileAttachment(name: "笔记.pdf", size: 10, isImage: false, localFileName: "note.pdf")
        var u = ChatMessage(role: .user, content: "", files: [note], createdAt: Date(timeIntervalSince1970: 0))
        let a = ChatMessage(
            parentId: u.id, role: .assistant, content: "收到附件",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        u.selectedChildId = a.id
        let session = ChatSession(title: "占位时间", rootMessageId: u.id, messages: [u, a])

        let result = try exportText([session], options: MarkdownExportOptions(includeTimestamps: true))
        defer { try? FileManager.default.removeItem(at: result.url) }
        let md = result.text

        let headers = headerLines(md)
        XCTAssertEqual(headers.count, 1)
        guard headers.count == 1 else { return }
        assertWholeMatch(headers[0], #"^> 导出时间：\d{4}-\d{2}-\d{2} \d{2}:\d{2} · 共 1 轮对话$"#)
        // 剔除文档头后与既有结构逐字一致：占位时间不输出时间行，空正文仅输出附件行
        let stripped = md.replacingOccurrences(of: headers[0] + "\n\n", with: "<HEADER>\n\n")
        XCTAssertEqual(
            stripped,
            "# 占位时间\n\n<HEADER>\n\n## 第 1 轮\n\n**用户：**\n\n> 附件：笔记.pdf\n\n**助手：**\n\n收到附件\n\n---\n\n"
        )
        XCTAssertTrue(timeStampLines(md).isEmpty)
    }

    /// 验证时间戳格式化：本地时区、24 小时制、年月日时分全部补零，且不含 AM/PM 标记。
    func testTimeStampFormatIsLocalZeroPadded24Hour() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let morning = calendar.date(from: DateComponents(year: 2024, month: 3, day: 5, hour: 7, minute: 9, second: 0))
        let evening = calendar.date(from: DateComponents(year: 2024, month: 12, day: 31, hour: 15, minute: 4, second: 0))
        XCTAssertEqual(DeepSeekZipExporter.markdownExportTimeStamp(try XCTUnwrap(morning)), "2024-03-05 07:09")
        XCTAssertEqual(DeepSeekZipExporter.markdownExportTimeStamp(try XCTUnwrap(evening)), "2024-12-31 15:04")
        assertWholeMatch(DeepSeekZipExporter.markdownExportTimeStamp(Date()), #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$"#)
    }

    // MARK: - Selective rounds export

    /// 验证自选轮次 Markdown 文档：文档头轮数取选中轮数、轮次自 1 重新编号、仅含选中轮次内容，思考块位于 `**助手：**` 之后，并按选项输出时间行/省略深度思考块。
    func testSelectiveRoundsDocumentUsesSelectedCountAndOptions() {
        let session = makeSession()
        let rounds = ContextCompaction.contextRounds(in: session.visibleMessages())
        XCTAssertEqual(rounds.count, 2)
        let exportedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let exportStamp = DeepSeekZipExporter.markdownExportTimeStamp(exportedAt)

        let picked = Array(rounds.suffix(1))
        let secondTime = DeepSeekZipExporter.markdownExportTimeStamp(rounds[1].question.createdAt)
        let md = DeepSeekZipExporter.markdownDocument(
            title: "江南夜雨",
            rounds: picked,
            options: MarkdownExportOptions(includeTimestamps: true),
            exportedAt: exportedAt
        )
        XCTAssertEqual(
            md,
            "# 江南夜雨\n\n"
                + "> 导出时间：\(exportStamp) · 共 1 轮对话\n\n"
                + "## 第 1 轮\n\n"
                + "**用户：**\n\n*\(secondTime)*\n\n> 附件：参考图.png\n\n继续写下去\n\n"
                + "**助手：**\n\n她撑伞走过石桥。\n\n---\n\n"
        )

        let noThinking = DeepSeekZipExporter.markdownDocument(
            title: "江南夜雨",
            rounds: rounds,
            options: MarkdownExportOptions(includeThinking: false, includeTimestamps: true),
            exportedAt: exportedAt
        )
        XCTAssertTrue(noThinking.hasPrefix("# 江南夜雨\n\n> 导出时间：\(exportStamp) · 共 2 轮对话\n\n## 第 1 轮\n\n"))
        XCTAssertFalse(noThinking.contains("<details>"))
        XCTAssertFalse(noThinking.contains("构思江南意象"))
        XCTAssertTrue(noThinking.contains("**助手：**\n\n雨落青瓦，长街灯火初明。\n\n---\n\n## 第 2 轮\n\n**用户：**\n\n*\(secondTime)*\n\n"))
        XCTAssertEqual(timeStampLines(noThinking).count, 2)

        // 默认选项：保留深度思考块（`**助手：**` 之后）、无时间行
        let legacy = DeepSeekZipExporter.markdownDocument(title: "江南夜雨", rounds: rounds, exportedAt: exportedAt)
        XCTAssertTrue(legacy.contains("**用户：**\n\n请写一段开场白\n\n**助手：**\n\n<details><summary>深度思考</summary>\n\n构思江南意象\n\n</details>\n\n雨落青瓦，长街灯火初明。\n\n---\n\n"))
        XCTAssertTrue(timeStampLines(legacy).isEmpty)
        XCTAssertTrue(legacy.hasSuffix("\n\n---\n\n"))
    }

    // MARK: - Settings persistence

    /// 验证设置默认值（包含深度思考 = 开，包含消息时间 = 关）、`markdownExportOptions` 快照以及切换后经 `UserDefaults` 重载仍持久化。
    @MainActor
    func testSettingsDefaultsAndPersistenceForMarkdownExportOptions() {
        let suiteName = "nuwa.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vault = CredentialVault(load: { _ in nil }, save: { _, _ in true })
        let store = SettingsStore(defaults: defaults, vault: vault, balanceLoader: { _, _, _, _ in nil })
        XCTAssertTrue(store.markdownExportIncludeThinking)
        XCTAssertFalse(store.markdownExportIncludeTimestamps)
        XCTAssertEqual(store.markdownExportOptions, MarkdownExportOptions())

        store.markdownExportIncludeThinking = false
        store.markdownExportIncludeTimestamps = true
        XCTAssertEqual(store.markdownExportOptions, MarkdownExportOptions(includeThinking: false, includeTimestamps: true))

        let reloaded = SettingsStore(defaults: defaults, vault: vault, balanceLoader: { _, _, _, _ in nil })
        XCTAssertFalse(reloaded.markdownExportIncludeThinking)
        XCTAssertTrue(reloaded.markdownExportIncludeTimestamps)
        XCTAssertEqual(reloaded.markdownExportOptions, MarkdownExportOptions(includeThinking: false, includeTimestamps: true))
        XCTAssertNotEqual(reloaded.markdownExportOptions, MarkdownExportOptions())
    }
}
