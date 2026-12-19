/// 模块职责：提供相机拍照曝光生命周期状态机（`CameraCapture`）与预览页点击“直接发送”时的跨异步阶段意图一致性守卫（`CameraSendIntent`）。
/// 调用链与依赖：由相机拍摄控制器在串行捕获队列上驱动 `CameraCapture` 配对 AVFoundation 照片处理回调与最终完成回调；由输入/发送流使用 `CameraSendIntent` 判定照片落盘完成后是否仍可安全自动触发发送。
/// 核心约束与不变量：`CameraCapture` 仅允许由 AVFoundation 的终态回调 `finish(id:failed:)` 结算单次曝光（兼容无中间处理回调的异常路径）；用户在相机预览点击发送后，一旦会话切换、渠道凭据变更、草稿文本被编辑或挂载了非本次拍照的其它附件，`CameraSendIntent.check` 必须立即返回 `.cancel` 中止自动发送。

import Foundation

/// 由串行拍摄队列独占持有的单次曝光数据收集状态机，确保仅在 AVFoundation 终态回调且曝光 ID 匹配时交付拍得的照片字节。
struct CameraCapture {
    private var exposure: (id: Int64, ticket: UUID, data: Data?)?

    mutating func begin(id: Int64, ticket: UUID) { exposure = (id, ticket, nil) }
    mutating func cancel() { exposure = nil }
    mutating func receive(id: Int64, data: Data?) {
        guard exposure?.id == id else { return }
        exposure?.data = data
    }

    mutating func finish(id: Int64, failed: Bool) -> (ticket: UUID, data: Data?)? {
        guard let current = exposure, current.id == id else { return nil }
        exposure = nil
        return (current.ticket, failed ? nil : current.data)
    }
}

/// 记录用户在相机预览页点击“发送”瞬间的会话、渠道代际与草稿快照，防止异步落盘期间上下文发生变更导致照片被误发至错误会话或错误渠道。
struct CameraSendIntent {
    let photo: String
    let session: UUID?
    let provider: UUID
    let draft: DraftEntry

    /// 拍照直发意图的下一步判定动作（继续等待照片就绪、上下文已变取消自动发送、或立即触发发送）。
    enum Action { case wait, cancel, send }

    /// 校验当前会话、服务商代际、忙碌状态与草稿附件队列是否仍与点击发送瞬间一致，决定继续等待、取消还是立即发送。
    func check(session: UUID?, provider: UUID, current: DraftEntry, canSend: Bool, busy: Bool) -> Action {
        guard !busy, self.session == session, self.provider == provider, draft.text == current.text else { return .cancel }
        if current.attachments == draft.attachments { return .wait }
        guard current.attachments.dropLast().elementsEqual(draft.attachments),
              let last = current.attachments.last, last.sourcePhotoAssetId == photo else { return .cancel }
        if case .failed = last.status { return .cancel }
        return last.status == .done && canSend ? .send : .wait
    }
}
