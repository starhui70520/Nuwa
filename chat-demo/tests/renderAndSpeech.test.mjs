/**
 * 模块职责：前端安全渲染（文档卡片纯字节下载、外链协议白名单、KaTeX 异步加载共享重试、Mermaid 零外联 CSP 沙盒）与云端语音 ASR/TTS 凭证隔离及流式播放生命周期测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，测试 `externalLink.ts`、`messageDocument.ts`、`markdown/katex.ts`、`markdown/mermaid.ts`、`api/speech.ts`、`speech/readAloud.ts` 与 `settings.ts`。
 * 核心约束：
 * 1. 消息文档卡片下载强制转换为 `application/octet-stream` 并剥离路径前缀仅保留安全叶文件名（`..` 回退为 `attachment`），防止 HTML/XML 在新窗口执行 XSS；
 * 2. 外链点击与校验仅放行完整 `http://` 或 `https://` 且不含用户凭证段（`user@host`）的 URL；Mermaid 沙盒 iframe 强制 `default-src 'none'` + 单次脚本 Nonce；
 * 3. 账号模式（`deepseek-account` / `rankai-free`）禁止把闲置 BYOK 密钥转发给云端语音接口，且请求在途切换模式绝不跨供应商重试；
 * 4. 云端 PCM 流式朗读无论在「播完先于流结束」、「流结束先于播完」、主动取消、空流或流报错顺序下，`AudioContext.close()` 必须且仅执行一次。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import './fixtures.mjs'
import { setImmediate as turn } from 'node:timers/promises'

const { safeExternalUrl, handleExternalAnchorClick } =
  await import('../src/services/externalLink.ts')
const { saveMessageDocument } = await import('../src/services/chat/messageDocument.ts')
const { createKatexLoader } = await import('../src/services/markdown/katex.ts')
const { mermaidFrameDocument, renderMermaid } = await import('../src/services/markdown/mermaid.ts')
const { useSettings } = await import('../src/services/settings.ts')
const { transcribe, synthesize } = await import('../src/services/api/speech.ts')
const { toggleReadAloud, stopReadAloud, useReadAloud } =
  await import('../src/services/speech/readAloud.ts')

/** 验证文档附件下载剥离任意目录分隔符并以二进制流触发单叶文件名下载，不会在新窗口渲染可执行 HTML/XML。 */
test('document cards download a single leaf as bytes, without opening a window', async (t) => {
  const downloads = []
  const original = new Blob(['plain sample'], { type: 'text/html' })
  const old = globalThis.document
  t.after(() => {
    globalThis.document = old
  })
  globalThis.document = {
    createElement: (tag) => {
      assert.equal(tag, 'a')
      return {
        click() {
          downloads.push(this.download)
        },
      }
    },
  }
  t.mock.method(URL, 'createObjectURL', (blob) => {
    assert.equal(blob.type, 'application/octet-stream')
    assert.equal(blob.size, original.size)
    return 'blob:synthetic'
  })
  t.mock.method(globalThis, 'setTimeout', () => 0)
  for (const name of ['page.html', 'page.htm', 'page.xhtml', 'page.xml', 'a.pdf']) {
    await saveMessageDocument('path\\to/' + name, original)
    assert.equal(downloads.at(-1), name)
  }
  await saveMessageDocument('..', original)
  assert.equal(downloads.at(-1), 'attachment')
})

/** 验证外链清洗与点击拦截器拒绝相对路径、非 HTTP(S) 协议、空主机及内嵌用户名的混淆链接。 */
test('only complete web addresses can become link targets or pass the click handler', () => {
  for (const bad of [
    undefined,
    '',
    '/relative',
    'custom:sample',
    'ftp://example.invalid',
    'https://',
    'https://user@example.invalid/',
  ]) {
    let blocked = false
    assert.equal(safeExternalUrl(bad), undefined)
    handleExternalAnchorClick(
      {
        preventDefault: () => {
          blocked = true
        },
      },
      bad
    )
    assert.equal(blocked, true)
  }
  assert.equal(safeExternalUrl(' HTTPS://Example.invalid/a b '), 'https://example.invalid/a%20b')
  handleExternalAnchorClick({ preventDefault: () => assert.fail() }, 'http://localhost:8080/')
})

/** 验证 KaTeX 按需加载器并发合并同一次失败的 Promise，且重试成功后无缝切换至同步快路径。 */
test('formula loading shares a failed attempt and returns to the synchronous fast path after retry', async () => {
  let calls = 0
  const module = {}
  const loader = createKatexLoader(async () => {
    if (++calls === 1) throw new Error('offline')
    return module
  })
  const first = loader.ensure()
  assert.equal(loader.ensure(), first)
  await assert.rejects(first, /offline/)
  assert.equal(loader.current(), null)
  assert.equal(await loader.ensure(), module)
  assert.equal(loader.ensure(), module)
  assert.equal(calls, 2)
})

/** 验证 Mermaid 渲染帧内联严格 CSP（禁止一切外部网络与 `unsafe-eval`）并在任务已取消时跳过初始化。 */
test('diagram sandbox denies resources by default and skips cancelled work before loading', async () => {
  const html = mermaidFrameDocument('/* local browser bundle */', '123')
  assert.match(html, /default-src 'none'/)
  assert.match(html, /script-src 'nonce-123'/)
  assert.doesNotMatch(html, /unsafe-eval|https?:/)
  assert.equal(await renderMermaid('graph TD', false, () => true), null)
})

const activate = () =>
  useSettings.setState({
    authMode: 'api-key',
    apiKey: 'fixture',
    apiBaseUrl: 'https://offline.invalid/v1',
    apiProtocol: 'openai',
  })

/** 验证云端 ASR/TTS 禁止跨认证模式透传非活跃密钥、强制 `redirect: 'error'` 且在模式切换后停止重试。 */
test('account modes cannot forward inactive speech credentials or retry across provider switches', async (t) => {
  activate()
  const requests = []
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    requests.push(url)
    assert.equal(init.redirect, 'error')
    useSettings.setState({ authMode: 'deepseek-account', dshToken: 'fixture-session' })
    return new Response('{}', { status: 404 })
  })
  const asr = () => transcribe('fixture', new Blob(['sample']))
  await assert.rejects(asr(), (error) => error.status === 401)
  for (const authMode of ['deepseek-account', 'rankai-free']) {
    useSettings.setState({ authMode })
    await assert.rejects(asr(), (error) => error.status === 401)
    await assert.rejects(
      synthesize('fixture', '', 'stella', new AbortController().signal),
      (error) => error.status === 401
    )
  }
  assert.deepEqual(requests, ['https://offline.invalid/v1/tools/asr'])
})

/** 遍历 5 种流结束与音频缓冲耗尽的交错时序，验证云端流式 TTS 精确关闭一次 `AudioContext` 并回到 `idle` 态。 */
for (const order of ['end-before-eof', 'eof-before-end', 'cancel', 'empty', 'stream-error']) {
  test('cloud playback cleans up exactly once on ' + order, async (t) => {
    activate()
    let writes
    let closed = 0
    let errors = 0
    let cancelled = false
    const sources = []
    const stream = new ReadableStream({
      start(controller) {
        writes = controller
      },
      cancel() {
        cancelled = true
      },
    })
    t.mock.method(globalThis, 'fetch', async () => new Response(stream))
    const previous = globalThis.AudioContext
    t.after(() => {
      stopReadAloud()
      globalThis.AudioContext = previous
    })
    globalThis.AudioContext = class {
      currentTime = 0
      createBuffer() {
        return { duration: 1, copyToChannel() {} }
      }
      createBufferSource() {
        return {
          connect() {},
          start() {
            sources.push(this)
          },
        }
      }
      async close() {
        closed++
      }
    }
    const status = () => useReadAloud.getState().status
    toggleReadAloud('m', 'hello', () => {
      errors++
    })
    if (order !== 'empty') {
      writes.enqueue(new Uint8Array([0]))
      writes.enqueue(new Uint8Array([0, 1, 2]))
      writes.enqueue(new Uint8Array([3, 4]))
      await turn()
      assert.equal(status(), 'playing')
      assert.equal(sources.length, 2)
      sources[1].onended()
      assert.equal(closed, 0)
    }
    if (order === 'cancel') {
      stopReadAloud()
      assert.equal(cancelled, true)
    } else if (order === 'stream-error') {
      writes.error(new Error('offline'))
    } else {
      if (order === 'end-before-eof') sources[0].onended()
      writes.close()
    }
    await turn()
    if (order === 'eof-before-end') assert.equal(status(), 'playing')
    sources[0]?.onended?.()
    assert.equal(status(), 'idle')
    assert.equal(closed, 1)
    assert.equal(errors, Number(order === 'stream-error'))
  })
}
