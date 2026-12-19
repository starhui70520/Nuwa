/// 模块职责：提供支持经典 ZIP 与 ZIP64 扩展规范的单卷中央目录（Central Directory / EOCD / ZIP64 Locator）边界定位、条目 64 位尺寸解析及尾部目录块序列化工具。
/// 调用链与依赖：供 `DeepSeekZipImporter` 与 `DeepSeekZipExporter` 读写超过 65,535 个条目或超过 4 GiB 偏移量的超大归档包。
/// 核心约束与不变量：严禁将传统 16-bit 条目总数作为循环上界（ZIP64 下该字段饱和为 `0xFFFF`，早期导出亦可能回绕）；ZIP64 Extra Field (`0x0001`) 内 64 位字段的出现顺序严格取决于哪些传统 32/16-bit 字段为全 1 哨兵值；拒绝多卷分盘归档（`disk != 0`）与任何溢出 64 位有符号整数上限的畸形偏移。

import Foundation

/// 单卷 ZIP / ZIP64 中央目录解析与尾部记录构造命名空间。
enum ArchiveZipDirectory {
    /// 中央目录在归档字节流中的精确起止偏移、真实条目总数及是否为 ZIP64 格式。
    struct Bounds {
        let start: Int
        let end: Int
        let count: Int
        let zip64: Bool
    }

    /// 单个中央目录条目解析出的真实未压缩大小、压缩后大小及本地文件头偏移。
    struct EntrySizes {
        let uncompressed: Int
        let compressed: Int
        let localOffset: Int
    }

    private static let max16 = Int(UInt16.max)
    private static let max32 = Int(UInt32.max)

    static func u16(_ data: Data, _ i: Int) -> Int {
        Int(data[i]) | (Int(data[i + 1]) << 8)
    }

    static func u32(_ data: Data, _ i: Int) -> Int {
        u16(data, i) | (u16(data, i + 2) << 16)
    }

    private static func int64(_ data: Data, _ i: Int) throws -> Int {
        let high = u32(data, i + 4)
        guard high <= Int.max >> 32 else { throw DeepSeekZipError.invalidDirectory }
        return u32(data, i) | (high << 32)
    }

    /// 从归档末尾反向扫描定位合法 EOCD（及可选的 ZIP64 EOCD Locator / Record），严格校验目录大小与偏移无间隙且无整数溢出。
    static func bounds(_ data: Data) throws -> Bounds {
        guard data.count >= 22 else { throw DeepSeekZipError.truncatedOrCorruptZip }
        var found: Int?
        var malformed = false
        for i in stride(from: data.count - 22, through: max(0, data.count - 65_557), by: -1) {
            guard u32(data, i) == 0x06054B50 else { continue }
            guard u16(data, i + 20) == data.count - i - 22 else { malformed = true; continue }
            found = i
            break
        }
        guard let eocd = found else {
            throw malformed ? DeepSeekZipError.invalidDirectory : DeepSeekZipError.truncatedOrCorruptZip
        }
        let count = u16(data, eocd + 10)
        let size = u32(data, eocd + 12)
        let start = u32(data, eocd + 16)
        guard u16(data, eocd + 4) == 0, u16(data, eocd + 6) == 0,
              u16(data, eocd + 8) == count else { throw DeepSeekZipError.invalidDirectory }
        let locator = eocd - 20
        if locator >= 0, u32(data, locator) == 0x07064B50 {
            let end = try int64(data, locator + 8)
            guard u32(data, locator + 4) == 0, u32(data, locator + 16) == 1,
                  end <= locator - 56, u32(data, end) == 0x06064B50,
                  try int64(data, end + 4) == locator - end - 12,
                  u32(data, end + 16) == 0, u32(data, end + 20) == 0
            else { throw DeepSeekZipError.invalidDirectory }
            let actual = try int64(data, end + 32)
            let bytes = try int64(data, end + 40)
            let offset = try int64(data, end + 48)
            guard try int64(data, end + 24) == actual,
                  count == max16 || count == actual,
                  size == max32 || size == bytes,
                  start == max32 || start == offset,
                  offset <= end, bytes == end - offset, actual <= bytes / 46
            else { throw DeepSeekZipError.invalidDirectory }
            return Bounds(start: offset, end: end, count: actual, zip64: true)
        }
        // A missing locator is acceptable at exactly 65,535 entries. A missing
        // size/offset extension is ambiguous, as is a gap before the EOCD.
        guard start < max32, size < max32, start <= eocd, size == eocd - start,
              count <= size / 46 else { throw DeepSeekZipError.invalidDirectory }
        return Bounds(start: start, end: eocd, count: count, zip64: false)
    }

    /// 解析中央目录条目的尺寸与偏移；当传统 32/16-bit 字段命中哨兵值时，按 PKWARE 规范顺序从 Extra Field (`0x0001`) 读取对应的 64 位扩展字段。
    static func entrySizes(_ data: Data, at cursor: Int, extra: Range<Int>) throws -> EntrySizes {
        var compressed = u32(data, cursor + 20)
        var uncompressed = u32(data, cursor + 24)
        var offset = u32(data, cursor + 42)
        var disk = u16(data, cursor + 34)
        if compressed == max32 || uncompressed == max32 || offset == max32 || disk == max16 {
            var i = extra.lowerBound
            var extended = false
            while i <= extra.upperBound - 4 {
                let kind = u16(data, i)
                let len = u16(data, i + 2)
                i += 4
                guard len <= extra.upperBound - i else { throw DeepSeekZipError.invalidDirectory }
                if kind == 1 {
                    let end = i + len
                    func next() throws -> Int {
                        guard i <= end - 8 else { throw DeepSeekZipError.invalidDirectory }
                        defer { i += 8 }
                        return try int64(data, i)
                    }
                    if uncompressed == max32 { uncompressed = try next() }
                    if compressed == max32 { compressed = try next() }
                    if offset == max32 { offset = try next() }
                    if disk == max16 {
                        guard i <= end - 4 else { throw DeepSeekZipError.invalidDirectory }
                        disk = u32(data, i)
                    }
                    extended = true
                    break
                }
                i += len
            }
            guard extended else { throw DeepSeekZipError.invalidDirectory }
        }
        guard disk == 0 else { throw DeepSeekZipError.invalidDirectory }
        return EntrySizes(uncompressed: uncompressed, compressed: compressed, localOffset: offset)
    }

    /// 生成归档尾部的 EOCD 记录字节流（当条目数 >= 65,535 或目录大小/偏移 >= 4 GiB 时自动前置写入 ZIP64 EOCD Record 与 Locator）。
    static func footer(count: UInt64, size: UInt64, offset: UInt64) throws -> Data {
        guard size <= UInt64.max - offset else { throw DeepSeekZipError.archiveTooLarge }
        var data = Data(capacity: 98)
        if count >= UInt16.max || size >= UInt32.max || offset >= UInt32.max {
            data.appendZipLE(UInt32(0x06064B50))
            data.appendZipLE(UInt64(44))
            data.appendZipLE(UInt16(45))
            data.appendZipLE(UInt16(45))
            data.appendZipLE(UInt32(0))
            data.appendZipLE(UInt32(0))
            data.appendZipLE(count)
            data.appendZipLE(count)
            data.appendZipLE(size)
            data.appendZipLE(offset)
            data.appendZipLE(UInt32(0x07064B50))
            data.appendZipLE(UInt32(0))
            data.appendZipLE(offset + size)
            data.appendZipLE(UInt32(1))
        }
        data.appendZipLE(UInt32(0x06054B50))
        data.appendZipLE(UInt16(0))
        data.appendZipLE(UInt16(0))
        data.appendZipLE(UInt16(clamping: count))
        data.appendZipLE(UInt16(clamping: count))
        data.appendZipLE(UInt32(clamping: size))
        data.appendZipLE(UInt32(clamping: offset))
        data.appendZipLE(UInt16(0))
        return data
    }
}

extension Data {
    /// 以小端字节序（Little-Endian）向 `Data` 追加定长整数（符合 ZIP 规范字节序）。
    mutating func appendZipLE<T: FixedWidthInteger>(_ number: T) {
        var little = number.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
