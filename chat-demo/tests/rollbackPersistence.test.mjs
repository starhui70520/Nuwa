/**
 * 模块职责：Web 发送前附件失败回滚后的草稿归属与既有会话写盘一致性回归。
 * 调用链与依赖：依赖 `fixtures.mjs` 内存 IndexedDB/localStorage，覆盖 `store.ts`、`drafts.ts`、`db.ts`、`attachments.ts` 与 `settings.ts`。
 * 核心约束：新对话回滚草稿必须回到 `null` 草稿槽；既有会话回滚必须覆盖写回清理后的快照，刷新不得复活未发送提问与占位回复。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import './fixtures.mjs'

globalThis.window = {
  setTimeout,
  clearTimeout,
  addEventListener() {},
  removeEventListener() {},
}
globalThis.document = { visibilityState: 'hidden', addEventListener() {}, removeEventListener() {} }
globalThis.requestAnimationFrame = () => 0
globalThis.cancelAnimationFrame = () => {}

const { useSettings } = await import('../src/services/settings.ts')
const { setOpenAIFileCapability } = await import('../src/services/api/openaiFiles.ts')
const { saveSession, loadSession } = await import('../src/services/chat/db.ts')
const { addDraftFiles, getDraft, setDraftText, clearAllDrafts } = await import('../src/services/chat/drafts.ts')
const { sendMessage, useChatStore } = await import('../src/services/chat/store.ts')

const waitStreamEnd = (id) => new Promise((resolve) => {
  if (!useChatStore.getState().streaming[id]) {
    resolve()
    return
  }
  const stop = useChatStore.subscribe((state) => {
    if (!state.streaming[id]) {
      stop()
      resolve()
    }
  })
})

/** 构造会触发本地预检 AttachmentDeliveryError 的当前轮草稿。 */
function prepareFailingDraft(target) {
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiKey: 'synthetic-rollback-key',
    apiBaseUrl: 'https://gateway.invalid/v1',
    apiModel: 'rollback-model',
  })
  setOpenAIFileCapability('unsupported')
  setDraftText(target, 'unsent rollback text')
  const broken = new File(['a\0b'], 'broken.txt', { type: 'text/plain' })
  assert.equal(addDraftFiles(target, [broken], 'synthetic'), null)
}

/** 既有会话的发送前快照已入写队列；回滚后持久层必须是清理后的版本，不能等刷新复活幽灵提问。 */
test('existing session rollback overwrites queued snapshot and persists the cleaned conversation', async () => {
  useChatStore.setState({ ready: true, activeId: null, sessions: [], sessionCache: {}, streaming: {}, sessionLoadErrors: {}, sessionSaveErrors: {} })
  const existing = {
    id: 'existing-rollback',
    title: '已有会话',
    createdAt: 1,
    updatedAt: 2,
    rootMessageId: 'u-old',
    messages: [
      { id: 'u-old', parentId: null, role: 'user', content: '旧提问', createdAt: 1, files: [], selectedChildId: 'a-old' },
      { id: 'a-old', parentId: 'u-old', role: 'assistant', content: '旧回答', createdAt: 2, status: 'done', blocks: [{ type: 'text', text: '旧回答' }] },
    ],
  }
  await saveSession(existing)
  const { toSessionSummary } = await import('../src/services/chat/types.ts')
  useChatStore.setState({
    ready: true,
    activeId: existing.id,
    sessions: [toSessionSummary(existing)],
    sessionCache: { [existing.id]: structuredClone(existing) },
  })
  prepareFailingDraft(existing.id)
  assert.equal(sendMessage(existing.id), true)
  await waitStreamEnd(existing.id)
  assert.equal(getDraft(existing.id).text, 'unsent rollback text')
  let persisted = await loadSession(existing.id)
  for (let attempt = 0; attempt < 30 && (persisted.messages.length !== 2 || persisted.messages.some((m) => m.status === 'pending')); attempt++) {
    await new Promise((resolve) => setTimeout(resolve, 20))
    persisted = await loadSession(existing.id)
  }
  assert.deepEqual(persisted.messages.map((message) => message.id), ['u-old', 'a-old'])
  assert.equal(persisted.messages.some((message) => message.status === 'pending'), false)
  clearAllDrafts()
})
