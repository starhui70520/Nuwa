package com.rankchord.nuwa.nativeapp.service

import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.util.PriorityQueue
import java.util.TreeSet
import java.util.zip.ZipException

/** Preserve ZipOutputStream's duplicate-path guarantee across batches without retaining all names. */
internal class ArchivePathRuns : Closeable {
    private val pending = TreeSet<String>()
    private var chars = 0
    private val runs = mutableListOf<File>()

    fun add(directory: File, name: String) {
        if (name.isEmpty() || !pending.add(name)) throw ZipException("Missing or duplicate ZIP entry")
        chars += name.length
        if (pending.size >= 16_384 || chars >= 1024 * 1024) {
            if (runs.size >= 32) {
                val merged = temp(directory)
                write(merged) { merge(it) }
                runs.filter { it != merged }.forEach { remove(it) }
            }
            write(temp(directory)) { out -> pending.forEach { out.writeKey(it) } }
            pending.clear()
            chars = 0
        }
    }

    fun verify() {
        if (runs.isNotEmpty()) merge(null)
    }

    private fun temp(directory: File) =
        File.createTempFile("nuwa-export-", ".part", directory).also { runs.add(it) }

    private fun write(file: File, block: (DataOutputStream) -> Unit) {
        DataOutputStream(file.outputStream().buffered()).use { stream ->
            block(stream)
            stream.writeShort(0)
        }
    }

    private fun DataOutputStream.writeKey(name: String) {
        val bytes = name.toByteArray(Charsets.UTF_8)
        check(bytes.size in 1..65535)
        writeShort(bytes.size)
        write(bytes)
    }

    private class Head(val stream: DataInputStream) {
        var name = ""
        fun advance(): Boolean {
            val length = stream.readUnsignedShort()
            if (length == 0) return false
            val bytes = ByteArray(length)
            stream.readFully(bytes)
            name = String(bytes, Charsets.UTF_8)
            return true
        }
    }

    /** At most 32 inputs at once. Stream a merged run, or verify runs against the final buffer. */
    private fun merge(output: DataOutputStream?) {
        val queue = PriorityQueue<Head>(compareBy { it.name })
        val inputs = if (output == null) runs else runs.dropLast(1)
        fun visit(i: Int) {
            if (i < inputs.size) {
                DataInputStream(inputs[i].inputStream().buffered()).use {
                    val head = Head(it)
                    if (head.advance()) queue.add(head)
                    visit(i + 1)
                }
                return
            }
            var previous: String? = null
            while (queue.isNotEmpty()) {
                val head = queue.remove()
                if (previous == head.name || (output == null && head.name in pending)) {
                    throw ZipException("Duplicate ZIP entry")
                }
                previous = head.name
                output?.writeKey(head.name)
                if (head.advance()) queue.add(head)
            }
        }
        visit(0)
    }

    private fun remove(file: File) {
        if (!file.delete() && file.exists()) throw IOException("导出路径缓存清理失败")
        runs.remove(file)
    }

    override fun close() {
        var failed = false
        for (file in runs) if (!file.delete() && file.exists()) failed = true
        if (failed) throw IOException("导出路径缓存清理失败")
    }
}
