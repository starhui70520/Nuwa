import { openDB, type DBSchema, type IDBPDatabase } from 'idb'
import { isLowPerfDevice, yieldToMain } from '../../app/devicePerf.js'
import { createId } from '../../utils/id.js'
import { recordAppLog } from '../errorLog.js'
import {
  clearNativeVaultSessions,
  deleteSessionFromNativeVault,
  isNativeAndroid,
  listNativeVaultSessionIds,
  readSessionFromNativeVault,
  saveSessionToNativeVault,
} from '../nativeBridge.js'
import { sameSummary, toSessionSummary, type Session, type SessionSummary } from './types.js'
import { planHistoryMerge, sameFileContents } from './history/merge.js'

/** IndexedDB 存储结构版本；新增或调整存储、索引时递增。 */
const DB_VERSION = 12

/** 文件原件按附件的本地 id 存储，所有引用同一 id 的消息共用一份；用于缩略图、打开查看，以及没有 serverId 时补传。 */
export type StoredFile = {
  id: string
  blob: Blob
  /** 每次写入都刷新。只用来复核事务外比对时读取的版本，不代表内容相同。 */
  revision?: string
}

const versionFile = (file: StoredFile): StoredFile => ({ ...file, revision: createId() })

/** 文件引用留在摘要中，删除会话时通过索引判断原件是否仍被引用。 */
type StoredSessionSummary = SessionSummary & { fileIds: string[] }

type VaultDeletion = { id: string; sessionId?: string; token: string }
const vaultDeletionKey = (id: string) => 'session:' + id

interface ChatDB extends DBSchema {
  /** 原生层明确确认删除前，与主库删除原子写入的标记阻止任何镜像恢复。 */
  vaultDeletes: { key: string; value: VaultDeletion }
  /** 当前使用的会话，界面读写都在这里 */
  sessions: { key: string; value: Session }
  sessionSummaries: {
    key: string
    value: StoredSessionSummary
    indexes: { fileIds: string }
  }
  /** 当前使用的文件原件 */
  files: { key: string; value: StoredFile }
  /**
   * 历史导入的暂存：导入过程中会话与原件只写入这两个存储，`sessions` / `files` 保持不变；
   * 全部校验通过后在一个事务中替换正式数据并清空暂存，失败时只清空暂存。
   */
  sessionsStaging: { key: string; value: Session }
  filesStaging: { key: string; value: StoredFile }
}

let dbPromise: Promise<IDBPDatabase<ChatDB>> | null = null
let persistRequested = false
let vaultEpoch = 0
const deletedInVaultEpoch = new Set<string>()

const requestPersistentStorage = () => {
  if (persistRequested || typeof navigator === 'undefined') {
    return
  }
  persistRequested = true
  try {
    void navigator.storage?.persist?.().catch(() => {})
  } catch {
    // 忽略低版本 WebView 不支持 storage.persist
  }
}

const hasExistingLoginInLocalStorage = (): boolean => {
  try {
    return Boolean(
      localStorage.getItem('chat-demo:dsh-token') || localStorage.getItem('chat-demo:api-key')
    )
  } catch {
    return false
  }
}

const pendingVaultMirrors = new Map<string, Session>()
let vaultMirrorTimer: ReturnType<typeof setTimeout> | null = null

const flushVaultMirrorNow = (session: Session) => {
  if (!isNativeAndroid()) {
    return
  }
  deletedInVaultEpoch.delete(session.id)
  try {
    saveSessionToNativeVault(session.id, JSON.stringify(session))
  } catch {
    // 序列化或原生桥接异常不阻断主流程
  }
}

/** 立即刷出所有待镜像到 Android 原生保险库的会话（切后台 / pagehide 时调用） */
export const flushPendingVaultMirrors = (): void => {
  if (vaultMirrorTimer !== null) {
    clearTimeout(vaultMirrorTimer)
    vaultMirrorTimer = null
  }
  if (pendingVaultMirrors.size === 0) {
    return
  }
  const batch = Array.from(pendingVaultMirrors.values())
  pendingVaultMirrors.clear()
  for (const session of batch) {
    if (!deletedInVaultEpoch.has(session.id)) {
      flushVaultMirrorNow(session)
    }
  }
}

/** 合并同一会话的短时间连续镜像，延后到当前事件循环后执行，避免超大对话 JSON.stringify 阻塞 IndexedDB 事务导致 TimeoutError。 */
const mirrorSessionToVault = (session: Session) => {
  if (!isNativeAndroid()) {
    return
  }
  deletedInVaultEpoch.delete(session.id)
  pendingVaultMirrors.set(session.id, session)
  if (vaultMirrorTimer === null) {
    vaultMirrorTimer = setTimeout(() => {
      vaultMirrorTimer = null
      flushPendingVaultMirrors()
    }, 80)
  }
}

const invalidateVaultMirrors = () => {
  vaultEpoch += 1
  deletedInVaultEpoch.clear()
  pendingVaultMirrors.clear()
  if (vaultMirrorTimer !== null) {
    clearTimeout(vaultMirrorTimer)
    vaultMirrorTimer = null
  }
}

const isValidVaultSession = (value: unknown): value is Session => {
  if (!value || typeof value !== 'object') {
    return false
  }
  const s = value as Partial<Session>
  return (
    typeof s.id === 'string' &&
    s.id.length > 0 &&
    typeof s.title === 'string' &&
    typeof s.createdAt === 'number' &&
    typeof s.updatedAt === 'number' &&
    Array.isArray(s.messages)
  )
}

const backfillVaultFromDb = async (sessionIds: string[], epoch: number): Promise<void> => {
  if (!isNativeAndroid() || sessionIds.length === 0) {
    return
  }
  for (let i = 0; i < sessionIds.length; i++) {
    if (epoch !== vaultEpoch) {
      return
    }
    const id = sessionIds[i]
    if (deletedInVaultEpoch.has(id)) {
      continue
    }
    try {
      const session = await loadSession(id)
      if (epoch !== vaultEpoch || deletedInVaultEpoch.has(id)) {
        continue
      }
      if (session) {
        mirrorSessionToVault(session)
      }
    } catch {
      // 单条补齐失败跳过，不影响其余会话备份
    }
    if ((i + 1) % 4 === 0) {
      await yieldToMain()
    }
  }
}

const storedSummary = (session: Session): StoredSessionSummary => {
  let seen: Set<string> | null = null
  const fileIds: string[] = []
  for (let i = 0; i < session.messages.length; i++) {
    const message = session.messages[i]
    if (message.role !== 'user' || message.files.length === 0) {
      continue
    }
    if (!seen) {
      seen = new Set<string>()
    }
    for (let j = 0; j < message.files.length; j++) {
      const id = message.files[j].id
      if (!seen.has(id)) {
        seen.add(id)
        fileIds.push(id)
      }
    }
  }
  return {
    ...toSessionSummary(session),
    fileIds,
  }
}

const abortTransaction = (tx: { abort(): void; done: Promise<unknown> }) => {
  // 同步 put 抛错时 Promise.all 还未注册，必须消费随后生成的 AbortError。
  void tx.done.catch(() => {})
  try {
    tx.abort()
  } catch {
    // 事务已因请求失败中止。
  }
}

// 每个操作拿到连接后立即创建事务；IndexedDB 按创建顺序执行范围重叠的事务，读取总能看到之前发起的写入。
const getDB = () => {
  requestPersistentStorage()
  return (dbPromise ??= openDB<ChatDB>('chat-demo', DB_VERSION, {
    upgrade(db, oldVersion, _newVersion, tx) {
      if (oldVersion === 0 && hasExistingLoginInLocalStorage()) {
        recordAppLog(
          'warn',
          'storage.db',
          'IndexedDB initialized from v0 while user credential already exists'
        )
      }
      // 初始化当前格式需要的存储与索引，不迁移旧消息。
      for (const name of ['sessions', 'files', 'sessionsStaging', 'filesStaging', 'vaultDeletes'] as const) {
        if (!db.objectStoreNames.contains(name)) {
          db.createObjectStore(name, { keyPath: 'id' })
        }
      }
      const summaries = db.objectStoreNames.contains('sessionSummaries')
        ? tx.objectStore('sessionSummaries')
        : db.createObjectStore('sessionSummaries', { keyPath: 'id' })
      if (!summaries.indexNames.contains('fileIds')) {
        summaries.createIndex('fileIds', 'fileIds', { multiEntry: true })
      }
    },
    blocking(_current, _blocked, event) {
      // 其他标签页需要升级存储结构时释放连接。
      ;(event.target as IDBDatabase).close()
      dbPromise = null
    },
    terminated() {
      // 系统回收存储进程或连接异常终止时释放旧连接，下次读写自动重连。
      dbPromise = null
    },
  }).catch((error: unknown) => {
    // 打开失败后允许界面重试，避免一直复用已拒绝的 Promise。
    dbPromise = null
    throw error
  }))
}

const isConnectionClosedError = (error: unknown): boolean => {
  if (!(error instanceof Error)) {
    return false
  }
  return (
    error.name === 'InvalidStateError' ||
    error.name === 'AbortError' ||
    error.name === 'TransactionInactiveError' ||
    error.name === 'TimeoutError' ||
    error.name === 'UnknownError' ||
    /database connection is closing|connection.*closed|backing store|transaction.*abort|timed out|timeout|inactive/i.test(
      error.message
    )
  )
}

/** 切后台/息屏后 WebView 可能静默回收 IndexedDB 连接；捕获连接失效后重置并静默重连重试一次。 */
const withDbReconnect = async <T>(run: (db: IDBPDatabase<ChatDB>) => Promise<T>): Promise<T> => {
  try {
    return await run(await getDB())
  } catch (error) {
    if (!isConnectionClosedError(error)) {
      throw error
    }
    dbPromise = null
    return await run(await getDB())
  }
}

const rebuildSummariesFromSessions = async (
  db: IDBPDatabase<ChatDB>
): Promise<SessionSummary[]> => {
  const rebuilt: SessionSummary[] = []
  const tx = db.transaction(['sessions', 'sessionSummaries'], 'readwrite')
  await Promise.all([
    (async () => {
      try {
        const summaryStore = tx.objectStore('sessionSummaries')
        await summaryStore.clear()
        for (
          let cursor = await tx.objectStore('sessions').openCursor();
          cursor;
          cursor = await cursor.continue()
        ) {
          const summary = storedSummary(cursor.value)
          await summaryStore.put(summary)
          rebuilt.push(toSessionSummary(summary))
        }
      } catch (error) {
        abortTransaction(tx)
        throw error
      }
    })(),
    tx.done,
  ])
  return rebuilt
}

let vaultCleanup: Promise<void> = Promise.resolve()
let cleanupPending = false
export const hasPendingVaultCleanup = () => cleanupPending

/** 旧壳可能无条件 resolve。仅新版原生层确认实际删除后才解除保护。 */
export const retryVaultCleanup = async (): Promise<void> => {
  if (!isNativeAndroid()) {
    return
  }
  vaultCleanup = vaultCleanup.then(async () => {
    const db = await getDB()
    const pending = await db.getAll('vaultDeletes')
    for (const marker of pending) {
      try {
        if (marker.sessionId === undefined) {
          await clearNativeVaultSessions()
        } else {
          await deleteSessionFromNativeVault(marker.sessionId)
        }
        const tx = db.transaction('vaultDeletes', 'readwrite')
        await Promise.all([
          (async () => {
            if ((await tx.store.get(marker.id))?.token === marker.token) {
              await tx.store.delete(marker.id)
            }
          })(),
          tx.done,
        ])
      } catch {
        recordAppLog('warn', 'storage.vault', 'Native cleanup pending')
      }
    }
    cleanupPending = (await db.count('vaultDeletes')) > 0
    if (!cleanupPending && pending.length) {
      // 清理重试期间用户可能已经新建对话，用主库最新版本补齐保险库。
      const keys = pending.some((entry) => entry.sessionId === undefined)
        ? await db.getAllKeys('sessions')
        : pending.flatMap((entry) => entry.sessionId ? [entry.sessionId] : [])
      void backfillVaultFromDb(keys, vaultEpoch)
    }
  }).catch(() => {
    // 清理属于已提交删除后的补偿任务，不能反向让界面误判主库回滚。
    cleanupPending = true
  })
  await vaultCleanup
}

export const loadSessionSummaries = async (): Promise<SessionSummary[]> => {
  let summaries = await withDbReconnect(async (db) => {
    const tx = db.transaction(['sessions', 'sessionSummaries'], 'readonly')
    // 在同一个事务快照内按主键逐页核对，避免一次反序列化整个目录和所有文件引用。
    const readPages = async (): Promise<SessionSummary[] | null> => {
      const size = isLowPerfDevice() ? 512 : 8192
      const result: SessionSummary[] = []
      let range: IDBKeyRange | undefined
      for (;;) {
        const [page, keys] = await Promise.all([
          tx.objectStore('sessionSummaries').getAll(range, size),
          tx.objectStore('sessions').getAllKeys(range, size),
        ])
        if (page.length !== keys.length || page.some((item, i) => item.id !== keys[i])) {
          return null
        }
        for (const item of page) {
          result.push(toSessionSummary(item))
        }
        if (keys.length < size) {
          return result
        }
        range = IDBKeyRange.lowerBound(keys[keys.length - 1], true)
      }
    }
    const [summaries] = await Promise.all([readPages(), tx.done])
    if (summaries === null) {
      const rebuilt = await rebuildSummariesFromSessions(db)
      if (rebuilt.length > 0) {
        recordAppLog(
          'warn',
          'storage.db',
          `Rebuilt ${rebuilt.length} sessionSummaries from sessions store`
        )
      }
      return rebuilt
    }
    return summaries
  })

  if (isNativeAndroid()) {
    await retryVaultCleanup()
    const epoch = vaultEpoch
    const vaultKeys = await listNativeVaultSessionIds()
    const existingIds = new Set(summaries.map((s) => s.id))
    const candidateVaultKeys = vaultKeys.filter((key) => !existingIds.has(key))

    // 当 WebView IndexedDB 因大退损坏或系统配额驱逐丢失记录时，自动从 Android 原生保险库恢复
    if (candidateVaultKeys.length > 0) {
      const recovered: SessionSummary[] = []
      for (let i = 0; i < candidateVaultKeys.length; i++) {
        if (epoch !== vaultEpoch) {
          break
        }
        const key = candidateVaultKeys[i]
        try {
          const raw = await readSessionFromNativeVault(key)
          if (!raw) {
            continue
          }
          const parsed: unknown = JSON.parse(raw)
          if (!isValidVaultSession(parsed) || existingIds.has(parsed.id)) {
            continue
          }
          const summary = storedSummary(parsed)
          const restored = await withDbReconnect(async (db) => {
            const tx = db.transaction(['sessions', 'sessionSummaries', 'vaultDeletes'], 'readwrite')
            const [accepted] = await Promise.all([
              (async () => {
                try {
                  const markers = tx.objectStore('vaultDeletes')
                  if (await markers.get('all') || await markers.get(vaultDeletionKey(parsed.id)) ||
                    await tx.objectStore('sessions').getKey(parsed.id) !== undefined ||
                    epoch !== vaultEpoch || deletedInVaultEpoch.has(parsed.id)) {
                    return false
                  }
                  await tx.objectStore('sessions').add(parsed)
                  await tx.objectStore('sessionSummaries').put(summary)
                  return true
                } catch (error) {
                  abortTransaction(tx)
                  throw error
                }
              })(),
              tx.done,
            ])
            return accepted
          })
          if (!restored || epoch !== vaultEpoch) {
            continue
          }
          existingIds.add(parsed.id)
          recovered.push(toSessionSummary(summary))
        } catch {
          // 单条损坏跳过，继续恢复其余会话
        }
        if ((i + 1) % 6 === 0) {
          await yieldToMain()
        }
      }
      if (recovered.length > 0) {
        summaries = [...summaries, ...recovered]
        recordAppLog(
          'warn',
          'storage.vault',
          `Recovered ${recovered.length} sessions from native Android vault`
        )
      }
    }

    // 首次升级或新增尚未备份到原生保险库的会话，后台分片静默补齐，不阻塞启动
    const vaultKeySet = new Set(vaultKeys)
    const missingInVault = summaries
      .filter((s) => !vaultKeySet.has(s.id))
      .map((s) => s.id)
    if (missingInVault.length > 0) {
      void backfillVaultFromDb(missingInVault, epoch)
    }
  }

  return summaries
}

export const loadSession = async (id: string): Promise<Session | undefined> => {
  const fromDb = await withDbReconnect((db) => db.get('sessions', id))
  if (fromDb || !isNativeAndroid()) {
    return fromDb
  }
  const epoch = vaultEpoch
  const raw = await readSessionFromNativeVault(id)
  if (!raw) {
    return undefined
  }
  try {
    const parsed: unknown = JSON.parse(raw)
    const db = await getDB()
    const tx = db.transaction('vaultDeletes')
    const [all, single] = await Promise.all([
      tx.store.get('all'), tx.store.get(vaultDeletionKey(id)), tx.done,
    ])
    return !all && !single && epoch === vaultEpoch && !deletedInVaultEpoch.has(id) &&
      isValidVaultSession(parsed) && parsed.id === id ? parsed : undefined
  } catch {
    return undefined
  }
}

export const saveSession = async (session: Session, files: StoredFile[] = []): Promise<void> => {
  await withDbReconnect(async (db) => {
    const summary = storedSummary(session)
    if (files.length === 0) {
      // 无新增附件时不锁 files 存储；同一同步轮次管线化提交全部 put，消除事务空闲超时（TimeoutError）
      const tx = db.transaction(['sessions', 'sessionSummaries'], 'readwrite')
      try {
        await Promise.all([
          tx.objectStore('sessions').put(session),
          tx.objectStore('sessionSummaries').put(summary),
          tx.done,
        ])
      } catch (error) {
        abortTransaction(tx)
        throw error
      }
      return
    }
    const tx = db.transaction(['sessions', 'sessionSummaries', 'files'], 'readwrite')
    try {
      const fileStore = tx.objectStore('files')
      await Promise.all([
        ...files.map(async (file) => fileStore.put(versionFile(file))),
        tx.objectStore('sessions').put(session),
        tx.objectStore('sessionSummaries').put(summary),
        tx.done,
      ])
    } catch (error) {
      abortTransaction(tx)
      throw error
    }
  })
  mirrorSessionToVault(session)
}

/** 未打开的会话也可重命名，只读取该会话，原子更新详情和列表。 */
export const renameSession = async (id: string, title: string): Promise<void> => {
  let updated: Session | undefined
  await withDbReconnect(async (db) => {
    const tx = db.transaction(['sessions', 'sessionSummaries'], 'readwrite')
    await Promise.all([
      (async () => {
        try {
          const sessions = tx.objectStore('sessions')
          const session = await sessions.get(id)
          if (session) {
            session.title = title
            await sessions.put(session)
            await tx.objectStore('sessionSummaries').put(storedSummary(session))
            updated = session
          }
        } catch (error) {
          abortTransaction(tx)
          throw error
        }
      })(),
      tx.done,
    ])
  })
  if (updated) {
    mirrorSessionToVault(updated)
  }
}

/** 未打开的会话也可置顶/取消置顶，原子更新详情和列表。 */
export const setSessionPinned = async (id: string, pinnedAt: number | undefined): Promise<void> => {
  let updated: Session | undefined
  await withDbReconnect(async (db) => {
    const tx = db.transaction(['sessions', 'sessionSummaries'], 'readwrite')
    await Promise.all([
      (async () => {
        try {
          const sessions = tx.objectStore('sessions')
          const session = await sessions.get(id)
          if (session) {
            if (pinnedAt) {
              session.pinnedAt = pinnedAt
            } else {
              delete session.pinnedAt
            }
            await sessions.put(session)
            await tx.objectStore('sessionSummaries').put(storedSummary(session))
            updated = session
          }
        } catch (error) {
          abortTransaction(tx)
          throw error
        }
      })(),
      tx.done,
    ])
  })
  if (updated) {
    mirrorSessionToVault(updated)
  }
}

/** 删除会话，仅清理已无会话引用的本地原件；远端文件不删。 */
export const deleteSession = async (sessionId: string): Promise<void> => {
  const native = isNativeAndroid()
  await withDbReconnect(async (db) => {
    const tx = db.transaction(['sessions', 'sessionSummaries', 'files', 'vaultDeletes'], 'readwrite')
    await Promise.all([
      (async () => {
        try {
          const summaries = tx.objectStore('sessionSummaries')
          const summary = await summaries.get(sessionId)
          if (native) {
            await tx.objectStore('vaultDeletes').put({
              id: vaultDeletionKey(sessionId), sessionId, token: createId(),
            })
          }
          await tx.objectStore('sessions').delete(sessionId)
          await summaries.delete(sessionId)
          for (const id of summary?.fileIds ?? []) {
            if ((await summaries.index('fileIds').count(id)) === 0) {
              await tx.objectStore('files').delete(id)
            }
          }
        } catch (error) {
          abortTransaction(tx)
          throw error
        }
      })(),
      tx.done,
    ])
  })
  if (native) {
    deletedInVaultEpoch.add(sessionId)
    pendingVaultMirrors.delete(sessionId)
    await retryVaultCleanup()
  }
}

const putFiles = async (store: 'files' | 'filesStaging', files: StoredFile[]) =>
  withDbReconnect(async (db) => {
    const tx = db.transaction(store, 'readwrite')
    try {
      await Promise.all([...files.map(async (file) => tx.store.put(versionFile(file))), tx.done])
    } catch (error) {
      abortTransaction(tx)
      throw error
    }
  })

export const saveFiles = (files: StoredFile[]): Promise<void> => putFiles('files', files)

export const loadFile = async (id: string): Promise<Blob | undefined> =>
  withDbReconnect(async (db) => (await db.get('files', id))?.blob)

/** 仅检查文件原件是否存在（不读取 Blob 字节，零内存占用，供流式导出首阶段生成会话索引） */
export const hasFile = async (id: string): Promise<boolean> =>
  withDbReconnect(async (db) => (await db.getKey('files', id)) !== undefined)

/** 清空导入暂存：开始导入前清除上次中断（如关闭页面）遗留的数据，导入失败后清除本次写入。 */
export const clearStaging = async (): Promise<void> => {
  const tx = (await getDB()).transaction(['sessionsStaging', 'filesStaging'], 'readwrite')
  await Promise.all([
    tx.objectStore('sessionsStaging').clear(),
    tx.objectStore('filesStaging').clear(),
    tx.done,
  ])
}

export const addStagingSession = async (session: Session): Promise<void> => {
  await (await getDB()).add('sessionsStaging', session)
}

export const addStagingSessions = async (sessions: Session[]): Promise<void> => {
  if (sessions.length === 0) {
    return
  }
  const tx = (await getDB()).transaction('sessionsStaging', 'readwrite')
  await Promise.all([
    (async () => {
      try {
        // Keep the small, byte-bounded staging batch in flight together.
        await Promise.all(sessions.map(async (session) => tx.store.add(session)))
      } catch (error) {
        abortTransaction(tx)
        throw error
      }
    })(),
    tx.done,
  ])
}

export const saveStagingFiles = (files: StoredFile[]): Promise<void> =>
  putFiles('filesStaging', files)

const applyFileTypesToSession = (
  session: Session,
  types: ReadonlyMap<string, string>
): boolean => {
  let changed = false
  for (let i = 0; i < session.messages.length; i++) {
    const message = session.messages[i]
    if (message.role !== 'user' || message.files.length === 0) {
      continue
    }
    for (let j = 0; j < message.files.length; j++) {
      const file = message.files[j]
      const type = types.get(file.id) ?? ''
      if (file.mimeType !== type) {
        file.mimeType = type
        changed = true
      }
    }
  }
  return changed
}

/** 图片位于会话 JSON 之后；全部读完后回填具体 MIME，保留归档给出的 isImage 标识。传入 targetSessionIds 时仅定向更新含图会话。 */
export const updateStagingFileTypes = async (
  types: ReadonlyMap<string, string>,
  targetSessionIds?: ReadonlySet<string>,
  signal?: AbortSignal
): Promise<void> => {
  if (types.size === 0 || (targetSessionIds && targetSessionIds.size === 0)) {
    return
  }
  const tx = (await getDB()).transaction('sessionsStaging', 'readwrite')
  await Promise.all([
    (async () => {
      try {
        if (targetSessionIds) {
          for (const id of targetSessionIds) {
            signal?.throwIfAborted()
            const session = await tx.store.get(id)
            if (session && applyFileTypesToSession(session, types)) {
              await tx.store.put(session)
            }
          }
          return
        }
        for (let cursor = await tx.store.openCursor(); cursor; cursor = await cursor.continue()) {
          signal?.throwIfAborted()
          const session = cursor.value
          if (applyFileTypesToSession(session, types)) {
            await cursor.update(session)
          }
        }
      } catch (error) {
        abortTransaction(tx)
        throw error
      }
    })(),
    tx.done,
  ])
}

/**
 * 导入完成后用暂存替换正式数据：同一事务中顺序替换会话、摘要和原件并清空暂存。
 * 逐条游标复制且不并发交叠大 Blob 与大会话，降低低内存机型峰值占用；事务失败时整体回滚。
 */
export const commitStaging = async (): Promise<SessionSummary[]> => {
  const summaries: SessionSummary[] = []
  const tx = (await getDB()).transaction(
    ['sessions', 'sessionSummaries', 'files', 'sessionsStaging', 'filesStaging', 'vaultDeletes'],
    'readwrite'
  )
  const move = async (from: 'sessionsStaging' | 'filesStaging', to: 'sessions' | 'files') => {
    const target = tx.objectStore(to)
    await target.clear()
    if (to === 'sessions') {
      await tx.objectStore('sessionSummaries').clear()
    }
    for (
      let cursor = await tx.objectStore(from).openCursor();
      cursor;
      cursor = await cursor.continue()
    ) {
      await target.put(cursor.value)
      if (to === 'sessions') {
        const summary = storedSummary(cursor.value as Session)
        await tx.objectStore('sessionSummaries').put(summary)
        summaries.push(toSessionSummary(summary))
      }
    }
    await tx.objectStore(from).clear()
  }
  await Promise.all([
    (async () => {
      try {
        await move('sessionsStaging', 'sessions')
        await move('filesStaging', 'files')
        if (isNativeAndroid()) {
          const markers = tx.objectStore('vaultDeletes')
          await markers.clear()
          await markers.put({ id: 'all', token: createId() })
        }
      } catch (error) {
        // 同步抛出的错误不会让事务自动回滚，需显式中止，避免只提交清空和部分移入。
        abortTransaction(tx)
        throw error
      }
    })(),
    tx.done,
  ])
  if (isNativeAndroid()) {
    invalidateVaultMirrors()
    await retryVaultCleanup()
  }
  // 直接返回本次提交的列表，调用方无需在替换成功后再发起可能失败的读取。
  if (summaries.length > 0) {
    void backfillVaultFromDb(
      summaries.map((s) => s.id),
      vaultEpoch
    )
  }
  return summaries
}

export const loadStagingFile = async (id: string): Promise<Blob | undefined> =>
  (await (await getDB()).get('filesStaging', id))?.blob

// 保存相同字节的两端版本，不持有 Blob。跨会话复用还需要双方都有版本，旧记录保守改号。
const compareOriginals = async (db: IDBPDatabase<ChatDB>, signal?: AbortSignal) => {
  const matches = new Map<string, { local?: string; staged?: string }>()
  const key = (local: string, source: string) => JSON.stringify([local, source])
  const candidates = new Map<string, Set<string>>()
  let range: IDBKeyRange | undefined
  for (;;) {
    signal?.throwIfAborted()
    const keys = await db.getAllKeys('filesStaging', range, 512)
    for (const source of keys) {
      candidates.set(source, new Set([source]))
    }
    if (keys.length < 512) {
      break
    }
    range = IDBKeyRange.lowerBound(keys[keys.length - 1], true)
  }
  if (candidates.size) {
    // 改号后的 B 要与 B 的本地原件比较，不能拿占用归档 ID 的 A 作证。
    // 一张图片不应导致读取两侧全部会话 ID 和每个重叠会话的正文。
    const tx = db.transaction(['sessionSummaries', 'sessionsStaging', 'sessions'])
    const index = tx.objectStore('sessionSummaries').index('fileIds')
    const seen = new Set<string>()
    const collect = async () => {
      for (let cursor = await index.openKeyCursor(); cursor; cursor = await cursor.continue()) {
        signal?.throwIfAborted()
        const id = cursor.primaryKey
        if (seen.has(id)) {
          continue
        }
        seen.add(id)
        if ((await tx.objectStore('sessionsStaging').getKey(id)) === undefined) {
          continue
        }
        const session = await tx.objectStore('sessions').get(id)
        for (const message of session?.messages ?? []) {
          if (message.role === 'user') {
            for (const file of message.files) {
              if (file.archiveSourceId) {
                candidates.get(file.archiveSourceId)?.add(file.id)
              }
            }
          }
        }
      }
    }
    await Promise.all([collect(), tx.done])
  }
  for (const [source, localIds] of candidates) {
    signal?.throwIfAborted()
    const staged = await db.get('filesStaging', source)
    if (!staged) {
      continue
    }
    for (const local of localIds) {
      const original = await db.get('files', local)
      if (original && (await sameFileContents(original.blob, staged.blob, signal))) {
        matches.set(key(local, source), { local: original.revision, staged: staged.revision })
      }
    }
  }
  return (original: StoredFile, staged: StoredFile) => {
    const match = matches.get(key(original.id, staged.id))
    return (
      match !== undefined && original.revision === match.local && staged.revision === match.staged
    )
  }
}

const withBranchPrefix = (title: string, prefix: 'N分支·' | 'D分支·'): string => {
  const base = title.replace(/^[ND]分支·/, '')
  return `${prefix}${base || '未命名对话'}`
}

/**
 * 增量合并导入：按会话 ID 保护合并，保留已有本地对话不清空。
 * 同会话 ID 下：
 * 1. DeepSeek 记录落后于或等于本地（无新增内容）：跳过，不覆盖本地；
 * 2. DeepSeek 记录多于本地且本地无新增：直接覆盖更新为 DeepSeek 记录；
 * 3. 本地与 DeepSeek 各自均有新增（产生分叉）：保留本地并加「N分支·」前缀，DeepSeek 记录另存新 ID 并加「D分支·」前缀。
 * 返回本次实际写入/更新/分叉的会话数与合并后的全部会话摘要。
 */
export const mergeStaging = async (
  pageSize = 1,
  signal?: AbortSignal,
  previous: readonly SessionSummary[] = []
): Promise<{
  importedCount: number
  changedSessionIds: string[]
  summaries: SessionSummary[]
}> => {
  let importedCount = 0
  const committedSummaries: SessionSummary[] = []
  // Reuse immutable summaries on repeat imports. The transaction still reads
  // every current row, including updates and deletes from other tabs. Sorting
  // references avoids a second 300k-key map and leaves the visible order intact.
  const prior = [...previous].sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
  const changedSessionIds: string[] = []
  const db = await getDB()
  const bytesMatch = await compareOriginals(db, signal)
  signal?.throwIfAborted()
  const tx = db.transaction(
    ['sessions', 'sessionSummaries', 'files', 'sessionsStaging', 'filesStaging'],
    'readwrite'
  )
  const target = tx.objectStore('sessions')
  const summaries = tx.objectStore('sessionSummaries')
  const files = tx.objectStore('files')
  const stagedFiles = tx.objectStore('filesStaging')
  const remapped = new Map<string, string>()

  // 只有真正接纳的新节点才能移入原件。即使缺少原件也不能借用同 ID 的其他本地文件。
  const importAttachments = async (
    session: Session,
    sharedIds?: ReadonlySet<string>,
    verified?: ReadonlyMap<string, string>
  ) => {
    for (const message of session.messages) {
      if (message.role !== 'user' || sharedIds?.has(message.id)) {
        continue
      }
      for (const attachment of message.files) {
        const source = attachment.id
        let id = verified?.get(source) ?? remapped.get(source)
        if (!id) {
          const staged = await stagedFiles.get(source)
          const original = await files.get(source)
          id = source
          if (!(original?.revision && staged?.revision && bytesMatch(original, staged))) {
            if (original || (await summaries.index('fileIds').getKey(source)) !== undefined) {
              id = createId()
            }
            if (staged) {
              await files.add(versionFile({ id, blob: staged.blob }))
            }
          }
          remapped.set(source, id)
        }
        if (id !== source) {
          attachment.archiveSourceId = source
          attachment.id = id
        }
      }
    }
  }
  const storeSession = async (session: Session) => {
    await target.put(session)
    await summaries.put(storedSummary(session))
    changedSessionIds.push(session.id)
  }
  const verifySharedFiles = async (pairs: ReadonlyMap<string, string>) => {
    const verified = new Map<string, string>()
    for (const [local, source] of pairs) {
      const staged = await stagedFiles.get(source)
      const original = staged && (await files.get(local))
      if (original && staged) {
        if (!bytesMatch(original, staged)) {
          return null
        }
        if (original.revision && staged.revision) {
          verified.set(source, local)
        }
      }
    }
    return verified
  }
  const mergeOne = async (incoming: Session) => {
    const existing = await target.get(incoming.id)
    if (!existing) {
      await importAttachments(incoming)
      await storeSession(incoming)
    } else {
      const plan = planHistoryMerge(existing, incoming)
      if (plan.kind === 'skip') {
        return
      }
      const verified = plan.kind === 'extend' && (await verifySharedFiles(plan.sharedFiles))
      if (plan.kind === 'extend' && verified) {
        await importAttachments(plan.session, plan.sharedIds, verified)
        await storeSession(plan.session)
      } else {
        // Replaying an already forked archive must not create another D branch.
        for (const id of existing.archiveForkIds ?? []) {
          const branch = await target.get(id)
          if (branch && planHistoryMerge(branch, incoming).kind === 'skip') {
            return
          }
        }
        const branchId = createId()
        await importAttachments(incoming)
        await storeSession({
          ...existing,
          archiveForkIds: [...(existing.archiveForkIds ?? []), branchId],
          title: withBranchPrefix(existing.title, 'N分支·'),
        })
        await storeSession({
          ...incoming,
          id: branchId,
          title: withBranchPrefix(incoming.title, 'D分支·'),
        })
      }
    }
    importedCount++
  }

  const mergeSessions = async () => {
    const staged = tx.objectStore('sessionsStaging')
    const batch = Number.isInteger(pageSize) && pageSize > 0 ? Math.min(pageSize, 192) : 1
    let range: IDBKeyRange | undefined
    for (;;) {
      const page = await staged.getAll(range, batch)
      if (!page.length) {
        break
      }
      const last = page[page.length - 1].id
      // Only pipeline new, text-only rows. Existing sessions and shared files
      // must see previous writes and use the same conflict handling as a single import.
      if (
        page.length > 1 &&
        page.every((row) => !row.messages.some((m) => m.role === 'user' && m.files.length)) &&
        (await target.count(IDBKeyRange.bound(page[0].id, last))) === 0
      ) {
        await Promise.all(
          page.map(async (row) => {
            await target.add(row)
            await summaries.put(storedSummary(row))
          })
        )
        for (const row of page) {
          changedSessionIds.push(row.id)
        }
        importedCount += page.length
      } else {
        for (const row of page) {
          await mergeOne(row)
        }
      }
      if (page.length < batch) {
        break
      }
      range = IDBKeyRange.lowerBound(last, true)
    }
    await staged.clear()
    await stagedFiles.clear()

    // Build the UI result before committing, without getAll() over the complete
    // summary store and a second resident copy containing every attachment ID.
    range = undefined
    const count = isLowPerfDevice() ? 512 : 4096
    let pos = 0
    for (;;) {
      const page = await summaries.getAll(range, count)
      for (const row of page) {
        while (pos < prior.length && prior[pos].id < row.id) {
          pos++
        }
        const old = prior[pos]
        committedSummaries.push(old && sameSummary(old, row) ? old : toSessionSummary(row))
      }
      if (page.length < count) {
        break
      }
      range = IDBKeyRange.lowerBound(page[page.length - 1].id, true)
    }
  }
  const cancel = () => abortTransaction(tx)
  signal?.addEventListener('abort', cancel, { once: true })
  try {
    await Promise.all([mergeSessions(), tx.done])
  } catch (error) {
    abortTransaction(tx)
    signal?.throwIfAborted()
    throw error
  } finally {
    signal?.removeEventListener('abort', cancel)
  }
  if (changedSessionIds.length > 0) {
    void backfillVaultFromDb(changedSessionIds, vaultEpoch)
  }
  return { importedCount, changedSessionIds, summaries: committedSummaries }
}

/** 本地存储失败不打断对话，只在控制台留痕 */
export const reportStorageError = (action: string) => (error: unknown) => {
  // eslint-disable-next-line no-console
  console.error(`[storage] ${action} failed`, error instanceof Error ? error.name : 'unknown')
}

const sessionMatchesKeyword = (session: Session, q: string): boolean => {
  if (session.title.toLowerCase().includes(q)) {
    return true
  }
  for (let i = 0; i < session.messages.length; i++) {
    const message = session.messages[i]
    if (message.role === 'user') {
      if (message.content.toLowerCase().includes(q)) {
        return true
      }
      continue
    }
    for (let j = 0; j < message.blocks.length; j++) {
      const block = message.blocks[j]
      if (block.type === 'text' && !block.isTemplate && block.text.toLowerCase().includes(q)) {
        return true
      }
    }
  }
  return false
}

/** 统计全部本地会话中开启了自动压缩或存在记忆压缩块的会话数（分片只读，不阻塞主线程） */
export const inspectAllSessionsCompaction = async (): Promise<{
  withAutoCompact: number
  withCompactions: number
}> => {
  const db = await getDB()
  const allKeys = await db.getAllKeys('sessions')
  let withAutoCompact = 0
  let withCompactions = 0
  const batchSize = isLowPerfDevice() ? 20 : 40
  for (let offset = 0; offset < allKeys.length; offset += batchSize) {
    const keys = allKeys.slice(offset, offset + batchSize)
    const tx = db.transaction('sessions', 'readonly')
    tx.done.catch(() => {})
    const sessions = await Promise.all(keys.map((id) => tx.store.get(id)))
    for (const session of sessions) {
      if (!session) {
        continue
      }
      if (session.autoCompact === true) {
        withAutoCompact += 1
      }
      if (session.compactions?.some((span) => !span.disabled)) {
        withCompactions += 1
      }
    }
    await yieldToMain()
  }
  return { withAutoCompact, withCompactions }
}

/** 分片批量更新所有满足条件的本地会话（用于一键关闭全部自动压缩 / 一键还原全部压缩记忆） */
export const bulkUpdateSessions = async (
  transform: (session: Session) => Session | null
): Promise<string[]> => {
  const db = await getDB()
  const allKeys = await db.getAllKeys('sessions')
  const updatedIds: string[] = []
  const batchSize = isLowPerfDevice() ? 16 : 32
  for (let offset = 0; offset < allKeys.length; offset += batchSize) {
    const keys = allKeys.slice(offset, offset + batchSize)
    const changed = await withDbReconnect(async (conn) => {
      const tx = conn.transaction(['sessions', 'sessionSummaries'], 'readwrite')
      const updates: Session[] = []
      await Promise.all([
        (async () => {
          try {
            const sessions = tx.objectStore('sessions')
            const loaded = await Promise.all(keys.map((id) => sessions.get(id)))
            for (const session of loaded) {
              const next = session && transform(session)
              if (next) {
                await sessions.put(next)
                await tx.objectStore('sessionSummaries').put(storedSummary(next))
                updates.push(next)
              }
            }
          } catch (error) {
            abortTransaction(tx)
            throw error
          }
        })(),
        tx.done,
      ])
      return updates
    })
    for (const item of changed) {
      updatedIds.push(item.id)
      mirrorSessionToVault(item)
    }
    await yieldToMain()
  }
  return updatedIds
}

/** 按关键词分片扫描本地会话正文，跳过已标题命中的会话并定期让出主线程，返回命中的会话 ID 集合 */
export const searchSessionIdsByContent = async (
  keyword: string,
  signal?: AbortSignal,
  skipIds?: ReadonlySet<string>,
  summaries?: readonly SessionSummary[],
  preview?: { limit: number; show: (matches: SessionSummary[]) => void }
): Promise<Set<string>> => {
  const q = keyword.trim().toLowerCase()
  const matched = new Set<string>()
  if (!q || signal?.aborted) {
    return matched
  }
  const db = await getDB()
  // 逐个检查完成的点读，限制同时在途的长会话数量。
  const readCandidates = async (candidates: readonly SessionSummary[]) => {
    const hits = new Set<string>()
    const batchSize = 8
    for (let i = 0; i < candidates.length && !signal?.aborted; i += batchSize) {
      const tx = db.transaction('sessions', 'readonly')
      await Promise.all([
        ...candidates.slice(i, i + batchSize).map(async ({ id }) => {
          const session = await tx.store.get(id)
          if (!signal?.aborted && session && sessionMatchesKeyword(session, q)) {
            hits.add(id)
          }
        }),
        tx.done,
      ])
    }
    return hits
  }
  if (summaries && summaries.length - (skipIds?.size ?? 0) <= 4096) {
    return readCandidates(skipIds?.size ? summaries.filter((s) => !skipIds.has(s.id)) : summaries)
  }

  // 主键顺序和侧栏的置顶、时间顺序可能不同。仅预览已按侧栏顺序核对的前缀，
  // 后续扫描只在全部完成时更新列表，避免新命中挤走正在操作的行。
  if (preview && summaries && !skipIds?.size && !signal?.aborted) {
    const first = summaries.slice(0, preview.limit)
    const hits = await readCandidates(first)
    if (hits.size && !signal?.aborted) {
      preview.show(first.filter((s) => hits.has(s.id)))
    }
  }

  const maxPage = isLowPerfDevice() ? 16 : 24
  let stopped = false
  const scanRange = async (initial?: IDBKeyRange, later?: string[]) => {
    const upper = initial?.upper
    let range = initial
    let size = maxPage
    while (!stopped && !signal?.aborted) {
      const tx = db.transaction('sessions', 'readonly')
      // 快页共用短事务。每页都可取消，定期结束事务，让写入有机会执行。
      const readPages = async () => {
        const store = tx.store
        const start = performance.now()
        for (let i = 0; i < 4; i++) {
          const before = performance.now()
          const page = await store.getAll(range, size)
          if (stopped || signal?.aborted) {
            return true
          }
          for (const session of page) {
            if (!skipIds?.has(session.id) && sessionMatchesKeyword(session, q)) {
              if (later) {
                later.push(session.id)
              } else {
                matched.add(session.id)
              }
            }
          }
          if (page.length < size) {
            return true
          }
          const last = page[page.length - 1].id
          // 等下一页时释放已经处理的正文。慢页后缩小批次，随后逐步恢复。
          page.length = 0
          range =
            upper === undefined
              ? IDBKeyRange.lowerBound(last, true)
              : IDBKeyRange.bound(last, upper, true, true)
          const now = performance.now()
          if (now - before > 12) {
            size = 4
          } else if (now - before < 4) {
            size = Math.min(maxPage, size + 4)
          }
          if (now - start >= 8) {
            break
          }
        }
        return false
      }
      const [done] = await Promise.all([readPages(), tx.done])
      if (done) {
        return
      }
    }
  }
  if (!summaries) {
    await scanRange()
    return matched
  }

  // 目录样本只用于估算分界。即使目录已变，两个区间仍覆盖全部实际主键且互不重叠。
  const sample = Array.from(
    { length: 31 },
    (_, i) => summaries[Math.floor(((i + 1) * summaries.length) / 32)].id
  )
  const pivot = sample.sort()[15]
  const later: string[] = []
  try {
    await Promise.all([
      scanRange(IDBKeyRange.upperBound(pivot, true)),
      scanRange(IDBKeyRange.lowerBound(pivot), later),
    ])
  } finally {
    // 任一区间失败后，另一区间不再发起新的读取。
    stopped = true
  }
  // 后半区仅暂存命中 ID，按原主键顺序合并。
  if (!signal?.aborted) {
    for (const id of later) {
      matched.add(id)
    }
  }
  return matched
}
