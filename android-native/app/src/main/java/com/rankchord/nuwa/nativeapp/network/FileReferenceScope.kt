package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults

/** Persisted attachment scope. Keep the origin, protocol and UTF-8 fingerprint compatible with existing imports. */
internal object FileReferenceScope {
    fun fnv1a32Fingerprint(secret: String): String {
        val trimmed = secret.trim()
        if (trimmed.isEmpty()) return "none"
        var hash = 0x811c9dc5u
        for (b in trimmed.toByteArray(Charsets.UTF_8)) {
            hash = (hash xor (b.toUInt() and 0xFFu)) * 0x01000193u
        }
        return hash.toString(16).padStart(8, '0')
    }

    fun providerScope(protocol: ApiProtocol, baseUrl: String, secret: String, useAccount: Boolean): String {
        val fp = fnv1a32Fingerprint(secret)
        return if (useAccount) {
            "dsh:${NuwaDefaults.DEEPSEEK_ORIGIN}:$fp"
        } else {
            "${protocol.key}:${ProviderEndpoints.normalizeOrigin(baseUrl).lowercase()}:$fp"
        }
    }

    fun isServerIdUsable(serverId: String?, scope: String?, currentScope: String, isOpenAI: Boolean): Boolean {
        if (serverId.isNullOrBlank()) return false
        if (!scope.isNullOrBlank()) return scope == currentScope
        // Old DeepSeek imports predate channel binding. Do not forward these IDs to relays.
        val origin = currentScope.substringAfter(':').substringBeforeLast(':')
        return origin.startsWith("https://", ignoreCase = true) &&
            (ProviderEndpoints.isDeepSeekHost(origin) || (!isOpenAI && ProviderEndpoints.isAnthropicOfficialHost(origin)))
    }
}

/** Verification on retry must use the exact same scope rule as request assembly. */
internal fun FileAttachment.canReferenceFrom(scope: String): Boolean =
    FileReferenceScope.isServerIdUsable(serverId, serverIdScope, scope, isOpenAI = scope.startsWith("openai:"))
