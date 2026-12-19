/**
 * 模块职责：上下文记忆压缩期间本地文档附件（`.docx` 与白名单纯文本/代码文件）的安全有界文本提取器。
 * 调用链与依赖：被 `chat/compactionCoordinator.ts` 在调用 `generateCompactionSpan` 时作为 `readAttachmentText` 回调注入；依赖 `api/openaiFiles.ts`、`chat/compaction.ts`、`history/zipReader.ts` 与 `textExcerpt.ts`。
 * 核心约束：
 * - 图片、标记了 `excludeFromMemory` 的附件、PDF/RTF 或伪装成文本的二进制内容（含控制字符 `\p{Cc}`、`%PDF-`、`{\rtf` 头或非法 UTF-8 字节）一律返回 `null`，仅在压缩提示词中保留文件名，绝不外发乱码或原始二进制；
 * - `.docx` 解压严格限制 ZIP 总条目数 `<= 4096`、累计解压字节 `<= 64 MiB`、原文件 `<= 12 MiB` 且 `word/document.xml <= 2 MiB`，防范 ZIP 炸弹耗尽内存；
 * - 超大纯文本文件采用 70% 头部 + 30% 尾部双窗口切片读取（最大读入 64 KiB），并在尾部切片起点自动跳过截断的 UTF-8 多字节续字节（`(b & 0xc0) === 0x80`）后再启用 `fatal: true` 解码。
 */
import { canInlineTextFile } from '../api/openaiFiles.js'
import type { CompactionDocumentSource } from './compaction.js'
import {
  extractPlainTextFromWordXml,
  MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE,
} from './compaction.js'
import { readArchive, readEntryText } from './history/zipReader.js'
import { headAndTail } from './textExcerpt.js'
import type { FileAttachment } from './types.js'

const MiB = 1024 * 1024
const readWordText = async (blob: Blob, signal?: AbortSignal) => {
  if (blob.size > 12 * MiB) {
    return null
  }
  const archive = readArchive(new File([blob], 'document.docx'), signal, {
    maxEntries: 4096,
    maxUncompressedBytes: 64 * MiB,
    maxEntryBytes: 16 * MiB,
    select: (path) => path.toLowerCase() === 'word/document.xml',
  })
  let text: string | null = null
  for await (const entry of archive) {
    if (text !== null || !entry.size || entry.size > 2 * MiB) {
      return null
    }
    const xml = await readEntryText(entry)
    text = extractPlainTextFromWordXml(xml, xml.length)
  }
  return text
}

const readTextWindows = async (
  blob: Blob,
  budget: number
): Promise<{ text: string; truncated: boolean }> => {
  const decode = (bytes: Uint8Array, stream = false) =>
    new TextDecoder('utf-8', { fatal: true }).decode(bytes, { stream })
  if (blob.size <= budget) {
    return { text: decode(new Uint8Array(await blob.arrayBuffer())), truncated: false }
  }
  const first = Math.floor(budget * 0.7)
  const head = decode(new Uint8Array(await blob.slice(0, first).arrayBuffer()), true)
  const tail = new Uint8Array(await blob.slice(first - budget).arrayBuffer())
  let i = 0
  while (i < 3 && (tail[i] & 0xc0) === 0x80) {
    i++
  }
  return {
    text: head.trimEnd() + '\n…（中间省略）…\n' + decode(tail.subarray(i)).trimStart(),
    truncated: true,
  }
}

/**
 * 按实际字节数限制读入，并返回文本是否完整保留。
 * 只有 `complete === true` 的文本才能被当作规则原文静态锚定；截断摘录必须继续走普通附件摘要。
 */
export const compactionDocumentSource = async (
  file: FileAttachment,
  load: () => Promise<Blob | null>,
  signal?: AbortSignal,
  maxChars = MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE
): Promise<CompactionDocumentSource | null> => {
  if (file.isImage || file.excludeFromMemory || maxChars <= 0 || signal?.aborted) {
    return null
  }
  const word = /\.docx$/i.test(file.name)
  if (!word && (!canInlineTextFile(file.name, 1) || /\.(?:pdf|rtf)$/i.test(file.name))) {
    return null
  }
  try {
    const blob = await load()
    if (!blob?.size || signal?.aborted) {
      return null
    }
    const byteCap = Math.min(64 * 1024, Math.max(4096, maxChars * 4))
    let text: string | null
    let truncated = false
    if (word) {
      text = await readWordText(blob, signal)
    } else {
      const window = await readTextWindows(blob, byteCap)
      text = window.text
      truncated = window.truncated
    }
    if (
      !text ||
      signal?.aborted ||
      /\p{Cc}/u.test(text.replace(/[\t\n\r]/g, '')) ||
      /^(?:%PDF-|\{\\rtf)/i.test(text)
    ) {
      return null
    }
    const trimmed = text.trim()
    const limited = headAndTail(trimmed, maxChars)
    if (!limited) {
      return null
    }
    return { text: limited, complete: !truncated && trimmed.length <= maxChars }
  } catch {
    return null
  }
}

/** 读取压缩提示词使用的文档文本；超长文件返回头尾摘录，调用方需要知道是否完整时应改用 `compactionDocumentSource`。 */
export const compactionDocumentText = async (
  file: FileAttachment,
  load: () => Promise<Blob | null>,
  signal?: AbortSignal,
  maxChars = MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE
): Promise<string | null> =>
  (await compactionDocumentSource(file, load, signal, maxChars))?.text ?? null
