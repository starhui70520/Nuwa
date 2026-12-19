package com.rankchord.nuwa.nativeapp.viewmodel

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 按住说话转写结果来源会话路由（`HoldVoiceRouting`，FL-22）纯 JVM 回归测试。
 *
 * - 模块职责：验证录音启动时捕获的 `originDraftKey` 与当前草稿键一致才允许写入当前输入框并自动发送；
 *   切会话/新建对话后迟到 1–2 秒返回的转写只追加回原会话草稿，绝不发给陌生或错误角色会话。
 * - 核心约束：原会话已有草稿时追加并自动空格衔接；空转写不改动草稿；普通已有会话、新对话键与待落盘角色键均纳入同一比较。
 */
class HoldVoiceRoutingTest {
    /** 松开后切到其他会话：迟到转写只并入原会话草稿，不写入当前会话、不自动发送。 */
    @Test
    fun transcriptArrivingAfterSessionSwitchNeverAutoSendsToCurrentSession() {
        val route = HoldVoiceRouting.route(originDraftKey = "session-a", currentDraftKey = "session-b")
        assertEquals("session-a", route.targetDraftKey)
        assertFalse("来源会话已不是当前会话，禁止自动发送", route.autoSend)

        // 追加到原会话既有草稿，保持原文与空格衔接，不触碰当前会话输入框内容
        assertEquals("未写完的草稿 这是刚说完的话", HoldVoiceRouting.append("未写完的草稿", " 这是刚说完的话 "))
        // 原会话没有草稿时直接成为其草稿正文
        assertEquals("第一句语音", HoldVoiceRouting.append("", " 第一句语音 "))
        assertEquals("已有内容", HoldVoiceRouting.append("已有内容", "   "))
        assertEquals("已有内容", HoldVoiceRouting.append("已有内容", ""))
    }

    /** 来源仍是当前草稿（同一已保存会话或同一待落盘新对话/新角色键）时允许写入当前输入框并自动发送。 */
    @Test
    fun sameOriginAndCurrentDraftAllowsAutoSend() {
        val saved = HoldVoiceRouting.route("session-a", "session-a")
        assertTrue(saved.autoSend)
        assertEquals("session-a", saved.targetDraftKey)
        val pendingNew = HoldVoiceRouting.route("__new__", "__new__")
        assertTrue(pendingNew.autoSend)
        val pendingChar = HoldVoiceRouting.route("__new__/character_chat/1/g/a", "__new__/character_chat/1/g/a")
        assertTrue(pendingChar.autoSend)
    }

    /** 新对话或角色单聊待落盘草稿切到其他会话/其他角色键时，绝不复用当前会话键自动发送。 */
    @Test
    fun pendingDraftSwitchedToAnotherSessionOrCharacterStaysOnOrigin() {
        val newToSaved = HoldVoiceRouting.route("__new__", "session-b")
        assertFalse(newToSaved.autoSend)
        assertEquals("__new__", newToSaved.targetDraftKey)

        val charAToCharB = HoldVoiceRouting.route("__new__/character_chat/1/g/a", "__new__/character_chat/1/g/b")
        assertFalse(charAToCharB.autoSend)
        assertEquals("__new__/character_chat/1/g/a", charAToCharB.targetDraftKey)
    }
}
