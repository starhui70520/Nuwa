package com.rankchord.nuwa.nativeapp.ui.components

/**
 * 模块职责：纯 Kotlin 实现的 Windows `.ico` 站点图标目录解析与未压缩 `BI_RGB` DIB 位图解码器。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[FaviconLoader] 在 Android 原生 `BitmapFactory` 无法直接解码传统多尺寸 `.ico` 字节流时回退调用本模块。
 * - 下游依赖：完全不依赖 Android Framework 类，便于在纯 JVM 单元测试中对畸形边界字节流执行确定性回归验证。
 *
 * 内存与边界安全约束：
 * - 所有目录偏移量与切片长度均须先通过防整数溢出辅助函数 [icoRangeFits] 校验（采用减法 `size <= bufferSize - offset` 杜绝 `offset + size` 32 位有符号溢出）。
 * - 最多扫描前 32 个图标目录项，单帧宽高严格限制在 `1..256` 像素内，防止恶意构造超大尺寸 DIB 头触发 OOM。
 */

/** 防整数溢出的字节数组切片边界校验：验证 `[offset, offset + size)` 完整落在 `0..bufferSize` 范围内且长度大于 0。 */
internal fun icoRangeFits(bufferSize: Int, offset: Int, size: Int): Boolean =
    offset in 0..bufferSize && size > 0 && size <= bufferSize - offset

private fun readU16Le(bytes: ByteArray, offset: Int): Int =
    (bytes[offset].toInt() and 0xFF) or ((bytes[offset + 1].toInt() and 0xFF) shl 8)

private fun readU32Le(bytes: ByteArray, offset: Int): Int =
    (bytes[offset].toInt() and 0xFF) or
        ((bytes[offset + 1].toInt() and 0xFF) shl 8) or
        ((bytes[offset + 2].toInt() and 0xFF) shl 16) or
        ((bytes[offset + 3].toInt() and 0xFF) shl 24)

/** `.ico` 目录中选出的最优单帧图标载荷元数据（区分内嵌 PNG 帧或原始 DIB 位图帧）。 */
internal data class ParsedIcoPayload(
    val isPng: Boolean,
    val width: Int,
    val height: Int,
    val offset: Int,
    val size: Int,
)

/**
 * 解析 `.ico` 文件头与目录表，按“内嵌 PNG 优先 -> 32..64px 黄金尺寸优先 -> 高色深优先”评分选出最佳图标帧。
 */
internal fun selectBestIcoEntry(bytes: ByteArray): ParsedIcoPayload? {
    if (bytes.size < 22) return null
    val reserved = readU16Le(bytes, 0)
    val iconType = readU16Le(bytes, 2)
    val count = readU16Le(bytes, 4)
    if (reserved != 0 || iconType != 1 || count <= 0) return null

    var best: ParsedIcoPayload? = null
    var bestScore = Int.MIN_VALUE
    val directoryEnd = 6 + count * 16
    if (directoryEnd > bytes.size) return null
    for (idx in 0 until count.coerceAtMost(32)) {
        val entryOff = 6 + idx * 16
        if (entryOff + 16 > bytes.size) break
        val w = (bytes[entryOff].toInt() and 0xFF).let { if (it == 0) 256 else it }
        val h = (bytes[entryOff + 1].toInt() and 0xFF).let { if (it == 0) 256 else it }
        val bpp = readU16Le(bytes, entryOff + 6)
        val imgSize = readU32Le(bytes, entryOff + 8)
        val imgOffset = readU32Le(bytes, entryOff + 12)
        if (imgOffset < directoryEnd || !icoRangeFits(bytes.size, imgOffset, imgSize)) continue

        val isPng = imgSize >= 8 &&
            (bytes[imgOffset].toInt() and 0xFF) == 0x89 &&
            bytes[imgOffset + 1] == 0x50.toByte() &&
            bytes[imgOffset + 2] == 0x4E.toByte() &&
            bytes[imgOffset + 3] == 0x47.toByte()
        // Prefer PNG entries, then sweet-spot 32..64px icons with higher color depth.
        val sizeScore = when {
            w in 32..64 -> 1000 + w
            w in 16..128 -> 600 + w
            else -> 200
        }
        val score = (if (isPng) 2000 else 0) + sizeScore + bpp * 4
        if (score > bestScore) {
            bestScore = score
            best = ParsedIcoPayload(isPng = isPng, width = w, height = h, offset = imgOffset, size = imgSize)
        }
    }
    return best
}

/**
 * 将 `.ico` 帧中的未压缩 `BI_RGB` 自底向上 DIB 数据解码为 `ARGB_8888` 像素数组 `(width, height, pixels)`。
 * 支持 32bpp BGRA（含全零 Alpha 通道自动回退 1bpp AND 透明掩码）、24bpp BGR 以及 8/4/1bpp 调色板索引格式。
 */
internal fun decodeIcoDibToArgb(bytes: ByteArray, entry: ParsedIcoPayload): Triple<Int, Int, IntArray>? {
    val off = entry.offset
    if (entry.size < 40 || !icoRangeFits(bytes.size, off, entry.size)) return null
    val entryEnd = off + entry.size
    val headerSize = readU32Le(bytes, off)
    if (headerSize !in 40..entry.size) return null
    val biWidth = readU32Le(bytes, off + 4)
    val biHeight = readU32Le(bytes, off + 8)
    val bpp = readU16Le(bytes, off + 14)
    val compression = readU32Le(bytes, off + 16)
    val clrUsed = readU32Le(bytes, off + 32)
    if (compression != 0 || bpp !in setOf(1, 4, 8, 24, 32)) return null

    val w = if (biWidth > 0) biWidth else entry.width
    val h = if (biHeight > 0) (biHeight / 2).coerceAtLeast(1) else entry.height
    if (w !in 1..256 || h !in 1..256) return null

    val paletteCount = when {
        bpp <= 8 -> if (clrUsed > 0) clrUsed.coerceAtMost(1 shl bpp) else (1 shl bpp)
        else -> 0
    }
    val paletteStart = off + headerSize
    if (paletteCount * 4 > entryEnd - paletteStart) return null
    val xorStart = paletteStart + paletteCount * 4
    val xorRowStride = ((w * bpp + 31) / 32) * 4
    if (xorRowStride * h > entryEnd - xorStart) return null
    val andStart = xorStart + xorRowStride * h
    val andRowStride = ((w + 31) / 32) * 4
    val hasAndMask = andRowStride * h <= entryEnd - andStart

    val pixels = IntArray(w * h)
    var anyAlphaNonZero = false
    for (y in 0 until h) {
        val srcRow = h - 1 - y // Bottom-up DIB
        val rowOff = xorStart + srcRow * xorRowStride
        val andRowOff = if (hasAndMask) andStart + srcRow * andRowStride else 0
        for (x in 0 until w) {
            val maskedOut = if (hasAndMask) {
                val maskByte = bytes[andRowOff + (x ushr 3)].toInt() and 0xFF
                ((maskByte ushr (7 - (x and 7))) and 1) != 0
            } else false

            val argb = when (bpp) {
                32 -> {
                    val p = rowOff + x * 4
                    val b = bytes[p].toInt() and 0xFF
                    val g = bytes[p + 1].toInt() and 0xFF
                    val r = bytes[p + 2].toInt() and 0xFF
                    val a = bytes[p + 3].toInt() and 0xFF
                    if (a != 0) anyAlphaNonZero = true
                    (a shl 24) or (r shl 16) or (g shl 8) or b
                }
                24 -> {
                    val p = rowOff + x * 3
                    val b = bytes[p].toInt() and 0xFF
                    val g = bytes[p + 1].toInt() and 0xFF
                    val r = bytes[p + 2].toInt() and 0xFF
                    val a = if (maskedOut) 0 else 0xFF
                    (a shl 24) or (r shl 16) or (g shl 8) or b
                }
                8 -> {
                    val idx = bytes[rowOff + x].toInt() and 0xFF
                    if (idx < paletteCount) {
                        val p = paletteStart + idx * 4
                        val b = bytes[p].toInt() and 0xFF
                        val g = bytes[p + 1].toInt() and 0xFF
                        val r = bytes[p + 2].toInt() and 0xFF
                        val a = if (maskedOut) 0 else 0xFF
                        (a shl 24) or (r shl 16) or (g shl 8) or b
                    } else 0
                }
                4 -> {
                    val byteVal = bytes[rowOff + (x ushr 1)].toInt() and 0xFF
                    val idx = if ((x and 1) == 0) (byteVal ushr 4) else (byteVal and 0x0F)
                    if (idx < paletteCount) {
                        val p = paletteStart + idx * 4
                        val b = bytes[p].toInt() and 0xFF
                        val g = bytes[p + 1].toInt() and 0xFF
                        val r = bytes[p + 2].toInt() and 0xFF
                        val a = if (maskedOut) 0 else 0xFF
                        (a shl 24) or (r shl 16) or (g shl 8) or b
                    } else 0
                }
                1 -> {
                    val byteVal = bytes[rowOff + (x ushr 3)].toInt() and 0xFF
                    val idx = (byteVal ushr (7 - (x and 7))) and 1
                    if (idx < paletteCount) {
                        val p = paletteStart + idx * 4
                        val b = bytes[p].toInt() and 0xFF
                        val g = bytes[p + 1].toInt() and 0xFF
                        val r = bytes[p + 2].toInt() and 0xFF
                        val a = if (maskedOut) 0 else 0xFF
                        (a shl 24) or (r shl 16) or (g shl 8) or b
                    } else 0
                }
                else -> return null
            }
            pixels[y * w + x] = argb
        }
    }
    // Legacy 32bpp ICOs sometimes leave alpha channel = 0 everywhere and rely on the AND mask.
    if (bpp == 32 && !anyAlphaNonZero) {
        for (y in 0 until h) {
            val srcRow = h - 1 - y
            val andRowOff = if (hasAndMask) andStart + srcRow * andRowStride else 0
            for (x in 0 until w) {
                val maskedOut = if (hasAndMask) {
                    val maskByte = bytes[andRowOff + (x ushr 3)].toInt() and 0xFF
                    ((maskByte ushr (7 - (x and 7))) and 1) != 0
                } else false
                pixels[y * w + x] = if (maskedOut) 0 else (pixels[y * w + x] or (0xFF shl 24))
            }
        }
    }
    return Triple(w, h, pixels)
}
