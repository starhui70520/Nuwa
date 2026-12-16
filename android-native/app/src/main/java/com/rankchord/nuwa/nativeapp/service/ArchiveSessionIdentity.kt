package com.rankchord.nuwa.nativeapp.service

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
        val digest = MessageDigest.getInstance("SHA-256").digest((DOMAIN + key).toByteArray(Charsets.UTF_8))
        digest[6] = ((digest[6].toInt() and 0x0f) or 0x80).toByte()
        digest[8] = ((digest[8].toInt() and 0x3f) or 0x80).toByte()
        val bytes = ByteBuffer.wrap(digest)
        return UUID(bytes.long, bytes.long).toString()
    }
}
