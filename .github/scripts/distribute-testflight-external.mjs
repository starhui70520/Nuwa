#!/usr/bin/env node
/**
 * @file iOS TestFlight 外部测试组自动分发与 Beta App Review 提审脚本。
 *
 * 模块职责：
 * - 基于 App Store Connect REST API v1（ES256 JWT 鉴权），轮询等待已上传 IPA 构建处理完成（`VALID`）。
 * - 幂等声明出口合规加密豁免 (`usesNonExemptEncryption = false`)、写入本地化测试说明 (`betaBuildLocalizations`)、关联外部测试组并提交 Apple Beta 审核。
 *
 * 调用链与依赖：
 * - 上游：`.github/workflows/ios-ipa.yml` 在 `upload-ios-testflight.sh` 成功后调用；亦被 `release-workflows.test.mjs` 导入做离线单测。
 * - 下游：仅访问 `https://api.appstoreconnect.apple.com/v1/*`，将分发摘要追加至 `GITHUB_STEP_SUMMARY`。
 *
 * 核心安全与幂等约束：
 * - 仅对幂等 `GET` 请求执行最多 3 次指数退避重试；对于 `POST`/`PATCH` 写操作绝不盲目重放，遇到 `409` 或超时异常时必须通过二次 `GET` 回读确认目标远端状态完全一致后才视为成功。
 * - 屏蔽底层网络异常、完整请求 URL 与服务端原始错误响应体，避免在 CI 日志中泄露敏感凭据或内部细节。
 *
 * 必填环境变量：
 * - `APPSTORE_API_KEY_ID` / `APPSTORE_API_ISSUER_ID` / `APPSTORE_API_KEY_P8_PATH` (或 `APPSTORE_API_KEY_P8_BASE64`)
 * - `BUNDLE_ID` / `APP_VERSION` / `BUILD_NUMBER`
 * 可选环境变量：
 * - `TESTFLIGHT_EXTERNAL_GROUP` / `TESTFLIGHT_WHATS_NEW` / `TESTFLIGHT_POLL_TIMEOUT_SEC` / `TESTFLIGHT_POLL_INTERVAL_SEC`
 */

import { createPrivateKey, sign } from 'node:crypto'
import { appendFileSync, readFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'

const API_ORIGIN = 'https://api.appstoreconnect.apple.com'

/** 读取必填环境变量并去除首尾空白，缺失时抛出明确配置异常。 */
function requireEnv(name) {
  const value = (process.env[name] ?? '').trim()
  if (!value) {
    throw new Error(`Missing required environment variable: ${name}`)
  }
  return value
}

/** 优先从本地 `.p8` 文件路径读取 App Store Connect 私钥，未设置路径时回退解码 Base64 环境变量。 */
function loadPrivateKeyPem() {
  const path = (process.env.APPSTORE_API_KEY_P8_PATH ?? '').trim()
  if (path) {
    return readFileSync(path, 'utf8')
  }
  const b64 = (process.env.APPSTORE_API_KEY_P8_BASE64 ?? '').trim()
  if (b64) {
    return Buffer.from(b64, 'base64').toString('utf8')
  }
  throw new Error('Set APPSTORE_API_KEY_P8_PATH or APPSTORE_API_KEY_P8_BASE64')
}

function base64Url(input) {
  const buf = Buffer.isBuffer(input) ? input : Buffer.from(String(input), 'utf8')
  return buf.toString('base64').replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_')
}

/**
 * 签发有效期 15 分钟的 App Store Connect ES256 JWT（签名采用 `ieee-p1363` 原始 `r||s` 编码）。
 */
export function createAscJwt({ keyId, issuerId, privateKeyPem, nowSec = Math.floor(Date.now() / 1000) }) {
  const header = { alg: 'ES256', kid: keyId, typ: 'JWT' }
  const payload = {
    iss: issuerId,
    iat: nowSec,
    exp: nowSec + 15 * 60,
    aud: 'appstoreconnect-v1',
  }
  const signingInput = `${base64Url(JSON.stringify(header))}.${base64Url(JSON.stringify(payload))}`
  const key = createPrivateKey(privateKeyPem)
  const signature = sign('sha256', Buffer.from(signingInput, 'utf8'), {
    key,
    dsaEncoding: 'ieee-p1363',
  })
  return `${signingInput}.${base64Url(signature)}`
}

/** 封装面向 CI 日志输出的安全分发异常，携带可选 HTTP 状态码但剥离原始响应体。 */
class DistributionError extends Error {
  constructor(message, status = null) {
    super(message)
    this.status = status
  }
}

function transient(status) {
  return status === 0 || status === 408 || status === 429 || (status >= 500 && status <= 599)
}

/**
 * App Store Connect REST API v1 客户端：
 * 内置 10 分钟 JWT 缓存轮换、源域名与 `/v1/` 路径白名单校验、禁止重定向 (`redirect: 'error'`)、单次请求超时及只读请求退避重试。
 */
export class AscClient {
  constructor({ keyId, issuerId, privateKeyPem }, { fetchFn = fetch, delay = sleep, timeoutMs = 20_000 } = {}) {
    this.fetchFn = fetchFn
    this.delay = delay
    this.timeoutMs = timeoutMs
    this.keyId = keyId
    this.issuerId = issuerId
    this.privateKeyPem = privateKeyPem
    this.token = ''
    this.tokenIssuedAt = 0
  }

  getToken() {
    const now = Math.floor(Date.now() / 1000)
    if (!this.token || now - this.tokenIssuedAt >= 10 * 60) {
      this.token = createAscJwt({
        keyId: this.keyId,
        issuerId: this.issuerId,
        privateKeyPem: this.privateKeyPem,
        nowSec: now,
      })
      this.tokenIssuedAt = now
    }
    return this.token
  }

  async request(method, path, body = undefined, { allowStatuses = [], deadline = Infinity } = {}) {
    const url = new URL(path, API_ORIGIN)
    if (url.origin !== API_ORIGIN || url.username || url.password || !url.pathname.startsWith('/v1/')) {
      throw new DistributionError('Invalid App Store Connect API endpoint.')
    }
    const headers = { Authorization: `Bearer ${this.getToken()}`, Accept: 'application/json' }
    const payload = body === undefined ? undefined : JSON.stringify(body)
    if (payload !== undefined) headers['Content-Type'] = 'application/json'

    // A timed-out mutation may already have succeeded. Only safe reads retry.
    const attempts = method === 'GET' ? 3 : 1
    for (let attempt = 1; attempt <= attempts; attempt++) {
      const remaining = deadline - Date.now()
      if (remaining <= 0) throw new DistributionError('App Store Connect polling deadline reached.')
      const controller = new AbortController()
      const timer = setTimeout(() => controller.abort(), Math.min(this.timeoutMs, remaining))
      let status = 0
      let retryAfter = 0
      try {
        const res = await this.fetchFn(url, {
          method, headers, body: payload, signal: controller.signal, redirect: 'error',
        })
        status = res.status
        retryAfter = Number(res.headers?.get('retry-after')) * 1000
        const raw = await res.text()
        if (res.ok || allowStatuses.includes(status)) {
          const json = res.ok && raw ? JSON.parse(raw) : null
          return { status, json }
        }
      } catch {
        // Do not write transport exceptions, request URLs or response bodies to CI.
        status = 0
      } finally {
        clearTimeout(timer)
      }
      const failure = status ? `HTTP ${status}` : 'timeout, network or invalid response'
      if (attempt === attempts || !transient(status)) {
        throw new DistributionError(`App Store Connect ${method} failed (${failure}).`, status)
      }
      const backoff = Math.max(500 * 2 ** (attempt - 1), retryAfter || 0)
      if (backoff > 30_000 || Date.now() + backoff >= deadline) {
        throw new DistributionError('App Store Connect retry exceeds the available time.', status)
      }
      await this.delay(backoff)
    }
  }
}

/**
 * 执行非幂等写请求并在发生 `409 Conflict` 或瞬态传输中断时调用 `confirmed()` 回读验真，防止重复提交副作用。
 */
// A conflict or lost response is successful only if a fresh read confirms the
// exact requested state. Never replay an uncertain write.
async function mutate(client, method, path, body, confirmed) {
  try {
    return await client.request(method, path, body)
  } catch (error) {
    if (!(error instanceof DistributionError) || (error.status !== 409 && !transient(error.status))) throw error
    if (await confirmed()) return null
    throw error
  }
}

/** 安全拉取分页资源列表，硬限制最多 10 页以防异常游标导致无限拉取。 */
async function collect(client, path) {
  const entries = []
  for (let page = 0; path && page < 10; page++) {
    const { json } = await client.request('GET', path)
    if (!Array.isArray(json?.data)) throw new DistributionError('Invalid App Store Connect list response.')
    entries.push(...json.data)
    path = json.links?.next
  }
  if (path) throw new DistributionError('App Store Connect list is too large to verify safely.')
  return entries
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

/** 按精确 `bundleId` 查找 App Store Connect 应用记录。 */
export async function resolveApp(client, bundleId) {
  const query = new URLSearchParams({
    'filter[bundleId]': bundleId,
    'fields[apps]': 'bundleId,name',
    limit: '5',
  })
  const { json } = await client.request('GET', `/v1/apps?${query.toString()}`)
  const app = (json?.data ?? []).find((item) => item?.attributes?.bundleId === bundleId)
  if (!app?.id) {
    throw new DistributionError('No matching App Store Connect application.')
  }
  return app
}

/**
 * 在总截止时间内轮询指定 `version` + `buildNumber` 的构建处理状态，直至达到 `VALID`；若构建过期或标记为 `INVALID`/`FAILED` 立即终止。
 */
export async function waitForValidBuild(client, { appId, version, buildNumber, timeoutSec, intervalSec }) {
  const deadline = Date.now() + timeoutSec * 1000
  let lastState = ''
  const query = new URLSearchParams({
    'filter[app]': appId,
    'filter[preReleaseVersion.version]': version,
    'filter[version]': buildNumber,
    'fields[builds]': 'version,processingState,usesNonExemptEncryption,expired',
    limit: '5',
  })

  while (Date.now() < deadline) {
    const { json } = await client.request('GET', `/v1/builds?${query.toString()}`, undefined, { deadline })
    const build = (json?.data ?? []).find((item) => String(item?.attributes?.version ?? '') === String(buildNumber))
    const state = build?.attributes?.processingState ?? 'NOT_YET_LISTED'
    if (!['NOT_YET_LISTED', 'PROCESSING', 'VALID', 'INVALID', 'FAILED'].includes(state)) {
      throw new DistributionError('Unknown TestFlight build state.')
    }
    if (state !== lastState) {
      console.log(`[TestFlight] Build processing state: ${state}`)
      lastState = state
    }
    if (build?.attributes?.expired === true) throw new DistributionError('TestFlight build has expired.')
    if (build?.id && state === 'VALID') return build
    if (state === 'INVALID' || state === 'FAILED') {
      throw new DistributionError(`App Store Connect marked the requested build as ${state}.`)
    }
    await sleep(Math.min(intervalSec * 1000, Math.max(0, deadline - Date.now())))
  }
  throw new DistributionError('Timed out waiting for the requested TestFlight build.')
}

/** 确保构建的出口合规属性 `usesNonExemptEncryption` 已设为 `false`。 */
export async function ensureExportCompliance(client, build) {
  if (build?.attributes?.usesNonExemptEncryption === false) return
  const path = `/v1/builds/${build.id}`
  await mutate(client, 'PATCH', path, {
    data: { type: 'builds', id: build.id, attributes: { usesNonExemptEncryption: false } },
  }, async () => {
    const { json } = await client.request('GET', path + '?fields[builds]=usesNonExemptEncryption')
    return json?.data?.id === build.id && json.data.attributes?.usesNonExemptEncryption === false
  })
}

/**
 * 更新构建的“测试内容”（截断至 4000 字符）：若已存在本地化条目则逐一更新，否则默认创建 `zh-Hans` 条目。
 */
export async function updateWhatToTest(client, buildId, whatsNew) {
  const notes = whatsNew.trim().slice(0, 4000)
  if (!notes) return

  const path = `/v1/builds/${buildId}/betaBuildLocalizations?limit=50`
  const existing = await collect(client, path)
  if (existing.length) {
    for (const loc of existing) {
      if (loc.attributes?.whatsNew === notes) continue
      await mutate(client, 'PATCH', `/v1/betaBuildLocalizations/${loc.id}`, {
        data: { type: 'betaBuildLocalizations', id: loc.id, attributes: { whatsNew: notes } },
      }, async () => (await collect(client, path)).some((item) =>
        item.id === loc.id && item.attributes?.whatsNew === notes))
    }
    return
  }

  // Prefer the original default locale. An unrelated 409 must not silently
  // change the target locale or leave the release without verified notes.
  const locale = 'zh-Hans'
  await mutate(client, 'POST', '/v1/betaBuildLocalizations', {
    data: {
      type: 'betaBuildLocalizations',
      attributes: { locale, whatsNew: notes },
      relationships: { build: { data: { type: 'builds', id: buildId } } },
    },
  }, async () => (await collect(client, path)).some((item) =>
    item.attributes?.locale === locale && item.attributes?.whatsNew === notes))
}

/**
 * 解析目标外部测试组：未指定过滤条件时返回全部非内部组；指定逗号分隔组名时要求精确全集匹配，防止拼写错误扩大或缩减分发范围。
 */
export async function resolveExternalGroups(client, appId, requestedFilter) {
  const query = new URLSearchParams({ 'fields[betaGroups]': 'name,isInternalGroup', limit: '200' })
  const groups = await collect(client, `/v1/apps/${appId}/betaGroups?${query.toString()}`)
  const external = groups.filter((group) => group?.id && group.attributes?.isInternalGroup === false)
  if (!requestedFilter) return external
  const wanted = new Set(requestedFilter.split(',').map((s) => s.trim().toLowerCase()).filter(Boolean))
  const matched = external.filter((group) => wanted.has(String(group.attributes.name ?? '').trim().toLowerCase()))
  const actual = new Set(matched.map((group) => String(group.attributes.name).trim().toLowerCase()))
  if (!wanted.size || matched.length !== wanted.size || actual.size !== wanted.size) {
    throw new DistributionError('Could not resolve the exact set of requested external TestFlight groups.')
  }
  return matched
}

/** 将验证就绪的构建逐一绑定到目标外部测试组。 */
export async function attachBuildToGroups(client, buildId, groups) {
  for (const group of groups) {
    const groupPath = `/v1/betaGroups/${group.id}`
    await mutate(client, 'POST', groupPath + '/relationships/builds', {
      data: [{ type: 'builds', id: buildId }],
    }, async () => (await collect(client, groupPath + '/builds?limit=200')).some((item) =>
      item.type === 'builds' && item.id === buildId))
  }
}

/** 查询构建的 Beta 审核状态，尚未提审时创建 `betaAppReviewSubmissions` 并确认状态进入已受理集合。 */
export async function submitBetaAppReview(client, buildId) {
  const submitted = new Set(['APPROVED', 'WAITING_FOR_REVIEW', 'IN_REVIEW'])
  const readState = async () => {
    const result = await client.request('GET', `/v1/builds/${buildId}/betaAppReviewSubmission`, undefined, {
      allowStatuses: [404],
    })
    return result.json?.data?.attributes?.betaReviewState
  }
  let state = await readState()
  if (submitted.has(state)) return state
  const result = await mutate(client, 'POST', '/v1/betaAppReviewSubmissions', {
    data: {
      type: 'betaAppReviewSubmissions',
      relationships: { build: { data: { type: 'builds', id: buildId } } },
    },
  }, async () => {
    state = await readState()
    return submitted.has(state)
  })
  if (!result) return state
  const next = result.json?.data?.attributes?.betaReviewState
  if (next && !submitted.has(next)) throw new DistributionError('Beta App Review did not accept the build.')
  return next ?? 'SUBMITTED'
}

function writeSummary({ version, buildNumber, groups, reviewState }) {
  const summaryPath = process.env.GITHUB_STEP_SUMMARY
  if (!summaryPath) return
  const lines = [
    '### TestFlight External Distribution',
    '',
    `- Build ${version} (${buildNumber})`,
    `- External groups ${groups.length}`,
    `- Beta App Review ${reviewState}`,
  ]
  appendFileSync(summaryPath, `${lines.join('\n')}\n\n`)
}

/** CLI 主流程入口：串联应用解析、外部组筛选、构建就绪等待、合规声明、测试说明更新、组绑定与提审。 */
async function main() {
  const keyId = requireEnv('APPSTORE_API_KEY_ID')
  const issuerId = requireEnv('APPSTORE_API_ISSUER_ID')
  const privateKeyPem = loadPrivateKeyPem()
  const bundleId = requireEnv('BUNDLE_ID')
  const version = requireEnv('APP_VERSION')
  const buildNumber = requireEnv('BUILD_NUMBER')
  const groupFilter = (process.env.TESTFLIGHT_EXTERNAL_GROUP ?? '').trim()
  const whatsNew = (process.env.TESTFLIGHT_WHATS_NEW ?? '').trim() || `Nuwa v${version} (${buildNumber}) 更新与修复`
  const timeoutSec = Math.min(900, Math.max(60, Number.parseInt(process.env.TESTFLIGHT_POLL_TIMEOUT_SEC ?? '900', 10) || 900))
  const intervalSec = Math.max(5, Number.parseInt(process.env.TESTFLIGHT_POLL_INTERVAL_SEC ?? '20', 10) || 20)

  const client = new AscClient({ keyId, issuerId, privateKeyPem })

  const app = await resolveApp(client, bundleId)
  const groups = await resolveExternalGroups(client, app.id, groupFilter)
  if (groups.length === 0) {
    console.log('::warning::No external TestFlight beta groups found; skipping external distribution.')
    return
  }
  console.log(`[TestFlight] Selected ${groups.length} external group(s).`)

  const build = await waitForValidBuild(client, {
    appId: app.id,
    version,
    buildNumber,
    timeoutSec,
    intervalSec,
  })

  await ensureExportCompliance(client, build)
  await updateWhatToTest(client, build.id, whatsNew)
  await attachBuildToGroups(client, build.id, groups)
  const reviewState = await submitBetaAppReview(client, build.id)

  console.log(`[TestFlight] ${version} (${buildNumber}) · ${groups.length} external group(s) · Beta App Review ${reviewState}`)
  writeSummary({ version, buildNumber, groups, reviewState })
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((err) => {
    const message = err instanceof DistributionError ? err.message : 'TestFlight distribution failed. Check configuration.'
    console.error(`::error::${message}`)
    process.exitCode = 1
  })
}
