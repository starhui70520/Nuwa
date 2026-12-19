package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import java.io.Closeable
import java.io.File
import java.nio.file.Files
import java.util.UUID

/**
 * 模块职责：历史归档导入事务的隐藏暂存附件隔离区、引用筛选晋升（Publish）与失败精准回滚管理器。
 * 调用链与依赖：由 [HistoryFileReader.withFile] 创建并绑定到 [HistoryImportSource]；在持久化串行写事务提交前调用 [include] / [publish]，异常时调用 [rollback]。
 * 核心约束与容错边界：
 * 1. 每次导入在 `nuwa_attachments/.import-<uuid>` 下建立独立沙盒，仅被最终合并采纳会话引用的附件才会移入 `selected/` 并晋升到正式附件目录，归档中未被引用的垃圾文件随 [close] 一并销毁。
 * 2. 晋升至正式目录时绝不使用 `REPLACE_EXISTING`：若同名（SHA-256 寻址）文件已存在，逐字节比对内容完全一致才共享复用，若哈希碰撞或内容不一致立即报错中止合并；[rollback] 仅删除本次新发布的 `published` 文件，绝不误删历史既有共享图片。
 */
internal class ImportImages(private val store: AttachmentStore) : Closeable {
    private val root = File(store.filesDirectory, ".import-" + UUID.randomUUID())
    private val selected = File(root, "selected")
    val staging = store.inImportDirectory(root)
    private val published = ArrayList<File>()

    /** 扫描已通过校验的会话 [session]，将其消息引用的暂存区新附件移入待发布子目录 `selected/`。 */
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

    /**
     * 在同一串行写通道内、所有源会话校验通过后将 `selected/` 中的新附件原子移动发布至正式附件目录（同名已存在文件执行逐字节等价性核验）。
     */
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

    /** 当紧随其后的 SQLite 事务提交失败时，精准撤回并删除本次 [publish] 新晋升到正式目录的附件文件。 */
    fun rollback() {
        for (file in published) file.delete()
        published.clear()
    }

    /** 递归清理本次导入专属的 `.import-<uuid>` 隐藏暂存根目录。 */
    override fun close() {
        if (root.exists()) root.deleteRecursively()
    }

    /** 以双 32 KiB 缓冲流逐字节比对两个等长文件内容是否完全一致。 */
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
