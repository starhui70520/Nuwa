package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import java.io.Closeable
import java.io.File
import java.nio.file.Files
import java.util.UUID

/**
 * A single serialized import owns its hidden directory. Only referenced files are promoted
 * before SQLite commits. An error rolls back just the new files, never an older shared image.
 */
internal class ImportImages(private val store: AttachmentStore) : Closeable {
    private val root = File(store.filesDirectory, ".import-" + UUID.randomUUID())
    private val selected = File(root, "selected")
    val staging = store.inImportDirectory(root)
    private val published = ArrayList<File>()

    fun include(session: ChatSession) {
        for (message in session.messages) for (file in message.files) {
            val name = file.localFileName ?: continue
            if (name.isBlank() || name != File(name).name || name == "." || name == "..") continue
            val source = File(root, name)
            if (!source.isFile) continue // Original local binding or already selected.
            check(selected.isDirectory || selected.mkdir()) { "无法准备导入附件" }
            Files.move(source.toPath(), File(selected, name).toPath())
        }
    }

    /** Must run inside the same serial writer, after the last source record passed validation. */
    fun publish() {
        if (!selected.exists()) return
        Files.newDirectoryStream(selected.toPath()).use { paths ->
            for (path in paths) {
                val source = path.toFile()
                val destination = File(store.filesDirectory, source.name)
                if (destination.exists()) {
                    check(destination.isFile && sameContent(source, destination)) { "已有同名附件内容不同，已取消合并" }
                } else {
                    // Both paths live on the same volume. Never REPLACE_EXISTING.
                    Files.move(path, destination.toPath())
                    published.add(destination)
                }
            }
        }
    }

    fun rollback() {
        for (file in published) file.delete()
        published.clear()
    }

    override fun close() {
        if (root.exists()) root.deleteRecursively()
    }

    private fun sameContent(first: File, second: File): Boolean {
        if (first.length() != second.length()) return false
        first.inputStream().buffered().use { left ->
            second.inputStream().buffered().use { right ->
                val a = ByteArray(32 * 1024)
                val b = ByteArray(a.size)
                while (true) {
                    val n = left.read(a)
                    if (n < 0) return right.read() == -1
                    var offset = 0
                    while (offset < n) {
                        val read = right.read(b, offset, n - offset)
                        if (read <= 0) return false
                        offset += read
                    }
                    for (i in 0 until n) if (a[i] != b[i]) return false
                }
            }
        }
    }
}
