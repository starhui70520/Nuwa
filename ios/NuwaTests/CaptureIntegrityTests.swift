//
//  CaptureIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证相机拍照会话代际隔离、拍照直发意图（`CameraSendIntent`）防窜改校验、云端语音转写取消隔离与音频采样缓冲区重启隔离。
//  调用链与依赖：CaptureIntegrityTests -> CameraCapture / CameraSendIntent / DraftEntry / DraftAttachment /
//              SpeechTranscription / CloudAudioCaptureState。
//  核心约束：
//  1. 已取消或已完成的旧拍照会话 ID 的迟到曝光帧与完成回调必须被静默丢弃，且单次拍摄终态最多消费一次；
//  2. 拍照确认自动发送仅在原定会话、原定 Provider、草稿文本未改且带匹配 `sourcePhotoAssetId` 的图片上传完毕时触发，任何上下文漂移立即取消自动发送；
//  3. 已取消的旧语音转写异步回调不得覆盖或清空新发起的语音任务，重启后的音频采集状态不得混入旧实例残留采样。
//

import XCTest
@testable import Nuwa

/// 相机拍照采集、拍照直发上下文绑定、云端语音转写代际取消与音频缓冲隔离测试套件。
final class CaptureIntegrityTests: XCTestCase {
    /// 验证已取消旧快门 ID 的迟到图像帧被忽略、拍摄失败时仅返回凭据而不含脏数据，且正常完成回调具备一次性幂等语义。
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

    /// 验证拍照自动发送意图在附件上传中保持等待、上传完成后放行发送，一旦会话、Provider、草稿文本或照片资产 ID 变化立即取消。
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

    /// 验证云端语音识别取消会递增代际，使迟到恢复的旧识别结果被丢弃，绝不污染或清除后续新一轮按住说话任务的结果。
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

    /// 验证重启音频采集后旧 `CloudAudioCaptureState` 缓冲区的写入不会串入新状态实例，且 `drainSamples` 一次性排空采样。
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
