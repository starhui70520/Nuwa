/**
 * @file 华为 AppGallery Connect (HarmonyOS) 测试包流式上传与邀请测试自动提审脚本。
 *
 * 模块职责：
 * - 使用服务账号 JSON 签发 `PS256` JWT，向华为 Connect API 申请 OBS 预签名上传地址并以流式 HTTPS `PUT` 上传已签名 `.app` 包（最大 4 GiB）。
 * - 将产物注册至测试区 (`distributeMode: 1`) 并轮询云端包解析状态 (`/api/publish/v3/package/compile/status`)。
 * - 可选创建 89 天有效期的鸿蒙邀请测试版本 (`releaseType: 6, testType: 3`)、绑定外部/内部测试用户组并自动提审（亦支持对已有 `versionId` 单独提审）。
 *
 * 调用链与依赖：
 * - 上游：`.github/workflows/huawei-test-upload.yml` 调用；`test_release_workflows.py` 对其行为做安全与契约校验。
 * - 下游：访问 `https://connect-api.cloud.huawei.com` 与华为返回的 OBS 预签名 HTTPS 存储端点，输出摘要至 `GITHUB_STEP_SUMMARY`。
 *
 * 核心安全与可靠性约束：
 * - 使用 `fs.openAsBlob` 流式计算 SHA-256 与传输包体，不在内存中驻留整包；使用原生 `node:https` 保留华为预签名的 `Host` 与 `x-amz-*` 请求头（`fetch` 会覆盖 `Host` 导致验签失败）。
 * - OBS 上传遇到临时故障时每次重新申请新的 5 分钟预签名 URL；注册测试包 `POST` 不做自动重试以防超时后重复注册。
 * - 诊断头过滤含 `token`/`auth-key`/`secret` 的键名并截断单行消息，防止泄露鉴权凭据。
 */
import { constants, createHash, createPrivateKey, sign } from 'node:crypto'
import { openAsBlob } from 'node:fs'
import { request as httpsRequest } from 'node:https'
import { basename } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { pathToFileURL } from 'node:url'

const API_ORIGIN = 'https://connect-api.cloud.huawei.com'
const TOKEN_AUDIENCE = 'https://oauth-login.cloud.huawei.com/oauth2/v3/token'
const MAX_PACKAGE_BYTES = 4 * 1024 ** 3
const API_TIMEOUT_MS = 20_000
const UPLOAD_TIMEOUT_MS = 240_000
const POLL_INTERVAL_MS = 10_000
const MAX_POLLS = 60
const INVITE_TEST_DAYS = 89
const MAX_TEST_DESC_LENGTH = 50

/** 携带可重试标记 (`retryable`) 的华为上传受控异常类。 */
class UploadError extends Error {
  constructor(message, retryable = false) {
    super(message)
    this.retryable = retryable
  }
}

const encodeJson = (value) => Buffer.from(JSON.stringify(value)).toString('base64url')

/**
 * 解析 `HUAWEI_SERVICE_ACCOUNT_JSON` 服务账号密钥并签发有效期 1 小时的 `PS256` (RSA-PSS SHA-256) 华为 Connect API JWT。
 */
function createServiceToken(secretJson) {
  if (!secretJson) {
    throw new UploadError('Set the HUAWEI_SERVICE_ACCOUNT_JSON secret to the downloaded service account JSON.')
  }
  let credentials
  try {
    credentials = JSON.parse(secretJson.replace(/^\uFEFF/, ''))
  } catch {
    throw new UploadError('HUAWEI_SERVICE_ACCOUNT_JSON is not valid JSON.')
  }
  const { key_id: keyId, private_key: privateKey, sub_account: account } = credentials ?? {}
  if ([keyId, privateKey, account].some((value) => typeof value !== 'string' || !value.trim())) {
    throw new UploadError('The service account JSON must contain key_id, private_key and sub_account.')
  }

  const issuedAt = Math.floor(Date.now() / 1000)
  const header = encodeJson({ kid: keyId, typ: 'JWT', alg: 'PS256' })
  const claims = encodeJson({ aud: TOKEN_AUDIENCE, iss: account, exp: issuedAt + 3600, iat: issuedAt })
  const message = `${header}.${claims}`
  try {
    const signature = sign('sha256', Buffer.from(message), {
      key: createPrivateKey(privateKey),
      padding: constants.RSA_PKCS1_PSS_PADDING,
      saltLength: constants.RSA_PSS_SALTLEN_DIGEST,
    })
    return `${message}.${signature.toString('base64url')}`
  } catch {
    throw new UploadError('The service account private_key could not sign a PS256 token.')
  }
}

function safeCode(value) {
  return /^[A-Za-z0-9_-]{1,64}$/.test(String(value ?? '')) ? String(value) : 'unknown'
}

function httpError(label, status) {
  const retryable = status === 408 || status === 429 || status >= 500
  return new UploadError(`${label} failed with HTTP ${status}.`, retryable)
}

function safeMessage(value) {
  if (typeof value !== 'string') return ''
  return value.replace(/[\r\n\t]+/g, ' ').trim().slice(0, 240)
}

/**
 * 调用华为 Connect JSON API：统一附加 Bearer 令牌、20 秒超时、禁止重定向，并兼容校验 `ret.code` 与 `rtnCode` 两种业务返回码格式。
 */
async function requestApi(fetchImpl, token, label, path, query, body, { method, extraHeaders } = {}) {
  const target = new URL(path, API_ORIGIN)
  if (query && Object.keys(query).length > 0) {
    target.search = new URLSearchParams(query)
  }
  const resolvedMethod = method ?? (body === undefined ? 'GET' : 'POST')
  const headers = {
    authorization: `Bearer ${token}`,
    'content-type': 'application/json',
    ...(extraHeaders ?? {}),
  }
  let response
  try {
    response = await fetchImpl(target, {
      method: resolvedMethod,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
      redirect: 'error',
      signal: AbortSignal.timeout(API_TIMEOUT_MS),
    })
  } catch {
    throw new UploadError(`${label} could not connect or timed out.`, true)
  }
  if (!response.ok) {
    const errText = await response.text().catch(() => '')
    const detail = safeMessage(errText)
    const diagHeaders = []
    for (const [k, v] of response.headers.entries()) {
      const lower = k.toLowerCase()
      if (
        lower.startsWith('x-') ||
        lower === 'www-authenticate' ||
        lower === 'content-type' ||
        lower === 'retcode' ||
        lower === 'errcode'
      ) {
        if (!lower.includes('token') && !lower.includes('auth-key') && !lower.includes('secret')) {
          diagHeaders.push(`${k}=${safeMessage(v)}`)
        }
      }
    }
    const statusReason = safeMessage(response.statusText)
    const headerNote = diagHeaders.length > 0 ? ` [${diagHeaders.join('; ')}]` : ''
    throw new UploadError(
      `${label} failed with HTTP ${response.status}${statusReason ? ` ${statusReason}` : ''}${detail ? `: ${detail}` : ''}${headerNote}.`,
      response.status === 408 || response.status === 429 || response.status >= 500,
    )
  }
  let result
  try {
    result = await response.json()
  } catch {
    throw new UploadError(`${label} did not return a valid JSON response.`)
  }
  if (result?.ret !== undefined) {
    const code = result?.ret?.code
    if (code !== 0 && code !== '0') {
      const detail = safeMessage(result?.ret?.msg)
      throw new UploadError(
        `${label} failed with Huawei response code ${safeCode(code)}${detail ? ` (${detail})` : ''}.`,
      )
    }
  } else if (result?.rtnCode !== undefined) {
    const code = result.rtnCode
    if (code !== 0 && code !== '0') {
      const detail = safeMessage(result?.rtnMsg ?? result?.rtnDesc)
      throw new UploadError(
        `${label} failed with Huawei response code ${safeCode(code)}${detail ? ` (${detail})` : ''}.`,
      )
    }
  }
  return result
}

/** 对标记为 `retryable === true` 的临时故障按 `1s -> 3s` 退避最多执行 3 次尝试。 */
async function retryTemporary(operation, pause) {
  for (const wait of [1000, 3000]) {
    try {
      return await operation()
    } catch (error) {
      if (!(error instanceof UploadError) || !error.retryable) {
        throw error
      }
      await pause(wait)
    }
  }
  return operation()
}

/** 校验 `.app` 文件名与体积边界（`1 B ~ 4 GiB`），使用 `openAsBlob` 流式计算十六进制 SHA-256 摘要。 */
async function readPackage(appPath) {
  const fileName = basename(appPath)
  if (!/\.app$/i.test(fileName) || fileName.length > 255) {
    throw new UploadError('Pass a signed HarmonyOS .app file with a filename of at most 255 characters.')
  }
  try {
    // openAsBlob streams the file without keeping the package in memory and detects file changes.
    const blob = await openAsBlob(appPath, { type: 'application/octet-stream' })
    if (blob.size < 1 || blob.size > MAX_PACKAGE_BYTES) {
      throw new UploadError('The .app file must be nonempty and at most 4 GiB.')
    }
    const hash = createHash('sha256')
    for await (const chunk of blob.stream()) {
      hash.update(chunk)
    }
    return { blob, fileName, sha256: hash.digest('hex') }
  } catch (error) {
    if (error instanceof UploadError) {
      throw error
    }
    throw new UploadError('The .app file could not be read or changed while calculating its checksum.')
  }
}

/** 校验华为返回的 OBS 预签名 `PUT` 地址与必填 AWS S3 兼容签名头，防止凭据被诱导发往非 HTTPS 或异常端点。 */
function storageRequest(urlInfo, blob) {
  if (urlInfo?.method !== 'PUT' || typeof urlInfo.objectId !== 'string' || !urlInfo.objectId) {
    throw new UploadError('Huawei did not return a valid storage PUT method and object ID.')
  }
  let target
  let headers
  try {
    target = new URL(urlInfo.url)
    headers = new Headers(urlInfo.headers)
  } catch {
    throw new UploadError('Huawei returned an invalid storage URL or signed headers.')
  }
  if (target.protocol !== 'https:' || target.username || target.password || target.hash) {
    throw new UploadError('Huawei returned an unexpected storage URL.')
  }
  const requiredHeaders = ['authorization', 'x-amz-content-sha256', 'x-amz-date', 'host', 'user-agent', 'content-type']
  if (requiredHeaders.some((name) => !headers.get(name)) || headers.get('content-type') !== blob.type) {
    throw new UploadError('Huawei did not return the expected signed headers for a binary upload.')
  }
  const contentLength = String(blob.size)
  if (headers.has('content-length') && headers.get('content-length') !== contentLength) {
    throw new UploadError('Huawei returned a storage content length that differs from the package size.')
  }
  headers.set('content-length', contentLength)
  return { target, options: { method: 'PUT', headers, body: blob } }
}

/**
 * 使用 `node:https` 流式上传 `.app` 二进制流并完整保留预签名 `Host` 头（240 秒超时）。
 * 若 OBS 服务端提前返回 HTTP 403/4xx 并主动断连触发写流 `EPIPE` / `ECONNRESET`，优先捕获并返回早期 HTTP 状态码，避免将权限拒绝误判为网络超时重传大包；
 * 提前收到非 200 响应时立即销毁请求释放连接，收到 200 时仍完整等待响应结束并观察后续错误，所有未等待的 Promise 拒绝均已标记处理。
 */
export async function transferStorageFile(target, { method, headers, body }, requestImpl = httpsRequest) {
  // Fetch replaces the Host header. The HTTPS client preserves Huawei's signed headers.
  const request = requestImpl(target, {
    method,
    headers: Object.fromEntries(headers),
    signal: AbortSignal.timeout(UPLOAD_TIMEOUT_MS),
  })
  let responseStatus = null
  let responseError = null
  let responseSettled = false
  let settleResponse
  const receivedStatus = new Promise((resolve, reject) => {
    const settle = (callback) => (value) => {
      if (responseSettled) return
      responseSettled = true
      callback(value)
    }
    settleResponse = { resolve: settle(resolve), reject: settle(reject) }
    request.once('response', (response) => {
      responseStatus = response.statusCode ?? null
      response.once('error', (err) => {
        responseError = err
        if (responseStatus !== null && responseStatus !== 200) settleResponse.resolve(responseStatus)
        else settleResponse.reject(err)
        request.destroy?.()
      })
      response.once('end', () => settleResponse.resolve(responseStatus))
      response.resume()
    })
  })
  // 提前返回非 200 状态时不会再 await 此 Promise；先标记拒绝已观察，避免 Node 24 报未捕获拒绝并崩溃。
  receivedStatus.catch(() => {})
  let writeError = null
  request.on('error', (err) => {
    writeError ??= err
    if (responseStatus === null) return
    if (responseStatus === 200) settleResponse.reject(err)
    else settleResponse.resolve(responseStatus)
  })
  try {
    for await (const chunk of body.stream()) {
      if (writeError || responseError || responseStatus !== null) break
      if (!request.write(chunk)) {
        await new Promise((resolve) => {
          const done = () => {
            request.off?.('drain', done)
            request.off?.('error', done)
            request.off?.('response', done)
            request.off?.('close', done)
            resolve()
          }
          request.once('drain', done)
          request.once('error', done)
          request.once('response', done)
          request.once('close', done)
          if (writeError || responseError || responseStatus !== null) done()
        })
      }
    }
    if (!writeError && !responseError && responseStatus === null) {
      request.end()
    }
  } catch (err) {
    writeError = writeError ?? err
  }
  if (responseStatus !== null) {
    if (responseStatus !== 200) {
      // 提前拒绝（如 403）时必须停止上传并销毁请求，防止半开连接悬挂在事件循环。
      request.destroy?.()
      return responseStatus
    }
    // 提前 200 不能绕过 receivedStatus：仍须等待响应完整结束并观察其后可能的错误。
    try {
      return await receivedStatus
    } finally {
      request.destroy?.()
    }
  }
  if (writeError) {
    const code = writeError?.code
    if (code === 'EPIPE' || code === 'ECONNRESET' || code === 'ERR_STREAM_WRITE_AFTER_END' || code === 'ERR_STREAM_PREMATURE_CLOSE') {
      const earlyStatus = await Promise.race([
        receivedStatus.catch(() => null),
        delay(250, null),
      ])
      request.destroy?.()
      if (typeof earlyStatus === 'number') return earlyStatus
    } else {
      request.destroy?.()
    }
    throw writeError
  }
  request.once('error', (err) => settleResponse.reject(err))
  try {
    return await receivedStatus
  } catch (error) {
    request.destroy?.()
    throw error
  }
}

/**
 * 执行测试包上传主事务：获取 OBS 预签名 URL -> 流式 PUT 上传 -> 注册测试区包版本 -> 轮询最多 60 次等待包解析通过。
 *
 * @param {string} appPath 本地已签名 `.app` 文件路径
 * @returns {Promise<string>} 解析通过后的华为测试包 ID (`packageId`)
 */
export async function uploadTestPackage(appPath, {
  env = process.env,
  fetchImpl = fetch,
  storageUpload = transferStorageFile,
  pause = delay,
  progress = console.log,
} = {}) {
  const appId = env.HUAWEI_APP_ID?.trim()
  if (!/^\d{1,32}$/.test(appId ?? '')) {
    throw new UploadError('Set HUAWEI_APP_ID to the numeric App ID from HarmonyOS Developer Center.')
  }
  const chineseMainlandFlag = env.HUAWEI_CHINESE_MAINLAND_FLAG?.trim() || '1'
  if (chineseMainlandFlag !== '0' && chineseMainlandFlag !== '1') {
    throw new UploadError('HUAWEI_CHINESE_MAINLAND_FLAG must be 0 or 1.')
  }
  const token = createServiceToken(env.HUAWEI_SERVICE_ACCOUNT_JSON)
  const { blob, fileName, sha256 } = await readPackage(appPath)

  const objectId = await retryTemporary(async () => {
    // Get a fresh signature on each attempt, since the upload URL only lasts about five minutes.
    const { urlInfo } = await requestApi(
      fetchImpl, token, 'Getting a storage URL', '/api/publish/v2/upload-url/for-obs',
      { appId, fileName, sha256, contentLength: String(blob.size), chineseMainlandFlag },
    )
    const { target, options } = storageRequest(urlInfo, blob)
    let status
    try {
      status = await storageUpload(target, options)
    } catch (error) {
      if (error instanceof UploadError) throw error
      throw new UploadError('Uploading the .app file could not connect or timed out.', true)
    }
    if (status !== 200) {
      throw httpError('Uploading the .app file', status)
    }
    return urlInfo.objectId
  }, pause)

  let registration
  try {
    // Mode 1 is the testing area. Registration is kept separate from submitting a test or release.
    // This POST is not retried because a timeout may occur after Huawei has registered the package.
    registration = await requestApi(
      fetchImpl, token, 'Registering the test package', '/api/publish/v2/test/version/pkg', { appId },
      { distributeMode: 1, file: { fileName, objectId } },
    )
  } catch (error) {
    if (error instanceof UploadError) {
      throw new UploadError(`${error.message} Check Huawei's testing package inventory before retrying.`)
    }
    throw error
  }
  const packageId = registration.pkgVersion?.[0]
  if (!Array.isArray(registration.pkgVersion) || typeof packageId !== 'string' || safeCode(packageId) !== packageId) {
    throw new UploadError('Huawei did not return a test package ID. Check the testing package inventory before retrying.')
  }
  progress(`Huawei test package ${packageId} is registered. Waiting for package analysis.`)

  for (let attempt = 0; attempt < MAX_POLLS; attempt++) {
    const { pkgStateList } = await retryTemporary(() => requestApi(
      fetchImpl, token, 'Checking test package analysis', '/api/publish/v3/package/compile/status',
      { appId, pkgIds: packageId },
    ), pause)
    if (!Array.isArray(pkgStateList)) {
      throw new UploadError(`Huawei did not return analysis status for test package ${packageId}.`)
    }
    const state = pkgStateList.find((entry) => entry?.pkgId === packageId)
    if (state?.successStatus === 0) {
      return packageId
    }
    if (state?.successStatus === 2) {
      const detail = state.errorCode ? ` (code ${safeCode(state.errorCode)})` : ''
      throw new UploadError(`Huawei could not analyze test package ${packageId}${detail}.`)
    }
    if (state && state.successStatus !== 1) {
      throw new UploadError(`Huawei returned an unknown analysis status for test package ${packageId}.`)
    }
    await pause(POLL_INTERVAL_MS)
  }
  throw new UploadError(`Test package ${packageId} is registered, but analysis is still pending. Check Huawei before rerunning.`)
}

function normalizeTestDesc(raw, fallback) {
  const clean = String(raw ?? '')
    .replace(/[\r\n\t]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
  const text = clean || fallback
  return Array.from(text).slice(0, MAX_TEST_DESC_LENGTH).join('')
}

async function listHuaweiTestGroups(fetchImpl, token, appId, groupType) {
  const result = await requestApi(
    fetchImpl,
    token,
    `Listing Huawei test groups (groupType=${groupType})`,
    '/api/app-test/v1/test-group/list',
    { groupType: String(groupType), current: '1', pageSize: '100' },
    undefined,
    { extraHeaders: { appId } },
  )
  return Array.isArray(result?.groups) ? result.groups : []
}

/** 解析目标华为测试用户组：未指定过滤名时优先使用外部组（无外部组时回退内部组）；指定过滤名时强制精确匹配全部请求组名（`matched.length === wanted.size`），禁止部分静默漏绑。 */
export async function resolveHuaweiTestGroups(fetchImpl, token, appId, requestedFilter) {
  const externalGroups = await listHuaweiTestGroups(fetchImpl, token, appId, 0)
  const requestedNames = requestedFilter
    ? requestedFilter
        .split(',')
        .map((name) => name.trim())
        .filter(Boolean)
    : []
  const wanted = new Set(requestedNames.map((name) => name.toLowerCase()))

  if (wanted.size === 0) {
    if (externalGroups.length > 0) {
      return externalGroups
    }
    const internalGroups = await listHuaweiTestGroups(fetchImpl, token, appId, 1).catch(() => [])
    return internalGroups
  }

  const internalGroups = await listHuaweiTestGroups(fetchImpl, token, appId, 1).catch(() => [])
  const seenIds = new Set()
  const allGroups = [...externalGroups, ...internalGroups].filter((g) => {
    const id = String(g?.groupId ?? '')
    if (!id || seenIds.has(id)) return false
    seenIds.add(id)
    return true
  })
  const matched = allGroups.filter((g) => wanted.has(String(g?.groupName ?? '').trim().toLowerCase()))
  const matchedNames = new Set(matched.map((g) => String(g?.groupName ?? '').trim().toLowerCase()))
  const missing = []
  const seenMissing = new Set()
  for (const name of requestedNames) {
    const lower = name.toLowerCase()
    if (!matchedNames.has(lower) && !seenMissing.has(lower)) {
      seenMissing.add(lower)
      missing.push(name)
    }
  }
  if (missing.length > 0 || matched.length !== wanted.size) {
    const available = allGroups.map((g) => g?.groupName).filter(Boolean).join(', ') || '(none)'
    const reason = missing.length > 0
      ? `Missing requested Huawei test group(s): ${missing.join(', ')}.`
      : `Ambiguous duplicate Huawei test group match for "${requestedFilter}".`
    throw new UploadError(`${reason} Available groups: ${available}.`)
  }
  return matched
}

/** 对已创建完成的华为邀请测试版本 (`versionId`) 直接发起提审请求。 */
export async function submitExistingInviteTestVersion({
  appId,
  versionId,
  token,
  fetchImpl = fetch,
  progress = console.log,
}) {
  await requestApi(
    fetchImpl,
    token,
    'Submitting Huawei invite-test version for review',
    '/api/publish/v2/test/app/version/submit',
    { appId },
    { versionId },
  )
  progress(`Submitted Huawei invite-test version ${versionId} for review.`)
  return { versionId }
}

/**
 * 创建鸿蒙邀请测试版本、绑定已解析的 `packageId` 与测试用户组（默认有效期 89 天）并提交审核。
 */
export async function submitInviteTestVersion({
  appId,
  packageId,
  token,
  testDesc,
  groupFilter = '',
  onshelfSelfDetect = 0,
  fetchImpl = fetch,
  progress = console.log,
}) {
  const groups = await resolveHuaweiTestGroups(fetchImpl, token, appId, groupFilter)
  if (groups.length === 0) {
    throw new UploadError('No Huawei test groups found. Create a test group in AppGallery Connect before auto-submitting.')
  }
  const groupNames = groups.map((g) => g.groupName || g.groupId).join(', ')
  progress(`Resolved Huawei test group(s): ${groupNames}`)

  const desc = normalizeTestDesc(testDesc, 'HarmonyOS 邀请测试版本')
  const created = await requestApi(
    fetchImpl,
    token,
    'Creating Huawei invite-test version',
    '/api/publish/v2/test/app/version',
    { appId },
    {
      releaseType: 6,
      testType: 3,
      testDesc: desc,
      onshelfSelfDetect: onshelfSelfDetect ? 1 : 0,
    },
  )
  const versionId = String(created?.versionId ?? created?.data?.versionId ?? '').trim()
  if (!versionId) {
    throw new UploadError('Huawei created the test version but did not return a versionId.')
  }
  progress(`Created Huawei invite-test version ${versionId} (onshelfSelfDetect=${onshelfSelfDetect ? 1 : 0}).`)

  const startTime = Date.now()
  const endTime = startTime + INVITE_TEST_DAYS * 24 * 60 * 60 * 1000
  await requestApi(
    fetchImpl,
    token,
    'Updating Huawei invite-test version',
    '/api/publish/v2/test/app/version',
    { appId },
    {
      versionId,
      pkgId: packageId,
      openTestInfo: {
        startTime,
        endTime,
        testDesc: desc,
        testTaskInfo: {
          groupInfos: groups.map((g) => ({
            groupId: g.groupId,
            groupName: g.groupName,
            bind: 1,
          })),
          displayArea: '1',
          needShareLink: 1,
          needNotify: 1,
        },
      },
    },
    { method: 'PUT' },
  )
  progress(`Bound package ${packageId} and group(s) [${groupNames}] to test version ${versionId}.`)

  await requestApi(
    fetchImpl,
    token,
    'Submitting Huawei invite-test version for review',
    '/api/publish/v2/test/app/version/submit',
    { appId },
    { versionId },
  )
  progress(`Submitted Huawei invite-test version ${versionId} for review.`)
  return { versionId, groupNames, desc, onshelfSelfDetect: onshelfSelfDetect ? 1 : 0 }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const existingVersionId = process.env.HUAWEI_SUBMIT_VERSION_ID?.trim()
    if (existingVersionId) {
      const appId = process.env.HUAWEI_APP_ID?.trim()
      if (!/^\d{1,32}$/.test(appId ?? '')) {
        throw new UploadError('Set HUAWEI_APP_ID to the numeric App ID from HarmonyOS Developer Center.')
      }
      const token = createServiceToken(process.env.HUAWEI_SERVICE_ACCOUNT_JSON)
      await submitExistingInviteTestVersion({ appId, versionId: existingVersionId, token })
      if (process.env.GITHUB_STEP_SUMMARY) {
        const { appendFileSync } = await import('node:fs')
        appendFileSync(
          process.env.GITHUB_STEP_SUMMARY,
          [
            '### Huawei testing area',
            '',
            `- Invite-test versionId: \`${existingVersionId}\``,
            '- Status: submitted for Huawei invite-test review',
            '',
          ].join('\n'),
        )
      }
    } else {
      if (process.argv.length !== 3) {
        throw new UploadError('Usage: node .github/scripts/upload-huawei-test-package.mjs <signed.app>')
      }
      const packageId = await uploadTestPackage(process.argv[2])
      console.log(`Huawei test package ${packageId} passed analysis and is ready in the testing package inventory.`)
      if (process.env.HUAWEI_SUBMIT_INVITE_TEST === 'true') {
        const appId = process.env.HUAWEI_APP_ID?.trim()
        const token = createServiceToken(process.env.HUAWEI_SERVICE_ACCOUNT_JSON)
        const selfDetect = process.env.HUAWEI_ONSHELF_SELF_DETECT === '1' || process.env.HUAWEI_ONSHELF_SELF_DETECT === 'true' ? 1 : 0
        const submitted = await submitInviteTestVersion({
          appId,
          packageId,
          token,
          testDesc: process.env.HUAWEI_TEST_DESC || '',
          groupFilter: process.env.HUAWEI_TEST_GROUP || '',
          onshelfSelfDetect: selfDetect,
        })
        if (process.env.GITHUB_STEP_SUMMARY) {
          const { appendFileSync } = await import('node:fs')
          appendFileSync(
            process.env.GITHUB_STEP_SUMMARY,
            [
              `- Invite-test versionId: \`${submitted.versionId}\``,
              `- Package ID: \`${packageId}\``,
              `- Test group(s): \`${submitted.groupNames}\``,
              `- On-shelf self-detect: \`${submitted.onshelfSelfDetect}\``,
              `- Status: submitted for Huawei invite-test review`,
              '',
            ].join('\n'),
          )
        }
      }
    }
  } catch (error) {
    // Only print messages built locally from known fields.
    console.error(error instanceof UploadError ? error.message : 'Huawei test package upload failed.')
    process.exitCode = 1
  }
}
