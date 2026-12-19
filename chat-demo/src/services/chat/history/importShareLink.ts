/**
 * @fileoverview DeepSeek 分享链接与远程导出压缩包统一导入服务。
 *
 * 模块职责：
 * - 从用户粘贴的混合分享文案、完整 URL、裸分享 ID 或短链重定向目标中提取 DeepSeek 分享 ID 或远程下载链接；
 * - 拉取单条分享对话 JSON 并重建为本地消息树会话，或下载官方导出的远程 ZIP 压缩包并走增量归档合并流程。
 *
 * 调用链与依赖：
 * - 上游：迁移弹窗与设置页链接导入入口（UI 层）；
 * - 下游：`../../nativeBridge.js`（原生端免跨域请求与大文件下载）、`./shareSession.js`（分享消息转本地 `Session`）、`../store.js`（`importSingleSession`）、`../backup.js`（`importHistory`）。
 *
 * 核心约束：
 * - Web 端直接调用 `fetch` 受浏览器 CORS 策略约束，失败时向用户抛出引导手动下载导入的明确提示；
 * - 原生端（Android/iOS）通过 `DeepSeekMigration` 插件绕过 WebView CORS，并在跟随重定向后二次识别分享链接；
 * - 非 ZIP 响应仅在体积不超过 512 KiB 时尝试按 HTML/文本嗅探内嵌分享 ID，防止大体积未知响应耗尽内存。
 */
import { Capacitor } from '@capacitor/core'
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../../nativeBridge.js'
import { importHistory } from '../backup.js'
import { importSingleSession } from '../store.js'
import { buildSessionFromShare, type ShareMessage } from './shareSession.js'
import type { Session } from '../types.js'

/** DeepSeek 官方分享内容接口（`/api/v0/share/content`）响应载荷结构。 */
type ShareApiResponse = {
  code?: number
  msg?: string
  data?: {
    biz_code?: number
    biz_msg?: string
    biz_data?: {
      title?: string | null
      messages?: ShareMessage[]
    } | null
  } | null
}

const SHARE_URL_PATTERN =
  /(?:https?:\/\/|(?<![A-Za-z0-9._:/@-]))(?:[a-z0-9-]+\.)*deepseek\.com\/(?:a\/chat\/s|share)\/([A-Za-z0-9_-]{4,64})/i
const BARE_SHARE_ID_PATTERN = /^[A-Za-z0-9_-]{8,64}$/
const HTTP_URL_PATTERN = /https?:\/\/[^\s<>"'`）)】》]+/i

/** 从用户输入（完整分享文案、URL 或纯 ID）中提取 DeepSeek 分享 ID */
export const extractDeepSeekShareId = (input: string): string | null => {
  const trimmed = input.trim()
  if (!trimmed) {
    return null
  }
  const urlMatch = SHARE_URL_PATTERN.exec(trimmed)
  if (urlMatch?.[1]) {
    return urlMatch[1]
  }
  if (BARE_SHARE_ID_PATTERN.test(trimmed)) {
    return trimmed
  }
  return null
}

/** 从用户输入中提取任意 http(s) 链接（支持华为云 OBS 导出 ZIP 链接、短链/重定向链接等） */
export const extractHttpUrl = (input: string): string | null => {
  const match = HTTP_URL_PATTERN.exec(input.trim())
  if (!match?.[0]) {
    return null
  }
  return match[0].replace(/[.,;:!?。，；：！？]+$/, '')
}

/** 检测前 4 字节是否为标准 ZIP 文件头签名（`PK\x03\x04` 本地头或 `PK\x05\x06` 空归档尾）。 */
const isZipHeader = (bytes: Uint8Array): boolean =>
  bytes.length >= 4 &&
  bytes[0] === 0x50 &&
  bytes[1] === 0x4b &&
  (bytes[2] === 0x03 || bytes[2] === 0x05)

/** 拉取指定 `shareId` 的分享接口 JSON；原生端走插件请求以规避 CORS，Web 端走浏览器 `fetch`。 */
const fetchShareJson = async (shareId: string): Promise<ShareApiResponse> => {
  let status = 0
  let body = ''
  if (isNativeAndroid() || isNativeIos()) {
    const res = await DeepSeekMigration.fetchShareContent({ shareId })
    status = res.status
    body = res.body
  } else {
    const res = await fetch(
      `https://chat.deepseek.com/api/v0/share/content?share_id=${encodeURIComponent(shareId)}`,
      { headers: { Accept: 'application/json' } }
    )
    status = res.status
    body = await res.text()
  }
  if (status < 200 || status >= 300) {
    throw new Error(`HTTP ${status || 'network'}`)
  }
  return JSON.parse(body) as ShareApiResponse
}

/** 根据分享 ID 拉取远端载荷、校验业务状态码并转换写入本地会话列表。 */
const importByShareId = async (shareId: string): Promise<Session> => {
  const payload = await fetchShareJson(shareId)
  if (payload.code !== 0 || payload.data?.biz_code !== 0) {
    throw new Error(payload.data?.biz_msg || payload.msg || '分享链接已失效或无法访问')
  }
  const biz = payload.data?.biz_data
  if (!biz || !Array.isArray(biz.messages) || biz.messages.length === 0) {
    throw new Error('该分享链接中没有可导入的对话内容')
  }
  const session = buildSessionFromShare(biz.title, biz.messages)
  if (session.messages.length === 0) {
    throw new Error('该分享链接中没有可导入的对话内容')
  }
  await importSingleSession(session)
  return session
}

/** 通过 DeepSeek 分享链接拉取对话并导入为本地新会话，返回导入后的会话对象 */
export const importFromShareLink = async (input: string): Promise<Session> => {
  const shareId = extractDeepSeekShareId(input)
  if (!shareId) {
    throw new Error('未识别到有效的 DeepSeek 分享链接（格式如 https://chat.deepseek.com/share/...）')
  }
  return importByShareId(shareId)
}

/** `importFromLink` 统一导入结果：单条分享对话或批量归档导入条数。 */
export type ImportFromLinkResult =
  | { kind: 'share'; session: Session }
  | { kind: 'archive'; count: number }

/**
 * 统一链接导入入口：
 * 1. DeepSeek 分享链接（含各类子域名与分享文案）→ 直接拉取单条对话导入；
 * 2. DeepSeek 官方数据导出 ZIP 下载链接（如华为云 OBS 签名链接）或任意重定向短链 →
 *    自动追踪重定向并下载，若是分享页则按分享导入，若是 ZIP 压缩包则直接增量导入全部对话。
 */
export const importFromLink = async (
  input: string,
  onStage?: (stage: string) => void
): Promise<ImportFromLinkResult> => {
  const directShareId = extractDeepSeekShareId(input)
  if (directShareId) {
    onStage?.('正在拉取分享对话…')
    const session = await importByShareId(directShareId)
    return { kind: 'share', session }
  }

  const remoteUrl = extractHttpUrl(input)
  if (!remoteUrl) {
    throw new Error('未识别到有效链接（支持 DeepSeek 分享链接或官方数据导出 ZIP 下载链接）')
  }

  onStage?.('正在下载链接内容…')
  let blob: Blob
  let fileName = 'deepseek_export.zip'

  if (isNativeAndroid() || isNativeIos()) {
    const res = await DeepSeekMigration.downloadRemoteFile({ url: remoteUrl })
    try {
      const redirectedShareId = extractDeepSeekShareId(res.finalUrl)
      if (redirectedShareId) {
        onStage?.('正在拉取分享对话…')
        const session = await importByShareId(redirectedShareId)
        return { kind: 'share', session }
      }
      if (res.status === 403 || res.status === 404 || res.status === 410) {
        throw new Error('导出链接已失效或无权访问（DeepSeek 导出链接有时效限制，请重新导出后再试）')
      }
      if (res.status < 200 || res.status >= 300) {
        throw new Error(`链接下载失败（HTTP ${res.status || '网络错误'}）`)
      }
      fileName = res.fileName || fileName
      const localRes = await fetch(Capacitor.convertFileSrc(res.filePath))
      if (!localRes.ok) {
        throw new Error(`读取下载文件失败（HTTP ${localRes.status}）`)
      }
      blob = await localRes.blob()
    } finally {
      if (res.filePath) {
        void DeepSeekMigration.cleanupRemoteFile?.({ filePath: res.filePath }).catch(() => {})
      }
    }
  } else {
    let res: Response
    try {
      res = await fetch(remoteUrl)
    } catch {
      throw new Error(
        '浏览器受跨域限制无法直接拉取该链接，请先在浏览器打开链接下载 ZIP 文件后，点下方「导入对话记录」导入'
      )
    }
    const redirectedShareId = extractDeepSeekShareId(res.url)
    if (redirectedShareId) {
      onStage?.('正在拉取分享对话…')
      const session = await importByShareId(redirectedShareId)
      return { kind: 'share', session }
    }
    if (res.status === 403 || res.status === 404 || res.status === 410) {
      throw new Error('导出链接已失效或无权访问（DeepSeek 导出链接有时效限制，请重新导出后再试）')
    }
    if (!res.ok) {
      throw new Error(`链接下载失败（HTTP ${res.status}）`)
    }
    blob = await res.blob()
  }

  const head = new Uint8Array(await blob.slice(0, 4).arrayBuffer())
  if (isZipHeader(head)) {
    onStage?.('正在导入对话记录…')
    const count = await importHistory(new File([blob], fileName, { type: 'application/zip' }))
    return { kind: 'archive', count }
  }

  if (blob.size > 0 && blob.size <= 512 * 1024) {
    const embeddedShareId = extractDeepSeekShareId(await blob.text())
    if (embeddedShareId) {
      onStage?.('正在拉取分享对话…')
      const session = await importByShareId(embeddedShareId)
      return { kind: 'share', session }
    }
  }

  throw new Error('该链接返回的内容不是有效的 DeepSeek 导出压缩包（ZIP）或分享对话')
}
