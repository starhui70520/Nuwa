import Foundation

/// 模块职责：纯 Swift 实现的 Windows `.ico` 网页站点图标（Favicon）二进制解析器，支持提取内嵌 PNG 帧或将 1/4/8/24/32-bit 未压缩 DIB 位图解码为标准顶向下 RGBA 像素缓冲区。
/// 调用链与依赖：上游由网页搜索结果/引用链接的站点图标加载器在 `UIImage(data:)` 无法直接识别传统 `.ico` 格式时调用；纯 `Foundation` 字节解码，无系统图像库依赖。
/// 核心约束：
/// 1. 帧优选策略：最多扫描前 32 个目录项，优先选择 PNG 编码、尺寸落在 `32...64` 区间且色深更高的图标帧，尺寸硬限制在 `1...256` 像素内。
/// 2. 严格越界防护与掩码回退：对所有偏移量、DIB 头大小、调色板索引、XOR 位图行跨度及可选 AND 透明掩码执行字节边界校验；当 32-bit DIB 全图 Alpha 通道均为 0（旧式 RGB0 图标）时自动回退使用 1-bit AND 掩码恢复透明度。
enum WindowsIcon {
    /// 内嵌的原始 PNG 图像数据。
    case png(Data)
    /// 已解码为自顶向下排列的 8-bit RGBA 像素缓冲区。
    case rgba(width: Int, height: Int, pixels: Data)

    private static func readU16LE(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    private static func readU32LE(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset])
            | (Int(bytes[offset + 1]) << 8)
            | (Int(bytes[offset + 2]) << 16)
            | (Int(bytes[offset + 3]) << 24)
    }

    /// 解析 `.ico` 二进制数据并返回最优图标帧的 PNG 数据或 RGBA 像素位图；头部损坏、压缩格式不支持或越界时安全返回 `nil`。
    static func decode(_ data: Data) -> WindowsIcon? {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        guard readU16LE(bytes, 0) == 0, readU16LE(bytes, 2) == 1 else { return nil }
        let count = min(readU16LE(bytes, 4), 32)
        guard count > 0 else { return nil }

        var bestEntry: (isPng: Bool, w: Int, h: Int, off: Int, size: Int)?
        var bestScore = Int.min
        for i in 0..<count {
            let e = 6 + i * 16
            guard e + 16 <= bytes.count else { break }
            let w = bytes[e] == 0 ? 256 : Int(bytes[e])
            let h = bytes[e + 1] == 0 ? 256 : Int(bytes[e + 1])
            let bpp = readU16LE(bytes, e + 6)
            let size = readU32LE(bytes, e + 8)
            let off = readU32LE(bytes, e + 12)
            guard size > 0, off >= 6, off + size <= bytes.count else { continue }
            let isPng = size >= 8 && bytes[off] == 0x89 && bytes[off + 1] == 0x50 && bytes[off + 2] == 0x4E && bytes[off + 3] == 0x47
            let sizeScore = (w >= 32 && w <= 64) ? (1000 + w) : ((w >= 16 && w <= 128) ? (600 + w) : 200)
            let score = (isPng ? 2000 : 0) + sizeScore + bpp * 4
            if score > bestScore {
                bestScore = score
                bestEntry = (isPng, w, h, off, size)
            }
        }
        guard let entry = bestEntry else { return nil }
        if entry.isPng {
            let pngData = Data(bytes[entry.off..<(entry.off + entry.size)])
            return .png(pngData)
        }
        let off = entry.off
        guard entry.size >= 40, off + 40 <= bytes.count else { return nil }
        let headerSize = readU32LE(bytes, off)
        guard headerSize >= 40, off + headerSize <= bytes.count else { return nil }
        let biW = readU32LE(bytes, off + 4)
        let biH = readU32LE(bytes, off + 8)
        let bpp = readU16LE(bytes, off + 14)
        let comp = readU32LE(bytes, off + 16)
        let clrUsed = readU32LE(bytes, off + 32)
        guard comp == 0 else { return nil }
        let w = biW > 0 ? biW : entry.w
        let h = biH > 0 ? max(1, biH / 2) : entry.h
        guard (1...256).contains(w), (1...256).contains(h) else { return nil }

        let paletteCount = bpp <= 8 ? (clrUsed > 0 ? min(clrUsed, 1 << bpp) : (1 << bpp)) : 0
        let paletteStart = off + headerSize
        let xorStart = paletteStart + paletteCount * 4
        let xorStride = ((w * bpp + 31) / 32) * 4
        let andStart = xorStart + xorStride * h
        let andStride = ((w + 31) / 32) * 4
        guard xorStart + xorStride * h <= off + entry.size else { return nil }
        let hasAnd = andStart + andStride * h <= off + entry.size

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var anyAlphaNonZero = false
        for y in 0..<h {
            let srcRow = h - 1 - y
            let rowOff = xorStart + srcRow * xorStride
            let andOff = andStart + srcRow * andStride
            for x in 0..<w {
                let masked = hasAnd ? (((Int(bytes[andOff + (x >> 3)]) >> (7 - (x & 7))) & 1) != 0) : false
                var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 255
                switch bpp {
                case 32:
                    let p = rowOff + x * 4
                    b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = bytes[p + 3]
                    if a != 0 { anyAlphaNonZero = true }
                case 24:
                    let p = rowOff + x * 3
                    b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                case 8:
                    let idx = Int(bytes[rowOff + x])
                    if idx < paletteCount {
                        let p = paletteStart + idx * 4
                        b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                    } else { a = 0 }
                case 4:
                    let bv = Int(bytes[rowOff + (x >> 1)])
                    let idx = (x & 1) == 0 ? (bv >> 4) : (bv & 0x0F)
                    if idx < paletteCount {
                        let p = paletteStart + idx * 4
                        b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                    } else { a = 0 }
                case 1:
                    let bv = Int(bytes[rowOff + (x >> 3)])
                    let idx = (bv >> (7 - (x & 7))) & 1
                    if idx < paletteCount {
                        let p = paletteStart + idx * 4
                        b = bytes[p]; g = bytes[p + 1]; r = bytes[p + 2]; a = masked ? 0 : 255
                    } else { a = 0 }
                default:
                    return nil
                }
                let dst = (y * w + x) * 4
                rgba[dst] = r; rgba[dst + 1] = g; rgba[dst + 2] = b; rgba[dst + 3] = a
            }
        }
        if bpp == 32 && !anyAlphaNonZero {
            for y in 0..<h {
                let srcRow = h - 1 - y
                let andOff = andStart + srcRow * andStride
                for x in 0..<w {
                    let masked = hasAnd ? (((Int(bytes[andOff + (x >> 3)]) >> (7 - (x & 7))) & 1) != 0) : false
                    rgba[(y * w + x) * 4 + 3] = masked ? 0 : 255
                }
            }
        }
        return .rgba(width: w, height: h, pixels: Data(rgba))
    }
}
