/**
 * 模块职责：API 异常与 HTTP 状态码统一语义分类、可重试性判定、失效服务端 `file_id` 提取与 Files API 配额/解析错误识别。
 * 调用链与依赖：依赖 `api/client.ts` 的 `ApiError`；被 `attachments.ts`、`openaiFiles.ts`、`chat/describe.ts`、`chat/requestFiles.ts`、语音服务等统一调用以决策自动重传自愈或展示场景化提示。
 * 核心约束：
 * - 本模块只输出结构化条件枚举（`ApiErrorCondition` / `FileErrorCode` / `UploadErrorInfo`），不硬编码具体 UI 文案；
 * - `getFileErrorCode` 仅匹配 HTTP 400/404/410/422 中明确属于 `file_id` 不存在、过期或格式非法的响应，配合 `extractFileIds` 实现仅对失效附件精准重传自愈；
 * - 401/402/413/400 参数错误判定为不可重试（`isRetryableApiError = false`），仅网络错误、429 限流与 5xx 繁忙允许重试。
 */
import { ApiError } from './client.js'

/**
 * 接口失败的统一分类。各调用方按自己的场景给同一种情况配不同文案，
 * 例如余额不足在回答、上传、朗读里措辞不同，所以这里只归类，不生成文案。
 */
export type ApiErrorCondition =
  | 'unauthorized'
  | 'insufficientBalance'
  | 'tooLarge'
  | 'rateLimited'
  | 'serverBusy'
  | 'network'
  | 'other'

/** 按 HTTP 状态码归类；没有状态码（请求没到达服务端）时按网络问题处理 */
export const classifyStatus = (status: number | undefined): ApiErrorCondition => {
  if (status === 401) {
    return 'unauthorized'
  }
  if (status === 402) {
    return 'insufficientBalance'
  }
  if (status === 413) {
    return 'tooLarge'
  }
  if (status === 429) {
    return 'rateLimited'
  }
  if ((status ?? 0) >= 500) {
    return 'serverBusy'
  }
  return 'other'
}

/** 将任意捕获异常归类为标准 `ApiErrorCondition`（非 `ApiError` 归为 `'other'`，无状态码的网络失败归为 `'network'`）。 */
export const classifyApiError = (error: unknown): ApiErrorCondition => {
  if (!(error instanceof ApiError)) {
    return 'other'
  }
  if (error.status === undefined) {
    return error.kind === 'network' ? 'network' : 'other'
  }
  return classifyStatus(error.status)
}

/** 重试可能成功的情况：网络、限流、服务端繁忙；参数或鉴权类错误重试无用 */
export const isRetryableApiError = (error: unknown): boolean => {
  const condition = classifyApiError(error)
  return (
    !(error instanceof ApiError) ||
    condition === 'network' ||
    condition === 'rateLimited' ||
    condition === 'serverBusy'
  )
}

/** 服务端判定附件失效的情况：本地有原件时重新上传即可自愈 */
export type FileErrorCode = 'fileIdMissing' | 'fileDataMissing' | 'invalidFileId'

/** 400 只带 message 文本，按文案前缀区分；顺序无关，互不重叠 */
const FILE_ERROR_PATTERNS: ReadonlyArray<readonly [FileErrorCode, RegExp]> = [
  ['fileIdMissing', /file_ids? do(?:es)? not exist or (?:are|is) not created under your account/i],
  ['fileDataMissing', /file data not found for file_id|file_id.*(?:not found|does not exist)|\bfile (?:has )?expired\b|(?:file_id|\bfile[-_ ](?:rk-|api-)?[\w-]+).*\bexpired\b|expired file(?:_| )id/i],
  ['invalidFileId', /(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id/i],
]

/**
 * 只识别「附件 file_id 失效」这一类 400 / 404 / 410 / 422：服务端查不到文件、文件数据丢失、file_id 格式非法。
 * 其余错误（限流、余额、purpose 不合规等）不在这里处理，保持原有失败提示。
 */
export const getFileErrorCode = (error: unknown): FileErrorCode | null => {
  if (!(error instanceof ApiError) || ![400, 404, 410, 422].includes(error.status ?? 0)) {
    return null
  }
  return FILE_ERROR_PATTERNS.find(([, pattern]) => pattern.test(error.message))?.[0] ?? null
}

/** 从报错文案里取出服务端 file_id（兼容 DeepSeek file-api-、RankAI file-rk- 及 OpenAI file-），用于只重置真正失效的附件 */
export const extractFileIds = (message: string): string[] => [
  ...new Set(message.match(/\bfile-[a-zA-Z0-9_-]+\b/g) ?? []),
]

/** 上传失败里能识别出具体原因的情况；其余统一按「上传失败」处理 */
export type UploadErrorCode = 'fileCountLimit' | 'storageLimit' | 'parseFailed'

/** Files API 400 上传错误解析结果（含错误原因码及配额上限数值字符串）。 */
export type UploadErrorInfo = { code: UploadErrorCode; limit?: string }

/** 服务端无法解析文件内容：图片损坏或尺寸过大、格式不受支持、加密、文档解析失败 */
const PARSE_FAILED_CODES = new Set([
  'unsupported_file_type',
  'invalid_file_type',
  'unsupported_media_type',
  'empty_file',
])

const PARSE_FAILED_PATTERNS = [
  /unsupported_file_type|unsupported file format|empty_file|uploaded file is empty|invalid_file_type|unsupported_media_type/i,
  /You have uploaded an (unsupported|invalid) (file|image)/i,
  /The image is too large to process/i,
  /password-protected/i,
  /Failed to recognize the file/i,
]

/**
 * 识别 Files API 上传的单文件 400/415/422 拒收。配额类文案带上限数值，单个 Key 与账号合计（across all sub keys）共用同一提示。
 */
export const getUploadErrorInfo = (error: unknown): UploadErrorInfo | null => {
  if (!(error instanceof ApiError) || (error.status !== 400 && error.status !== 415 && error.status !== 422)) {
    return null
  }
  if (error.status === 415) {
    return { code: 'parseFailed' }
  }
  const { message, errorCode } = error
  const count = /User file count limit exceeded.*?limit (\d+)/i.exec(message)
  if (count) {
    return { code: 'fileCountLimit', limit: count[1] }
  }
  const storage = /User storage quota exceeded.*?limit ([\d.]+) GB/i.exec(message)
  if (storage) {
    return { code: 'storageLimit', limit: storage[1] }
  }
  if (
    (errorCode && PARSE_FAILED_CODES.has(errorCode.toLowerCase())) ||
    PARSE_FAILED_PATTERNS.some((pattern) => pattern.test(message))
  ) {
    return { code: 'parseFailed' }
  }
  return null
}
