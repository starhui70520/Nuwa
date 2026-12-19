/**
 * @fileoverview 首轮回复完成后的轻量级对话标题自动总结与清洗服务（支持 OpenAI / Gemini / 标准 Anthropic / RankAI 等未内置标题字段的渠道）。
 *
 * 模块职责：
 * - 封装跨渠道一致的自动生标题提示词构造（`buildAutoTitlePrompt`）与模型输出清洗（`sanitizeGeneratedTitle`）；
 * - 管理每个会话正在运行的后台异步生标题 `AbortController` 生命周期（`cancelAutoTitleJob` / `cancelAllAutoTitleJobs`）；
 * - 仅在首轮回复成功、服务端未返回内联 `delta.title`、用户开启自动标题开关且会话未被手动重命名/删除/切渠道时异步写回短标题。
 *
 * 核心约束：
 * - 计费透明默认策略：见 `effectiveAutoGenerateTitle`，默认仅对零额外费用的 DeepSeek 官方账号开启；
 * - 不阻塞下一轮输入与发送：独立后台任务，强制关闭思考与联网搜索、截断输入（400+600 字）、限时 25 秒、失败静默忽略。
 */
import { streamMessage } from '../api/client.js'
import { watchActiveProvider } from '../api/providerSession.js'
import { effectiveAutoGenerateTitle, getActiveSecret } from '../settings.js'
import type { Session } from './types.js'

const MAX_QUESTION_CHARS = 400
const MAX_ANSWER_CHARS = 600
const MAX_COLLECTED_CHARS = 512
const MAX_TITLE_CHARS = 32
const AUTO_TITLE_TIMEOUT_MS = 25_000

export const AUTO_TITLE_SYSTEM_PROMPT =
  'Generate a concise chat title (4-14 Chinese characters or 2-6 English words) matching the conversation language. Output ONLY the plain title text without quotes, markdown, or trailing punctuation.'

const activeTitleJobs = new Map<string, AbortController>()

/** 构造首轮异步生成对话标题的轻量用户提示词（截断问题前 400 字与回复前 600 字以控本）。 */
export const buildAutoTitlePrompt = (question: string, answer: string): string => {
  const q = question.trim().slice(0, MAX_QUESTION_CHARS)
  const a = answer.trim().slice(0, MAX_ANSWER_CHARS)
  return `User:\n${q}\n\nAssistant:\n${a}\n\nTitle:`
}

/** 清理模型返回的对话标题文本：剥离 `<think>` 块、Markdown 标题符、常见前缀、包裹引号及尾部标点，最长保留 32 个字符。 */
export const sanitizeGeneratedTitle = (raw: string): string => {
  let cleaned = raw
    .replace(/<think>[\s\S]*?<\/think>/gi, ' ')
    .replace(/<think>[\s\S]*$/gi, ' ')
    .trim()
  const firstLine = cleaned
    .split(/\r?\n/)
    .map((line) => line.trim())
    .find((line) => line.length > 0)
  if (!firstLine) {
    return ''
  }
  cleaned = firstLine
    .replace(/^#+\s*/, '')
    .replace(/^[-*•·]\s+/, '')
    .replace(/^(?:标题|对话标题|题目|title|chat title)\s*[:：\-—]\s*/i, '')
    .replace(/^["'“”‘’「」『』《》【】`*\s]+/, '')
    .replace(/["'“”‘’「」『』《》【】`*。！？.!?：:；;，,\s]+$/, '')
    .replace(/\s+/g, ' ')
    .trim()
  if (!cleaned) {
    return ''
  }
  const chars = Array.from(cleaned)
  return chars.length > MAX_TITLE_CHARS ? chars.slice(0, MAX_TITLE_CHARS).join('').trim() : cleaned
}

/** 取消指定会话正在运行的后台自动生成标题任务（用于手动重命名、删除会话等场景）。 */
export const cancelAutoTitleJob = (sessionId: string): void => {
  const active = activeTitleJobs.get(sessionId)
  if (active) {
    activeTitleJobs.delete(sessionId)
    active.abort()
  }
}

/** 取消全部在途后台自动生成标题任务（用于关闭自动生标题开关、全量清空或替换历史）。 */
export const cancelAllAutoTitleJobs = (): void => {
  for (const controller of activeTitleJobs.values()) {
    controller.abort()
  }
  activeTitleJobs.clear()
}

export type AsyncTitleParams = {
  sessionId: string
  question: string
  answer: string
  model: string
  getSession: (id: string) => Session | undefined
  updateSession: (id: string, update: (session: Session) => Session) => void
  persist: (id: string) => void
  isImporting: () => boolean
  isDeleted: (id: string) => boolean
}

/** 首轮完成后异步向当前激活模型发起一次极轻量标题总结请求，仅在仍未命名且环境未变更时写回。 */
export const scheduleAsyncSessionTitle = async (params: AsyncTitleParams): Promise<void> => {
  const { sessionId, question, answer, model, getSession, updateSession, persist, isImporting, isDeleted } =
    params
  if (!effectiveAutoGenerateTitle() || isImporting() || isDeleted(sessionId)) {
    return
  }
  const existing = getSession(sessionId)
  if (!existing || existing.title) {
    return
  }
  const secret = getActiveSecret()
  if (!secret || (!question.trim() && !answer.trim())) {
    return
  }
  cancelAutoTitleJob(sessionId)
  const controller = new AbortController()
  activeTitleJobs.set(sessionId, controller)
  const releaseProvider = watchActiveProvider(controller)
  const timer = setTimeout(() => {
    controller.abort()
  }, AUTO_TITLE_TIMEOUT_MS)

  try {
    const prompt = buildAutoTitlePrompt(question, answer)
    const events = streamMessage(
      secret,
      {
        model,
        system: AUTO_TITLE_SYSTEM_PROMPT,
        messages: [{ role: 'user', content: prompt }],
        thinking: { type: 'disabled' },
        safety_check: { level: 'low' },
      },
      controller.signal,
      {
        includeThinking: false,
        searchMode: 'none',
        geminiSearch: false,
        geminiThinking: false,
      }
    )
    let raw = ''
    for await (const event of events) {
      if (controller.signal.aborted || activeTitleJobs.get(sessionId) !== controller) {
        return
      }
      if (event.type === 'content_block_delta' && event.delta.type === 'text_delta') {
        const remain = MAX_COLLECTED_CHARS - raw.length
        if (remain > 0) {
          raw += event.delta.text.slice(0, remain)
        }
        if (raw.length >= MAX_COLLECTED_CHARS) {
          break
        }
      }
    }
    const stillCurrent = releaseProvider()
    if (
      !stillCurrent ||
      controller.signal.aborted ||
      activeTitleJobs.get(sessionId) !== controller ||
      !effectiveAutoGenerateTitle() ||
      isImporting() ||
      isDeleted(sessionId)
    ) {
      return
    }
    const title = sanitizeGeneratedTitle(raw)
    if (!title) {
      return
    }
    const latest = getSession(sessionId)
    if (!latest || latest.title) {
      return
    }
    updateSession(sessionId, (session) => (session.title ? session : { ...session, title }))
    persist(sessionId)
  } catch {
    // 静默回退：标题总结失败绝不影响正常聊天体验。
  } finally {
    clearTimeout(timer)
    releaseProvider()
    if (activeTitleJobs.get(sessionId) === controller) {
      activeTitleJobs.delete(sessionId)
    }
  }
}
