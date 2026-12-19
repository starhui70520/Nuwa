'use strict'

/**
 * 模块职责：在宿主机 Node 测试环境中模拟 HarmonyOS `@kit.BasicServicesKit` `zlib.createZip()` 原生无头 DEFLATE（`windowBits = -15`）流式解压接口。
 * 调用链与依赖：被 `archive-compat-test.cjs` 与 `backup-zip64-test.cjs` 注入沙箱 `@kit.BasicServicesKit` 以驱动生产模块 `NativeBackupZip`；底层委托 Node `node:zlib`（`inflateRawSync` / `createInflateRaw`）。
 * 核心约束：
 * 1. 强制断言 `inflateInit2` 传入 `-15`（原始无头 ZIP DEFLATE），单块输入小于 64 KiB 时限制解压输出不超过 16 MiB 防御测试期压缩炸弹。
 * 2. 按调用方 `availableOut` 步进吐出解压字节并实时维护 `getZStream()` 剩余输入/输出计数，确保与设备侧 HarmonyOS `zlib` 状态机契约一致。
 */
const assert = require('node:assert/strict')
const zlib = require('node:zlib')
const { finished } = require('node:stream/promises')
const MiB = 1024 * 1024
const inputBytes = 64 * 1024

/** 创建单个有状态原始 DEFLATE 解压器桩实例，适配 HarmonyOS `zlib` 异步 `inflateInit2` / `inflate` / `getZStream` / `inflateEnd` 协议。 */
function makeInflater() {
  let stream
  let output = Buffer.alloc(0)
  let ended = false
  let state
  let failure
  return {
    inflateInit2: async (_state, width) => { assert.equal(width, -15); return 0 },
    async inflate(req) {
      let availableIn = req.availableIn
      if (!output.length && !ended) {
        const input = Buffer.from(req.nextIn)
        if (!stream && input.length < inputBytes) {
          const full = zlib.inflateRawSync(input, { info: true, maxOutputLength: 16 * MiB })
          output = full.buffer
          availableIn -= full.engine.bytesWritten
          ended = true
        } else {
          if (!stream) {
            stream = zlib.createInflateRaw()
            stream.on('error', error => { failure = error })
            stream.on('data', chunk => { output = output.length ? Buffer.concat([output, chunk]) : chunk })
          }
          const before = stream.bytesWritten
          if (input.length === inputBytes) {
            await new Promise((resolve, reject) => {
              const failed = error => reject(error)
              stream.once('error', failed)
              stream.write(input, () => {
                stream.removeListener('error', failed)
                resolve()
              })
            })
          } else {
            stream.end(input)
            await finished(stream)
            ended = true
          }
          availableIn -= stream.bytesWritten - before
        }
      }
      if (failure) throw failure
      const count = Math.min(output.length, req.availableOut)
      new Uint8Array(req.nextOut).set(output.subarray(0, count))
      output = output.subarray(count)
      state = { availableOut: req.availableOut - count, availableIn }
      return ended && !output.length ? 1 : 0
    },
    getZStream: async () => state,
    inflateEnd: async () => { stream?.destroy() },
  }
}

module.exports = {
  createZip: async () => makeInflater(), ReturnStatus: { OK: 0, STREAM_END: 1 },
  CompressFlushMode: { NO_FLUSH: 0 },
}
