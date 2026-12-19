/**
 * @file Nuwa 浏览器扩展隔离世界内容脚本桥接模块（Isolated Content Script）。
 *
 * 模块职责：
 * - 注入到目标 Nuwa 页面顶层文档，充当 Service Worker (`background.js`) 与页面主世界 Web 应用之间的安全消息中继。
 * - 接收后台发来的分片数据 (`DSAPP_BEGIN` / `DSAPP_CHUNK`) 重组为 `File`，并通过 `window.postMessage` 向同源主窗口投递探测 (`dsapp:import-probe`) 与导入请求 (`dsapp:import-zip`)。
 *
 * 调用链与依赖：
 * - 上游：由 `background.js` 通过 `chrome.scripting.executeScript` 先注入 `transfer.js` 再注入本脚本，监听 `chrome.runtime.onMessage`。
 * - 下游：通过 `window.postMessage` 与 Nuwa 前端页面导入监听器交互，回传结构化确认或归一化错误码。
 *
 * 核心约束：
 * - 幂等守卫 `globalThis.NuwaImportReceiver` 防止重复注册监听器。
 * - 严格校验 `sender.id === chrome.runtime.id`、`matchesAppUrl(window.location.href, expectedUrl)` 以及页面回执的 `event.origin === origin && event.source === window && data.requestId === requestId`。
 * - 页面错误信息仅白名单透传固定枚举（`invalid-archive` / `import-failed` / `storage-full` / `busy`），防止泄露隐私详情；提交等待超时为 120 秒。
 */
;(() => {
  if (globalThis.NuwaImportReceiver) return
  globalThis.NuwaImportReceiver = true

  const { DEFAULT_APP_URL, validId, matchesAppUrl, receiver, CHUNK } = NuwaTransfer
  const failure = { ok: false, reason: 'transfer-failed' }
  let incoming
  let expiry
  let ready
  let committing = false

  /** 清空分片重组缓冲、已协商就绪的请求 ID 及空闲看门狗定时器。 */
  const discard = () => {
    clearTimeout(expiry)
    incoming = undefined
    ready = undefined
  }
  /** 刷新分片接收阶段的 60 秒空闲超时，超时自动丢弃半途分片释放页面内存。 */
  const renew = () => {
    clearTimeout(expiry)
    expiry = setTimeout(discard, 60_000)
  }
  /**
   * 向同源页面主世界发送 `dsapp:import-probe`（当 `payload === undefined` 时，500ms 超时）或 `dsapp:import-zip`（120s 超时），
   * 并在收到匹配 `requestId` 的回执或触发 `pagehide`/超时后精确回调一次 `sendResponse`，同时彻底清理事件监听。
   */
  const replyToPage = (requestId, payload, name, sendResponse) => {
    const probing = payload === undefined
    const origin = window.location.origin
    const expected = probing ? 'dsapp:import-ready' : 'dsapp:import-result'
    let done = false
    const finish = (result) => {
      if (done) return
      done = true
      clearTimeout(timer)
      window.removeEventListener('message', onResult)
      window.removeEventListener('pagehide', onLeave)
      if (!probing) committing = false
      sendResponse(result)
    }
    const onLeave = () => finish(probing ? failure : { ok: false, reason: 'unconfirmed' })
    const onResult = (event) => {
      if (event.origin !== origin || event.source !== window) return
      const data = event.data
      if (data?.type !== expected || data.requestId !== requestId) return
      if (probing) {
        ready = requestId
        renew()
        finish({ ready: true, id: requestId })
      } else if (data.ok === true && Number.isSafeInteger(data.importedCount) && data.importedCount >= 0) {
        finish({ ok: true, importedCount: data.importedCount })
      } else if (data.ok === false) {
        const reasons = ['invalid-archive', 'import-failed', 'storage-full', 'busy']
        finish({ ok: false, reason: reasons.includes(data.reason) ? data.reason : 'import-failed' })
      }
    }
    const timer = setTimeout(onLeave, probing ? 500 : 120_000)
    window.addEventListener('message', onResult)
    window.addEventListener('pagehide', onLeave)
    try {
      if (probing) {
        window.postMessage({ type: 'dsapp:import-probe', requestId }, origin)
      } else {
        committing = true
        window.postMessage({
          type: 'dsapp:import-zip', requestId, payload, name: name || 'deepseek_data.zip',
        }, origin, payload instanceof ArrayBuffer ? [payload] : [])
      }
    } catch {
      finish(failure)
    }
  }

  /**
   * 监听扩展后台 Service Worker 消息，驱动 `PROBE -> BEGIN -> CHUNK* -> COMMIT / CANCEL` 状态机，并兼容旧版单包 `DSAPP_IMPORT_ZIP`。
   */
  chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender.id !== chrome.runtime.id || !message?.type) return false
    const legacy = message.type === 'DSAPP_IMPORT_ZIP'
    const expectedUrl = legacy ? DEFAULT_APP_URL : message.expectedUrl
    if (!matchesAppUrl(window.location.href, expectedUrl)) return false
    if (committing) {
      sendResponse({ ok: false, reason: 'busy' })
      return false
    }
    if (legacy) {
      // Old workers only ever targeted the default local address.
      if (!Array.isArray(message.bytes) || message.bytes.length > CHUNK) return false
      replyToPage(crypto.randomUUID(), new Uint8Array(message.bytes).buffer, message.name, sendResponse)
      return true
    }
    if (!validId(message.id)) return false
    try {
      if (message.type === 'DSAPP_PROBE') {
        discard()
        replyToPage(message.id, undefined, undefined, sendResponse)
        return true
      }
      if (message.id !== ready) return false
      if (message.type === 'DSAPP_BEGIN') {
        incoming = receiver(message)
        renew()
        sendResponse({ id: message.id, next: 0 })
      } else if (message.type === 'DSAPP_CHUNK' && incoming) {
        const next = incoming.append(message)
        renew()
        sendResponse({ id: message.id, next })
      } else if (message.type === 'DSAPP_COMMIT' && incoming) {
        const file = incoming.finish(message.id)
        discard()
        replyToPage(message.id, file, file.name, sendResponse)
        return true
      } else if (message.type === 'DSAPP_CANCEL') {
        discard()
        sendResponse(failure)
      } else {
        sendResponse(failure)
      }
    } catch {
      discard()
      sendResponse(failure)
    }
    return false
  })
})()
