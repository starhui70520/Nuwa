package com.rankchord.nuwa.nativeapp.service

import java.io.InputStream
import java.io.Reader
import java.nio.ByteBuffer
import java.nio.CharBuffer

/**
 * 模块职责：容忍物理 EOF 处半截多字节 UTF-8 码点的严格流式字符解码器。
 * 调用链与依赖：由 [HistoryJsonStream] 包裹在 `BudgetInput` 之上供 `JsonReader` 流式读取超大型或尾部截断的备份 JSON。
 * 核心约束与容错边界：
 * 1. 标准 `InputStreamReader` 预读缓冲遇到尾部被截断的多字节汉字时可能直接抛异常，导致前面已完整闭合的会话对象无法返回；
 *    本类始终以 `endOfInput = false` 驱动 `CharsetDecoder.decode`，仅在中间出现非法 UTF-8 字节时抛错。
 * 2. 到达物理 EOF 时若尚有未凑齐码点的残余字节，仅将 [incomplete] 置为 `true`（且所有原始字节均已被底层 CRC 流计入），由上层结合是否处于截断恢复模式决定放行或报错。
 */
internal class ArchiveUtf8Reader(private val source: InputStream) : Reader() {
    private val decoder = Charsets.UTF_8.newDecoder()
    private val input = ByteBuffer.allocate(8192).apply { limit(0) }
    private val chars = CharBuffer.allocate(8192).apply { limit(0) }
    private var eof = false
    var incomplete = false
        private set

    override fun read(buffer: CharArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        while (!chars.hasRemaining()) {
            if (eof) return -1
            input.compact()
            val n = source.read(input.array(), input.position(), input.remaining())
            if (n < 0) eof = true else input.position(input.position() + n)
            input.flip()
            chars.clear()
            val result = decoder.decode(input, chars, false)
            if (result.isError) result.throwException()
            chars.flip()
            // UNDERFLOW with bytes remaining is the only accepted truncated sequence.
            if (eof) incomplete = input.hasRemaining()
        }
        val count = minOf(length, chars.remaining())
        chars.get(buffer, offset, count)
        return count
    }

    override fun close() = source.close()
}
