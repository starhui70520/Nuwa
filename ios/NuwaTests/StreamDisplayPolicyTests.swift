import XCTest
@testable import Nuwa

final class StreamDisplayPolicyTests: XCTestCase {
    func testDrainPreservesBacklogBoundaryAndShortTail() {
        XCTAssertEqual(StreamDisplayPolicy.drainCount(queued: 3, minimum: 6), 3)
        XCTAssertEqual(StreamDisplayPolicy.drainCount(queued: 7, minimum: 6), 6)
        XCTAssertEqual(StreamDisplayPolicy.drainCount(queued: 240, minimum: 6), 75)
        XCTAssertEqual(StreamDisplayPolicy.drainCount(queued: 241, minimum: 6), 120)
    }

    func testFlushUsesUtf8SizeAndDeviceTier() {
        let cases: [(Int, UInt64, UInt64)] = [
            (6_000, 30, 42), (6_001, 38, 54), (18_000, 38, 54), (18_001, 48, 72)
        ]
        for (size, normal, constrained) in cases {
            XCTAssertEqual(StreamDisplayPolicy.flushNanoseconds(bytes: size, constrained: false), normal * 1_000_000)
            XCTAssertEqual(StreamDisplayPolicy.flushNanoseconds(bytes: size, constrained: true), constrained * 1_000_000)
        }
    }
}
