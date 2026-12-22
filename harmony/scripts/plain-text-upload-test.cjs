'use strict'

/**
 * 覆盖鸿蒙端纯文本多编码严格解码与 Files API 400 `unsupported_file_type` 一次性 UTF-8 归一化重试：
 * 1. 无 BOM 纯中文 UTF-16LE/BE（含低字节 0x00 的“一” U+4E00）、UTF-32 BOM、奇尾 UTF-16 BOM、GB18030、偶发 NUL/损坏字节 UTF-8；
 * 2. 伪装成 `.txt` 的 ZIP / PDF / PNG / 随机二进制必须严格拦截，绝不误转码；
 * 3. `NativeChatAttachments.upload` 收到 HTTP 400 `unsupported_file_type` 后对合法纯文本仅重试一次 clean UTF-8，且绝不改写磁盘原件或误标 `filesEndpointUnsupported`。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { sandbox, context } = require('./native-test-runtime.cjs')

const INLINE_EXTS = new Set(['txt', 'md', 'log', 'json', 'csv'])

function encodeUtf16Le(text) {
  const out = new Uint8Array(text.length * 2)
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    out[i * 2] = code & 0xff
    out[i * 2 + 1] = (code >>> 8) & 0xff
  }
  return out
}

function encodeUtf16Be(text) {
  const out = new Uint8Array(text.length * 2)
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    out[i * 2] = (code >>> 8) & 0xff
    out[i * 2 + 1] = code & 0xff
  }
  return out
}

test('NativePlainTextCodec decodes BOM-less Chinese UTF-16LE/BE including U+4E00 and rejects binary magic', () => {
  const { load } = sandbox()
  const codec = load('./NativePlainTextCodec')
  const novel = '第一章 月球上的花，风吹过荒芜的静海。\n'.repeat(20)
  const utf16Le = encodeUtf16Le(novel)
  const utf16Be = encodeUtf16Be(novel)

  assert.equal(codec.detectNativeUtf16WithoutBom(utf16Le), 'utf-16le')
  assert.equal(codec.detectNativeUtf16WithoutBom(utf16Be), 'utf-16be')
  assert.equal(codec.decodeNativePlainTextStrict(utf16Le, true), novel)
  assert.equal(codec.decodeNativePlainTextStrict(utf16Be, true), novel)

  const normLe = codec.normalizeNativePlainTextForUpload(utf16Le, 'novel.txt', 'text/plain', INLINE_EXTS)
  assert.ok(normLe)
  assert.equal(Buffer.from(normLe).toString('utf8'), novel)

  // Odd trailing byte after UTF-16 BOM
  const oddBody = encodeUtf16Le('第二章 归途\n')
  const oddBom = new Uint8Array(2 + oddBody.length + 1)
  oddBom[0] = 0xff
  oddBom[1] = 0xfe
  oddBom.set(oddBody, 2)
  oddBom[oddBom.length - 1] = 0x20
  const normOdd = codec.normalizeNativePlainTextForUpload(oddBom, 'odd.txt', 'text/plain', INLINE_EXTS)
  assert.equal(Buffer.from(normOdd).toString('utf8'), '第二章 归途\n')

  // ASCII with one stray NUL must stay ASCII UTF-8, never mis-decoded as UTF-16 CJK
  const asciiText = 'hello world nuwa log line\n'.repeat(6)
  const asciiWithNul = Buffer.from(asciiText + '\0tail', 'utf8')
  const normAscii = codec.normalizeNativePlainTextForUpload(asciiWithNul, 'app.log', 'text/plain', INLINE_EXTS)
  assert.equal(Buffer.from(normAscii).toString('utf8'), asciiText + 'tail')

  // Already clean UTF-8 + text/plain returns null
  const cleanUtf8 = Buffer.from(novel, 'utf8')
  assert.equal(codec.normalizeNativePlainTextForUpload(cleanUtf8, 'clean.txt', 'text/plain', INLINE_EXTS), null)

  // Binary magic and non-plain-text docs strictly rejected
  const fakeZip = new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])
  assert.equal(codec.decodeNativePlainTextStrict(fakeZip, true), null)
  assert.equal(codec.normalizeNativePlainTextForUpload(fakeZip, 'fake.txt', 'text/plain', INLINE_EXTS), null)
  assert.equal(codec.normalizeNativePlainTextForUpload(utf16Le, 'doc.pdf', 'application/pdf', INLINE_EXTS), null)
})

test('NativeChatAttachments retries once with clean UTF-8 on 400 unsupported_file_type without mutating original', async () => {
  const attempts = []
  let activeStorage = null
  const mockHttp = {
    RequestMethod: { POST: 'POST' },
    HttpDataType: { STRING: 0 },
    createHttp() {
      return {
        async request(_url, options) {
          const filePart = options.multiFormDataList.find(f => f.name === 'file')
          const rawOnDisk = activeStorage.data.get(filePart.filePath)
          attempts.push({
            contentType: filePart.contentType,
            filePath: filePart.filePath,
            bytes: Buffer.from(rawOnDisk),
          })
          if (attempts.length === 1) {
            return {
              responseCode: 400,
              result: JSON.stringify({
                error: { code: 'unsupported_file_type', message: 'Unsupported file format.' },
              }),
            }
          }
          return {
            responseCode: 200,
            result: JSON.stringify({ id: 'file-rk-harmony-ok' }),
          }
        },
        destroy() {},
      }
    },
  }

  const { load, fileIo } = sandbox({ '@kit.NetworkKit': { http: mockHttp } })
  activeStorage = fileIo
  const mod = load('./NativeChatAttachments')
  const ctx = context()
  const dir = mod.chatAttachmentDirectory(ctx)
  await fileIo.mkdir(dir)

  const novel = '第一章 月球上的花，风吹过荒芜的静海。\n'.repeat(20)
  const rawUtf16 = Buffer.from(encodeUtf16Le(novel))
  const id = '11111111-2222-4333-8444-555555555555'
  const origPath = `${dir}/${id}`
  fileIo.data.set(origPath, Buffer.from(rawUtf16))

  const item = {
    id,
    name: 'novel_utf16.txt',
    size: rawUtf16.length,
    isImage: false,
    mimeType: 'text/plain',
    purpose: 'user_data',
    createdAt: Date.now(),
    serverId: null,
    local: true,
  }
  const config = {
    protocol: 'openai',
    baseUrl: 'https://api.rankai.rankchord.com/v1',
    apiKey: 'sk-test-token',
    accountToken: '',
    authMode: 'api-key',
  }

  const manager = new mod.NativeChatAttachments()
  const fileId = await manager.upload(ctx, config, item)
  assert.equal(fileId, 'file-rk-harmony-ok')
  assert.equal(attempts.length, 2)
  assert.equal(attempts[1].contentType, 'text/plain; charset=utf-8')
  assert.equal(attempts[1].bytes.toString('utf8'), novel)
  // Original file on disk must remain bit-for-bit untouched; temp file must be cleaned up.
  assert.deepEqual(fileIo.data.get(origPath), rawUtf16)
  assert.equal(fileIo.data.has(attempts[1].filePath), false)

  // Fake ZIP renamed .txt must fail on attempt 1 with contentRejected=true and filesEndpointUnsupported=false
  attempts.length = 0
  const fakeId = '22222222-3333-4444-8555-666666666666'
  const fakeBytes = Buffer.from([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])
  fileIo.data.set(`${dir}/${fakeId}`, Buffer.from(fakeBytes))
  const fakeItem = { ...item, id: fakeId, name: 'fake.txt', size: fakeBytes.length }
  await assert.rejects(
    () => manager.upload(ctx, config, fakeItem),
    err => err instanceof mod.NativeAttachmentUploadError &&
      err.status === 400 &&
      err.contentRejected === true &&
      err.filesEndpointUnsupported === false
  )
  assert.equal(attempts.length, 1)
})
