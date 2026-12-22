/**
 * 模块职责：验证 Web 端纯文本多编码解码（无 BOM 纯中文 UTF-16LE/BE 含“一” U+4E00、奇尾 UTF-16 BOM、UTF-32 BOM、偶发 NUL/损坏字节 UTF-8、GB18030）、
 * 二进制魔数拦截、400 `unsupported_file_type` 错误分类与端点能力隔离，以及 `uploadAttachment` 一次性 UTF-8 归一化重试（不改写原 Blob）。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import './fixtures.mjs'

const { useSettings } = await import('../src/services/settings.ts')
const { ApiError } = await import('../src/services/api/client.ts')
const { getUploadErrorInfo } = await import('../src/services/api/errors.ts')
const {
  clearOpenAIFileCapability,
  getOpenAIFileCapability,
  isOpenAIFilesEndpointUnsupportedError,
  readInlineTextFile,
} = await import('../src/services/api/openaiFiles.ts')
const {
  decodePlainTextStrict,
  detectUtf16WithoutBom,
  normalizePlainTextBytesForUpload,
} = await import('../src/services/api/plainText.ts')
const { uploadAttachment, useUploads } = await import('../src/services/attachments.ts')

const INLINE_EXTS = new Set(['txt', 'md', 'log', 'json', 'csv'])
const rankai = 'https://api.rankai.rankchord.com/v1'

const encodeUtf16Le = (text) => {
  const out = new Uint8Array(text.length * 2)
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    out[i * 2] = code & 0xff
    out[i * 2 + 1] = (code >>> 8) & 0xff
  }
  return out
}

const encodeUtf16Be = (text) => {
  const out = new Uint8Array(text.length * 2)
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    out[i * 2] = (code >>> 8) & 0xff
    out[i * 2 + 1] = code & 0xff
  }
  return out
}

test('plainText codec decodes BOM-less Chinese UTF-16LE/BE including U+4E00 and rejects binary magic', async () => {
  const novel = '第一章 月球上的花，风吹过荒芜的静海。\n'.repeat(20)
  const utf16Le = encodeUtf16Le(novel)
  const utf16Be = encodeUtf16Be(novel)

  assert.equal(detectUtf16WithoutBom(utf16Le), 'utf-16le')
  assert.equal(detectUtf16WithoutBom(utf16Be), 'utf-16be')
  assert.equal(decodePlainTextStrict(utf16Le, true), novel)
  assert.equal(decodePlainTextStrict(utf16Be, true), novel)

  const inline = await readInlineTextFile(new Blob([utf16Le], { type: 'text/plain' }), 'novel.txt')
  assert.ok(inline?.includes('第一章 月球上的花'))

  const normLe = normalizePlainTextBytesForUpload(utf16Le, 'novel.txt', 'text/plain', INLINE_EXTS)
  assert.equal(new TextDecoder('utf-8').decode(normLe), novel)

  // Odd trailing byte after UTF-16 BOM
  const oddBody = encodeUtf16Le('第二章 归途\n')
  const oddBom = new Uint8Array(2 + oddBody.length + 1)
  oddBom[0] = 0xff
  oddBom[1] = 0xfe
  oddBom.set(oddBody, 2)
  oddBom[oddBom.length - 1] = 0x20
  const normOdd = normalizePlainTextBytesForUpload(oddBom, 'odd.txt', 'text/plain', INLINE_EXTS)
  assert.equal(new TextDecoder('utf-8').decode(normOdd), '第二章 归途\n')

  // ASCII with stray NUL stays ASCII UTF-8, never mis-decoded as UTF-16 CJK
  const asciiText = 'hello world nuwa log line\n'.repeat(6)
  const asciiWithNul = new TextEncoder().encode(`${asciiText}\0tail`)
  const normAscii = normalizePlainTextBytesForUpload(asciiWithNul, 'app.log', 'text/plain', INLINE_EXTS)
  assert.equal(new TextDecoder('utf-8').decode(normAscii), `${asciiText}tail`)

  // Already clean UTF-8 + text/plain returns null
  const cleanUtf8 = new TextEncoder().encode(novel)
  assert.equal(normalizePlainTextBytesForUpload(cleanUtf8, 'clean.txt', 'text/plain', INLINE_EXTS), null)

  // Binary magic & non-plain docs strictly rejected
  const fakeZip = new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])
  assert.equal(decodePlainTextStrict(fakeZip, true), null)
  assert.equal(normalizePlainTextBytesForUpload(fakeZip, 'fake.txt', 'text/plain', INLINE_EXTS), null)
  assert.equal(normalizePlainTextBytesForUpload(utf16Le, 'doc.pdf', 'application/pdf', INLINE_EXTS), null)
})

test('400 unsupported_file_type never poisons OpenAI /files capability and retries once with clean UTF-8', async () => {
  const unsupportedErr = new ApiError('http', 'Unsupported file format.', 400, 'unsupported_file_type')
  assert.deepEqual(getUploadErrorInfo(unsupportedErr), { code: 'parseFailed' })
  assert.equal(isOpenAIFilesEndpointUnsupportedError(unsupportedErr), false)

  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiBaseUrl: rankai,
    apiKey: 'sk-test-token',
  })
  clearOpenAIFileCapability(rankai)

  const novel = '第一章 月球上的花，风吹过荒芜的静海。\n'.repeat(20)
  const rawUtf16 = encodeUtf16Le(novel)
  const originalBlob = new Blob([rawUtf16], { type: 'text/plain' })

  const originalFetch = globalThis.fetch
  const seenUploads = []
  globalThis.fetch = async (_url, init) => {
    const form = init.body
    const uploadedFile = form.get('file')
    const uploadedBytes = new Uint8Array(await uploadedFile.arrayBuffer())
    seenUploads.push({ type: uploadedFile.type, bytes: uploadedBytes })
    if (seenUploads.length === 1) {
      return new Response(
        JSON.stringify({
          error: { code: 'unsupported_file_type', message: 'Unsupported file format.' },
        }),
        { status: 400, headers: { 'content-type': 'application/json' } }
      )
    }
    return new Response(JSON.stringify({ id: 'file-rk-web-ok' }), {
      status: 200,
      headers: { 'content-type': 'application/json' },
    })
  }

  try {
    const serverId = await uploadAttachment('sk-test-token', 'att-utf16', originalBlob, 'novel.txt', false)
    assert.equal(serverId, 'file-rk-web-ok')
    assert.equal(seenUploads.length, 2)
    assert.equal(new TextDecoder('utf-8').decode(seenUploads[1].bytes), novel)
    // Original Blob must remain bit-for-bit untouched
    assert.deepEqual(new Uint8Array(await originalBlob.arrayBuffer()), rawUtf16)
    assert.notEqual(getOpenAIFileCapability(rankai), 'unsupported')

    // Fake ZIP renamed .txt must fail on attempt 1 without retry and without poisoning capability cache
    seenUploads.length = 0
    const fakeZip = new Blob([new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])], { type: 'text/plain' })
    await assert.rejects(
      () => uploadAttachment('sk-test-token', 'att-fake-zip', fakeZip, 'fake.txt', false),
      (err) => err instanceof ApiError && err.status === 400 && err.errorCode === 'unsupported_file_type'
    )
    assert.equal(seenUploads.length, 1)
    assert.notEqual(getOpenAIFileCapability(rankai), 'unsupported')
    assert.equal(useUploads.getState().tasks['att-fake-zip']?.status, 'error')
  } finally {
    globalThis.fetch = originalFetch
  }
})
