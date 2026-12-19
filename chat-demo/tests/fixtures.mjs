/**
 * 模块职责：Node 测试套件公共离线环境沙盒与领域夹具（Fixtures）工厂模块。
 * 调用链与依赖：上游被所有 `chat-demo/tests/` 下的 `.test.mjs` 与 `zip64RoundTrip.mjs` 首行导入；
 * 下游注入 `fake-indexeddb/auto` 内存 IndexedDB、离线拦截版 `globalThis.fetch`、内存 `localStorage`、
 * 以及 `@capacitor/core` 原生桥（`DeepSeekMigration` 会话保险库与保活接口）模拟桩。
 * 核心约束：
 * 1. 默认 `globalThis.fetch` 抛出 `Unexpected network access`，强制所有单测在完全离线、可重复的确定性沙盒下运行；
 * 2. `native` 状态对象供各用例按需开启 Capacitor 原生平台分支并注入模拟 I/O 错误或旧版静默插件返回行为；
 * 3. `conversation` 生成的消息树严格维护双向 `parentId` / `selectedChildId` 与 `rootMessageId` 拓扑不变量。
 */
import 'fake-indexeddb/auto'
import { Capacitor } from '@capacitor/core'

globalThis.__API_ORIGIN__ = 'https://offline.invalid'
globalThis.fetch = async () => {
  throw new Error('Unexpected network access')
}
const storage = new Map()
Object.defineProperty(globalThis, 'localStorage', {
  configurable: true,
  value: {
    getItem: (key) => storage.get(key) ?? null,
    setItem: (key, value) => storage.set(key, value),
    removeItem: (key) => storage.delete(key),
  },
})

/** 控制模拟 Capacitor 原生环境开关、内存保险库文件映射及故障注入模式（none / error / legacy）的共享状态桩。 */
export const native = { enabled: false, files: new Map(), failure: 'none' }
Capacitor.isNativePlatform = () => native.enabled
Capacitor.getPlatform = () => (native.enabled ? 'android' : 'web')
Capacitor.PluginHeaders = [
  {
    name: 'DeepSeekMigration',
    methods: [
      'vaultListSessionIds',
      'vaultReadSession',
      'vaultSaveSession',
      'vaultClearSessions',
      'vaultDeleteSession',
      'setStreamKeepAlive',
    ].map((name) => ({ name, rtype: 'promise' })),
  },
]
Capacitor.nativePromise = async (_, method, options) => {
  if (method === 'vaultListSessionIds') return { ids: [...native.files.keys()] }
  if (method === 'vaultReadSession') return { json: native.files.get(options.id) }
  if (method === 'vaultSaveSession') return native.files.set(options.id, options.json)
  if (method === 'vaultClearSessions' || method === 'vaultDeleteSession') {
    if (native.failure === 'error') throw new Error('simulated I/O error')
    if (native.failure === 'legacy') return undefined
    if (method === 'vaultClearSessions') native.files.clear()
    else native.files.delete(options.id)
    return { deleted: true }
  }
}

/**
 * 构造标准本地图片附件元数据夹具。
 *
 * @param {string} [id='f1'] 附件本地唯一标识
 * @param {number} [size=3] 附件字节大小
 * @returns {object} 符合消息附件 Schema 的元数据对象
 */
export const attachment = (id = 'f1', size = 3) => ({
  id,
  name: 'q.png',
  size,
  isImage: true,
  mimeType: 'image/png',
  serverId: null,
})

/**
 * 构造包含 `count` 轮问答（共 `2 * count` 条消息）及完整父子选中链的合成会话对象。
 *
 * @param {string} id 会话 ID 与默认标题
 * @param {number} count 问答轮数（0 表示空会话）
 * @param {{ prefix?: string, file?: object, text?: string }} [options={}] ID 前缀、首轮携带附件与回答追加文本选项
 * @returns {object} 完整的本地会话实体
 */
export function conversation(id, count, options = {}) {
  const messages = []
  const mid = (i) => (options.prefix ?? 'uuid-') + i
  for (let n = 1; n <= count; n++) {
    const user = {
      id: mid(n * 2 - 1),
      parentId: n === 1 ? null : mid(n * 2 - 2),
      role: 'user',
      content: 'Q' + n,
      createdAt: n,
      files: n === 1 && options.file ? [structuredClone(options.file)] : [],
    }
    messages.push(user, {
      id: mid(n * 2),
      parentId: user.id,
      role: 'assistant',
      model: null,
      status: 'done',
      prefix: false,
      createdAt: n,
      blocks: [{ type: 'text', text: 'A' + n + (options.text ?? '') }],
    })
  }
  messages.slice(0, -1).forEach((item, i) => (item.selectedChildId = messages[i + 1].id))
  return {
    id,
    title: id,
    createdAt: 1,
    updatedAt: count,
    messages,
    rootMessageId: messages[0]?.id ?? null,
  }
}

/**
 * 构造覆盖第 `start` 至第 `end` 轮对话的上下文压缩记忆片段（Compaction Span）夹具。
 *
 * @param {number} start 起始轮次号（1-based）
 * @param {number} end 结束轮次号（1-based，含）
 * @param {string} [summary='剧情'] 压缩摘要正文
 * @returns {object} 压缩记忆片段对象
 */
export const memory = (start, end, summary = '剧情') => ({
  id: 'span-' + start,
  startMessageId: 'uuid-' + (start * 2 - 1),
  endMessageId: 'uuid-' + end * 2,
  title: '记忆',
  summary,
  coveredRounds: end - start + 1,
  source: 'manual',
  summaryTokensEstimate: 10,
  originalTokensEstimate: 100,
  createdAt: 1,
  updatedAt: 1,
})
