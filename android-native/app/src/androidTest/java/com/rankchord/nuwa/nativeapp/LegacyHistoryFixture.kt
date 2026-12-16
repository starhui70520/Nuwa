package com.rankchord.nuwa.nativeapp

import java.io.File
import java.io.OutputStream
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** Deterministic JSON and local ZIP records generated entirely on the test device. */
internal object LegacyHistoryFixture {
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

    private fun entry(n: Int, id: UUID) = (
        """{"id":"$id","title":"Java $n","current_message_id":2,"messages":[""" +
            """{"id":1,"role":"USER","parent_id":null,"fragments":[{"type":"REQUEST","content":"Q$n"}]},""" +
            """{"id":2,"role":"ASSISTANT","parent_id":1,"fragments":[{"type":"RESPONSE","content":"A$n"}]}]}"""
        ).toByteArray()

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
