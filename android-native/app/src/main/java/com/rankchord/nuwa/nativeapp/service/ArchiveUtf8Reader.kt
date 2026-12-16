package com.rankchord.nuwa.nativeapp.service

import java.io.InputStream
import java.io.Reader
import java.nio.ByteBuffer
import java.nio.CharBuffer

/**
 * A strict decoder except for an unfinished code point at physical EOF. A normal
 * InputStreamReader may throw while reading ahead, before returning earlier valid JSON.
 * Keep all bytes (including the unfinished tail) in the checked input's CRC.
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
