package com.rankchord.nuwa.nativeapp.service

import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.util.PriorityQueue
import java.util.TreeSet
import java.util.zip.ZipException

/**
 * 模块职责：基于外部归并排序（External Merge-Sort Runs）的超大规模 ZIP 导出路径全局查重器。
 * 调用链与依赖：由 [ArchiveZipWriter] 在分段轮转写出巨型备份归档时持有并调用，确保跨批次仍严格维持 `ZipOutputStream` 的无重名条目契约。
 * 核心约束与容错边界：
 * 1. 内存缓冲 `pending`（[TreeSet]）达到 16384 条路径或 1 MiB 字符量即有序溢写为磁盘临时段文件（`.part`），防止数十万附件名撑爆 JVM 堆。
 * 2. 磁盘段文件满 32 个时先执行一次多路归并压缩为单段，控制同时打开的文件描述符上限不超过 32。
 * 3. [close] 保证无论正常结束或异常取消均清理所有临时段文件，清理失败时显式抛出 [IOException]。
 */
internal class ArchivePathRuns : Closeable {
    private val pending = TreeSet<String>()
    private var chars = 0
    private val runs = mutableListOf<File>()

    /**
     * 记录并校验新写入的归档条目名 [name]；若为空或在当前内存批次内重复则立即抛出 [ZipException]，满阈值时溢写至 [directory]。
     */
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

    /**
     * 在归档封尾前将所有历史磁盘有序段与残余内存集合 `pending` 做一次多路归并扫描，拦截任何跨批次重名条目。
     */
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

    /**
     * 基于最小堆的多路有序段归并器：同时打开最多 32 个段流；当 [output] 非空时将前 N-1 段归并写出新段，
     * 当 [output] 为 `null` 时对全部段及内存 `pending` 执行跨段重名校验。
     */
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
