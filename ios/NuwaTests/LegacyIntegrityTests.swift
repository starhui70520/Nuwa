//
//  LegacyIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证旧版 DeepSeek `mapping` 节点图结构（多分支、`current_node`、思维链/搜索/工具片段、单向 `parent` 回指、
//           重复边、数字节点 ID 及有向环）在直传 JSON 解析与 V3 ZIP 导出再导入往返中的无损转换与防死循环能力。
//  调用链与依赖：LegacyIntegrityTests -> DeepSeekZipImporter.parseDirectJsonData ->
//              DeepSeekZipExporter.exportSessionsToZip -> DeepSeekZipImporter.parseZipData。
//  核心约束：
//  1. 旧版 `THINK` / `SEARCH` / `TOOL` / `RESPONSE` / `FILE` 片段及 `nuwa_exclude_from_memory` 标记在升级 V3 归档往返后须完整保留，且剥离未落盘的旧路径与外部 ID；
//  2. 遇到重复子节点引用、整数类型节点键或恶意/异常父子环路时，图遍历必须去重断环，不产生重复消息行也不陷入无限递归。
//

import XCTest
@testable import Nuwa

/// 旧版 `mapping` 会话图多分支元数据升级往返与异常环路/重复边防御测试套件。
final class LegacyIntegrityTests: XCTestCase {
    /// 覆盖双分支、`current_node` 选中路径、仅含 `parent` 属性的悬挂载点、记忆排除附件及思考/搜索/网页抓取片段的旧版 JSON 夹具。
    private let fixture = Data(#"""
    [{"id":"legacy-branches","title":"legacy","current_node":"first","mapping":{
      "root":{"children":["q"]},
      "q":{"message":{"fragments":[{"type":"REQUEST","content":"question"},{"type":"FILE","files":[
        {"file_name":"guide.txt","file_size":12,"export_path":"legacy/guide.txt","nuwa_exclude_from_memory":true}
      ]}]},"children":["first","second"]},
      "first":{"message":{"fragments":[
        {"type":"THINK","content":"reason"},
        {"type":"SEARCH","query":"poi","results":[{"url":"https://example.org","title":"source"}]},
        {"type":"TOOL","action":"open","url":"https://example.org","title":"source"},
        {"type":"RESPONSE","content":"one"}
      ]}},
      "second":{"message":{"fragments":[{"type":"RESPONSE","content":"two"}]}},
      "follow":{"parent":"second","message":{"fragments":[{"type":"REQUEST","content":"more"}]}}
    }}]
    """#.utf8)

    /// 验证旧版多分支会话及思考链、搜索结果、网页打开工具块与附件记忆排除属性在导出为 V3 ZIP 并重导入后完全一致。
    func testLegacyBranchesAndMetadataSurviveV3RoundTrip() throws {
        let session = try XCTUnwrap(DeepSeekZipImporter.parseDirectJsonData(fixture).first)
        let bytes = try DeepSeekZipExporter.exportSessionsToZip([session])
        let reopened = try XCTUnwrap(DeepSeekZipImporter.parseZipData(bytes).first)
        for chat in [session, reopened] {
            XCTAssertEqual(chat.messages.count, 4)
            XCTAssertEqual(chat.visibleMessages().map(\.content), ["question", "one"])
            let second = try XCTUnwrap(chat.messages.first(where: { $0.content == "two" }))
            XCTAssertEqual(chat.messages.first(where: { $0.content == "more" })?.parentId, second.id)
            let file = try XCTUnwrap(chat.messages.first?.files.first)
            XCTAssertEqual(file.name, "guide.txt")
            XCTAssertEqual(file.size, 12)
            XCTAssertNil(file.serverId)
            XCTAssertNil(file.localFileName)
            XCTAssertEqual(file.excludeFromMemory, true)
            let reply = try XCTUnwrap(chat.messages.first(where: { $0.content == "one" }))
            XCTAssertEqual(reply.reasoning, "reason")
            XCTAssertTrue(reply.blocks.contains {
                if case .webSearchResult(_, _, _, let items, _) = $0 { return items.first?.title == "source" }
                return false
            })
            XCTAssertTrue(reply.blocks.contains {
                if case .webFetchResult = $0 { return true }
                return false
            })
        }
    }

    /// 验证 `mapping` 图中存在重复子节点边（`[1,1]`）、数字 ID 及 `2 -> 1` 回环时，解析器准确去重并收敛为 3 条消息与正确的可见主线。
    func testLegacyRepeatedEdgesNumericIdsAndCycleDoNotDuplicateRows() throws {
        let data = Data(#"""
        [{"mapping":{"root":{"children":[1,1]},"1":{"message":{"role":"user","content":"q"},"children":[2,3]},
        "2":{"message":{"content":"old"},"children":[1]},"3":{"message":{"content":"active"}}}}]
        """#.utf8)
        let chat = try XCTUnwrap(DeepSeekZipImporter.parseDirectJsonData(data).first)
        XCTAssertEqual(chat.messages.count, 3)
        XCTAssertEqual(chat.visibleMessages().map(\.content), ["q", "active"])
    }
}
