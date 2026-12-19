import Foundation

/// 模块职责：负责一键迁移（如 DeepSeek 历史导出归档）过程中将 WebView JS Bridge 传回的 Base64 数据块流式或单次落盘为临时 ZIP 文件，并校验归档结构完整性。
/// 调用链与依赖：上游由迁移 WebView 桥接控制器调用；下游依赖 `MigrationPolicy`（分块与容量上限策略）及 `ClientDiagnostics`。
/// 核心约束：
/// 1. 内存与并发边界：所有文件句柄读写、移动与删除均在串行 `ioQueue`（`.utility`）中执行，避免大归档分块解码撑爆主线程或 WebContent 进程内存。
/// 2. 完整性校验：流式写入严格核对总字节数（`22...MigrationPolicy.maxBytes`）、单块上限（`MigrationPolicy.chunkBytes`）及精确 Base64 编码长度；落盘后校验 ZIP Local File Header（`PK\x03\x04`）与尾部 EOCD 签名（`PK\x05\x06`）。
/// 3. 异常清理：任意分块失败、取消或实例析构（`deinit`）均会关闭句柄并删除未提交的 `.part` 临时文件。
final class MigrationBlobStreamWriter: @unchecked Sendable {
    /// 归档写入结束后的结果状态。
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

    /// 在后台 I/O 队列异步校验指定路径文件是否为合法 ZIP 归档。
    func validateArchive(at url: URL, completion: @escaping @Sendable (Bool) -> Void) {
        ioQueue.async {
            let valid = Self.isValidZipArchive(at: url)
            completion(valid)
        }
    }

    /// 初始化新的分块流式写入会话，清理残留 `.part` 文件并校验预期总字节数范围。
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

    /// 解码单个 Base64 分块并追加写入 `.part` 文件；严格校验分块尺寸、剩余配额与 Base64 字节长度。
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

    /// 刷盘并关闭流式 `.part` 文件，校验累计写入字节数与 ZIP 结构签名后原子移动为正式临时归档。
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

    /// 在 `autoreleasepool` 中将小体积单条 Base64 载荷（上限 `MigrationPolicy.singleMessageBytes`）一次性原子写入临时归档并校验 ZIP 结构。
    func writeSingleBase64(_ base64: String, fileName: String, completion: @escaping @Sendable (EndOutcome) -> Void) {
        let dest = MigrationPolicy.temporaryArchive()
        ioQueue.async {
            var outcome: EndOutcome = .failed("Invalid base64 payload")
            autoreleasepool {
                if base64.utf8.count <= ((MigrationPolicy.singleMessageBytes + 2) / 3) * 4,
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

    /// 取消当前进行中的流式写入并清理临时 `.part` 文件。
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

    /// 快速校验本地文件是否为合法常规 ZIP 文件：检查文件尺寸范围、头部 `PK\x03\x04` 签名及末尾 65557 字节窗口内的 `PK\x05\x06` EOCD 签名。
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
