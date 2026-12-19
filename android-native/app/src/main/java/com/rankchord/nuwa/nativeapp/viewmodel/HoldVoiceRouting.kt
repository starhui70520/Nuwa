package com.rankchord.nuwa.nativeapp.viewmodel

/**
 * 模块职责：按住说话语音转写结果的来源会话路由策略（FL-22）。
 * 调用链与依赖：由 `ChatViewModel.startHoldVoiceRecording` / `sendHoldVoiceTranscript` 使用；
 * 录音启动时捕获来源草稿键，延迟 1–2 秒返回的转写结果只能回到来源会话。
 * 核心约束：来源草稿键与当前草稿键一致才允许写入当前输入框并自动发送；切换会话/新建对话/退后台后，
 * 迟到转写只追加到原会话草稿，绝不写入陌生人会话或自动提交给错误角色。
 */
internal object HoldVoiceRouting {
    /** 转写落点：`targetDraftKey` 为应写入的草稿键；`autoSend` 仅当来源仍是当前会话时为 `true`。 */
    data class Route(val targetDraftKey: String, val autoSend: Boolean)

    fun route(originDraftKey: String, currentDraftKey: String): Route =
        if (originDraftKey == currentDraftKey) Route(currentDraftKey, autoSend = true)
        else Route(originDraftKey, autoSend = false)

    /** 将转写文本追加到既有草稿末尾（自动处理空格衔接并忽略空转写）。 */
    fun append(existing: String, transcript: String): String {
        val clean = transcript.trim()
        if (clean.isEmpty()) return existing
        return if (existing.isBlank()) clean else "$existing $clean"
    }
}
