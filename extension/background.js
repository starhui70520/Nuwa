/**
 * @file Nuwa 浏览器扩展 MV3 Service Worker 后台编排模块。
 *
 * 模块职责：
 * - 监听浏览器下载完成事件，自动识别官方 DeepSeek 导出包并读取本地 ZIP。
 * - 接收弹窗 (`popup.js`) 手动选择的本地 ZIP 分片流并重组为内存 `File`。
 * - 定位或创建目标 Nuwa 标签页，注入隔离内容脚本桥接层 (`transfer.js` + `content.js`)，执行探测 (`DSAPP_PROBE`)、分片传输 (`DSAPP_BEGIN`/`DSAPP_CHUNK`) 与单次提交 (`DSAPP_COMMIT`)。
 *
 * 调用链与依赖：
 * - 上游：`chrome.downloads.onChanged` 自动触发、`popup.js` 通过 `chrome.runtime.sendMessage` (`PUSH_ZIP_*`) 手动触发。
 * - 下游：依赖 `NuwaTransfer` (`transfer.js`) 协议工具，向目标标签页 `content.js` 发送 `DSAPP_*` 消息，并将最终状态写入 `chrome.storage.local`。
 *
 * 核心约束：
 * - 仅持久化传输阶段边界 (`transferPhase`: `staging` | `sending` | `committing`) 与人类可读状态 (`lastStatus`)，绝不持久化 ZIP 内容；Service Worker 重启后对 `committing` 阶段标记为“未确认”且绝不自动重放提交，防止重复导入。
 * - 全局单任务互斥 (`active`)，弹窗分片暂存设置 60 秒空闲超时自动释放。
 */
importScripts('transfer.js')

const {
  DEFAULT_APP_URL, MAX_BYTES, CHUNK, appAddress, approvedApp, isOfficialExport, hostPermission,
  localFileUrl, leaf, matchesAppUrl, receiver, sendChunks, validSize,
} = NuwaTransfer

/** 校验内容脚本返回的导入确认结果是否包含非负安全整数 `importedCount`。 */
const confirmed = (result) =>
  result?.ok === true && Number.isSafeInteger(result.importedCount) && result.importedCount >= 0
/** 将导入结果或结构化失败原因映射为用户可见的中文状态提示文案。 */
const outcomeMessage = (result) => {
  if (confirmed(result)) {
    return result.importedCount === 0
      ? '导入已确认，没有新增或更新的对话'
      : '导入已确认，新增或更新 ' + result.importedCount + ' 条对话'
  }
  switch (result?.reason) {
    case 'invalid-archive': return '导入失败，请检查 ZIP 文件是否完整'
    case 'storage-full': return '导入失败，Nuwa 存储空间不足'
    case 'busy': return 'Nuwa 正在处理其他导入，请稍后再试'
    case 'import-failed': return 'Nuwa 未能完成导入，请查看应用提示'
    case 'unapproved': return '请先确认 Nuwa 接收地址并授予访问权限'
    case 'size': return '文件为空或超过扩展 512 MiB 上限，请在 Nuwa 中直接导入原件'
    case 'read': return '无法自动读取导出包，请检查文件访问权限，或在弹窗中手动选择'
    case 'transfer-failed': return '传输失败，未提交导入。请检查 Nuwa 地址、页面版本和文件，再手动重试'
    default: return '尚未收到导入确认，请先在 Nuwa 核对结果，避免重复导入'
  }
}

const failed = (reason = 'transfer-failed') => ({ ok: false, reason })
/** 将传输终态写入 `chrome.storage.local` 并清空 `transferPhase`。 */
const report = async (result) => {
  const status = outcomeMessage(result)
  await chrome.storage.local.set({ lastStatus: status, transferPhase: null })
  return { ok: confirmed(result), status }
}

/**
 * 在用户通过 Chrome 原生权限框授予自定义主机权限后，完成 `pendingAppUrl` 到正式 `appUrl`/`approvedAppUrl` 的落盘并安全回收旧自定义域名权限。
 * 解决 Chrome 弹出原生权限气泡时自动销毁扩展弹窗 (`popup.html`) 导致后续保存逻辑中断的问题。
 */
const finalizePendingApp = async (addedOrigins) => {
  const { pendingAppUrl } = await chrome.storage.local.get(['pendingAppUrl'])
  if (pendingAppUrl === undefined) return false
  const address = appAddress(pendingAppUrl)
  if (!address) {
    await chrome.storage.local.remove('pendingAppUrl')
    return false
  }
  const requiredOrigin = hostPermission(address).origins[0]
  if (address !== DEFAULT_APP_URL && Array.isArray(addedOrigins) &&
      !addedOrigins.includes(requiredOrigin) && !addedOrigins.includes('<all_urls>')) {
    return false
  }
  if (address !== DEFAULT_APP_URL && !await chrome.permissions.contains(hostPermission(address))) {
    return false
  }
  const previous = await approvedApp()
  await chrome.storage.local.set({
    appUrl: address,
    approvedAppUrl: address,
    lastStatus: '已更新接收地址',
  })
  await chrome.storage.local.remove('pendingAppUrl')
  if (previous && previous !== DEFAULT_APP_URL &&
      hostPermission(previous).origins[0] !== requiredOrigin &&
      hostPermission(previous).origins[0] !== hostPermission(DEFAULT_APP_URL).origins[0]) {
    await chrome.permissions.remove(hostPermission(previous)).catch(() => {})
  }
  return true
}

chrome.permissions?.onAdded?.addListener((permissions) => {
  void finalizePendingApp(permissions?.origins).catch(() => {})
})

/**
 * Service Worker 冷启动自检协程：
 * 若上次进程在传输中途被回收，按所处阶段区分“未提交失败”与“已提交未确认”，补齐已授权的 `pendingAppUrl` 并清理遗留字段 `lastExport`。
 */
// Only persist the delivery boundary. A restarted worker cannot replay an archive.
const restored = (async () => {
  const { transferPhase } = await chrome.storage.local.get(['transferPhase'])
  if (transferPhase) await report(failed(transferPhase === 'committing' ? 'unconfirmed' : 'transfer-failed'))
  await finalizePendingApp()
  await chrome.storage.local.remove('lastExport')
})().catch(() => {})

/**
 * 查找并复用同源同基路径（兼容 SPA `#/...` Hash 与前端子路由）的已打开 Nuwa 标签页，不存在时新建标签页并等待加载至 `complete` 状态（最长 30 秒超时）。
 */
const openApp = async (address) => {
  const tabs = await chrome.tabs.query({ url: hostPermission(address).origins })
  const existing = tabs.find((tab) => matchesAppUrl(tab.url, address) && tab.id != null)
  const tab = existing
    ? await chrome.tabs.update(existing.id, { active: true })
    : await chrome.tabs.create({ url: address })
  if (tab?.id == null) throw new Error('Tab unavailable')
  if (tab.status !== 'complete') {
    await new Promise((resolve, reject) => {
      const finish = (error) => {
        clearTimeout(timer)
        chrome.tabs.onUpdated.removeListener(updated)
        chrome.tabs.onRemoved.removeListener(removed)
        if (error) reject(error)
        else resolve()
      }
      const updated = (tabId, info) => {
        if (tabId === tab.id && info.status === 'complete') finish()
      }
      const removed = (tabId) => { if (tabId === tab.id) finish(new Error('Tab closed')) }
      const timer = setTimeout(() => finish(new Error('Tab timeout')), 30_000)
      chrome.tabs.onUpdated.addListener(updated)
      chrome.tabs.onRemoved.addListener(removed)
      chrome.tabs.get(tab.id).then((current) => updated(tab.id, current), finish)
    })
  }
  return tab.id
}

/**
 * 在每次跨上下文交互前后复核目标标签页仍位于已批准的同源基路径下、加载完成且用户授权未发生漂移或撤销。
 */
const checkTarget = async (tabId, address) => {
  const tab = await chrome.tabs.get(tabId)
  if (!matchesAppUrl(tab.url, address) || tab.status !== 'complete' || await approvedApp() !== address) {
    throw new Error('Receiver changed')
  }
}

const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

/**
 * 向目标标签页顶层 frame (`frameIds: [0]`) 注入传输脚本，绑定 `documentId` 并轮询最多 20 次（间隔 150ms）等待页面应用挂载及 IndexedDB 就绪。
 * 若页面正在执行其他导入（返回 `reason: 'busy'`），返回 `null` 交由上层提示稍后重试。
 */
const connect = async (id, address) => {
  const tabId = await openApp(address)
  await checkTarget(tabId, address)
  const [injected] = await chrome.scripting.executeScript({
    target: { tabId, frameIds: [0] },
    files: ['transfer.js', 'content.js'],
  })
  const target = injected?.documentId ? { documentId: injected.documentId } : { frameId: 0 }
  const send = (type, fields) => chrome.tabs.sendMessage(tabId, { ...fields, type, id, expectedUrl: address }, target)
  // Injection is complete, but the app may still be mounting or opening IndexedDB.
  for (let attempt = 0; attempt < 20; attempt++) {
    await checkTarget(tabId, address)
    const ready = await send('DSAPP_PROBE').catch(() => null)
    if (ready?.reason === 'busy') return null
    if (ready?.ready === true && ready.id === id) {
      return { send, check: () => checkTarget(tabId, address) }
    }
    if (attempt < 19) await delay(150)
  }
  throw new Error('Page bridge unavailable')
}

/**
 * 执行完整的单文件跨标签页可靠投递事务：`BEGIN -> CHUNK* -> COMMIT`。
 * 一旦发出 `DSAPP_COMMIT` (`submitted = true`)，若通道异常断开且无法证明接收端不存在，则返回 `unconfirmed` 而非自动重试；若在提交前中断，则在 `finally` 发送 `DSAPP_CANCEL` 释放内容脚本缓冲。
 */
const deliver = async (file, address, id) => {
  let receiver
  let submitted = false
  try {
    if (!validSize(file.size)) return failed('size')
    if (!address || address !== await approvedApp()) return failed('unapproved')
    receiver = await connect(id, address)
    if (!receiver) return failed('busy')
    await receiver.check()
    const start = await receiver.send('DSAPP_BEGIN', { name: file.name, size: file.size })
    if (start?.id !== id || start.next !== 0) return failed()
    await sendChunks(file, id, async (chunk) => {
      await receiver.check()
      return receiver.send('DSAPP_CHUNK', chunk)
    })
    await receiver.check()
    await chrome.storage.local.set({ transferPhase: 'committing', lastStatus: '正在等待 Nuwa 确认导入结果' })
    const result = receiver.send('DSAPP_COMMIT')
    submitted = true
    return await result
  } catch (error) {
    // A closed port after delivery is ambiguous. Never resend a commit automatically.
    const noReceiver = /receiving end does not exist|no tab with id|message length exceeded/i.test(String(error))
    return failed(submitted && !noReceiver ? 'unconfirmed' : 'transfer-failed')
  } finally {
    if (receiver && !submitted) {
      try { await receiver.send('DSAPP_CANCEL') } catch { /* Page already gone. */ }
    }
  }
}

let active
let expiry
/** 释放当前全局活动传输锁与弹窗暂存超时定时器。 */
const release = () => {
  clearTimeout(expiry)
  active = undefined
}
/** 刷新弹窗分片暂存 60 秒看门狗；若弹窗中途关闭未发结束信号则自动释放锁并记录失败。 */
const renew = () => {
  clearTimeout(expiry)
  expiry = setTimeout(() => {
    release()
    void report(failed()).catch(() => {})
  }, 60_000)
}

/**
 * 在全局互斥锁保护下加载归档文件并调用 `deliver` 投递至目标地址，统一落盘状态报告并确保锁释放。
 */
const withDelivery = async (load, address, id) => {
  clearTimeout(expiry)
  active = { id }
  try {
    await chrome.storage.local.set({ transferPhase: 'sending', lastStatus: '正在传输 ZIP，尚未提交导入' })
    let file
    try {
      file = await load()
    } catch (error) {
      return await report(failed(error?.reason === 'size' ? 'size' : 'read'))
    }
    const result = await deliver(file, address, id)
    return await report(result)
  } finally {
    release()
  }
}

const sizeLimitError = () => Object.assign(new Error('Archive size out of range'), { reason: 'size' })

/**
 * 以 `MAX_BYTES` (`512 MiB`) 硬上限流式读取本地归档文件，防止 `DownloadItem.fileSize <= 0`（如 `-1` 分块流未知大小）时超大文件撑爆 Service Worker 内存。
 */
const readBoundedFile = async (url, name) => {
  const response = await fetch(url, { redirect: 'error', cache: 'no-store', credentials: 'omit' })
  if (!response.ok) throw new Error('Read failed')
  const declared = Number(response.headers?.get?.('content-length'))
  if (Number.isFinite(declared) && declared > MAX_BYTES) {
    await response.body?.cancel?.().catch(() => {})
    throw sizeLimitError()
  }
  if (response.body && typeof response.body.getReader === 'function') {
    const reader = response.body.getReader()
    const parts = []
    let total = 0
    try {
      while (true) {
        const { done, value } = await reader.read()
        if (done) break
        if (!value?.byteLength) continue
        total += value.byteLength
        if (total > MAX_BYTES) {
          await reader.cancel().catch(() => {})
          throw sizeLimitError()
        }
        parts.push(new Blob([value]))
      }
    } finally {
      reader.releaseLock()
    }
    if (!validSize(total)) throw sizeLimitError()
    return new File(parts, name, { type: 'application/zip' })
  }
  const blob = await response.blob()
  if (!validSize(blob.size)) throw sizeLimitError()
  return new File([blob], name, { type: 'application/zip' })
}

/**
 * 处理 `chrome.downloads.onChanged` 完成事件：
 * 识别官方 DeepSeek 导出 ZIP，校验授权地址与体积上限后，通过 `readBoundedFile(file:///)` 有界流式读取本地归档并触发自动投递。
 */
const download = async (delta) => {
  if (delta.state?.current !== 'complete') return
  await restored
  const [item] = await chrome.downloads.search({ id: delta.id })
  if (!isOfficialExport(item)) return
  const address = await approvedApp()
  if (active) return
  if (!address) return report(failed('unapproved'))
  if (item.fileSize === 0 || item.fileSize > MAX_BYTES) return report(failed('size'))
  return withDelivery(
    () => readBoundedFile(localFileUrl(item.filename), leaf(item.filename)),
    address,
    crypto.randomUUID(),
  )
}

chrome.downloads.onChanged.addListener((delta) => download(delta).catch(() => {}))

/**
 * 处理来自扩展弹窗 (`popup.html`) 的 `PUSH_ZIP_*` 状态查询、分片上传及旧版单包兼容请求。
 * 绑定 `sender.documentId` 防止多个弹窗实例交叉污染分片流。
 */
const popupMessage = async (message, sender) => {
  await restored
  if (message.type === 'PUSH_ZIP_FINALIZE_APP') {
    const ok = await finalizePendingApp()
    const { lastStatus } = await chrome.storage.local.get(['lastStatus'])
    return { ok, status: lastStatus }
  }
  if (message.type === 'PUSH_ZIP_STATUS') {
    const { lastStatus } = await chrome.storage.local.get(['lastStatus'])
    return { status: lastStatus }
  }
  if (message.type === 'PUSH_ZIP_BEGIN' || message.type === 'PUSH_ZIP_BYTES') {
    const address = await approvedApp()
    if (active) return { ok: false, status: outcomeMessage(failed('busy')) }
    // Old popups do not display a destination. Never send their files to a custom address.
    const expected = message.type === 'PUSH_ZIP_BEGIN' ? message.expectedUrl : NuwaTransfer.DEFAULT_APP_URL
    if (!address || address !== expected) {
      return report(failed('unapproved'))
    }
    if (message.type === 'PUSH_ZIP_BYTES') {
      if (!Array.isArray(message.bytes) || message.bytes.length > CHUNK) return report(failed())
      return withDelivery(() => new File([new Uint8Array(message.bytes)], leaf(message.name)), address, crypto.randomUUID())
    }
    if (!validSize(message.size)) return report(failed('size'))
    let incoming
    try {
      incoming = receiver(message)
    } catch {
      return report(failed())
    }
    active = { incoming, address, documentId: sender.documentId, id: message.id }
    renew()
    await chrome.storage.local.set({ transferPhase: 'staging', lastStatus: '正在读取本地 ZIP，请保持弹窗打开' })
    return { id: message.id, next: 0 }
  }
  if (!active?.incoming || active.id !== message.id || active.documentId !== sender.documentId) {
    return { ok: false, status: outcomeMessage(failed()) }
  }
  let file
  try {
    if (message.type === 'PUSH_ZIP_CHUNK') {
      const next = active.incoming.append(message)
      renew()
      return { id: active.id, next }
    }
    if (message.type !== 'PUSH_ZIP_FINISH') throw new Error('Cancelled')
    file = active.incoming.finish(message.id)
  } catch {
    release()
    return report(failed())
  }
  return withDelivery(() => file, active.address, active.id)
}

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (sender.id !== chrome.runtime.id || sender.url !== chrome.runtime.getURL('popup.html') ||
      typeof message?.type !== 'string' || !message.type.startsWith('PUSH_ZIP_')) return false
  popupMessage(message, sender)
    .then(sendResponse)
    .catch(() => sendResponse({ ok: false, status: outcomeMessage(null) }))
  return true
})
