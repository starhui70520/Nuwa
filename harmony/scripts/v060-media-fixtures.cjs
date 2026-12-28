'use strict'

// Only synthetic bytes. No filesystem, UI, network, credentials or external encoders.
const assert = require('node:assert/strict')
const { randomUUID, createHash } = require('node:crypto')
const { posix } = require('node:path')
const { crc32, deflateSync, inflateSync } = require('node:zlib')
const { sandbox, context } = require('./native-test-runtime.cjs')
const { fakeResponses } = require('./native-test-stream.cjs')

const digest = bytes => createHash('sha256').update(bytes).digest('hex')
const mime = { jpg: 'image/jpeg', png: 'image/png', txt: 'text/plain', pdf: 'application/pdf',
  docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' }

// One 8x8 grayscale JPEG block. Quantization=8, DC category=6, AC=EOB, no EXIF.
// The two one-bit Huffman codes and six signed DC amplitude bits use exactly one byte.
function jpeg(delta) {
  assert.ok(Math.abs(delta) >= 32 && Math.abs(delta) < 64)
  const marker = (id, data) => Buffer.from([255, id, 0, data.length + 2, ...data])
  return Buffer.concat([Buffer.from([255,216]), marker(224, [74,70,73,70,0,1,1,0,0,1,0,1,0,0]),
    marker(219, [0,...Array(64).fill(8)]), marker(192, [8,0,8,0,8,1,1,17,0]),
    marker(196, [0,1,...Array(15).fill(0),6,16,1,...Array(15).fill(0),0]),
    marker(218, [1,1,0,0,63,0]), Buffer.from([(delta < 0 ? 63 + delta : delta) * 2,255,217])])
}

function png(delta) {
  const word = n => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b }
  const chunk = (key, data) => {
    const payload = Buffer.concat([Buffer.from(key), data])
    return Buffer.concat([word(data.length), payload, word(crc32(payload))])
  }
  const pixels = Buffer.from(Array.from({ length: 8 }, () => [0, ...Array(8).fill(128 + delta)]).flat())
  return Buffer.concat([Buffer.from([137,80,78,71,13,10,26,10]),
    chunk('IHDR', Buffer.concat([word(8), word(8), Buffer.from([8,0,0,0,0])])),
    chunk('IDAT', deflateSync(pixels)), chunk('IEND', Buffer.alloc(0))])
}

function pdf(label) {
  assert.match(label, /^[A-Z0-9_-]+$/)
  const content = 'BT /F1 14 Tf 24 120 Td (' + label + ') Tj ET\n'
  const objects = ['<< /Type /Catalog /Pages 2 0 R >>','<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 320 200] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    '<< /Length ' + content.length + ' >>\nstream\n' + content + 'endstream']
  let data = '%PDF-1.4\n'
  const rows = ['0000000000 65535 f ']
  objects.forEach((value, i) => {
    rows.push(String(data.length).padStart(10, '0') + ' 00000 n ')
    data += (i + 1) + ' 0 obj\n' + value + '\nendobj\n'
  })
  const offset = data.length
  return Buffer.from(data + 'xref\n0 6\n' + rows.join('\n') + '\ntrailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n' + offset + '\n%%EOF\n')
}

function docx(zip, text) {
  const files = [
    ['[Content_Types].xml', '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>' +
      '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>'],
    ['_rels/.rels', '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
      '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>'],
    ['word/document.xml', '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">' +
      '<w:body><w:p><w:r><w:t>' + text + '</w:t></w:r></w:p></w:body></w:document>'],
  ]
  return Buffer.from(zip.writeBackupZip(files.map(([name, xml]) => ({ name, data: Buffer.from(xml) }))))
}

function addFixture(env, group, ext, options = {}, byteLength = 0) {
  const label = group + '-' + ext.toUpperCase()
  const mark = 'SYNTH_' + group + '_' + ext.toUpperCase() + '_0723'
  const body = mark + ' 仅用于离线校验。' + '校对两份同名资料，保留准确顺序和完整数字，不要混用版本。'.repeat(2) + '🌿 FIN_' + label
  const text = byteLength ? body + 'x'.repeat(byteLength - Buffer.byteLength(body)) : body
  const delta = { A: -48, B: 48, C: -40, D: 40, E: 56, F: -56 }[group]
  const bytes = ext === 'jpg' ? jpeg(delta) : ext === 'png' ? png(delta) :
    ext === 'docx' ? docx(env.load('./NativeBackupZip'), text) : ext === 'pdf' ? pdf(mark) : Buffer.from(text)
  const file = { id: randomUUID(), name: 'sample.' + ext, size: bytes.length, mimeType: mime[ext],
    isImage: ext === 'jpg' || ext === 'png', purpose: 'user_data', local: true, serverId: null, createdAt: 1700000000000, ...options }
  const path = env.attachments.originalPath(env.ctx, file)
  env.fileIo.dirs.add(posix.dirname(path))
  env.fileIo.data.set(path, Buffer.from(bytes))
  const sha = digest(bytes)
  assert.ok(!env.files.has(sha), 'each fixture must have distinct bytes')
  const item = { label, file, path, sha, ext, text, mark }
  env.files.set(sha, item)
  return item
}

// Only the OS codec boundary is emulated. Synthetic JPEGs already have no metadata.
// NativeChatAttachments still creates, reads, encodes and removes its temporary file.
function createEnv(prior) {
  const image = {
    PropertyKey: { ORIENTATION: 'Orientation' },
    createImageSource(path) {
      const bytes = env.fileIo.data.get(path)
      assert.ok(env.files.get(digest(bytes)).file.isImage)
      return { getImageInfo: async () => ({ size: { width: 8, height: 8 } }), getImageProperty: async () => '1',
        createPixelMap: async () => ({ bytes, release: async () => {} }), release: async () => {} }
    },
    createImagePacker: () => ({
      async packToFile(pixels, fd, opts) {
        assert.equal(opts.format, 'image/jpeg')
        assert.match(fd, /\.upload$/)
        const original = env.files.get(digest(pixels.bytes))
        env.repacked.push(original.label)
        let bytes = pixels.bytes
        if (original.ext === 'png') {
          const gray = inflateSync(bytes.subarray(41, 41 + bytes.readUInt32BE(33)))
          assert.equal(gray.length, 72)
          bytes = jpeg(gray[1] - 128)
          env.conversions.set(digest(bytes), original)
        }
        await env.fileIo.write(fd, bytes)
      }, release: async () => {},
    }),
  }
  const uniformTypeDescriptor = { getUniformDataTypeByFilenameExtension: ext => ext,
    getTypeDescriptor: ext => ({ mimeTypes: [mime[ext.slice(1)]] }) }
  const env = sandbox({ '@kit.ImageKit': { image }, '@kit.ArkData': { uniformTypeDescriptor } })
  Object.assign(env.api, env.load('./NativeReplyBilling'))
  env.ctx = prior?.ctx ?? context()
  env.files = prior?.files ?? new Map()
  env.uploads = prior?.uploads ?? new Map()
  env.repacked = []
  env.conversions = new Map()
  env.mockFailures = []
  env.attachments = new env.api.NativeChatAttachments()
  if (prior) {
    for (const dir of prior.fileIo.dirs) env.fileIo.dirs.add(dir)
    for (const [path, bytes] of prior.fileIo.data) env.fileIo.data.set(path, Buffer.from(bytes))
  }
  return env
}

// The mock server issues an ID only after reading the multipart file selected by
// the real uploader. The wire decoder resolves each ID against this ledger.
function capture(env, ...responses) {
  const sent = fakeResponses(env.http, responses)
  const stream = env.http.createHttp
  env.http.HttpDataType = { STRING: 'STRING' }
  env.http.createHttp = () => Object.assign(stream(), {
    async request(url, options) {
      try {
        return validateMultipart(env, url, options)
      } catch (error) {
        env.mockFailures.push(error)
        throw error
      }
    },
  })
  return sent
}

function validateMultipart(env, url, options) {
  assert.match(url, /\/files$/)
  assert.equal(options.method, 'POST')
  const parts = options.multiFormDataList.filter(f => f.name === 'file')
  assert.equal(parts.length, 1)
  const [part] = parts
  const sha = digest(env.fileIo.data.get(part.filePath))
  const item = env.files.get(sha)
  assert.ok(item, 'multipart file must match known bytes')
  assert.equal(part.remoteFileName, item.file.name)
  assert.equal(part.contentType, item.file.mimeType)
  const id = 'mock-file-' + (env.uploads.size + 1)
  env.uploads.set(id, sha)
  return { responseCode: 200, result: JSON.stringify({ id }) }
}

module.exports = { createEnv, addFixture, capture, digest }
