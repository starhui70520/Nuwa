/**
 * @fileoverview 首轮回复完成后的轻量级对话标题自动总结、单次重试与清洗服务（支持 RankAI / DeepSeek 账号 / OpenAI / Gemini / 标准 Anthropic 全渠道）。
 *
 * 模块职责：
 * - 封装跨渠道一致的自动生标题提示词构造（`buildAutoTitlePrompt`）与模型输出清洗（`sanitizeGeneratedTitle`）；
 * - 管理每个会话正在运行的后台异步生标题 `AbortController` 生命周期（`cancelAutoTitleJob` / `cancelAllAutoTitleJobs`）；
 * - 提供首轮自动总结（`scheduleAsyncSessionTitle`）与用户手动触发重新总结（`generateSessionTitleNow`）两条路径。
 *
 * 核心约束：
 * - 默认全渠道开启：见 `effectiveAutoGenerateTitle`（未显式关闭时开启，可在设置中随时关闭）；
 * - 不阻塞下一轮输入与发送：独立后台任务，强制关闭思考与联网搜索、截断输入（500+1000 字）、限时 25 秒、瞬态异常退避重试 1 次。
 */
import { streamMessage } from '../api/client.js'
import { watchActiveProvider } from '../api/providerSession.js'
import { effectiveAutoGenerateTitle, getActiveSecret } from '../settings.js'
import type { Session } from './types.js'

const MAX_QUESTION_CHARS = 500
const MAX_ANSWER_CHARS = 1000
const MAX_COLLECTED_CHARS = 2048
const MAX_TITLE_CHARS = 32
const AUTO_TITLE_TIMEOUT_MS = 25_000
const AUTO_TITLE_RETRY_DELAY_MS = 1_200

const PLACEHOLDER_TITLES = new Set(['新对话', '未命名对话', 'new chat', 'untitled', 'untitled chat'])

export const AUTO_TITLE_SYSTEM_PROMPT =
  "You summarize a chat conversation into a single concise, descriptive title in the same language as the user's message (4 to 14 Chinese characters or 2 to 6 English words). For creative writing, stories, novels, or articles, prefer the work's own title or core literary theme instead of repeating the user's instruction phrasing. Output ONLY the plain title text without quotes, book-title marks, markdown, prefixes, or trailing punctuation."

const activeTitleJobs = new Map<string, AbortController>()

/** 构造异步生成对话标题的轻量用户提示词（截断问题前 500 字与回复前 1000 字以兼顾小说/长文首段与控本）。 */
export const buildAutoTitlePrompt = (question: string, answer: string): string => {
  const q = question.trim().slice(0, MAX_QUESTION_CHARS)
  const a = answer.trim().slice(0, MAX_ANSWER_CHARS)
  return `User:\n${q}\n\nAssistant:\n${a}\n\nConcise title:`
}

/** 清理模型返回的对话标题文本：剥离闭合/未闭合思考块、Markdown 标题符、常见前缀、包裹引号及尾部标点，拒收通用占位词，最长保留 32 个字符。 */
export const sanitizeGeneratedTitle = (raw: string): string => {
  let cleaned = raw
    .replace(/<(?:think|reasoning|thought)>[\s\S]*?<\/(?:think|reasoning|thought)>/gi, ' ')
    .replace(/<(?:think|reasoning|thought)>[\s\S]*$/gi, ' ')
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
    .replace(/^(?:标题|对话标题|会话标题|题目|小说标题|主题|title|chat title|summary)\s*[:：\-—]\s*/i, '')
    .replace(/^["'“”‘’「」『』《》【】`*\s]+/, '')
    .replace(/["'“”‘’「」『』《》【】`*。！？.!?：:；;，,\s]+$/, '')
    .replace(/\s+/g, ' ')
    .trim()
  if (!cleaned || PLACEHOLDER_TITLES.has(cleaned.toLowerCase())) {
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
  forceOverwrite?: boolean
}

const requestTitleOnce = async (
  secret: NonNullable<ReturnType<typeof getActiveSecret>>,
  model: string,
  prompt: string,
  signal: AbortSignal
): Promise<string> => {
  const events = streamMessage(
    secret,
    {
      model,
      system: AUTO_TITLE_SYSTEM_PROMPT,
      messages: [{ role: 'user', content: prompt }],
      thinking: { type: 'disabled' },
      safety_check: { level: 'low' },
    },
    signal,
    {
      includeThinking: false,
      searchMode: 'none',
      geminiSearch: false,
      geminiThinking: false,
    }
  )
  let raw = ''
  for await (const event of events) {
    if (signal.aborted) {
      return ''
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
  return sanitizeGeneratedTitle(raw)
}

/** 异步向当前激活模型发起轻量标题总结请求（瞬态失败退避重试 1 次），返回实际写回的标题或 `null`。 */
export const generateSessionTitleNow = async (
  params: AsyncTitleParams
): Promise<string | null> => {
  const {
    sessionId,
    question,
    answer,
    model,
    getSession,
    updateSession,
    persist,
    isImporting,
    isDeleted,
    forceOverwrite = false,
  } = params
  if ((!forceOverwrite && !effectiveAutoGenerateTitle()) || isImporting() || isDeleted(sessionId)) {
    return null
  }
  const existing = getSession(sessionId)
  if (!forceOverwrite && (!existing || existing.title)) {
    return null
  }
  const secret = getActiveSecret()
  if (!secret || (!question.trim() && !answer.trim())) {
    return null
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
    let title = ''
    for (let attempt = 0; attempt < 2; attempt += 1) {
      if (controller.signal.aborted || activeTitleJobs.get(sessionId) !== controller) {
        return null
      }
      try {
        title = await requestTitleOnce(secret, model, prompt, controller.signal)
        if (title) {
          break
        }
      } catch {
        // Retry once on transient transport error unless aborted or auth/quota rejected.
      }
      if (attempt === 0 && !controller.signal.aborted) {
        await new Promise((resolve) => setTimeout(resolve, AUTO_TITLE_RETRY_DELAY_MS))
      }
    }
    const stillCurrent = releaseProvider()
    if (
      !stillCurrent ||
      !title ||
      controller.signal.aborted ||
      activeTitleJobs.get(sessionId) !== controller ||
      (!forceOverwrite && !effectiveAutoGenerateTitle()) ||
      isImporting() ||
      isDeleted(sessionId)
    ) {
      return null
    }
    if (!forceOverwrite) {
      const latest = getSession(sessionId)
      if (!latest || latest.title) {
        return null
      }
      updateSession(sessionId, (session) => (session.title ? session : { ...session, title }))
    } else {
      updateSession(sessionId, (session) => ({ ...session, title }))
    }
    persist(sessionId)
    return title
  } catch {
    return null
  } finally {
    clearTimeout(timer)
    releaseProvider()
    if (activeTitleJobs.get(sessionId) === controller) {
      activeTitleJobs.delete(sessionId)
    }
  }
}

/** 首轮完成后异步向当前激活模型发起一次极轻量标题总结请求，仅在仍未命名且环境未变更时写回。 */
export const scheduleAsyncSessionTitle = async (params: AsyncTitleParams): Promise<void> => {
  await generateSessionTitleNow({ ...params, forceOverwrite: false })
}
