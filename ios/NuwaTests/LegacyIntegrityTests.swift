import XCTest
@testable import Nuwa

final class LegacyIntegrityTests: XCTestCase {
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
