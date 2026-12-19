package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 手动角色记忆提炼会话归属校验（`MemoryExtractionPolicy`，FL-01）纯 JVM 回归测试。
 *
 * - 模块职责：验证「从当前会话提炼」只允许目标角色本人的单聊会话或群像会话中该角色自己的发言记录；
 *   普通助手会话、其他角色单聊、群像导演主会话整段提炼一律拒绝。
 * - 核心约束：仅目标角色单聊可推进 `lastAutoExtractMsgCount` 自动提炼游标；群像记录提炼、跨会话迟到记录与拒绝分支均不得改写游标，
 *   且群像提炼文本只包含该角色自身的情境提问与回应，绝不携带导演上帝视角正文。
 */
class MemoryExtractionPolicyTest {
    private val charA = CharacterCard(id = "a", name = "甲", persona = "")
    private val charB = CharacterCard(id = "b", name = "乙", persona = "")

    private fun chat(sessionId: String, charId: String) = SessionCreationBinding(
        sessionId = sessionId, mode = SessionRoleMode.CHARACTER_CHAT, characterId = charId,
    )

    private fun creation(sessionId: String, groupId: String = "g") = SessionCreationBinding(
        sessionId = sessionId, mode = SessionRoleMode.CREATION_SESSION, groupId = groupId,
    )

    private fun record(
        sessionId: String,
        charId: String = "a",
        name: String = "甲",
        prompt: String = "雨夜重逢，请回应",
        reply: String = "我在这里等你",
    ) = CharacterInvocationRecord(
        sessionId = sessionId,
        assistantMessageId = "m1",
        characterId = charId,
        characterName = name,
        promptToCharacter = prompt,
        characterReply = reply,
        status = CharacterCallStatus.DONE,
    )

    /** 普通助手会话、其他角色单聊、绑定会话错位与空会话均不得为角色甲提炼或推进游标。 */
    @Test fun ordinaryAssistantAndOtherCharacterSessionsAreDenied() {
        val ordinary = MemoryExtractionPolicy.forActiveSession("s-chat", null, charA.id, charA.name)
        assertFalse(ordinary.allowed)
        assertFalse(ordinary.updateAutoExtractCursor)
        assertNotNull(ordinary.denialMessage)

        val otherCharacter = MemoryExtractionPolicy.forActiveSession("s-chat", chat("s-chat", charB.id), charA.id, charA.name)
        assertFalse(otherCharacter.allowed)
        assertFalse(otherCharacter.updateAutoExtractCursor)
        assertTrue(otherCharacter.denialMessage.orEmpty().contains("甲"))

        val mismatchedBinding = MemoryExtractionPolicy.forActiveSession("s-chat", chat("s-other", charA.id), charA.id, charA.name)
        assertFalse(mismatchedBinding.allowed)
        assertFalse(mismatchedBinding.updateAutoExtractCursor)

        val noSession = MemoryExtractionPolicy.forActiveSession(null, null, charA.id, charA.name)
        assertFalse(noSession.allowed)
        assertFalse(noSession.updateAutoExtractCursor)
    }

    /** 目标角色本人的单聊会话允许提炼并推进自动提炼游标；为其他角色提炼仍须拒绝。 */
    @Test fun ownCharacterChatAllowsOnlyItsOwnTargetAndAdvancesCursor() {
        val own = MemoryExtractionPolicy.forActiveSession("s-a", chat("s-a", charA.id), charA.id, charA.name)
        assertTrue(own.allowed)
        assertTrue(own.updateAutoExtractCursor)
        assertNull(own.denialMessage)

        val wrongTarget = MemoryExtractionPolicy.forActiveSession("s-a", chat("s-a", charA.id), charB.id, charB.name)
        assertFalse(wrongTarget.allowed)
        assertFalse(wrongTarget.updateAutoExtractCursor)
    }

    /** 群像导演主会话禁止整段提炼；仅该会话内目标角色自己的发言记录放行，且永不推进单聊自动提炼游标。 */
    @Test fun creationSessionRequiresMatchingInvocationRecordAndNeverAdvancesCursor() {
        val binding = creation("s-group")
        val wholeSession = MemoryExtractionPolicy.forActiveSession("s-group", binding, charA.id, charA.name)
        assertFalse(wholeSession.allowed)
        assertFalse(wholeSession.updateAutoExtractCursor)
        assertTrue(wholeSession.denialMessage.orEmpty().contains("发言卡片"))

        val matching = MemoryExtractionPolicy.forInvocationRecord("s-group", binding, record("s-group"))
        assertTrue(matching.allowed)
        assertFalse(matching.updateAutoExtractCursor)

        // 用户切走会话后迟到的记录不得再写入任何角色记忆
        val stale = MemoryExtractionPolicy.forInvocationRecord("s-other", binding, record("s-group"))
        assertFalse(stale.allowed)
        assertFalse(stale.updateAutoExtractCursor)

        // 角色单聊会话不能借发言记录入口绕过归属校验
        val characterChat = MemoryExtractionPolicy.forInvocationRecord("s-a", chat("s-a", charA.id), record("s-a"))
        assertFalse(characterChat.allowed)
        assertFalse(characterChat.updateAutoExtractCursor)

        // 角色尚未产生自身回应时不得仅凭导演视角提问提炼
        val noReply = MemoryExtractionPolicy.forInvocationRecord("s-group", binding, record("s-group", reply = "   "))
        assertFalse(noReply.allowed)
        assertFalse(noReply.updateAutoExtractCursor)
    }

    /** 群像记录提炼文本仅由该角色自身的情境提问与回应组成，不含其他角色或导演正文。 */
    @Test fun invocationTranscriptContainsOnlyThatCharactersScopedPromptAndReply() {
        val recA = record("s-group", reply = "甲的原声台词")
        assertEquals("【情境】雨夜重逢，请回应\n【甲回应】甲的原声台词", MemoryExtractionPolicy.transcriptFor(recA))

        val recB = record("s-group", charId = charB.id, name = "乙", prompt = "乙被单独告知的线索", reply = "乙的回应")
        val transcriptB = MemoryExtractionPolicy.transcriptFor(recB)
        assertTrue(transcriptB.contains("【乙回应】乙的回应"))
        assertFalse(transcriptB.contains("【甲回应】"))
        assertFalse(transcriptB.contains("甲的原声台词"))
    }
}
