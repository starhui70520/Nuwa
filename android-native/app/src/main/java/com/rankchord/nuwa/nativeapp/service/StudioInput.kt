package com.rankchord.nuwa.nativeapp.service

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.nio.ByteBuffer

/** Applies even if a content provider does not report the file size. */
internal object StudioInput {
    const val MAX_BYTES = 24 * 1024 * 1024

    fun readBytes(input: InputStream, limit: Int = MAX_BYTES): ByteArray {
        require(limit in 1..MAX_BYTES)
        val output = ByteArrayOutputStream(minOf(limit, 16 * 1024))
        val buffer = ByteArray(16 * 1024)
        while (true) {
            val n = input.read(buffer, 0, minOf(buffer.size, limit - output.size() + 1))
            if (n < 0) return output.toByteArray()
            check(n > 0) { "读取文件失败" }
            check(n <= limit - output.size()) { "文件体积超过 ${limit / (1024 * 1024)} MiB 上限" }
            output.write(buffer, 0, n)
        }
    }

    fun readJson(input: InputStream, limit: Int = MAX_BYTES): String {
        val bytes = readBytes(input, limit)
        val text = Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString().removePrefix("\uFEFF")
        require(text.firstOrNull { !it.isWhitespace() } in listOf('{', '[')) { "请选择 JSON 文件" }
        return text
    }
}
