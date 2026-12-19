package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode

/**
 * 模块职责：手动「从当前会话提炼角色记忆」的会话归属校验策略，阻断跨会话污染角色记忆库与导演上帝视角机密泄露。
 * 调用链与依赖：由 `ChatViewModel.extractCharacterMemoriesFromActiveSession` / `extractCharacterMemoriesFromInvocationRecord`
 * 及隐私授权回调后的实际启动阶段重复调用；仅依赖纯 Kotlin 模型，可在主机 JVM 直接回归。
 * 核心约束与容错边界：
 * 1. 常规入口仅允许在「目标角色本人的单聊会话」中提炼，即活跃会话绑定必须满足 `mode == CHARACTER_CHAT && characterId == 目标角色`；
 *    普通助手会话、其他角色单聊、群像创作主会话一律拒绝并返回清晰中文提示。
 * 2. 群像创作会话只允许从目标角色自身的 `CharacterInvocationRecord` 发言记录提炼（情境提问 + 该角色回应），
 *    绝不把导演主会话的 `director_only` 正文或整段全视角对话交给记忆提取器。
 * 3. 仅当活跃会话确系目标角色单聊时，才允许推进该会话的 `lastAutoExtractMsgCount` 自动提炼游标；
 *    群像记录提炼或任何拒绝分支都不得改写游标。
 */
internal object MemoryExtractionPolicy {
    /** 手动提炼门禁结果：`updateAutoExtractCursor` 仅对目标角色单聊返回 `true`。 */
    data class Decision(
        val allowed: Boolean,
        val updateAutoExtractCursor: Boolean = false,
        val denialMessage: String? = null,
    )

    private fun denied(message: String) = Decision(allowed = false, updateAutoExtractCursor = false, denialMessage = message)

    /** 校验常规「从当前会话提炼」入口的活跃会话归属。 */
    fun forActiveSession(
        activeSessionId: String?,
        binding: SessionCreationBinding?,
        characterId: String,
        characterName: String,
    ): Decision {
        if (activeSessionId.isNullOrBlank()) return denied("当前对话暂无可提炼的互动内容")
        val bound = binding?.takeIf { it.sessionId == activeSessionId }
            ?: return denied("当前是普通助手会话，仅支持从该角色的单聊会话提炼记忆")
        return when (bound.mode) {
            SessionRoleMode.CHARACTER_CHAT -> {
                if (bound.characterId == characterId && characterId.isNotBlank()) {
                    Decision(allowed = true, updateAutoExtractCursor = true)
                } else {
                    val label = characterName.trim().ifEmpty { "该角色" }
                    denied("当前会话不是「$label」的单聊，无法为其提炼记忆")
                }
            }
            SessionRoleMode.CREATION_SESSION ->
                denied("群像创作会话请在该角色的发言卡片上点击提炼，避免带入导演视角正文")
        }
    }

    /** 校验群像创作会话内「按角色发言记录提炼」入口：记录必须与当前活跃会话一致，且确有该角色自身发言。 */
    fun forInvocationRecord(
        activeSessionId: String?,
        binding: SessionCreationBinding?,
        record: CharacterInvocationRecord,
    ): Decision {
        if (activeSessionId.isNullOrBlank()) return denied("当前对话暂无可提炼的互动内容")
        val bound = binding?.takeIf { it.sessionId == activeSessionId }
            ?: return denied("当前是普通助手会话，仅支持从该角色的单聊会话提炼记忆")
        if (bound.mode != SessionRoleMode.CREATION_SESSION) {
            return denied("仅群像创作会话的发言卡片支持按记录提炼记忆")
        }
        if (record.sessionId != activeSessionId) return denied("会话已切换，本次提炼已取消")
        if (record.characterId.isBlank()) return denied("该发言未绑定角色，无法提炼记忆")
        if (record.characterReply.isBlank()) return denied("该角色尚未产生可提炼的发言内容")
        return Decision(allowed = true, updateAutoExtractCursor = false)
    }

    /** 仅截取该角色自身发言记录中的情境提问与角色回应，不包含导演主会话正文或整段全视角历史。 */
    fun transcriptFor(record: CharacterInvocationRecord): String = buildString {
        val prompt = record.promptToCharacter.trim()
        if (prompt.isNotEmpty()) append("【情境】").append(prompt)
        val reply = record.characterReply.trim()
        if (reply.isNotEmpty()) {
            if (isNotEmpty()) append('\n')
            val speaker = record.characterName.trim().ifEmpty { "角色" }
            append("【").append(speaker).append("回应】").append(reply)
        }
    }
}
