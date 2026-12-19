'use strict'

/**
 * 模块职责：组装完整的单轮普通对话（`ordinary`）与三阶段导演模式对话（`director`）测试夹具，提取 `NativeChat` 页面中附件预处理、协议内联降级、流式接收、记忆提取与上下文压缩相关真实方法集。
 * 调用链与依赖：被 `governance-test.cjs`、`compaction-recovery-test.cjs`、`director-flow-test.cjs` 与 `wire-image-test.cjs` 导入；依赖 `./native-test-runtime.cjs`。
 * 核心约束：
 * 1. 默认预置包含 16 条带时间戳状态记忆的角色工作室快照（`studioSnapshot`），并默认令附件上传与内联读取返回失败/空值，迫使各测试用例显式声明其期望的文件水合或上传路径。
 */
const { conversation, context, pageMethods, util } = require('./native-test-runtime.cjs')

/** 构建绑定到指定测试会话且预填 16 条递增槽位状态记忆的工作室快照夹具。 */
function studioSnapshot(api, chat) {
  const now = chat.createdAt
  let snapshot = api.upsertCharacterInSnapshot(api.createEmptyStudioSnapshot(), {
    id: 'character', name: '旅者', aliases: [], avatarPreset: 'ink_sword', personality: '',
    persona: '观察员', openingGreeting: '', memories: [], createdAt: now, updatedAt: now,
  })
  snapshot.bindings.push({ sessionId: chat.id, mode: 'character_chat', characterId: 'character', createdAt: now })
  for (let i = 1; i <= 16; i++) {
    snapshot = api.upsertMemoryInSnapshot(snapshot, {
      id: 'm' + i, characterId: 'character', category: '状态', slotKey: 'slot' + i, content: 'value_' + i,
      keywords: [], isPinned: false, createdAt: now + i, updatedAt: now + i, sourceSessionId: chat.id,
    })
  }
  return snapshot
}

const config = { baseUrl: 'https://api.rankai.rankchord.com/v1', model: 'fixture', apiKey: 'simulated', protocol: 'openai' }
/** 创建带默认远端 `serverId` 与当前渠道 `serverBinding` 的合成附件引用对象。 */
function fixtureAttachment(id, options = {}) {
  return { id, name: 'reference.txt', size: 128, isImage: false, mimeType: 'text/plain', purpose: 'user_data',
    createdAt: 1700000000000, local: true, serverBinding: 'binding', serverId: 'remote-' + id, ...options }
}

/** 实例化挂载了指定待发附件与状态扩展的 `NativeChat` 单回合执行上下文，暴露 `director()` 与 `ordinary()` 快捷驱动函数。 */
function turn(env, files, extra = {}) {
  const { api } = env
  const session = conversation(api, 1)
  const [question, message] = session.messages
  question.content = '本轮问题'
  question.files = files
  Object.assign(message, { content: '', status: 'pending' })
  const reply = { message, sessionId: session.id, stopped: false, client: new api.NativeChatClient(),
    attachmentBinding: 'binding', uploadingIds: [] }
  class Collector { apply() { return false } }
  const replyNotice = env.load('./NativeReplyNotice')
  const page = pageMethods({ ...api, util, RANKAI_BASE_URL: config.baseUrl, RANKAI_MODEL: config.model,
    ...replyNotice,
    NativeChatSources: env.load('./NativeChatSources').NativeChatSources ?? Collector,
    NativeToolTimeline: env.load('./NativeToolTimeline').NativeToolTimeline ?? Collector,
    NativeReadLinkCollector: env.load('./NativeReadLinks').NativeReadLinkCollector ?? Collector,
    isOfficialNativeReadLinkRoute: () => false, createNativeLatestReminder: () => 'fixture-reminder',
    hydrateImportedAttachment: env.hydrate ?? (async () => undefined),
  }, [
    'runCreationDirectorTurn', 'prepareReplyAttachmentMap', 'prepareStandardAnthropicInlineFallbacks',
    'prepareOpenAIInlineFallbacks', 'prepareOpenAIReplyFiles',
    'prepareReplyFiles', 'prepareReplyFile', 'updatePreparedAttachment', 'prepareRequestMessages', 'buildPreparedMessages',
    'collectActiveHistoryFiles', 'attachmentRequestError', 'attachmentValidationMessage', 'applyReplyOutcome', 'stopReply',
    'requestReply', 'mergeReplyTimeline', 'invalidateReplyFiles', 'restoreFailedAttachmentDraft', 'restoreDraft', 'canContinue',
    'receive', 'streamMessage', 'uploadDraftFile', 'replaceDraftFile', 'draftItems', 'updateDraftItems',
    'completedStudioHistory', 'extractCharacterMemoriesFromSession', 'executeCompaction', 'syncActiveCompactionProgress', 'compactionFailureLabel',
  ])
  const calls = []
  const notices = []
  const group = { id: 'project', name: '试验', description: '', characterIds: ['character'] }
  Object.assign(page, {
    attachments: { readInlineText: async () => null, encodeBinaryDataUrl: async () => null, encodeImageDataUrl: async () => null,
      upload: async () => { throw new Error('Unavailable') }, readTextForCompaction: async () => null },
    settings: { attachmentBinding: 'binding' }, studioSnapshot: studioSnapshot(api, session),
    studioActiveTurnPrefix: new Map(), liveInvocations: [], deletingSessionIds: new Set(), memoryExtractions: new Map(),
    sessionsRequiring1M: new Set(), nextCompactionBatch: new Map(), compactionRunners: new Map(), compactionProgress: new Map(),
    history: { sessions: [session], activeId: session.id }, session() { return this.history.sessions[0] },
    reply() { return reply }, activeBinding: () => ({ mode: 'creation_session' }), messages() { return api.visibleMessages(this.session()) },
    requestConfig: () => ({ ...config }), compactionRequestConfig: () => ({ ...config }), activeRankAISecret: () => '',
    characterById() { return this.studioSnapshot.characters[0] }, projectCast() { return this.studioSnapshot.characters },
    label: zh => zh, toast: message => notices.push(message), paintLiveReplies() {}, scheduleStreamCheckpoint() {},
    host: context, save() {},
    waitForFileRetry: async () => {}, upsertInvocationRecord: async record => { calls.push(record); return true },
    saveStudioSnapshot: async function (update) {
      const saved = update(this.studioSnapshot)
      if (saved) this.studioSnapshot = saved
      return !!saved
    },
    drafts: new Map(), draftFiles: [], draft: '', scheduleDraftSave() {}, draftUploadAttempts: new Map(),
    replies: [reply], cancelStreamCheckpoint() {}, syncReplyKeepAlive() {}, queueBalanceRefresh() {}, bindingForSession: () => null,
    ...extra,
  })
  const director = (base = config) => page.runCreationDirectorTurn(context(), { ...base }, session, reply, group)
  const ordinary = (base = config) => page.requestReply(context(), { ...base }, session, reply)
  return { page, session, question, reply, calls, notices, director, ordinary }
}

const invoke = '<call_character name="旅者"><knowledge>已到城门</knowledge><prompt>打算做什么</prompt></call_character>'


module.exports = { studioSnapshot, config, fixtureAttachment, turn, invoke }
