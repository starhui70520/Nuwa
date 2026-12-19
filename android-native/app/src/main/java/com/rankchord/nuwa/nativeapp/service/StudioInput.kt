package com.rankchord.nuwa.nativeapp.service

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.nio.ByteBuffer

/**
 * 模块职责：角色工作坊（Studio）文件导入的有界字节流读取与严格 UTF-8 JSON 首字符预校验工具。
 * 调用链与依赖：被 [CharacterCardReader] 及 Studio 项目/世界书 JSON 导入入口调用。
 * 核心约束与容错边界：即使底层 `ContentProvider` 未报告文件长度，[readBytes] 也强制施加 24 MiB 硬上限（每次多探读 1 字节提前拦截超限流）；[readJson] 使用严格 `CharsetDecoder` 解码（拒绝非法字节序列）、剥离 BOM 并要求首个非空白字符必须为 `{` 或 `[`。
 */
internal object StudioInput {
    const val MAX_BYTES = 24 * 1024 * 1024

    /** 从 [input] 读取不超过 [limit]（最大 24 MiB）的完整字节数组，超限时立即抛出异常。 */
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

    /** 有界读取 [input] 并按严格 UTF-8 解码为去 BOM 的 JSON 文本（校验首字符为对象或数组起始符）。 */
    fun readJson(input: InputStream, limit: Int = MAX_BYTES): String {
        val bytes = readBytes(input, limit)
        val text = Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString().removePrefix("\uFEFF")
        require(text.firstOrNull { !it.isWhitespace() } in listOf('{', '[')) { "请选择 JSON 文件" }
        return text
    }
}
