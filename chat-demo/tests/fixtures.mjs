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

export const attachment = (id = 'f1', size = 3) => ({
  id,
  name: 'q.png',
  size,
  isImage: true,
  mimeType: 'image/png',
  serverId: null,
})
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
