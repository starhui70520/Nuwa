package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID

/** Stable cross-platform ID for legacy exports. Never infer identity from a title or wall clock. */
internal object ArchiveSessionIdentity {
    private const val DOMAIN = "nuwa.archive.session/v1\u0000"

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
     * A D branch belongs to one original conversation. Titles can change, and a
     * completely unrelated chat can have the exact same text. Use a stable lookup
     * key, then let the merge code verify the actual tree before skipping a row.
     * Android and iOS normalize UUIDs and order the raw SHA-256 bytes identically.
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

    private fun uuid(digest: ByteArray): String {
        digest[6] = ((digest[6].toInt() and 0x0f) or 0x80).toByte()
        digest[8] = ((digest[8].toInt() and 0x3f) or 0x80).toByte()
        val bytes = ByteBuffer.wrap(digest)
        return UUID(bytes.long, bytes.long).toString()
    }
}
