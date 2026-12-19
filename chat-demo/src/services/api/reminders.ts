/**
 * 模块职责：将 DeepSeek Chat Engine 私有的 `latest_reminder` 动态环境快照消息内联降级到紧随其后的 `user` 消息中。
 * 调用链与依赖：被 `api/openai.ts`、`api/gemini.ts` 与 `api/anthropic.ts`（官方直连路径）在序列化协议消息前调用；依赖 `api/types.js` 的 `MessageParam`。
 * 核心约束：
 * - 标准 OpenAI / Gemini / 官方 Anthropic 协议均不识别 `role: 'latest_reminder'`，必须转换为 `[Context: ...]\n\n` 文本前缀挂载到下一条 `user` 消息开头；
 * - 若 `user.content` 为多模态内容块数组，前缀作为独立 `{ type: 'text' }` 块置于数组首位，严格保持原有附件块与文本块相对顺序。
 */
import type { MessageParam } from './types.js'

/** 标准协议没有 latest_reminder 角色。把变化的快照附在下一条用户消息前，保持工具块与附件顺序。 */
export function* withInlineReminders(messages: MessageParam[]) {
  let reminder = ''
  for (const message of messages) {
    if (message.role === 'latest_reminder') {
      reminder = message.content.trim()
      continue
    }
    if (reminder && message.role === 'user') {
      const prefix = '[Context: ' + reminder + ']\n\n'
      const content =
        typeof message.content === 'string'
          ? prefix + message.content
          : [{ type: 'text' as const, text: prefix }, ...message.content]
      reminder = ''
      yield { role: 'user' as const, content }
    } else {
      yield message
    }
  }
}
