/**
 * @file Nuwa 浏览器扩展弹窗交互控制脚本 (`popup.html`)。
 *
 * 模块职责：
 * - 展示并管理 Nuwa 接收端地址配置，引导用户对自定义域名执行确认与 `chrome.permissions` 最小主机权限授权（切换地址时自动回收不再使用的旧主机权限）。
 * - 提供手动选择本地 DeepSeek 导出 ZIP 的入口，按 192 KiB 分片将文件流式推送至后台 Service Worker (`PUSH_ZIP_BEGIN` / `PUSH_ZIP_CHUNK` / `PUSH_ZIP_FINISH`) 并实时展示传输与导入确认状态。
 *
 * 调用链与依赖：
 * - 上游：`popup.html` 先加载 `transfer.js` 暴露 `NuwaTransfer`，再加载本脚本绑定 DOM 事件。
 * - 下游：通过 `chrome.runtime.sendMessage` 与 `background.js` 通信，读写 `chrome.storage.local` 及 `chrome.permissions`。
 *
 * 核心约束：
 * - 分片读取期间必须保持弹窗打开；一旦发出 `PUSH_ZIP_FINISH` (`submitted = true`) 后若连接中断，绝不发送 `PUSH_ZIP_CANCEL`，改为提示用户在 Nuwa 页面核对结果。
 */
const { DEFAULT_APP_URL, appAddress, approvedApp, hostPermission, sendChunks, validSize } = NuwaTransfer
const statusEl = document.getElementById('status')
const fileInput = document.getElementById('fileInput')
const addressInput = document.getElementById('appUrl')
const currentApp = document.getElementById('currentApp')
const pickZip = document.getElementById('pickZip')
const saveApp = document.getElementById('saveApp')
const resetApp = document.getElementById('resetApp')
const openApp = document.getElementById('openApp')
const confirmPanel = document.getElementById('confirmPanel')
const confirmAddressText = document.getElementById('confirmAddress')
const confirmGrant = document.getElementById('confirmGrant')
const cancelConfirm = document.getElementById('cancelConfirm')
const request = (type, fields) => chrome.runtime.sendMessage({ ...fields, type })
const showError = () => { statusEl.textContent = '无法读取设置，请检查扩展权限' }
/** 当前在弹窗 DOM 内等待用户二次确认的自定义接收地址；不用于授权落盘。 */
let confirmingAddress = null

/** 隐藏弹窗内自定义地址二次确认面板并恢复按钮可用状态（不修改 storage）。 */
const hideConfirmation = () => {
  confirmingAddress = null
  confirmPanel.hidden = true
  confirmAddressText.textContent = ''
  confirmGrant.disabled = cancelConfirm.disabled = false
}

/** 同步刷新输入框地址、收敛待定授权地址提示及文件选择/打开按钮的可用状态。 */
const displayAddress = async () => {
  const { pendingAppUrl } = await chrome.storage.local.get(['pendingAppUrl'])
  if (pendingAppUrl !== undefined) {
    const pending = appAddress(pendingAppUrl)
    if (pending && (pending === DEFAULT_APP_URL || await chrome.permissions.contains(hostPermission(pending)))) {
      await request('PUSH_ZIP_FINALIZE_APP').catch(() => {})
    } else if (pendingAppUrl !== confirmingAddress) {
      // 仍在本弹窗等待用户点击 DOM 确认按钮的地址不得被启动清理误删。
      await chrome.storage.local.remove('pendingAppUrl')
    }
  }
  const { appUrl } = await chrome.storage.local.get(['appUrl'])
  const address = await approvedApp()
  addressInput.value = appAddress(appUrl) ?? DEFAULT_APP_URL
  currentApp.textContent = address ? '接收地址 ' + address : '请重新确认接收地址并授予权限'
  pickZip.disabled = openApp.disabled = !address
}

/**
 * 将已无需二次授权的地址（默认本机地址或已获 Chrome 授权的自定义地址）落盘，并回收不再使用的旧自定义域名权限。
 */
const persistApprovedAddress = async (address) => {
  const previous = await approvedApp()
  await chrome.storage.local.set({ appUrl: address, approvedAppUrl: address })
  await chrome.storage.local.remove('pendingAppUrl')
  if (previous && previous !== address && previous !== DEFAULT_APP_URL &&
      hostPermission(previous).origins[0] !== hostPermission(address).origins[0] &&
      hostPermission(previous).origins[0] !== hostPermission(DEFAULT_APP_URL).origins[0]) {
    await chrome.permissions.remove(hostPermission(previous)).catch(() => {})
  }
}

/**
 * 校验 Nuwa 接收端地址并进入变更流程。
 * 自定义地址不调用 `window.confirm`，也不在本函数中请求权限：先持久化 `pendingAppUrl` 并在弹窗内展示 DOM 二次确认，只有用户直接点击 `confirmGrant` 的同步回调才可调用 `chrome.permissions.request`（Chrome 弹出权限气泡时可能销毁弹窗，由后台 `permissions.onAdded` 兜底落盘与旧权限回收）。
 */
const changeAddress = async (address) => {
  if (!address) {
    statusEl.textContent = '地址无效。请使用 HTTPS 或本机 HTTP 地址，不含登录信息、查询或片段。'
    return
  }
  if (address !== DEFAULT_APP_URL) {
    await chrome.storage.local.set({ pendingAppUrl: address })
    confirmingAddress = address
    confirmAddressText.textContent = address
    confirmGrant.disabled = cancelConfirm.disabled = false
    confirmPanel.hidden = false
    statusEl.textContent = '请确认是否将导出文件发送到以上自定义地址，再点击“确认授权并切换地址”。'
    return
  }
  hideConfirmation()
  await persistApprovedAddress(address)
  await displayAddress()
  statusEl.textContent = '已更新接收地址'
}

/**
 * 等待用户点击 DOM 确认按钮后同步发起的权限请求结果，并在弹窗仍存活时完成自定义地址切换。
 * 权限气泡正常会销毁弹窗，此时由后台 `permissions.onAdded` 接管；若请求被拒绝或抛错则清理待定地址且不改动当前接收地址。
 */
const finishCustomAddress = async (address, granting) => {
  confirmGrant.disabled = cancelConfirm.disabled = true
  statusEl.textContent = '请在浏览器弹出的权限提示中允许访问 ' + address
  let granted = false
  try {
    granted = await granting
  } catch (error) {
    await chrome.storage.local.remove('pendingAppUrl').catch(() => {})
    hideConfirmation()
    throw error
  }
  if (!granted) {
    await chrome.storage.local.remove('pendingAppUrl').catch(() => {})
    hideConfirmation()
    statusEl.textContent = '未授予权限，接收地址未更改'
    return
  }
  const finalized = await request('PUSH_ZIP_FINALIZE_APP').catch(() => null)
  if (finalized?.ok) {
    hideConfirmation()
    await displayAddress()
    statusEl.textContent = finalized.status || '已更新接收地址'
    return
  }
  hideConfirmation()
  await persistApprovedAddress(address)
  await displayAddress()
  statusEl.textContent = '已更新接收地址'
}

saveApp.addEventListener('click', () => void changeAddress(appAddress(addressInput.value)).catch(showError))
resetApp.addEventListener('click', () => void changeAddress(DEFAULT_APP_URL).catch(showError))
confirmGrant.addEventListener('click', () => {
  const address = confirmingAddress
  if (!address) return
  // 必须保持从点击手势同步直接调用，之前不得出现 window.confirm、await 或任何 storage IPC；
  // 异步续体统一放入 finishCustomAddress，Chrome 才会接受 permissions.request。
  let granting
  try {
    granting = chrome.permissions.request(hostPermission(address))
  } catch {
    void chrome.storage.local.remove('pendingAppUrl').catch(() => {})
    hideConfirmation()
    statusEl.textContent = '无法请求接收地址权限，请重试'
    return
  }
  void finishCustomAddress(address, granting).catch(showError)
})
cancelConfirm.addEventListener('click', () => {
  if (confirmGrant.disabled) return
  hideConfirmation()
  void chrome.storage.local.remove('pendingAppUrl').then(() => {
    if (confirmingAddress === null) statusEl.textContent = '已取消更改接收地址'
  }).catch(showError)
})
document.getElementById('openDs').addEventListener('click', () => {
  void chrome.tabs.create({ url: 'https://chat.deepseek.com/' }).catch(showError)
})
openApp.addEventListener('click', async () => {
  try {
    const url = await approvedApp()
    if (url) await chrome.tabs.create({ url })
    else await displayAddress()
  } catch {
    showError()
  }
})

pickZip.addEventListener('click', () => fileInput.click())
/** 处理用户手动选择 ZIP 文件：前置校验体积与授权地址后分片推送至后台 Service Worker。 */
fileInput.addEventListener('change', async (event) => {
  const file = event.target.files?.[0]
  if (!file) return
  const id = crypto.randomUUID()
  let submitted = false
  pickZip.disabled = saveApp.disabled = resetApp.disabled = true
  try {
    if (!validSize(file.size)) {
      statusEl.textContent = '文件为空或超过 512 MiB，请直接在 Nuwa 中导入原件'
      return
    }
    if (!/\.zip$/i.test(file.name)) {
      statusEl.textContent = '仅支持 .zip 文件，请在 DeepSeek 中导出数据后选择官方导出包或在 Nuwa 中直接导入原件'
      return
    }
    const expectedUrl = await approvedApp()
    if (!expectedUrl) {
      statusEl.textContent = '请先确认 Nuwa 接收地址'
      return
    }
    statusEl.textContent = '正在读取 ZIP，请保持弹窗打开'
    const start = await request('PUSH_ZIP_BEGIN', { id, expectedUrl, name: file.name, size: file.size })
    if (start?.id !== id || start.next !== 0) {
      statusEl.textContent = start?.status || '未能开始传输，请重新打开弹窗'
      return
    }
    await sendChunks(file, id, (chunk) => request('PUSH_ZIP_CHUNK', chunk))
    statusEl.textContent = '正在传输，稍后重新打开弹窗可查看结果'
    const pending = request('PUSH_ZIP_FINISH', { id })
    submitted = true
    const result = await pending
    statusEl.textContent = result?.status || '尚未收到确认，请在 Nuwa 核对结果'
  } catch {
    if (!submitted) await request('PUSH_ZIP_CANCEL', { id }).catch(() => {})
    statusEl.textContent = submitted
      ? '尚未收到确认，请在 Nuwa 核对结果'
      : '传输失败，未提交导入。请重新选择文件'
  } finally {
    fileInput.value = ''
    saveApp.disabled = resetApp.disabled = false
    await displayAddress().catch(showError)
  }
})

void displayAddress().catch(showError)
void request('PUSH_ZIP_STATUS').then((result) => {
  if (result?.status) statusEl.textContent = result.status
}).catch(showError)
