/**
 * @fileoverview RankChord 统一账号会话快照的原子存储、旧版多键平滑迁移与按世代单飞并发控制器。
 *
 * 模块职责：
 * - 将用户档案、Access/Refresh 轮换令牌对、个人托管 RankAI API Key 与每日额度模式聚合进单一 JSON 键（`chat-demo:rc-account-v1`）原子读写；
 * - 首次加载时自动识别旧版分散的 8 个 `localStorage` 键并无损升级迁移至新版单键结构，清理遗留散键；
 * - 通过 `observed` 快照执行乐观并发检测（`isCurrent`），防止多标签页切换不同账号后发生跨账号令牌覆盖拼接；
 * - 提供按登录世代号（`rcGeneration`）隔离的单飞执行器 `perSessionFlight`。
 *
 * 调用链与依赖：
 * - 上游：`./settings.ts`、`./api/rankChordAuth.ts`（令牌刷新与托管 Key 签发单飞控制）；
 * - 下游：`./settings.js`（仅引用 `RankChordAccountUser` 类型）。
 *
 * 核心约束：
 * - 任何非退出保存前必须校验 `isCurrent()`，若其他标签页已变更 `SESSION_KEY` 则立即抛错中止旧页写入；
 * - 退出登录（写入 `SIGNED_OUT`）遇到存储配额已满时仍强制执行 `removeItem` 清除旧凭据，绝不让已退出的令牌残留在磁盘上。
 */
import type { RankChordAccountUser } from './settings.js'

/** RankChord 账号与托管 RankAI 密钥的原子会话状态结构。 */
export type RankChordSession = {
  rcAccessToken: string | null
  rcRefreshToken: string | null
  rcAccessExpiresAt: number
  rcSessionId: string | null
  rcUser: RankChordAccountUser | null
  rcRankaiApiKey: string | null
  rcRankaiKeyId: string | null
  rcDailyQuotaMode: string
  /** 单次登录流程的世代标识：仅用于区分同账号的例行令牌轮换与重新登录。 */
  rcLoginId?: string | null
}

/** 未登录或已退出状态下的标准空会话快照常量。 */
export const SIGNED_OUT: RankChordSession = {
  rcAccessToken: null,
  rcRefreshToken: null,
  rcAccessExpiresAt: 0,
  rcSessionId: null,
  rcUser: null,
  rcRankaiApiKey: null,
  rcRankaiKeyId: null,
  rcDailyQuotaMode: 'unlimited',
  rcLoginId: null,
}

/** RankChord 原子会话快照在 `localStorage` 中的唯一主键名。 */
export const SESSION_KEY = 'chat-demo:rc-account-v1'

const legacy = {
  rcAccessToken: 'chat-demo:rc-access-token',
  rcRefreshToken: 'chat-demo:rc-refresh-token',
  rcAccessExpiresAt: 'chat-demo:rc-access-expires-at',
  rcSessionId: 'chat-demo:rc-session-id',
  rcUser: 'chat-demo:rc-user',
  rcRankaiApiKey: 'chat-demo:rc-rankai-api-key',
  rcRankaiKeyId: 'chat-demo:rc-rankai-key-id',
  rcDailyQuotaMode: 'chat-demo:rc-daily-quota-mode',
}

const asString = (value: unknown) =>
  typeof value === 'string' && value.trim() ? value.trim() : null

const validate = (input: Partial<RankChordSession> | null): RankChordSession => {
  const user = input?.rcUser
  const rcAccessToken = asString(input?.rcAccessToken)
  const rcRefreshToken = asString(input?.rcRefreshToken)
  if (!user || !asString(user.id) || !(rcAccessToken || rcRefreshToken)) {
    return SIGNED_OUT
  }
  return {
    rcAccessToken,
    rcRefreshToken,
    rcAccessExpiresAt: Number(input?.rcAccessExpiresAt) || 0,
    rcSessionId: asString(input?.rcSessionId),
    rcUser: {
      ...user,
      username: asString(user.username) ?? '',
      nickname: asString(user.nickname) ?? '',
      avatar_url: asString(user.avatar_url),
      primary_email: asString(user.primary_email) ?? '',
    },
    rcRankaiApiKey: asString(input?.rcRankaiApiKey),
    rcRankaiKeyId: asString(input?.rcRankaiKeyId),
    rcDailyQuotaMode: asString(input?.rcDailyQuotaMode) ?? 'unlimited',
    rcLoginId: asString(input?.rcLoginId),
  }
}

/** 账号、轮换令牌对、托管密钥和额度在一次 setItem 中提交，不能跨账号拼接。 */
export const createRankChordStorage = (
  storage: Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>
) => {
  let observed: string | null = null
  const read = (key: string) => {
    try {
      return storage.getItem(key)
    } catch {
      return null
    }
  }
  const clearLegacy = () => {
    for (const key of Object.values(legacy)) {
      try {
        storage.removeItem(key)
      } catch {
        // 新快照优先，包括退出登录时的空快照。
      }
    }
  }
  const isCurrent = () => observed === read(SESSION_KEY)
  const save = (session: RankChordSession) => {
    if (!isCurrent()) {
      throw new Error('Account changed in another tab')
    }
    const value = validate(session)
    const serialized = JSON.stringify(value)
    try {
      storage.setItem(SESSION_KEY, serialized)
      if (observed === null) {
        clearLegacy()
      }
      observed = serialized
    } catch {
      if (value !== SIGNED_OUT) {
        throw new Error('Could not save account session')
      }
      // 存储已满时仍尝试移除旧凭据。退出始终清空内存态。
      clearLegacy()
      try {
        storage.removeItem(SESSION_KEY)
      } catch {
        // WebView 可能禁止访问持久存储。
      }
      observed = read(SESSION_KEY)
    }
  }
  const load = (): RankChordSession => {
    observed = read(SESSION_KEY)
    if (observed !== null) {
      clearLegacy()
      try {
        return validate(JSON.parse(observed))
      } catch {
        return SIGNED_OUT
      }
    }
    const rawUser = read(legacy.rcUser)
    if (!rawUser) {
      return SIGNED_OUT
    }
    let session: RankChordSession
    try {
      session = validate({
        rcUser: JSON.parse(rawUser),
        rcAccessToken: read(legacy.rcAccessToken),
        rcRefreshToken: read(legacy.rcRefreshToken),
        rcAccessExpiresAt: Number(read(legacy.rcAccessExpiresAt)),
        rcSessionId: read(legacy.rcSessionId),
        rcRankaiApiKey: read(legacy.rcRankaiApiKey),
        rcRankaiKeyId: read(legacy.rcRankaiKeyId),
        rcDailyQuotaMode: read(legacy.rcDailyQuotaMode) ?? 'unlimited',
      })
    } catch {
      return SIGNED_OUT
    }
    try {
      save(session)
    } catch {
      // 写入失败保留完整的旧版数据，下次启动重试。
    }
    return session
  }
  return { isCurrent, save, load }
}

/** 新登录不等待旧请求。已失效任务完成时也不能释放新登录的互斥锁。 */
export const perSessionFlight = <T>() => {
  let active: { generation: number; promise: Promise<T> } | undefined
  return (generation: number, work: () => Promise<T>): Promise<T> => {
    if (active?.generation === generation) {
      return active.promise
    }
    const promise = work().finally(() => {
      if (active?.promise === promise) {
        active = undefined
      }
    })
    active = { generation, promise }
    return promise
  }
}
