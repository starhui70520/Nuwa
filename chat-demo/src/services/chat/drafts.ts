import { create } from 'zustand'
import { showToast } from '../../components/base/toastState.js'
import type { TranslationMessage } from '../../i18n/index.js'
import { createId } from '../../utils/id.js'
import {
  cancelUpload,
  describeUploadFailure,
  describeUploadQuota,
  isImage,
  markAttachmentLocalReady,
  resolveMimeType,
  uploadAttachment,
  validateFiles,
  type UploadTask,
} from '../attachments.js'
import {
  canInlineTextFile,
  clearOpenAIFileCapability,
  getOpenAIFileCapability,
  getActiveFileProviderScope,
} from '../api/openaiFiles.js'
import {
  getActiveSecret,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  useSettings,
} from '../settings.js'
import type { FileAttachment } from './types.js'

export type DraftAttachment = {
  /** 本地标识，也是 IndexedDB 原件与上传任务的 key */
  id: string
  file: File
  isImage: boolean
  previewUrl: string | null
}

type PendingPhoto = { photoId: string }
export type Draft = {
  text: string
  attachments: DraftAttachment[]
  pendingPhotos?: PendingPhoto[]
}

export const EMPTY_DRAFT: Draft = { text: '', attachments: [] }

/** 草稿只保存在本次页面的内存中，独立于会话详情缓存；null 是新对话的草稿。 */
export const useDrafts = create<{ drafts: Map<string | null, Draft> }>(() => ({
  drafts: new Map(),
}))

export const getDraft = (sessionId: string | null): Draft =>
  useDrafts.getState().drafts.get(sessionId) ?? EMPTY_DRAFT

const updateDraft = (sessionId: string | null, update: (draft: Draft) => Draft) =>
  useDrafts.setState((state) => {
    const draft = update(state.drafts.get(sessionId) ?? EMPTY_DRAFT)
    const drafts = new Map(state.drafts)
    if (draft.text || draft.attachments.length > 0 || draft.pendingPhotos?.length) {
      drafts.set(sessionId, draft)
    } else {
      drafts.delete(sessionId)
    }
    return { drafts }
  })

export const setDraftText = (sessionId: string | null, text: string) =>
  updateDraft(sessionId, (draft) => ({ ...draft, text }))

const isOpenAIMode = () =>
  isUsingRankAIFree() ||
  (!isUsingDeepSeekAccount() && useSettings.getState().apiProtocol === 'openai')

const isGeminiMode = () =>
  !isUsingRankAIFree() &&
  !isUsingDeepSeekAccount() &&
  useSettings.getState().apiProtocol === 'gemini'

const upload = (attachment: DraftAttachment, apiKey: string) => {
  if (isGeminiMode()) {
    // Google Gemini 原生协议通过 inlineData / 纯文本内联直传图片、PDF、音视频与文档，无需走 /files 上传
    markAttachmentLocalReady(attachment.id, true)
    return
  }
  if (isOpenAIMode()) {
    const cap = getOpenAIFileCapability()
    if (attachment.isImage) {
      // 未知或不支持 Files API 的第三方 OpenAI 端点，图片直接走最通用的 base64 image_url
      if (cap === 'unknown' || cap === 'unsupported') {
        markAttachmentLocalReady(attachment.id, true)
        return
      }
    } else if (cap === 'unsupported') {
      if (canInlineTextFile(attachment.file.name, attachment.file.size)) {
        markAttachmentLocalReady(attachment.id, true)
        return
      }
      showToast({ key: 'uploadOpenAIFilesUnsupported', type: 'error' })
      return
    }
  }
  // 上传任务负责记录错误，输入框的附件卡片展示失败及重试入口；非配额类错误额外弹 toast 说明具体原因。
  void uploadAttachment(
    apiKey,
    attachment.id,
    attachment.file,
    attachment.file.name,
    attachment.isImage
  ).catch((error: unknown) => {
    if (error instanceof DOMException && error.name === 'AbortError') {
      return
    }
    if (!describeUploadQuota(error)) {
      showToast({ ...describeUploadFailure(error), type: 'error' })
    }
  })
}

/** 整批校验通过后才创建预览和开始上传。 */
export const addDraftFiles = (
  sessionId: string | null,
  files: File[],
  apiKey: string
): TranslationMessage | null => {
  if (files.length === 0) {
    return null
  }
  const error = validateFiles(files, getDraft(sessionId).attachments.length)
  if (error) {
    return error
  }
  if (isOpenAIMode() && getOpenAIFileCapability() === 'unsupported') {
    const hasBlockedDoc = files.some(
      (file) => !isImage(resolveMimeType(file)) && !canInlineTextFile(file.name, file.size)
    )
    if (hasBlockedDoc) {
      return { key: 'uploadOpenAIFilesUnsupported' }
    }
  }
  const added = files.map((file): DraftAttachment => {
    const image = isImage(resolveMimeType(file))
    return {
      id: createId(),
      file,
      isImage: image,
      previewUrl: image ? URL.createObjectURL(file) : null,
    }
  })
  updateDraft(sessionId, (draft) => ({ ...draft, attachments: [...draft.attachments, ...added] }))
  added.forEach((attachment) => upload(attachment, apiKey))
  return null
}

/** 原生相册读取期间锁定该草稿的发送资格。按对象身份回填，清空或重建后的同名草稿不接收旧结果。 */
export const readDraftPhoto = async (
  sessionId: string | null,
  photoId: string,
  read: () => Promise<File>,
  canAttach: () => boolean
): Promise<{ attachmentId?: string; error?: TranslationMessage }> => {
  if (!canAttach() || getDraft(sessionId).pendingPhotos?.some((item) => item.photoId === photoId)) {
    return {}
  }
  const scope = getActiveFileProviderScope()
  const pending = { photoId }
  updateDraft(sessionId, (draft) => ({
    ...draft,
    pendingPhotos: [...(draft.pendingPhotos ?? []), pending],
  }))
  const active = () => getDraft(sessionId).pendingPhotos?.includes(pending)
  try {
    const file = await read()
    if (!active() || !canAttach()) {
      return {}
    }
    if (scope !== getActiveFileProviderScope()) {
      return { error: { key: 'attachmentScopeChanged' } }
    }
    const error = addDraftFiles(sessionId, [file], getActiveSecret())
    return error ? { error } : { attachmentId: getDraft(sessionId).attachments.at(-1)?.id }
  } catch {
    return active() ? { error: { key: 'draftPhotoReadFailed' } } : {}
  } finally {
    if (active()) {
      updateDraft(sessionId, (draft) => ({
        ...draft,
        pendingPhotos: draft.pendingPhotos?.filter((item) => item !== pending),
      }))
    }
  }
}

export const retryDraftAttachment = (
  sessionId: string | null,
  attachmentId: string,
  apiKey: string
) => {
  const attachment = getDraft(sessionId).attachments.find((item) => item.id === attachmentId)
  if (attachment) {
    const validation = validateFiles([attachment.file], 0)
    if (validation) {
      showToast({ ...validation, type: 'error' })
      return
    }
    if (isOpenAIMode()) {
      // 用户主动重试时清空该端点的 unsupported 缓存，以便服务端刚上线 /files 后能立即生效
      clearOpenAIFileCapability()
    }
    upload(attachment, apiKey)
  }
}

/** 发送按钮和提交共用规则。切换渠道后，已就绪的本地原件交给发送前检查按新渠道补传。 */
export const prepareDraftMessage = (draft: Draft, tasks: Record<string, UploadTask>) => {
  const text = draft.text.trim()
  if (draft.pendingPhotos?.length || (!text && draft.attachments.length === 0)) {
    return null
  }
  const files: (FileAttachment & { serverId: string | null; blob: Blob })[] = []
  for (const attachment of draft.attachments) {
    const task = tasks[attachment.id]
    if (task?.status !== 'done') {
      return null
    }
    files.push({
      id: attachment.id,
      serverId: task.serverId,
      ...(task.serverIdScope ? { serverIdScope: task.serverIdScope } : {}),
      expiresAt: task.expiresAt,
      name: attachment.file.name,
      size: attachment.file.size,
      isImage: attachment.isImage,
      mimeType: resolveMimeType(attachment.file),
      blob: attachment.file,
    })
  }
  return { text, files }
}

const releaseAttachment = (attachment: DraftAttachment, cancel: boolean) => {
  if (cancel) {
    cancelUpload(attachment.id)
  }
  if (attachment.previewUrl) {
    URL.revokeObjectURL(attachment.previewUrl)
  }
}

export const removeDraftAttachment = (sessionId: string | null, attachmentId: string) => {
  const attachment = getDraft(sessionId).attachments.find((item) => item.id === attachmentId)
  if (!attachment) {
    return
  }
  releaseAttachment(attachment, true)
  updateDraft(sessionId, (draft) => ({
    ...draft,
    attachments: draft.attachments.filter((item) => item.id !== attachmentId),
  }))
}

/** 发送成功后原件与 serverId 已交给会话，释放预览但保留上传完成态。 */
export const clearSentDraft = (sessionId: string | null) => {
  getDraft(sessionId).attachments.forEach((attachment) => releaseAttachment(attachment, false))
  updateDraft(sessionId, () => EMPTY_DRAFT)
}

// 降级或切换渠道导致本轮未能送达时还原原始选择，保留用户在等待期间另写的新草稿。
export const restoreUnsentDraft = (sessionId: string, draft: Draft) => {
  const current = getDraft(sessionId)
  if (current.text || current.attachments.length > 0 || current.pendingPhotos?.length) {
    return
  }
  updateDraft(sessionId, () => ({
    text: draft.text,
    attachments: draft.attachments.map((attachment) => ({
      ...attachment,
      previewUrl: attachment.isImage ? URL.createObjectURL(attachment.file) : null,
    })),
  }))
}

/** 删除会话或替换历史成功后，释放尚未发送的草稿及上传任务。 */
export const clearDraft = (sessionId: string | null) => {
  getDraft(sessionId).attachments.forEach((attachment) => releaseAttachment(attachment, true))
  updateDraft(sessionId, () => EMPTY_DRAFT)
}

export const clearAllDrafts = () => {
  for (const draft of useDrafts.getState().drafts.values()) {
    draft.attachments.forEach((attachment) => releaseAttachment(attachment, true))
  }
  useDrafts.setState({ drafts: new Map() })
}
