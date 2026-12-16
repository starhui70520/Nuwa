import Foundation

final class MigrationBlobStreamWriter: @unchecked Sendable {
    enum EndOutcome: Sendable {
        case success(URL, String)
        case invalidZip
        case failed(String)
    }

    private let ioQueue = DispatchQueue(label: "com.rankchord.nuwa.migration.blob", qos: .utility)
    private var handle: FileHandle?
    private var partURL: URL?
    private var targetFileName = "deepseek_data.zip"
    private var writeFailed = false
    private var bytesWritten = 0
    private var expectedBytes = 0

    deinit {
        try? handle?.close()
        if let partURL { try? FileManager.default.removeItem(at: partURL) }
    }

    func validateArchive(at url: URL, completion: @escaping @Sendable (Bool) -> Void) {
        ioQueue.async {
            let valid = Self.isValidZipArchive(at: url)
            completion(valid)
        }
    }

    func startStream(fileName: String, total: Int) {
        ioQueue.async {
            try? self.handle?.close()
            self.handle = nil
            if let old = self.partURL { try? FileManager.default.removeItem(at: old) }
            self.partURL = nil
            self.bytesWritten = 0
            self.expectedBytes = total
            let part = MigrationPolicy.temporaryArchive().appendingPathExtension("part")
            guard total >= 22, total <= MigrationPolicy.maxBytes,
                  FileManager.default.createFile(atPath: part.path, contents: nil) else {
                self.writeFailed = true
                return
            }
            self.partURL = part
            self.targetFileName = fileName
            self.writeFailed = false
            self.handle = try? FileHandle(forWritingTo: part)
            if self.handle == nil {
                self.writeFailed = true
            }
        }
    }

    func appendBase64Chunk(_ base64: String, size: Int, completion: @escaping @Sendable (Bool) -> Void) {
        ioQueue.async {
            guard !self.writeFailed, let handle = self.handle, size > 0, size <= MigrationPolicy.chunkBytes,
                  size <= self.expectedBytes - self.bytesWritten, base64.utf8.count == ((size + 2) / 3) * 4,
                  let chunk = Data(base64Encoded: base64), chunk.count == size else {
                self.writeFailed = true
                completion(false)
                return
            }
            do {
                try handle.write(contentsOf: chunk)
                self.bytesWritten += chunk.count
                completion(true)
            } catch {
                self.writeFailed = true
                completion(false)
            }
        }
    }

    func finishStream(completion: @escaping @Sendable (EndOutcome) -> Void) {
        ioQueue.async {
            do {
                try self.handle?.synchronize()
                try self.handle?.close()
            } catch { self.writeFailed = true }
            self.handle = nil
            let part = self.partURL
            self.partURL = nil
            let fileName = self.targetFileName
            let failed = self.writeFailed || self.bytesWritten != self.expectedBytes
            let dest = MigrationPolicy.temporaryArchive()

            guard !failed, let part else {
                if let part { try? FileManager.default.removeItem(at: part) }
                completion(.failed("Streamed blob chunk write/decode failed"))
                return
            }

            do {
                try FileManager.default.moveItem(at: part, to: dest)
                guard Self.isValidZipArchive(at: dest) else {
                    try? FileManager.default.removeItem(at: dest)
                    completion(.invalidZip)
                    return
                }
                completion(.success(dest, fileName))
            } catch {
                try? FileManager.default.removeItem(at: part)
                completion(.failed(ClientDiagnostics.failure(error)))
            }
        }
    }

    func writeSingleBase64(_ base64: String, fileName: String, completion: @escaping @Sendable (EndOutcome) -> Void) {
        let dest = MigrationPolicy.temporaryArchive()
        ioQueue.async {
            var outcome: EndOutcome = .failed("Invalid base64 payload")
            autoreleasepool {
                if base64.utf8.count <= (MigrationPolicy.singleMessageBytes / 3) * 4,
                   let data = Data(base64Encoded: base64), data.count <= MigrationPolicy.singleMessageBytes {
                    do {
                        try data.write(to: dest, options: [.atomic])
                        if Self.isValidZipArchive(at: dest) {
                            outcome = .success(dest, fileName)
                        } else {
                            try? FileManager.default.removeItem(at: dest)
                            outcome = .invalidZip
                        }
                    } catch {
                        outcome = .failed(ClientDiagnostics.failure(error))
                    }
                }
            }
            completion(outcome)
        }
    }

    func cancel() {
        ioQueue.async {
            try? self.handle?.close()
            self.handle = nil
            if let part = self.partURL {
                try? FileManager.default.removeItem(at: part)
                self.partURL = nil
            }
        }
    }

    static func isValidZipArchive(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? Int,
              attrs[.type] as? FileAttributeType == .typeRegular, fileSize >= 22, fileSize <= MigrationPolicy.maxBytes
        else { return false }
        guard let header = try? handle.read(upToCount: 4),
              header.count == 4,
              header[0] == 0x50, header[1] == 0x4B, header[2] == 0x03, header[3] == 0x04
        else { return false }
        let tailLen = min(fileSize, 65557)
        let seekOffset = UInt64(fileSize - tailLen)
        guard (try? handle.seek(toOffset: seekOffset)) != nil,
              let tail = try? handle.read(upToCount: tailLen),
              tail.count >= 22
        else { return false }
        for i in stride(from: tail.count - 22, through: 0, by: -1) {
            if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06 {
                return true
            }
        }
        return false
    }
}
