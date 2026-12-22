/**
 * 模块职责：Web 端纯文本多编码严格解码（UTF-8 / UTF-16 BOM / UTF-32 BOM / 无 BOM 中英文 UTF-16LE/BE / GB18030）与 Files API 400 `unsupported_file_type` 一次性 UTF-8 归一化引擎。
 * 调用链与依赖：被 `openaiFiles.ts`（`readInlineTextFile`）与 `attachments.ts`（上传 400 归一化重试）调用；纯浏览器 / Node 标准 `TextDecoder` / `TextEncoder` 实现，无外部依赖。
 * 核心约束：
 * - 严格拦截常见二进制/压缩包/媒体/Office 魔数，绝不将伪装成 `.txt` 的二进制文件猜测性转码；
 * - 无 BOM UTF-16 探测同时兼容纯中文（含低字节为 `0x00` 的常见汉字如“一” U+4E00）与英文混合文本，并防御带偶发 NUL 的纯 ASCII UTF-8 被误判为 CJK UTF-16；
 * - 上传归一化仅返回内存新 `File`（上限 16 MiB），绝不修改 IndexedDB 中存储的用户原始 `Blob`。
 */

export const MAX_PLAIN_TEXT_NORMALIZE_BYTES = 16 * 1024 * 1024

const NON_PLAIN_DOCUMENT_EXTS = new Set([
  'pdf', 'doc', 'docx', 'ppt', 'pptx', 'xls', 'xlsx', 'odt', 'ods', 'odp', 'rtf', 'epub', 'pages', 'numbers', 'key',
  'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'dmg', 'iso', 'pkg', 'exe', 'dll', 'so', 'dylib',
  'apk', 'ipa', 'hap', 'mp3', 'wav', 'm4a', 'aac', 'flac', 'ogg', 'mp4', 'mov', 'avi', 'mkv', 'webm',
  'sqlite', 'db', 'psd', 'ai', 'sketch', 'fig',
])

const IMAGE_EXTS = new Set([
  'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp', 'tif', 'tiff', 'avif',
])

const TEXT_APPLICATION_MIMES = new Set([
  'application/json', 'application/xml', 'application/javascript', 'application/x-javascript',
  'application/typescript', 'application/csv', 'application/yaml', 'application/x-yaml',
  'application/toml', 'application/sql', 'application/x-sh',
])

type Utf16Score = {
  alignedAscii: number
  weightedScore: number
}

const getExt = (name: string): string => {
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : ''
}

/** 识别常见二进制/容器/媒体魔数，拒绝伪装成 `.txt` 的非文本载荷。 */
export const hasBinaryMagic = (bytes: Uint8Array): boolean => {
  const len = bytes.length
  if (len >= 5 && bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 && bytes[3] === 0x46 && bytes[4] === 0x2d) {
    return true
  }
  if (
    len >= 4 &&
    bytes[0] === 0x50 &&
    bytes[1] === 0x4b &&
    ((bytes[2] === 0x03 && bytes[3] === 0x04) ||
      (bytes[2] === 0x05 && bytes[3] === 0x06) ||
      (bytes[2] === 0x07 && bytes[3] === 0x08))
  ) {
    return true
  }
  if (
    len >= 8 &&
    bytes[0] === 0xd0 && bytes[1] === 0xcf && bytes[2] === 0x11 && bytes[3] === 0xe0 &&
    bytes[4] === 0xa1 && bytes[5] === 0xb1 && bytes[6] === 0x1a && bytes[7] === 0xe1
  ) {
    return true
  }
  if (
    len >= 8 &&
    bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47 &&
    bytes[4] === 0x0d && bytes[5] === 0x0a && bytes[6] === 0x1a && bytes[7] === 0x0a
  ) {
    return true
  }
  if (len >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return true
  }
  if (
    len >= 6 &&
    bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x38 &&
    (bytes[4] === 0x37 || bytes[4] === 0x39) && bytes[5] === 0x61
  ) {
    return true
  }
  if (
    len >= 12 &&
    bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
    ((bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) ||
      (bytes[8] === 0x57 && bytes[9] === 0x41 && bytes[10] === 0x56 && bytes[11] === 0x45) ||
      (bytes[8] === 0x41 && bytes[9] === 0x56 && bytes[10] === 0x49 && bytes[11] === 0x20))
  ) {
    return true
  }
  if (
    len >= 6 &&
    bytes[0] === 0x52 && bytes[1] === 0x61 && bytes[2] === 0x72 && bytes[3] === 0x21 &&
    bytes[4] === 0x1a && bytes[5] === 0x07
  ) {
    return true
  }
  if (
    len >= 6 &&
    bytes[0] === 0x37 && bytes[1] === 0x7a && bytes[2] === 0xbc && bytes[3] === 0xaf &&
    bytes[4] === 0x27 && bytes[5] === 0x1c
  ) {
    return true
  }
  if (len >= 3 && bytes[0] === 0x1f && bytes[1] === 0x8b && bytes[2] === 0x08) {
    return true
  }
  if (
    len >= 6 &&
    bytes[0] === 0xfd && bytes[1] === 0x37 && bytes[2] === 0x7a && bytes[3] === 0x58 &&
    bytes[4] === 0x5a && bytes[5] === 0x00
  ) {
    return true
  }
  if (len >= 4 && bytes[0] === 0x28 && bytes[1] === 0xb5 && bytes[2] === 0x2f && bytes[3] === 0xfd) {
    return true
  }
  if (len >= 4 && bytes[0] === 0x7f && bytes[1] === 0x45 && bytes[2] === 0x4c && bytes[3] === 0x46) {
    return true
  }
  if (
    len >= 16 &&
    bytes[0] === 0x53 && bytes[1] === 0x51 && bytes[2] === 0x4c && bytes[3] === 0x69 &&
    bytes[4] === 0x74 && bytes[5] === 0x65 && bytes[15] === 0x00
  ) {
    return true
  }
  if (len >= 12 && bytes[4] === 0x66 && bytes[5] === 0x74 && bytes[6] === 0x79 && bytes[7] === 0x70) {
    return true
  }
  if (
    len >= 14 &&
    bytes[0] === 0x42 && bytes[1] === 0x4d &&
    bytes[6] === 0x00 && bytes[7] === 0x00 && bytes[8] === 0x00 && bytes[9] === 0x00
  ) {
    return true
  }
  if (
    len >= 4 &&
    ((bytes[0] === 0x49 && bytes[1] === 0x49 && bytes[2] === 0x2a && bytes[3] === 0x00) ||
      (bytes[0] === 0x4d && bytes[1] === 0x4d && bytes[2] === 0x00 && bytes[3] === 0x2a))
  ) {
    return true
  }
  return false
}

const decodeWithCharset = (bytes: Uint8Array, encoding: string, fatal: boolean): string | null => {
  if (bytes.length === 0) {
    return null
  }
  try {
    return new TextDecoder(encoding, { fatal, ignoreBOM: true }).decode(bytes)
  } catch {
    return null
  }
}

const decodeUtf32 = (bytes: Uint8Array, littleEndian: boolean): string | null => {
  if (bytes.length < 4) {
    return null
  }
  const usable = bytes.length - (bytes.length % 4)
  if (usable <= 0) {
    return null
  }
  const parts: string[] = []
  for (let i = 0; i < usable; i += 4) {
    const cp = littleEndian
      ? (bytes[i] | (bytes[i + 1] << 8) | (bytes[i + 2] << 16) | (bytes[i + 3] << 24)) >>> 0
      : ((bytes[i] << 24) | (bytes[i + 1] << 16) | (bytes[i + 2] << 8) | bytes[i + 3]) >>> 0
    if (cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) {
      return null
    }
    parts.push(String.fromCodePoint(cp))
  }
  return parts.join('')
}

const hasDisallowedControlsStrict = (text: string): boolean => {
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    if (code === 0xfffd) {
      return true
    }
    if (
      (code < 0x20 && code !== 0x09 && code !== 0x0a && code !== 0x0d && code !== 0x0c) ||
      (code >= 0x7f && code <= 0x9f)
    ) {
      return true
    }
  }
  return false
}

const passesControlThreshold = (text: string): boolean => {
  if (!text) {
    return false
  }
  let bad = 0
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    if (
      (code < 0x20 && code !== 0x09 && code !== 0x0a && code !== 0x0d && code !== 0x0c) ||
      (code >= 0x7f && code <= 0x9f)
    ) {
      bad += 1
    }
  }
  return bad * 100 <= text.length
}

const stripLeadingBom = (text: string): string => (text.startsWith('\uFEFF') ? text.slice(1) : text)

const scoreUtf16 = (sample: Uint8Array, sampleLen: number, littleEndian: boolean): Utf16Score | null => {
  const pairs = Math.floor(sampleLen / 2)
  let totalUnits = 0
  let alignedAscii = 0
  let cjkCommon = 0
  let latinCommon = 0
  let validSurrogates = 0
  let pua = 0
  let i = 0
  while (i < pairs) {
    const a = sample[2 * i]
    const b = sample[2 * i + 1]
    const unit = littleEndian ? a | (b << 8) : (a << 8) | b
    if (unit === 0x0000 || unit === 0xfffe || unit === 0xffff) {
      return null
    }
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (i + 1 >= pairs) {
        break
      }
      const na = sample[2 * (i + 1)]
      const nb = sample[2 * (i + 1) + 1]
      const low = littleEndian ? na | (nb << 8) : (na << 8) | nb
      if (low < 0xdc00 || low > 0xdfff) {
        return null
      }
      totalUnits += 1
      validSurrogates += 1
      i += 2
      continue
    }
    if (unit >= 0xdc00 && unit <= 0xdfff) {
      return null
    }
    if (
      (unit < 0x20 && unit !== 0x09 && unit !== 0x0a && unit !== 0x0d && unit !== 0x0c) ||
      (unit >= 0x7f && unit <= 0x9f)
    ) {
      return null
    }
    totalUnits += 1
    if (unit >= 0xe000 && unit <= 0xf8ff) {
      pua += 1
    } else if ((unit >= 0x20 && unit <= 0x7e) || unit === 0x09 || unit === 0x0a || unit === 0x0d) {
      alignedAscii += 1
    } else if (
      (unit >= 0x4e00 && unit <= 0x9fff) ||
      (unit >= 0x3400 && unit <= 0x4dbf) ||
      (unit >= 0x3000 && unit <= 0x303f) ||
      (unit >= 0xff01 && unit <= 0xff60) ||
      (unit >= 0xffe0 && unit <= 0xffee) ||
      (unit >= 0x2010 && unit <= 0x203b) ||
      (unit >= 0x3040 && unit <= 0x30ff) ||
      (unit >= 0xac00 && unit <= 0xd7af)
    ) {
      cjkCommon += 1
    } else if (unit >= 0x00a0 && unit <= 0x024f) {
      latinCommon += 1
    }
    i += 1
  }
  if (totalUnits < 2 || pua * 50 > totalUnits) {
    return null
  }
  const common = alignedAscii + cjkCommon + latinCommon + validSurrogates
  if (common * 100 < totalUnits * 85) {
    return null
  }
  return {
    alignedAscii,
    weightedScore: alignedAscii * 3 + cjkCommon * 2 + latinCommon * 2 + validSurrogates * 2,
  }
}

/** 面向中英文混合与纯中文文档的无 BOM UTF-16LE / UTF-16BE 探测。 */
export const detectUtf16WithoutBom = (sample: Uint8Array): 'utf-16le' | 'utf-16be' | null => {
  const sampleLen = Math.min(sample.length, 4096) & ~1
  if (sampleLen < 4 || hasBinaryMagic(sample)) {
    return null
  }
  let nulCount = 0
  for (let i = 0; i < sampleLen; i++) {
    if (sample[i] === 0) {
      nulCount += 1
    }
  }
  if (nulCount > 0 && nulCount * 100 <= sampleLen) {
    const stripped = new Uint8Array(sampleLen - nulCount)
    let w = 0
    for (let i = 0; i < sampleLen; i++) {
      if (sample[i] !== 0) {
        stripped[w++] = sample[i]
      }
    }
    const utf8 = decodeWithCharset(stripped, 'utf-8', true)
    if (utf8 !== null && !hasDisallowedControlsStrict(utf8)) {
      return null
    }
  }
  const le = scoreUtf16(sample, sampleLen, true)
  const be = scoreUtf16(sample, sampleLen, false)
  if (!le && !be) {
    return null
  }
  if (le && !be) {
    return 'utf-16le'
  }
  if (be && !le) {
    return 'utf-16be'
  }
  if (le && be) {
    if ((le.alignedAscii >= 2 || be.alignedAscii >= 2) && le.alignedAscii !== be.alignedAscii) {
      return le.alignedAscii > be.alignedAscii ? 'utf-16le' : 'utf-16be'
    }
    if (le.weightedScore * 100 >= be.weightedScore * 115) {
      return 'utf-16le'
    }
    if (be.weightedScore * 100 >= le.weightedScore * 115) {
      return 'utf-16be'
    }
  }
  return null
}

/** 面向内联预览与摘要提取的严格纯文本解码（支持 UTF-32/UTF-16 BOM、UTF-8、GB18030 与无 BOM 中英文 UTF-16）。 */
export const decodePlainTextStrict = (bytes: Uint8Array, allowLegacy = true): string | null => {
  if (bytes.length === 0 || hasBinaryMagic(bytes)) {
    return null
  }
  if (bytes.length >= 4) {
    if (bytes[0] === 0xff && bytes[1] === 0xfe && bytes[2] === 0x00 && bytes[3] === 0x00) {
      if (bytes.length % 4 !== 0) {
        return null
      }
      const decoded = decodeUtf32(bytes.subarray(4), true)
      if (decoded !== null) {
        const clean = stripLeadingBom(decoded)
        if (clean && !hasDisallowedControlsStrict(clean)) {
          return clean
        }
      }
      return null
    }
    if (bytes[0] === 0x00 && bytes[1] === 0x00 && bytes[2] === 0xfe && bytes[3] === 0xff) {
      if (bytes.length % 4 !== 0) {
        return null
      }
      const decoded = decodeUtf32(bytes.subarray(4), false)
      if (decoded !== null) {
        const clean = stripLeadingBom(decoded)
        if (clean && !hasDisallowedControlsStrict(clean)) {
          return clean
        }
      }
      return null
    }
  }
  if (bytes.length >= 2 && ((bytes[0] === 0xff && bytes[1] === 0xfe) || (bytes[0] === 0xfe && bytes[1] === 0xff))) {
    if (bytes.length % 2 !== 0) {
      return null
    }
    const enc = bytes[0] === 0xff ? 'utf-16le' : 'utf-16be'
    const decoded = decodeWithCharset(bytes.subarray(2), enc, true)
    if (decoded !== null) {
      const clean = stripLeadingBom(decoded)
      if (clean && !hasDisallowedControlsStrict(clean)) {
        return clean
      }
    }
    return null
  }
  const hasUtf8Bom = bytes.length >= 3 && bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf
  const body = hasUtf8Bom ? bytes.subarray(3) : bytes
  let hasNul = false
  for (let i = 0; i < body.length; i++) {
    if (body[i] === 0) {
      hasNul = true
      break
    }
  }
  if (!hasNul) {
    const utf8 = decodeWithCharset(body, 'utf-8', true)
    if (utf8 !== null) {
      const clean = stripLeadingBom(utf8)
      if (clean && !hasDisallowedControlsStrict(clean)) {
        return clean
      }
    }
    if (allowLegacy && !hasUtf8Bom) {
      const gb = decodeWithCharset(body, 'gb18030', true)
      if (gb !== null) {
        const clean = stripLeadingBom(gb)
        if (clean && !hasDisallowedControlsStrict(clean)) {
          return clean
        }
      }
    }
  }
  if (allowLegacy && !hasUtf8Bom && bytes.length % 2 === 0) {
    const guessed = detectUtf16WithoutBom(bytes)
    if (guessed !== null) {
      const decoded = decodeWithCharset(bytes, guessed, true)
      if (decoded !== null) {
        const clean = stripLeadingBom(decoded)
        if (clean && !hasDisallowedControlsStrict(clean)) {
          return clean
        }
      }
    }
  }
  return null
}

/** 判定非图片文件是否允许进入上传格式拒收后的纯文本 UTF-8 归一化通道。 */
export const isPlainTextUploadCandidate = (
  fileName: string,
  mimeType: string,
  inlineExts: ReadonlySet<string>
): boolean => {
  const ext = getExt(fileName)
  if (IMAGE_EXTS.has(ext) || NON_PLAIN_DOCUMENT_EXTS.has(ext)) {
    return false
  }
  if (ext && inlineExts.has(ext)) {
    return true
  }
  const baseMime = mimeType.split(';')[0]?.trim().toLowerCase() ?? ''
  if (baseMime.startsWith('image/')) {
    return false
  }
  return baseMime.startsWith('text/') || TEXT_APPLICATION_MIMES.has(baseMime)
}

const isNearValidMultibyteUtf8 = (raw: Uint8Array, utf8Lossy: string): boolean => {
  if (utf8Lossy.length < 32 || !passesControlThreshold(utf8Lossy)) {
    return false
  }
  let replacements = 0
  let nonAscii = 0
  for (let i = 0; i < utf8Lossy.length; i++) {
    const code = utf8Lossy.charCodeAt(i)
    if (code === 0xfffd) {
      replacements += 1
    } else if (code >= 0x80) {
      nonAscii += 1
    }
  }
  let hasHighByte = false
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] >= 0x80) {
      hasHighByte = true
      break
    }
  }
  return hasHighByte && nonAscii >= 8 && replacements * 200 <= utf8Lossy.length
}

const decodeForUpload = (raw: Uint8Array): string | null => {
  if (raw.length >= 4) {
    if (raw[0] === 0xff && raw[1] === 0xfe && raw[2] === 0x00 && raw[3] === 0x00) {
      const avail = raw.length - 4
      if (avail < 4 || (avail % 4 !== 0 && avail < 8)) {
        return null
      }
      return decodeUtf32(raw.subarray(4, 4 + avail - (avail % 4)), true)
    }
    if (raw[0] === 0x00 && raw[1] === 0x00 && raw[2] === 0xfe && raw[3] === 0xff) {
      const avail = raw.length - 4
      if (avail < 4 || (avail % 4 !== 0 && avail < 8)) {
        return null
      }
      return decodeUtf32(raw.subarray(4, 4 + avail - (avail % 4)), false)
    }
  }
  if (raw.length >= 2 && ((raw[0] === 0xff && raw[1] === 0xfe) || (raw[0] === 0xfe && raw[1] === 0xff))) {
    const avail = raw.length - 2
    if (avail < 2 || (avail % 2 !== 0 && avail < 4)) {
      return null
    }
    const aligned = avail - (avail % 2)
    const enc = raw[0] === 0xff ? 'utf-16le' : 'utf-16be'
    const slice = raw.subarray(2, 2 + aligned)
    return decodeWithCharset(slice, enc, true) ?? decodeWithCharset(slice, enc, false)
  }
  const hasUtf8Bom = raw.length >= 3 && raw[0] === 0xef && raw[1] === 0xbb && raw[2] === 0xbf
  const bodyOffset = hasUtf8Bom ? 3 : 0
  if (bodyOffset >= raw.length) {
    return null
  }

  let nulCount = 0
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] === 0) {
      nulCount += 1
    }
  }
  if (!hasUtf8Bom && raw.length >= 4 && nulCount > 0) {
    const evenLen = raw.length & ~1
    const probe = raw.subarray(0, evenLen)
    const guessed = detectUtf16WithoutBom(probe)
    if (guessed !== null) {
      return decodeWithCharset(probe, guessed, true) ?? decodeWithCharset(probe, guessed, false)
    }
  }

  let working: Uint8Array
  if (nulCount === 0) {
    working = bodyOffset === 0 ? raw : raw.subarray(bodyOffset)
  } else if (nulCount * 100 <= raw.length && raw.length >= 16) {
    const stripped = new Uint8Array(raw.length - bodyOffset)
    let w = 0
    for (let i = bodyOffset; i < raw.length; i++) {
      if (raw[i] !== 0) {
        stripped[w++] = raw[i]
      }
    }
    working = stripped.subarray(0, w)
  } else {
    return null
  }
  if (working.length === 0) {
    return null
  }

  const strictUtf8 = decodeWithCharset(working, 'utf-8', true)
  if (strictUtf8 !== null && passesControlThreshold(strictUtf8)) {
    return strictUtf8
  }
  const lossyUtf8 = decodeWithCharset(working, 'utf-8', false)
  if (hasUtf8Bom) {
    return lossyUtf8
  }
  if (lossyUtf8 !== null && isNearValidMultibyteUtf8(working, lossyUtf8)) {
    return lossyUtf8
  }

  const strictGb = decodeWithCharset(working, 'gb18030', true)
  if (strictGb !== null && passesControlThreshold(strictGb)) {
    return strictGb
  }
  if (nulCount === 0 && raw.length >= 4 && raw.length % 2 === 0) {
    const guessed = detectUtf16WithoutBom(raw)
    if (guessed !== null) {
      const decoded = decodeWithCharset(raw, guessed, true)
      if (decoded !== null) {
        return decoded
      }
    }
  }

  const lossyGb = decodeWithCharset(working, 'gb18030', false)
  if (lossyUtf8 === null) {
    return lossyGb
  }
  if (lossyGb === null) {
    return lossyUtf8
  }
  let utf8Bad = 0
  let gbBad = 0
  for (let i = 0; i < lossyUtf8.length; i++) {
    if (lossyUtf8.charCodeAt(i) === 0xfffd) {
      utf8Bad += 1
    }
  }
  for (let i = 0; i < lossyGb.length; i++) {
    if (lossyGb.charCodeAt(i) === 0xfffd) {
      gbBad += 1
    }
  }
  return gbBad < utf8Bad ? lossyGb : lossyUtf8
}

const isReadableCharCode = (code: number): boolean => {
  if ((code >= 0x20 && code <= 0x7e) || code === 0x09 || code === 0x0a || code === 0x0d || code === 0x0c) {
    return true
  }
  if (code >= 0xe000 && code <= 0xf8ff) {
    return false
  }
  return code >= 0x00a0 && code < 0xd800
}

const sanitizeAndVerifyText = (decoded: string): string | null => {
  const withoutBom = stripLeadingBom(decoded)
  if (!withoutBom) {
    return null
  }
  let total = 0
  let disallowedControls = 0
  let replacements = 0
  let sampleChecked = 0
  let sampleReadable = 0
  const out: string[] = []
  let i = 0
  while (i < withoutBom.length) {
    const code = withoutBom.charCodeAt(i)
    if (code >= 0xd800 && code <= 0xdbff) {
      if (i + 1 < withoutBom.length) {
        const next = withoutBom.charCodeAt(i + 1)
        if (next >= 0xdc00 && next <= 0xdfff) {
          out.push(withoutBom.slice(i, i + 2))
          total += 1
          if (sampleChecked < 8192) {
            sampleChecked += 1
            sampleReadable += 1
          }
          i += 2
          continue
        }
      }
      total += 1
      replacements += 1
      i += 1
      continue
    }
    if (code >= 0xdc00 && code <= 0xdfff) {
      total += 1
      replacements += 1
      i += 1
      continue
    }
    total += 1
    if (code === 0xfffd) {
      replacements += 1
      out.push('\uFFFD')
      if (sampleChecked < 8192) {
        sampleChecked += 1
      }
      i += 1
      continue
    }
    if (
      (code < 0x20 && code !== 0x09 && code !== 0x0a && code !== 0x0d && code !== 0x0c) ||
      (code >= 0x7f && code <= 0x9f)
    ) {
      disallowedControls += 1
      if (sampleChecked < 8192) {
        sampleChecked += 1
      }
      i += 1
      continue
    }
    out.push(withoutBom.charAt(i))
    if (sampleChecked < 8192) {
      sampleChecked += 1
      if (isReadableCharCode(code)) {
        sampleReadable += 1
      }
    }
    i += 1
  }
  if (total === 0 || disallowedControls * 100 > total) {
    return null
  }
  if (total < 100 && replacements > 0) {
    return null
  }
  if (replacements * 50 > total) {
    return null
  }
  if (sampleChecked > 0 && sampleReadable * 100 < sampleChecked * 80) {
    return null
  }
  const result = out.join('')
  return result.trim() ? result : null
}

const bytesEqual = (a: Uint8Array, b: Uint8Array): boolean => {
  if (a.length !== b.length) {
    return false
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false
    }
  }
  return true
}

/** 将经严格验证的纯文本字节归一化为 UTF-8 `Uint8Array`；伪装二进制或无需改写时返回 `null`。 */
export const normalizePlainTextBytesForUpload = (
  raw: Uint8Array,
  fileName: string,
  mimeType: string,
  inlineExts: ReadonlySet<string>
): Uint8Array | null => {
  if (raw.length === 0 || raw.length > MAX_PLAIN_TEXT_NORMALIZE_BYTES) {
    return null
  }
  if (!isPlainTextUploadCandidate(fileName, mimeType, inlineExts)) {
    return null
  }
  if (hasBinaryMagic(raw)) {
    return null
  }
  const decoded = decodeForUpload(raw)
  if (decoded === null) {
    return null
  }
  const sanitized = sanitizeAndVerifyText(decoded)
  if (sanitized === null) {
    return null
  }
  const utf8 = new TextEncoder().encode(sanitized)
  if (utf8.length === 0) {
    return null
  }
  const baseMime = mimeType.split(';')[0]?.trim().toLowerCase() ?? ''
  if (bytesEqual(utf8, raw) && baseMime === 'text/plain') {
    return null
  }
  return utf8
}

/** 从 `Blob`/`File` 构造一次性归一化后的 UTF-8 `File`（不改写原对象）。 */
export const normalizePlainTextFileForUpload = async (
  blob: Blob,
  fileName: string,
  inlineExts: ReadonlySet<string>
): Promise<File | null> => {
  if (blob.size <= 0 || blob.size > MAX_PLAIN_TEXT_NORMALIZE_BYTES) {
    return null
  }
  if (!isPlainTextUploadCandidate(fileName, blob.type, inlineExts)) {
    return null
  }
  const raw = new Uint8Array(await blob.arrayBuffer())
  const normalized = normalizePlainTextBytesForUpload(raw, fileName, blob.type, inlineExts)
  if (!normalized) {
    return null
  }
  const copy = new Uint8Array(normalized.byteLength)
  copy.set(normalized)
  return new File([copy.buffer], fileName, { type: 'text/plain; charset=utf-8' })
}
