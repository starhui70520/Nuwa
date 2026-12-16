import XCTest
@testable import Nuwa

final class CaptureIntegrityTests: XCTestCase {
    func testLateExposureAndTerminalCallbackWithoutProcessedPhoto() {
        var capture = CameraCapture()
        let first = UUID(), second = UUID()
        capture.begin(id: 10, ticket: first)
        capture.receive(id: 10, data: Data([1]))
        capture.cancel()
        capture.begin(id: 11, ticket: second)
        capture.receive(id: 10, data: Data([2]))
        XCTAssertNil(capture.finish(id: 10, failed: false))
        let lost = capture.finish(id: 11, failed: true)
        XCTAssertEqual(lost?.ticket, second)
        XCTAssertNil(lost?.data)
        capture.begin(id: 12, ticket: first)
        capture.receive(id: 12, data: Data([3]))
        XCTAssertEqual(capture.finish(id: 12, failed: false)?.data, Data([3]))
        XCTAssertNil(capture.finish(id: 12, failed: false))
    }

    func testCameraSendTiedToReviewedImageDraftSessionAndProvider() {
        let session = UUID(), provider = UUID()
        let intent = CameraSendIntent(photo: "captured", session: session, provider: provider, draft: DraftEntry(text: "hello"))
        let image = FileAttachment(name: "test.jpg", size: 44, isImage: true)
        var item = DraftAttachment(id: image.id, file: image, status: .uploading, sourcePhotoAssetId: "captured")
        func action(_ current: UUID, _ channel: UUID, _ text: String) -> CameraSendIntent.Action {
            intent.check(session: current, provider: channel, current: DraftEntry(text: text, attachments: [item]), canSend: true, busy: false)
        }
        XCTAssertEqual(action(session, provider, "hello"), .wait)
        item.status = .done
        XCTAssertEqual(action(session, provider, "hello"), .send)
        XCTAssertEqual(action(UUID(), provider, "hello"), .cancel)
        XCTAssertEqual(action(session, UUID(), "hello"), .cancel)
        XCTAssertEqual(action(session, provider, "edited"), .cancel)
        item.sourcePhotoAssetId = nil
        XCTAssertEqual(action(session, provider, "hello"), .cancel)
    }

    @MainActor
    func testCancelledCloudCompletionCannotClearNextHoldOrSend() async {
        let work = SpeechTranscription()
        let old = work.generation
        var delivered = [String]()
        var release: CheckedContinuation<String, Never>?
        let pending = work.start(perform: {
            await withCheckedContinuation { release = $0 }
        }, deliver: { result in delivered.append((try? result.get()) ?? "stale error") })
        while release == nil { await Task.yield() }
        work.cancel()
        XCTAssertNotEqual(old, work.generation)
        let next = work.start(perform: { "new" }, deliver: { result in delivered.append((try? result.get()) ?? "error") })
        release?.resume(returning: "old")
        await pending.value
        await next.value
        XCTAssertEqual(delivered, ["new"])
    }

    func testAudioTapKeepsPreviousBufferIsolatedAfterRestart() {
        let old = CloudAudioCaptureState()
        _ = old.append([1, 2], now: 1)
        old.reset()
        let current = CloudAudioCaptureState()
        _ = old.append([7, 8], now: 2)
        _ = current.append([3, 4], now: 3)
        XCTAssertEqual(current.drainSamples(), [3, 4])
        XCTAssertTrue(current.drainSamples().isEmpty)
    }
}
