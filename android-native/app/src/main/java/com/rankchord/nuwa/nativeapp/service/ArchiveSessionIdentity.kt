package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID

/**
 * 模块职责：跨平台确定性归档会话 ID 与分叉对话（D 分支）派生 UUID 生成器。
 * 调用链与依赖：被 [ArchiveSessionReader]、[HistoryFileReader] 用于归一化外部导入会话 ID；被 [ArchiveTreeMerge] 用于分叉冲突时派生确定性分支 ID。
 * 核心约束与容错边界：
 * 1. 绝不依赖可变标题或本地系统时钟推断会话身份，确保同一份外部导出重复导入时始终命中同一主键。
 * 2. 标准 36 位 UUID 统一归一化为小写标准格式；非 UUID 外部键使用带域分隔前缀 `nuwa.archive.session/v1\0` 的 SHA-256 构造 RFC 4122 v8 风格 122-bit 确定性 UUID，与 iOS `DeepSeekZipImporter` 逐字节一致。
 * 3. 分支 UUID 对所有消息签名按无符号原始字节序排序后再与源会话 ID 及冲突重试序号 [attempt] 哈希，既对标题修改免疫，又支持幂等去重。
 */
internal object ArchiveSessionIdentity {
    private const val DOMAIN = "nuwa.archive.session/v1\u0000"

    /**
     * 将外部备份中的原始会话标识 [value] 转换为规范化 UUID；若为空则生成随机 UUID。
     */
    fun fromExternal(value: String?): String {
        val key = value?.trim().orEmpty()
        if (key.isEmpty()) return UUID.randomUUID().toString()
        if (key.length == 36) {
            val canonical = runCatching { UUID.fromString(key).toString() }.getOrNull()
            if (canonical != null && canonical.equals(key, ignoreCase = true)) return canonical
        }
        // Keep all 122 data bits. Match DeepSeekZipImporter on iOS byte for byte.
        return uuid(MessageDigest.getInstance("SHA-256").digest((DOMAIN + key).toByteArray(Charsets.UTF_8)))
    }

    /**
     * 为与本地历史发生不可线性扩展分叉的导入会话 [session] 计算第 [attempt] 个候选确定性分支 UUID。
     * Android 与 iOS 采用完全一致的 UUID 规范化与无符号字节字典序签名排列，保证跨端导入分叉收敛。
     */
    fun branch(session: ChatSession, attempt: Int): String {
        val hash = MessageDigest.getInstance("SHA-256")
        val signatures = session.messages.map { message ->
            val text = if (message.role == "user") message.content else {
                message.blocks.filterIsInstance<ReplyBlock.Text>().joinToString("\n") { it.text }
                    .ifEmpty { message.content }
            }
            hash.update(message.role.toByteArray())
            hash.update(0)
            hash.update(text.toByteArray())
            for (file in message.files) hash.update("\u0000${file.size}:${file.name}".toByteArray())
            hash.digest()
        }.sortedWith { left, right ->
            var difference = 0
            for (i in left.indices) {
                difference = (left[i].toInt() and 255) - (right[i].toInt() and 255)
                if (difference != 0) break
            }
            difference
        }
        val source = session.id.let { id ->
            if (id.length == 36) runCatching { UUID.fromString(id).toString() }.getOrDefault(id) else id
        }
        hash.update("nuwa.archive.branch/v1\u0000$source\u0000$attempt\u0000".toByteArray())
        signatures.forEach { hash.update(it) }
        return uuid(hash.digest())
    }

    /** 将 SHA-256 摘要前 16 字节注入版本号与变体位（保留 122 位熵）并格式化为标准 UUID 字符串。 */
    private fun uuid(digest: ByteArray): String {
        digest[6] = ((digest[6].toInt() and 0x0f) or 0x80).toByte()
        digest[8] = ((digest[8].toInt() and 0x3f) or 0x80).toByte()
        val bytes = ByteBuffer.wrap(digest)
        return UUID(bytes.long, bytes.long).toString()
    }
}
