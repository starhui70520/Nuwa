import Foundation

enum StreamDisplayPolicy {
    private static let backlogThreshold = 240
    private static let normalDrainDivisor = 3.2
    private static let mediumBytes = 6_000
    private static let largeBytes = 18_000

    static func drainCount(queued: Int, minimum: Int) -> Int {
        if queued <= minimum { return queued }
        if queued > backlogThreshold { return max(minimum, queued / 2) }
        return max(minimum, Int(ceil(Double(queued) / normalDrainDivisor)))
    }

    static func flushNanoseconds(bytes: Int, constrained: Bool) -> UInt64 {
        let milliseconds: UInt64
        if bytes > largeBytes {
            milliseconds = constrained ? 72 : 48
        } else if bytes > mediumBytes {
            milliseconds = constrained ? 54 : 38
        } else {
            milliseconds = constrained ? 42 : 30
        }
        return milliseconds * 1_000_000
    }
}
