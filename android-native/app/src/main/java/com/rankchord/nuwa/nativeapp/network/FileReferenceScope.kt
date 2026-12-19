package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults

/**
 * 模块职责：服务端已上传文件引用（`file_id`）的渠道隔离作用域计算与跨渠道可用性核验策略。
 * 调用链与依赖：被 [AiStreamClient]（组装历史与当前轮附件块）、[RequestAttachments]（筛选过期文件）与 [TurnTransport]（验证重传刷新结果）共用，依赖 [ProviderEndpoints]。
 * 核心约束：
 * 1. `providerScope` 由“协议标识 + 归一化源站 Origin + 密钥 UTF-8 FNV-1a 32 位十六进制指纹”三元组唯一确定，确保切换账号、API Key 或中转站后绝不泄露或误传前任账号的 `file_id`。
 * 2. 无 `serverIdScope` 的旧版导入附件仅允许发往 HTTPS 官方 DeepSeek 或非 OpenAI 协议的 Anthropic 官方源站，严禁转发至第三方中转网关。
 */
internal object FileReferenceScope {
    /** 计算去首尾空白后密钥的 UTF-8 32 位 FNV-1a 哈希指纹（空密钥返回 `"none"`），避免在持久化附件记录中落盘明文密钥。 */
    fun fnv1a32Fingerprint(secret: String): String {
        val trimmed = secret.trim()
        if (trimmed.isEmpty()) return "none"
        var hash = 0x811c9dc5u
        for (b in trimmed.toByteArray(Charsets.UTF_8)) {
            hash = (hash xor (b.toUInt() and 0xFFu)) * 0x01000193u
        }
        return hash.toString(16).padStart(8, '0')
    }

    /** 生成当前渠道请求上下文的附件作用域字符串（如 `dsh:https://api.deepseek.com:a1b2c3d4` 或 `openai:https://...:...`）。 */
    fun providerScope(protocol: ApiProtocol, baseUrl: String, secret: String, useAccount: Boolean): String {
        val fp = fnv1a32Fingerprint(secret)
        return if (useAccount) {
            "dsh:${NuwaDefaults.DEEPSEEK_ORIGIN}:$fp"
        } else {
            "${protocol.key}:${ProviderEndpoints.normalizeOrigin(baseUrl).lowercase()}:$fp"
        }
    }

    /** 校验指定 `serverId` 及其记录时的 `scope` 是否允许在当前渠道 [currentScope] 的请求中直接作为文件引用发送。 */
    fun isServerIdUsable(serverId: String?, scope: String?, currentScope: String, isOpenAI: Boolean): Boolean {
        if (serverId.isNullOrBlank() || serverId.startsWith("inline:")) return false
        if (!scope.isNullOrBlank()) return scope == currentScope
        // Old DeepSeek imports predate channel binding. Do not forward these IDs to relays.
        val origin = currentScope.substringAfter(':').substringBeforeLast(':')
        return origin.startsWith("https://", ignoreCase = true) &&
            (ProviderEndpoints.isDeepSeekHost(origin) || (!isOpenAI && ProviderEndpoints.isAnthropicOfficialHost(origin)))
    }
}

/** 在失效附件重传校验阶段复用与请求组装完全一致的作用域准入规则。 */
internal fun FileAttachment.canReferenceFrom(scope: String): Boolean =
    FileReferenceScope.isServerIdUsable(serverId, serverIdScope, scope, isOpenAI = scope.startsWith("openai:"))
