import Foundation

/// Owned by the serial capture queue. Only AVFoundation's terminal callback
/// can complete an exposure, including one with no processing callback.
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

/// The user tapped Send on a particular preview. A different attachment of
/// the same size, a new channel, or an edit to this draft invalidates that tap.
struct CameraSendIntent {
    let photo: String
    let session: UUID?
    let provider: UUID
    let draft: DraftEntry

    enum Action { case wait, cancel, send }

    func check(session: UUID?, provider: UUID, current: DraftEntry, canSend: Bool, busy: Bool) -> Action {
        guard !busy, self.session == session, self.provider == provider, draft.text == current.text else { return .cancel }
        if current.attachments == draft.attachments { return .wait }
        guard current.attachments.dropLast().elementsEqual(draft.attachments),
              let last = current.attachments.last, last.sourcePhotoAssetId == photo else { return .cancel }
        if case .failed = last.status { return .cancel }
        return last.status == .done && canSend ? .send : .wait
    }
}
