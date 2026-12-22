/**
 * 模块职责：聊天附件全生命周期预处理与并发上传队列管理，涵盖扩展名白名单与分渠道体积校验、魔数图片格式嗅探与超长图 Canvas 等比缩放转码、限流上传队列、OpenAI 无 Files API 端点平滑内联降级及敏感信息脱敏错误描述。
 * 调用链与依赖：上游被 `App.tsx`（配额通知订阅）、`chat/drafts.ts`、`chat/attachmentDelivery.ts` 与附件卡片 UI 调用；下游调用 `api/client.ts`（`uploadFile`）、`api/openaiFiles.ts`、`api/errors.ts`、`api/providerSession.ts` 与 `uploadExts.ts`。
 * 核心约束：
 * - 全局并发上传上限 `MAX_CONCURRENT = 3`，单批附件数上限 `MAX_COUNT = 50`；RankAI 策略下文档上限 50 MiB、处理后图片上限 20 MiB，常规策略下版面文档/原图上限 64 MiB、`user_data` 文件上限 32 MiB；
 * - 图片上传前通过前 16 字节文件头魔数嗅探真实格式（JPEG/PNG/GIF/WebP）：非标准格式（BMP/HEIC/AVIF 等）或任一边 `> 4096px` 的超长图自动经 Canvas 缩放并编码为 0.92 质量 JPEG，合规原图零损直传；
 * - 上传任务全程绑定 `uploadScope` 与 `watchActiveProvider`，队列等待或上传途中发生账号/渠道切换立即中止并拒绝提交；
 * - `sanitizeUploadDetail` 在拼接服务端错误详情前自动掩码 `sk-***` 与 `Bearer ***` 令牌并截断至 200 字符，严防报错弹窗泄漏密钥。
 */
import { create } from 'zustand'
import type { LinkedMessage, TranslationMessage } from '../i18n/index.js'
import { ApiError, uploadFile } from './api/client.js'
import { classifyApiError, getUploadErrorInfo, isRetryableApiError } from './api/errors.js'
import {
  canInlineTextFile,
  getActiveFileProviderScope,
  getActiveOpenAIBaseUrl,
  isOpenAIFilesEndpointUnsupportedError,
  normalizePlainTextForUpload,
  setOpenAIFileCapability,
} from './api/openaiFiles.js'
import type { FilePurpose, FileObject } from './api/types.js'
import { recordAppLog } from './errorLog.js'
import { isUsingDeepSeekAccount, isUsingRankAIFree, useSettings } from './settings.js'
import { watchActiveProvider } from './api/providerSession.js'
import { ACCEPT_FILE_EXTS, GEMINI_MEDIA_EXTS } from './uploadExts.js'

/** 允许上传的扩展名，按扩展名白名单过滤，清单见 uploadExts.ts */
export const ACCEPTED_EXTS = ACCEPT_FILE_EXTS
/** 选择文件对话框的过滤条件 */
export const ACCEPT = ACCEPTED_EXTS.map((ext) => `.${ext}`).join(',')
const GEMINI_ACCEPT = ACCEPT + ',' + GEMINI_MEDIA_EXTS.map((ext) => '.' + ext).join(',')
const useGeminiMedia = (state: ReturnType<typeof useSettings.getState>) =>
  state.authMode === 'api-key' && state.apiProtocol === 'gemini'
/** 根据当前生效协议动态生成 `<input type="file" accept="...">` 过滤串（Gemini 模式额外开放音视频媒体扩展名）。 */
export const attachmentAccept = (state: ReturnType<typeof useSettings.getState>) =>
  useGeminiMedia(state) ? GEMINI_ACCEPT : ACCEPT
/** 单文件大小上限与 Files API 一致 */
export const MAX_SIZE_MB = 64
/** 按 user_data 上传的文件（纯文本、代码、表格、电子书）原文件上限更小 */
export const MAX_USER_DATA_SIZE_MB = 32
export const MAX_COUNT = 50
/** 同时上传的文件数 */
const MAX_CONCURRENT = 3

/** 文件扩展名（小写，不含点）；没有扩展名时为空 */
export const getFileExt = (name: string) => {
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : ''
}

/** 校验文件名扩展名是否在当前渠道允许上传的白名单内。 */
export const isAcceptedExt = (name: string) => {
  const ext = getFileExt(name)
  return ACCEPTED_EXTS.includes(ext) || (useGeminiMedia(useSettings.getState()) && GEMINI_MEDIA_EXTS.includes(ext))
}

/** 需要服务端做版面解析的文档；其余非图片文件（纯文本、代码、表格、电子书）无需解析 */
const LAYOUT_RECOGNITION_EXTS = new Set(['pdf', 'doc', 'docx', 'ppt', 'pptx'])

/** 上传时的 purpose：图片不传，PDF 与 Word、PPT 做版面解析，其余按 user_data 上传 */
export const getUploadPurpose = (name: string, isImage: boolean): FilePurpose | null => {
  if (isImage) {
    return null
  }
  return LAYOUT_RECOGNITION_EXTS.has(getFileExt(name)) ? 'rich_layout_recognition' : 'user_data'
}

/** RankAI 渠道非图片文档单文件体积上限（50 MiB）。 */
export const RANKAI_DOCUMENT_MIB = 50
/** RankAI 渠道图片经缩放转码后实际投递体积上限（20 MiB）。 */
export const RANKAI_IMAGE_MIB = 20

/** 判断当前生效渠道是否适用 RankAI 专属文件体积策略（RankAI 免费额度或直连 `api.rankai.rankchord.com`）。 */
export const usesRankAIFilePolicy = (): boolean => {
  if (isUsingRankAIFree()) {
    return true
  }
  if (isUsingDeepSeekAccount() || useSettings.getState().apiProtocol !== 'openai') {
    return false
  }
  try {
    const url = new URL(getActiveOpenAIBaseUrl())
    return url.origin === 'https://api.rankai.rankchord.com' && !url.username && !url.password
  } catch {
    return false
  }
}

/** 计算指定文件在选取阶段（source）的单文件体积上限（单位 MiB）。 */
export const fileLimitMiB = (name: string, image: boolean): number => {
  if (!image && usesRankAIFilePolicy()) {
    return RANKAI_DOCUMENT_MIB
  }
  return getUploadPurpose(name, image) === 'user_data' ? MAX_USER_DATA_SIZE_MB : MAX_SIZE_MB
}

/** 校验文件在原件选取阶段（`source`）或转码后实际上传阶段（`upload`）是否超出渠道体积上限。 */
export const fileSizeError = (
  name: string,
  image: boolean,
  bytes: number,
  stage: 'source' | 'upload' = 'source'
): TranslationMessage | null => {
  // 先允许选取可缩放的原图，再按实际投递给 RankAI 的文件字节数校验。
  const limit = image && stage === 'upload' && usesRankAIFilePolicy()
    ? RANKAI_IMAGE_MIB
    : fileLimitMiB(name, image)
  return bytes > limit * 1024 * 1024 ? { key: 'uploadMaxMBSize', params: { size: limit } } : null
}

/** 将 Files API 返回的 `expires_at`（秒级/毫秒级时间戳或 ISO 字符串）统一解析为毫秒级 UTC 时间戳。 */
export const fileExpiry = (raw: FileObject['expires_at']): number | undefined => {
  if (raw === null || raw === undefined || raw === '') {
    return undefined
  }
  const value = typeof raw === 'number' ? raw : Number(raw)
  const ms = Number.isFinite(value)
    ? value < 1e12 ? value * 1000 : value
    : typeof raw === 'string' ? Date.parse(raw) : NaN
  return Number.isFinite(ms) && ms > 0 ? ms : undefined
}

/** 添加前校验：格式 → 大小 → 数量，任一不满足即整批不添加 */
export const validateFiles = (files: File[], currentCount: number): TranslationMessage | null => {
  if (files.some((file) => !isAcceptedExt(file.name))) {
    return { key: 'uploadUnsupportedFormat' }
  }
  for (const file of files) {
    const error = fileSizeError(file.name, isImage(resolveMimeType(file)), file.size)
    if (error) {
      return error
    }
  }
  if (currentCount + files.length > MAX_COUNT) {
    return { key: 'uploadMaxFiles', params: { count: MAX_COUNT } }
  }
  return null
}

/**
 * 上传失败在附件上显示的文案：与设计稿状态对应的用具体原因，其余统一「上传失败」。
 * 服务端原文多为英文且较长，不直接展示。
 */
export const describeUploadError = (error: unknown): TranslationMessage => {
  if (error instanceof ApiError && error.localMessage) {
    return error.localMessage
  }
  if (classifyApiError(error) === 'serverBusy') {
    return { key: 'uploadServerBusy' }
  }
  if (getUploadErrorInfo(error)?.code === 'parseFailed') {
    return { key: 'uploadParseFailed' }
  }
  return { key: 'uploadFileStatusFailed' }
}

const sanitizeUploadDetail = (raw: string): string =>
  raw
    .replace(/sk-[a-zA-Z0-9_-]{8,}/g, 'sk-***')
    .replace(/Bearer\s+[a-zA-Z0-9._-]{8,}/gi, 'Bearer ***')
    .replace(/[\r\n\t]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 200)

/**
 * 回复提示与草稿 toast 使用的详细上传错误文案：
 * 保留配额上限、401/402/413/429/5xx、网络异常以及其他 HTTP 状态码与服务端精简原文，不再全部折叠为「上传失败」。
 */
export const describeUploadFailure = (error: unknown): TranslationMessage => {
  if (error instanceof ApiError && error.localMessage) {
    return error.localMessage
  }
  const info = getUploadErrorInfo(error)
  if (info?.code === 'fileCountLimit') {
    return { key: 'uploadFileCountLimitReply', params: { limit: info.limit ?? '' } }
  }
  if (info?.code === 'storageLimit') {
    return { key: 'uploadStorageLimitReply', params: { limit: info.limit ?? '' } }
  }
  if (info?.code === 'parseFailed') {
    return { key: 'uploadParseFailedDetail' }
  }
  const condition = classifyApiError(error)
  if (condition === 'unauthorized') {
    return { key: 'replyInvalidApiKey' }
  }
  if (condition === 'insufficientBalance') {
    return { key: 'replyInsufficientBalance' }
  }
  if (condition === 'tooLarge') {
    return { key: 'uploadTooLargeDetail' }
  }
  if (condition === 'rateLimited') {
    return { key: 'uploadRateLimitedDetail' }
  }
  if (condition === 'serverBusy') {
    const status = error instanceof ApiError && error.status ? String(error.status) : '500'
    return { key: 'uploadServerBusyDetail', params: { status } }
  }
  if (condition === 'network') {
    return { key: 'uploadNetworkErrorDetail' }
  }
  if (error instanceof ApiError && error.status !== undefined) {
    const detail = sanitizeUploadDetail(error.message)
    return detail
      ? { key: 'uploadFailedWithStatus', params: { status: String(error.status), detail } }
      : { key: 'uploadFailedWithStatusOnly', params: { status: String(error.status) } }
  }
  if (error instanceof Error) {
    const detail = sanitizeUploadDetail(error.message)
    if (detail) {
      return { key: 'uploadFailedWithDetail', params: { detail } }
    }
  }
  return { key: 'uploadFileStatusFailed' }
}

type NoticeListener = (notice: LinkedMessage) => void
const noticeListeners = new Set<NoticeListener>()

/** 订阅需要额外提示的上传失败（配额达到上限），由界面层转成 toast */
export const onUploadNotice = (listener: NoticeListener) => {
  noticeListeners.add(listener)
  return () => {
    noticeListeners.delete(listener)
  }
}

/** 删除已上传文件的接口文档 */
const DELETE_FILE_DOCS_URL = 'https://api-docs.deepseek.com/api/delete-file'

/** 文件数或存储空间达到上限：附件上只放得下「上传失败」，原因另用 toast 说明并引导删除旧文件 */
export const describeUploadQuota = (error: unknown): LinkedMessage | undefined => {
  const info = getUploadErrorInfo(error)
  const link = { key: 'uploadDeleteFiles', href: DELETE_FILE_DOCS_URL } as const
  if (info?.code === 'fileCountLimit') {
    return { type: 'error', key: 'uploadFileCountLimit', params: { limit: info.limit ?? '' }, link }
  }
  if (info?.code === 'storageLimit') {
    return { type: 'error', key: 'uploadStorageLimit', params: { limit: info.limit ?? '' }, link }
  }
  return undefined
}

type Job = () => Promise<void>
const queue: Job[] = []
let running = 0

const next = () => {
  while (running < MAX_CONCURRENT) {
    const job = queue.shift()
    if (!job) {
      return
    }
    running++
    void job().finally(() => {
      running--
      next()
    })
  }
}

/** DeepSeek Messages API 原生稳定支持的图片格式 */
const API_SUPPORTED_IMAGE_TYPES = new Set(['image/jpeg', 'image/png', 'image/gif', 'image/webp'])

const sniffApiSupportedImageMime = async (blob: Blob): Promise<string | null> => {
  try {
    const bytes = new Uint8Array(await blob.slice(0, 16).arrayBuffer())
    if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
      return 'image/jpeg'
    }
    if (
      bytes.length >= 8 &&
      bytes[0] === 0x89 &&
      bytes[1] === 0x50 &&
      bytes[2] === 0x4e &&
      bytes[3] === 0x47 &&
      bytes[4] === 0x0d &&
      bytes[5] === 0x0a &&
      bytes[6] === 0x1a &&
      bytes[7] === 0x0a
    ) {
      return 'image/png'
    }
    const header = new TextDecoder('ascii').decode(bytes.subarray(0, 12))
    if (header.startsWith('GIF87a') || header.startsWith('GIF89a')) {
      return 'image/gif'
    }
    if (header.startsWith('RIFF') && header.slice(8, 12) === 'WEBP') {
      return 'image/webp'
    }
  } catch {
    // 忽略读取异常
  }
  return null
}

const replaceExtension = (name: string, ext: string) => {
  const dot = name.lastIndexOf('.')
  return dot > 0 ? `${name.slice(0, dot)}.${ext}` : `${name}.${ext}`
}

/** 服务端视觉模型单边最大像素上限 */
const MAX_IMAGE_DIMENSION = 4096

/**
 * 上传前规范化图片：
 * - BMP / AVIF / HEIC 等非标准格式经 Canvas 转为 JPEG；
 * - 任意宽或高超过 4096px 的长图（如手机长截图）等比缩放至 4096px 以内，避免服务端报 too large to process；
 * - 标准格式且尺寸合规的图片原样上传，无损保留。
 */
export const normalizeImageForUpload = async (file: Blob, name: string): Promise<File> => {
  const sniffed = await sniffApiSupportedImageMime(file)
  const formatSupported = Boolean(sniffed && API_SUPPORTED_IMAGE_TYPES.has(sniffed))
  const fallbackFile = () =>
    file instanceof File && (!sniffed || file.type === sniffed)
      ? file
      : new File([file], name, { type: sniffed || file.type })

  if (typeof document === 'undefined' || typeof URL === 'undefined') {
    return fallbackFile()
  }
  const objectUrl = URL.createObjectURL(file)
  try {
    const img = await new Promise<HTMLImageElement>((resolve, reject) => {
      const el = new Image()
      el.onload = () => resolve(el)
      el.onerror = () => reject(new Error('Image decode failed'))
      el.src = objectUrl
    })
    const width = img.naturalWidth || img.width
    const height = img.naturalHeight || img.height
    if (!width || !height) {
      return fallbackFile()
    }
    const needsResize = width > MAX_IMAGE_DIMENSION || height > MAX_IMAGE_DIMENSION
    if (formatSupported && !needsResize) {
      return fallbackFile()
    }
    const scale = needsResize ? MAX_IMAGE_DIMENSION / Math.max(width, height) : 1
    const targetW = Math.max(1, Math.floor(width * scale))
    const targetH = Math.max(1, Math.floor(height * scale))
    const canvas = document.createElement('canvas')
    canvas.width = targetW
    canvas.height = targetH
    const ctx = canvas.getContext('2d')
    if (!ctx) {
      return fallbackFile()
    }
    ctx.drawImage(img, 0, 0, targetW, targetH)
    const converted = await new Promise<Blob | null>((resolve) => {
      canvas.toBlob(resolve, 'image/jpeg', 0.92)
    })
    if (converted && converted.size > 0) {
      return new File([converted], replaceExtension(name, 'jpg'), { type: 'image/jpeg' })
    }
  } catch {
    // 浏览器无法解码时原样回退，由请求层兜底处理
  } finally {
    URL.revokeObjectURL(objectUrl)
  }
  return fallbackFile()
}

/** 将 Blob 转为 data URL（用于 OpenAI 兼容协议内联图片传输，兼容旧版 WebView） */
export const blobToDataUrl = (blob: Blob): Promise<string> =>
  new Promise<string>((resolve, reject) => {
    const reader = new FileReader()
    reader.onload = () => {
      if (typeof reader.result === 'string') {
        resolve(reader.result)
      } else {
        reject(new Error('Failed to encode image data URL'))
      }
    }
    reader.onerror = () => reject(reader.error ?? new Error('Failed to read image blob'))
    reader.readAsDataURL(blob)
  })

/** 排队上传，最多同时上传 MAX_CONCURRENT 个；排队期间中止的任务不会发出请求 */
const enqueueUpload = (
  apiKey: string,
  file: Blob,
  name: string,
  isImage: boolean,
  signal: AbortSignal,
  scope: string
) =>
  new Promise<FileObject>((resolve, reject) => {
    queue.push(async () => {
      if (signal.aborted) {
        reject(signal.reason)
        return
      }
      try {
        const validate = (size: number, stage: 'source' | 'upload') => {
          if (scope !== getActiveFileProviderScope()) {
            throw new ApiError('protocol', { key: 'attachmentScopeChanged' })
          }
          const error = fileSizeError(name, isImage, size, stage)
          if (error) {
            throw new ApiError('protocol', error, 413)
          }
        }
        validate(file.size, 'source')
        const body = isImage
          ? await normalizeImageForUpload(file, name)
          : file instanceof File
            ? file
            : new File([file], name, { type: file.type })
        validate(body.size, 'upload')
        const purpose = getUploadPurpose(body.name, isImage)
        let uploaded: FileObject
        try {
          uploaded = await uploadFile(apiKey, body, purpose, signal)
        } catch (firstError) {
          if (
            !isImage &&
            !signal.aborted &&
            getUploadErrorInfo(firstError)?.code === 'parseFailed'
          ) {
            const normalized = await normalizePlainTextForUpload(body, name)
            if (normalized && !signal.aborted) {
              validate(normalized.size, 'upload')
              uploaded = await uploadFile(apiKey, normalized, purpose, signal)
            } else {
              throw firstError
            }
          } else {
            throw firstError
          }
        }
        validate(body.size, 'upload')
        if (!uploaded.id?.trim()) {
          throw new ApiError('protocol', { key: 'uploadFileStatusFailed' })
        }
        resolve(uploaded)
      } catch (error) {
        reject(error)
      }
    })
    next()
  })

/**
 * 上传任务按附件的本地 id 登记：输入框选中即开始上传，全部成功后携带 serverId 发送，
 * 不会重复上传；导入的历史附件没有任务，发送前按本地原件补传。
 * 任务只在内存里，历史附件补传未完成时，刷新后会在下次请求前重新上传。
 */
export type UploadTask =
  | { status: 'uploading' }
  | { status: 'done'; serverId: string | null; serverIdScope?: string; expiresAt?: number; inlineFallback?: boolean }
  | { status: 'error'; error: TranslationMessage; retryable: boolean }

type UploadState = { tasks: Record<string, UploadTask> }

/** 附件上传任务的内存状态存储（按附件本地 `id` 索引）。 */
export const useUploads = create<UploadState>(() => ({ tasks: {} }))

const setTask = (id: string, task: UploadTask | null) =>
  useUploads.setState((state) => ({
    tasks: task
      ? { ...state.tasks, [id]: task }
      : Object.fromEntries(Object.entries(state.tasks).filter(([key]) => key !== id)),
  }))

const pending = new Map<string, { promise: Promise<string>; controller: AbortController; scope: string }>()

const isOpenAIUploadActive = () =>
  isUsingRankAIFree() ||
  (!isUsingDeepSeekAccount() && useSettings.getState().apiProtocol === 'openai')

/** 开始（或复用进行中的）上传，返回服务端 file_id；OpenAI 接口不支持 /files 时自动降级或给出明确提示 */
export const uploadAttachment = (
  apiKey: string,
  id: string,
  blob: Blob,
  name: string,
  isImage: boolean
): Promise<string> => {
  const current = pending.get(id)
  const uploadScope = getActiveFileProviderScope()
  if (current?.scope === uploadScope && !current.controller.signal.aborted) {
    return current.promise
  }
  current?.controller.abort()
  const controller = new AbortController()
  const releaseProvider = watchActiveProvider(controller)
  const openAIActive = isOpenAIUploadActive()
  setTask(id, { status: 'uploading' })
  const promise = enqueueUpload(apiKey, blob, name, isImage, controller.signal, uploadScope)
    .then((uploaded) => {
      if (controller.signal.aborted) {
        throw controller.signal.reason
      }
      const serverId = uploaded.id
      setTask(id, { status: 'done', serverId, serverIdScope: uploadScope, expiresAt: fileExpiry(uploaded.expires_at) })
      return serverId
    })
    .catch((error: unknown) => {
      if (controller.signal.aborted) {
        // 切账号/渠道等外部中止：不能把任务清成 null（DraftAttachments 会回落为永久「上传中」锁死发送），
        // 而应写入可重试失败态；用户手动删除附件时 cancelUpload 会先移除 pending 并清理任务（FL-17）。
        if (pending.get(id)?.controller === controller) {
          setTask(id, {
            status: 'error',
            error: { key: 'attachmentScopeChanged' },
            retryable: true,
          })
        }
        throw error
      }
      if (openAIActive && uploadScope === getActiveFileProviderScope() && isOpenAIFilesEndpointUnsupportedError(error)) {
        setOpenAIFileCapability('unsupported')
        // 图片或 ≤200KB 纯文本/代码文件无缝降级为本地内联模式，不打断用户发送
        if (isImage || canInlineTextFile(name, blob.size)) {
          setTask(id, { status: 'done', serverId: null, inlineFallback: true })
          return ''
        }
        const wrapped = new ApiError(
          'http',
          { key: 'uploadOpenAIFilesUnsupported' },
          error instanceof ApiError ? error.status : undefined
        )
        setTask(id, {
          status: 'error',
          error: { key: 'uploadOpenAIFilesUnsupported' },
          retryable: false,
        })
        throw wrapped
      }
      if (!(error instanceof ApiError)) {
        recordAppLog('error', 'attachment.upload', 'Upload failed')
      }
      setTask(id, {
        status: 'error',
        error: describeUploadError(error),
        retryable: isRetryableApiError(error),
      })
      const notice = describeUploadQuota(error)
      if (notice) {
        for (const listener of noticeListeners) {
          listener(notice)
        }
      }
      throw error
    })
    .finally(() => {
      releaseProvider()
      if (pending.get(id)?.controller === controller) {
        pending.delete(id)
      }
    })
  pending.set(id, { promise, controller, scope: uploadScope })
  return promise
}

/** OpenAI 兼容协议图片或小文本文件无需走 Files API 时直接标记本地就绪（发送时内联） */
export const markAttachmentLocalReady = (id: string, inlineFallback = true) => {
  setTask(id, { status: 'done', serverId: null, inlineFallback })
}

/** 取消指定本地附件 ID 的在途上传任务并从任务状态表中移除。 */
export const cancelUpload = (id: string) => {
  const current = pending.get(id)
  if (current) {
    // 先摘除 pending，abort 回调据此识别为主动取消，不再写入可重试错误态。
    pending.delete(id)
    current.controller.abort()
  }
  setTask(id, null)
}

/** 各扩展名对应的 MIME：部分系统（如 Windows）给不出 file.type，按扩展名补齐 */
const MIME_BY_EXT: Record<string, string> = {
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  heic: 'image/heic',
  heif: 'image/heif',
}

/** 取文件的 MIME：优先用浏览器给出的类型，缺失时按扩展名推断 */
export const resolveMimeType = (file: File) =>
  file.type && file.type !== 'application/octet-stream' ? file.type : MIME_BY_EXT[getFileExt(file.name)] || file.type || ''

/** 判断给定 MIME 类型是否为图片类型（`image/` 前缀）。 */
export const isImage = (mimeType: string) => mimeType.startsWith('image/')

/** 文件扩展名（大写），用于卡片元信息 */
export const getExtension = (name: string) => {
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(dot + 1).toUpperCase() : ''
}

/** 将字节数格式化为人类可读的 `B / KB / MB / GB` 字符串。 */
export const formatSize = (bytes: number) => {
  if (bytes < 1024) {
    return `${bytes} B`
  }
  const units = ['KB', 'MB', 'GB']
  let value = bytes / 1024
  let unit = 0
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024
    unit++
  }
  return `${value < 10 ? value.toFixed(1) : Math.round(value)} ${units[unit]}`
}
