/**
 * @fileoverview 聊天业务门面（Facade）：消息发送、重新生成、编辑分叉、版本切换、中断续写与上传重试入口。
 *
 * 模块职责：
 * - 统一重导出 `sessionStore`、`providerMessages` 与 `compactionCoordinator` 的核心状态与动作，作为 UI 组件消费聊天能力的唯一聚合入口；
 * - 校验并消费输入框草稿与已上传附件，支持新建首轮会话或向既有分支追加问答节点并启动 `streamReply`；
 * - 实现非破坏性消息树操作：同问题重新生成回答分支（`regenerateReply`）、编辑历史提问开辟新分支（`editMessage`）、切换兄弟版本（`selectMessageVersion`）、末尾截断续写（`continueReply`）及附件补传失败原地重试（`retryUpload`）。
 *
 * 调用链与依赖：
 * - 上游：聊天主视图、消息气泡操作栏、输入框组件、`./history/importShareLink.ts`；
 * - 下游：`./sessionStore.js`、`./streamReply.js`、`./drafts.js`、`./branches.js`、`./reply.js`、`../attachments.js`、`../settings.js`、`./billing.js`。
 *
 * 核心约束：
 * - 历史导入（`importingHistory`）、目标会话删除中（`deletingSessions`）或已有活跃流生成（`getStreamController`）期间，所有写操作与生成动作一律幂等拒绝；
 * - `sendMessage` 在同步将用户消息与附件 `Blob` 移交 `sessionWrites` 队列后才清空草稿；若发送前附件补传失败，`streamReply` 会通过回调自动将原草稿无损恢复回输入框。
 */
import { showToast } from '../../components/base/toastState.js'
import { createId } from '../../utils/id.js'
import { validateFiles, useUploads } from '../attachments.js'
import { stopReadAloud } from '../speech/readAloud.js'
import {
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  RANKAI_MODEL,
  useSettings,
} from '../settings.js'
import { isBillingSupportedSettings } from './billing.js'
import {
  appendBranch,
  deleteBranch,
  getVisibleMessages,
  pruneOtherBranches,
  selectVersion,
} from './branches.js'
import {
  deletingSessions,
  get,
  getSession,
  getStreamController,
  persist,
  set,
  sortSessions,
  touchSession,
  updateReply,
  updateSession,
} from './sessionStore.js'
import { clearSentDraft, getDraft, prepareDraftMessage, restoreUnsentDraft } from './drafts.js'
import { canContinueReply, getReplyText } from './reply.js'
import { generateSessionTitleNow } from './autoTitle.js'
import * as db from './db.js'
import { toSessionSummary, type AssistantMessage, type Session, type UserMessage } from './types.js'
import { MODEL } from './requestPolicy.js'
import { streamReply } from './streamReply.js'

export {
  bindChatPersistence,
  branchSession,
  importSingleSession,
  initChat,
  loadMessageFile,
  mergeHistory,
  newChat,
  pendingSessionSnapshot,
  removeSession,
  renameSession,
  replaceHistory,
  retryNativeCleanup,
  retrySaveSessions,
  selectSession,
  setImportProgress,
  setSessionsPinned,
  togglePinSession,
  useChatStore,
  type ImportProgress,
} from './sessionStore.js'
export { buildGeminiRequestMessages, buildOpenAIRequestMessages } from './providerMessages.js'
export * from './compactionCoordinator.js'

/** 清除指定会话遗留的旧版排除历史图片名单并持久化。 */
export const restoreExcludedImages = (sessionId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId) || getStreamController(sessionId)) {
    return
  }
  updateSession(sessionId, (session) => ({ ...session, excludedHistoryImages: undefined }))
  persist(sessionId)
}

/** 按当前开关创建回复：深度思考对应 thinking，智能搜索控制 deepseek_web_search。 */
const createReply = (): AssistantMessage => {
  const { thinking, search } = useSettings.getState()
  const settings = useSettings.getState()
  const resolvedModel = isUsingRankAIFree(settings)
    ? RANKAI_MODEL
    : isUsingDeepSeekAccount(settings)
      ? MODEL
      : settings.apiModel.trim() || MODEL
  const billingSource: AssistantMessage['billingSource'] = isUsingRankAIFree(settings)
    ? 'rankai'
    : isBillingSupportedSettings(settings)
      ? 'deepseek'
      : undefined
  return {
    id: createId(),
    role: 'assistant',
    createdAt: Date.now(),
    model: resolvedModel,
    thinking,
    search,
    prefix: true,
    status: 'pending',
    blocks: [],
    ...(billingSource ? { billingSource } : {}),
  }
}

/** 中止指定会话当前正在进行的流式回复请求。 */
export const stopReply = (sessionId: string) => getStreamController(sessionId)?.abort()

/**
 * 提交指定会话的最新草稿；null 表示新建会话。
 * 同步接收成功才清空草稿，附件原件由会话接管；保存失败仍通过保存入口重试。
 */
export const sendMessage = (targetSessionId: string | null) => {
  if (get().importingHistory || !get().ready) {
    return false
  }
  const draft = getDraft(targetSessionId)
  const validation = validateFiles(
    draft.attachments.map((item) => item.file),
    0
  )
  if (validation) {
    showToast({ ...validation, type: 'error' })
    return false
  }
  const prepared = prepareDraftMessage(draft, useUploads.getState().tasks)
  if (!prepared) {
    return false
  }
  const { text, files } = prepared
  const now = Date.now()
  let sessionId = targetSessionId
  if (
    sessionId !== null &&
    (deletingSessions.has(sessionId) || getStreamController(sessionId) || !getSession(sessionId))
  ) {
    return false
  }
  if (sessionId === null) {
    const session: Session = {
      id: createId(),
      title: '',
      createdAt: now,
      updatedAt: now,
      messages: [],
      rootMessageId: null,
    }
    sessionId = session.id
    touchSession(session.id)
    set((state) => ({
      sessions: sortSessions([toSessionSummary(session), ...state.sessions]),
      sessionCache: { ...state.sessionCache, [session.id]: session },
      activeId: session.id,
    }))
  }
  const current = getSession(sessionId)
  if (!current) {
    return false
  }
  const history = getVisibleMessages(current)
  const question: UserMessage = {
    id: createId(),
    role: 'user',
    content: text,
    files: files.map(
      ({ id, serverId, serverIdScope, expiresAt, name, size, isImage, mimeType }) => ({
        id,
        serverId,
        ...(serverIdScope ? { serverIdScope } : {}),
        expiresAt,
        name,
        size,
        isImage,
        mimeType,
      })
    ),
    createdAt: now,
  }
  const reply = createReply()
  updateSession(sessionId, (session) => ({
    ...appendBranch(session, history.at(-1)?.id ?? null, [question, reply]),
    updatedAt: now,
  }))
  persist(
    sessionId,
    files.map(({ id, blob }) => ({ id, blob }))
  )
  clearSentDraft(targetSessionId)
  const submittedId = sessionId
  void streamReply(
    sessionId,
    reply,
    { history, question },
    () => restoreUnsentDraft(targetSessionId === null ? null : submittedId, draft),
    { draftKey: targetSessionId === null ? null : submittedId, ephemeralSession: targetSessionId === null }
  )
  return true
}

/** 重新生成当前路径上的回答：在原问题下新增版本，不覆盖旧回答和后续对话。 */
export const regenerateReply = (sessionId: string, messageId?: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return
  }
  const path = getVisibleMessages(session)
  const index =
    messageId === undefined ? path.length - 1 : path.findIndex((m) => m.id === messageId)
  const question = path[index - 1]
  if (question?.role !== 'user' || path[index]?.role !== 'assistant') {
    return
  }
  const history = path.slice(0, index - 1)
  const reply = createReply()
  updateSession(sessionId, (s) => ({
    ...appendBranch(s, question.id, [reply]),
    updatedAt: Date.now(),
  }))
  persist(sessionId)
  void streamReply(sessionId, reply, { history, question })
}

/** 编辑提问后新增同父版本，保留原文件；旧问题的所有回答与后续对话仍可切回。 */
export const editMessage = (sessionId: string, messageId: string, content: string): boolean => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return false
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return false
  }
  const path = getVisibleMessages(session)
  const index = path.findIndex((message) => message.id === messageId)
  const previous = path[index]
  const text = content.trim()
  if (previous?.role !== 'user' || (!text && previous.files.length === 0)) {
    return false
  }
  const question: UserMessage = {
    id: createId(),
    role: 'user',
    content: text,
    files: previous.files,
    createdAt: Date.now(),
  }
  const reply = createReply()
  updateSession(sessionId, (s) => ({
    ...appendBranch(s, path[index - 1]?.id ?? null, [question, reply]),
    updatedAt: Date.now(),
  }))
  persist(sessionId)
  void streamReply(sessionId, reply, { history: path.slice(0, index), question })
  return true
}

/** 切换指定消息节点的激活分支版本并持久化，历史分支上下文保持无损可切回。 */
export const selectMessageVersion = (sessionId: string, messageId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  if (getStreamController(sessionId)) {
    return
  }
  // 切换兄弟分支后旧分支的朗读按钮与文本不再可见，必须先停止 TTS，避免隐藏分支音频继续播放（FL-50）。
  stopReadAloud()
  updateSession(sessionId, (session) => selectVersion(session, messageId))
  persist(sessionId)
}

/** 递归删除指定兄弟分支及其子孙消息，自动切换至相邻保留分支并持久化（生成或压缩期间幂等拒绝）。 */
export const deleteMessageBranch = (sessionId: string, messageId: string): boolean => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return false
  }
  if (getStreamController(sessionId) || get().compacting[sessionId]) {
    return false
  }
  let removed = false
  updateSession(sessionId, (session) => {
    const res = deleteBranch(session, messageId)
    if (res.removedCount > 0) {
      removed = true
      return res.session
    }
    return session
  })
  if (!removed) {
    return false
  }
  stopReadAloud()
  persist(sessionId)
  showToast({ key: 'branchDeletedToast' })
  return true
}

/** 仅保留指定兄弟分支（及其后代），批量清理同级所有其余冗余分支并持久化。 */
export const pruneOtherMessageBranches = (sessionId: string, keepMessageId: string): boolean => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return false
  }
  if (getStreamController(sessionId) || get().compacting[sessionId]) {
    return false
  }
  let removed = false
  updateSession(sessionId, (session) => {
    const res = pruneOtherBranches(session, keepMessageId)
    if (res.removedCount > 0) {
      removed = true
      return res.session
    }
    return session
  })
  if (!removed) {
    return false
  }
  stopReadAloud()
  persist(sessionId)
  showToast({ key: 'branchPrunedToast' })
  return true
}

/** 继续最后一条未完成的回答：保留原消息与开关，仅将新流的内容追加到原块之后。 */
export const continueReply = (sessionId: string, messageId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return
  }
  const path = getVisibleMessages(session)
  const question = path.at(-2)
  const previous = path.at(-1)
  if (
    question?.role !== 'user' ||
    previous?.role !== 'assistant' ||
    previous.id !== messageId ||
    !canContinueReply(previous)
  ) {
    return
  }
  const { thinking, search } = useSettings.getState()
  const reply: AssistantMessage = {
    ...previous,
    // 未记录请求配置的回复，续写时使用默认模型和当前开关。
    model: previous.model ?? MODEL,
    thinking: previous.thinking ?? thinking,
    search: previous.search ?? search,
    status: 'pending',
    stopReason: undefined,
    stopDetails: undefined,
    // 保留首段 usage 作为续写累计计费基线；第 2 段失败时也不得丢失首段已有消耗（FL-13）。
    requestContext: undefined,
    error: undefined,
  }
  updateReply(sessionId, reply)
  updateSession(sessionId, (s) => ({ ...s, updatedAt: Date.now() }))
  persist(sessionId)
  void streamReply(sessionId, reply, { history: path.slice(0, -2), question, prefix: previous })
}

/** 附件补传失败后重试：保留原回答位置，重新补传并请求；续写中途补传失败时恢复续写前缀与用量基线 */
export const retryUpload = (sessionId: string, messageId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return
  }
  const path = getVisibleMessages(session)
  const index = path.findIndex((message) => message.id === messageId)
  const question = path[index - 1]
  const previous = path[index]
  if (
    question?.role !== 'user' ||
    previous?.role !== 'assistant' ||
    previous.error?.kind !== 'upload'
  ) {
    return
  }
  const isContinuation = Boolean(
    previous.error.isContinuation || (previous.prefix && previous.blocks.length > 0)
  )
  const reply: AssistantMessage = {
    ...previous,
    status: 'pending',
    stopReason: undefined,
    stopDetails: undefined,
    requestContext: undefined,
    error: undefined,
  }
  updateReply(sessionId, reply)
  persist(sessionId)
  void streamReply(sessionId, reply, {
    history: path.slice(0, index - 1),
    question,
    ...(isContinuation ? { prefix: previous } : {}),
  })
}

/** 用户手动触发「AI 生成标题」：读取会话首轮有效问答并调用当前激活渠道总结新标题。 */
export const regenerateSessionTitle = async (
  sessionId: string
): Promise<'no_content' | 'failed' | { title: string }> => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return 'failed'
  }
  const source = getSession(sessionId) ?? (await db.loadSession(sessionId))
  if (!source || deletingSessions.has(sessionId)) {
    return 'no_content'
  }
  const path = getVisibleMessages(source)
  let questionText = ''
  let answerText = ''
  for (let i = 0; i < path.length; i += 1) {
    const msg = path[i]
    if (msg.role === 'assistant' && msg.status === 'done' && msg.stopReason !== 'refusal') {
      const text = getReplyText(msg).trim()
      if (text) {
        answerText = text
        for (let j = i - 1; j >= 0; j -= 1) {
          const prev = path[j]
          if (prev.role === 'user') {
            questionText =
              prev.content.trim() ||
              prev.files
                .map((file) => file.name.trim())
                .filter(Boolean)
                .join(', ')
            break
          }
        }
        break
      }
    }
  }
  if (!answerText) {
    return 'no_content'
  }
  const settings = useSettings.getState()
  const model = isUsingRankAIFree(settings)
    ? RANKAI_MODEL
    : isUsingDeepSeekAccount(settings)
      ? MODEL
      : settings.apiModel.trim() || MODEL
  const generated = await generateSessionTitleNow({
    sessionId,
    question: questionText,
    answer: answerText,
    model,
    getSession: (id) => getSession(id) ?? (id === sessionId ? source : undefined),
    updateSession: (id, update) => {
      if (getSession(id)) {
        updateSession(id, update)
      } else {
        const next = update(source)
        set((state) => ({
          sessions: state.sessions.map((item) =>
            item.id === id ? { ...item, title: next.title } : item
          ),
        }))
        void db.renameSession(id, next.title)
      }
    },
    persist: (id) => {
      if (getSession(id)) {
        persist(id)
      }
    },
    isImporting: () => get().importingHistory,
    isDeleted: (id) => deletingSessions.has(id),
    forceOverwrite: true,
  })
  return generated ? { title: generated } : 'failed'
}
