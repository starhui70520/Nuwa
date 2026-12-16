import Foundation

/// Server indices address the final payload, including reminders, projected
/// summaries and any blocks retained by this attempt's image cap.
enum HistoryImageRejection {
    static func discardLegacyCache(in defaults: UserDefaults) {
        defaults.removeObject(forKey: "nuwa_rejected_history_images")
    }

    static func resolve(
        _ error: AIClientError, sent: [[String: Any]],
        current: [FileAttachment], excluded: Set<String>
    ) -> Error? {
        guard case .httpError(let status, let message) = error, status == 400 || status == 422,
              message.range(of: #"unsupported image|invalid image|image is too large|too large to process"#,
                            options: [.caseInsensitive, .regularExpression]) != nil else { return nil }

        // A description alone, several locations or a text/document block
        // cannot authorize dropping any image or refreshing another file.
        guard let regex = try? NSRegularExpression(
            pattern: #"\bmessages(?:\.([0-9]+)|\[([0-9]+)\])\.content(?:\.([0-9]+)|\[([0-9]+)\])(?=[:.\s,]|$)"#,
            options: [.caseInsensitive]
        ) else { return error }
        let locations = regex.matches(in: message, range: NSRange(message.startIndex..., in: message))
        guard locations.count == 1, let match = locations.first else { return error }
        func index(_ first: Int) -> Int? {
            for group in first...(first + 1) {
                if let range = Range(match.range(at: group), in: message) { return Int(message[range]) }
            }
            return nil
        }
        guard let mi = index(1), let bi = index(3), sent.indices.contains(mi),
              sent[mi]["role"] as? String == "user",
              let blocks = sent[mi]["content"] as? [[String: Any]], blocks.indices.contains(bi),
              blocks[bi]["type"] as? String == "image",
              let source = blocks[bi]["source"] as? [String: Any], source["type"] as? String == "file",
              let id = source["file_id"] as? String, !id.isEmpty,
              let currentIndex = sent.lastIndex(where: { $0["role"] as? String == "user" }) else { return error }
        if mi == currentIndex {
            guard current.indices.contains(bi), current[bi].isImage, current[bi].serverId == id else { return error }
            return AttachmentDeliveryError(fileName: current[bi].name, reason: "当前渠道无法读取图片，请重新选择")
        }
        guard !excluded.contains(id), !current.contains(where: { $0.serverId == id }) else { return error }
        let occurrences = sent.reduce(into: 0) { count, turn in
            guard turn["role"] as? String == "user", let parts = turn["content"] as? [[String: Any]] else { return }
            for part in parts where (part["source"] as? [String: Any])?["file_id"] as? String == id { count += 1 }
        }
        guard occurrences == 1 else { return error }
        return AIClientError.unsupportedImage(historyFileIds: [id], message: message)
    }

    /// Each logical send owns this set. An explicit retry starts with an empty
    /// set, even if it uses the same session, account, endpoint and server ID.
    static func eligible(
        _ candidates: [String], in history: [ChatMessage], current: [FileAttachment], excluded: Set<String>
    ) -> String? {
        let remaining = Set(candidates).subtracting(current.compactMap(\.serverId)).subtracting(excluded)
        guard remaining.count == 1, let id = remaining.first, !id.isEmpty else { return nil }
        var found = false
        for turn in history where turn.role == .user {
            for file in turn.files where file.serverId == id {
                guard !found, file.isImage else { return nil }
                found = true
            }
        }
        return found ? id : nil
    }
}
