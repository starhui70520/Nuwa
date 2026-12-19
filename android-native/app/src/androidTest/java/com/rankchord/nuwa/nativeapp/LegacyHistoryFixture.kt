package com.rankchord.nuwa.nativeapp

import java.io.File
import java.io.OutputStream
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * 设备端确定性大规模旧版与尾截断无目录 ZIP 历史归档夹具生成器。
 *
 * - **模块职责**：在不依赖外部大文件资源包的前提下，直接在测试设备本地流式生成数十万规模的两种恢复压测夹具：
 *   1. `"array"`：带 UTF-8 BOM 头与外层包装对象的单文件 `sessions` JSON 大数组；
 *   2. `"rescue"`：每 1024 条分块写出完整 ZIP Local File Header、压缩体与 CRC Data Descriptor，但在 `close()` 前主动丢弃 Central Directory 目录尾以复现下载中断的受损归档。
 * - **调用链与依赖**：由 [LargeHistoryDeviceTest] 在 `phase=recover` 时调用生成临时文件，并交由 [LargeHistoryRestoreTest.checkRestore] 验证大规模抢救恢复。
 * - **核心约束**：仅允许写入预先创建的 0 字节空临时文件（`file.length() == 0L`），严禁意外覆盖其他测试的既有归档文件。
 */
internal object LegacyHistoryFixture {
    /** 向指定空白临时文件流式生成 `count` 条指定形态（`"array"` 或 `"rescue"`）的确定性历史归档数据。 */
    fun create(file: File, count: Int, shape: String) {
        require(file.isFile && file.length() == 0L) { "Refusing to overwrite another test's archive" }
        file.outputStream().buffered(64 * 1024).use { output ->
            when (shape) {
                "array" -> {
                    output.write("\uFEFF{\"format\":\"test\",\"sessions\":[".toByteArray())
                    for (n in 0 until count) {
                        if (n > 0) output.write(','.code)
                        output.write(entry(n, UUID(0, n + 1L)))
                    }
                    output.write("]}".toByteArray())
                }
                "rescue" -> writeWithoutDirectory(output, count)
                else -> error("Unknown recovery fixture")
            }
        }
    }

    /** 生成第 `n` 号具有确定性 UUID 与一问一答片段结构的单条 DeepSeek 兼容会话 JSON 字节数组。 */
    private fun entry(n: Int, id: UUID) = (
        """{"id":"$id","title":"Java $n","current_message_id":2,"messages":[""" +
            """{"id":1,"role":"USER","parent_id":null,"fragments":[{"type":"REQUEST","content":"Q$n"}]},""" +
            """{"id":2,"role":"ASSISTANT","parent_id":1,"fragments":[{"type":"RESPONSE","content":"A$n"}]}]}"""
        ).toByteArray()

    /** 分块写出完整 ZIP 局部条目头、数据流与 CRC 描述符，并在关闭 `ZipOutputStream` 前切断底层输出以剥离末尾中央目录。 */
    // Each chunk writes complete local headers, bodies and CRC descriptors.
    // Drop only the directory in close(), reproducing an interrupted download.
    private fun writeWithoutDirectory(output: OutputStream, count: Int) {
        for (start in 0 until count step 1024) {
            val sink = object : OutputStream() {
                var keep = true
                override fun write(b: Int) { if (keep) output.write(b) }
                override fun write(b: ByteArray, off: Int, len: Int) { if (keep) output.write(b, off, len) }
            }
            ZipOutputStream(sink).use { zip ->
                for (n in start until minOf(count, start + 1024)) {
                    val id = UUID(0, n + 1L)
                    zip.putNextEntry(ZipEntry("chat_sessions/$id.json"))
                    zip.write(entry(n, id))
                    zip.closeEntry()
                }
                sink.keep = false
            }
        }
    }
}
