/**
 * 模块职责：HarmonyOS 嵌入式 ArkWeb Mermaid 图表安全渲染与流式渐进容错脚本（运行于 `rawfile/mermaid/` 预览沙箱页，向宿主暴露 `window.NuwaMermaid`）。
 * 调用链与依赖：
 * - 上游：由 ArkTS 侧 Mermaid 图表卡片组件通过 `NuwaMermaid.draw(base64Payload, theme, loading)` 触发渲染，并轮询 `NuwaMermaid.status()` 获取图表像素高度或负值状态码（`-1` 渲染中、`-2` 语法错误、`-3` 空内容、`-4` 流式等待首帧有效前缀）；
 * - 下游：依赖同页加载的 `window.mermaid` 引擎与 `window.NuwaMermaidYamlTitle` YAML 标题解析辅助函数。
 * 核心约束：
 * 1. 多层指令与标签净化（防配置覆盖与外链泄露）：`prepareSource` 剥离所有 `%%{...}%%` Mermaid 指令、仅提取并安全重编码 YAML frontmatter 中的 `title` 字段、转义 `<img>`/`<image>` 标签；`mermaid.initialize` 锁定 `securityLevel: 'strict'` 与 `secure` 受保护键列表；渲染产物在挂载前经惰性 `<template>`（`safeSvg`）二次剔除脚本/媒体/表单标签、事件处理器及非 `#` 锚点外链；
 * 2. 复杂度上限：Base64 载荷 `<= 267,000` 字符，源码 `<= 50,000` 字符（`sourceLimit`），最大边数 `maxEdges: 500`；
 * 3. 流式输出防闪烁回退：当 `loading === true` 且末尾半行语法尚不完整导致渲染失败时，自动截取最后一个换行符之前的完整前缀尝试渲染（`'-prefix'`），若仍失败则保留上一帧已成功展示的 SVG 直至流结束。
 */
(() => {
  'use strict'

  const diagram = document.getElementById('diagram')
  const systemDark = window.matchMedia('(prefers-color-scheme: dark)')
  const sourceLimit = 50000
  const frontmatter = /^(?:[^\S\n]*\n)*([^\S\n]*)---[^\S\n]*\n([\s\S]*?)\n\1---[^\S\n]*(?:\n|$)/
  let latest = 0
  let result = -1
  let queue = Promise.resolve()
  let lastInput
  let displayedSource = ''
  let displayedDark

  const clear = () => {
    diagram.replaceChildren()
    displayedSource = ''
    displayedDark = undefined
  }

  /** 在惰性 `<template>` 中校验根 `<svg>` 命名空间，并剥离一切脚本、嵌入媒体、外部图片、事件属性与非页内锚点 `href`。 */
  function safeSvg(svg) {
    // The renderer emits sanitized SVG in strict mode. Use an inert template before
    // mounting it, and keep the preview independent of links, media, and handlers.
    const template = document.createElement('template')
    template.innerHTML = svg
    const root = template.content.firstElementChild
    if (!root || root.localName !== 'svg' || root.namespaceURI !== 'http://www.w3.org/2000/svg') {
      throw new Error('Invalid diagram output')
    }
    for (const item of root.querySelectorAll('script, iframe, object, embed, img, image, audio, video, link, form')) {
      item.remove()
    }
    for (const item of [root, ...root.querySelectorAll('*')]) {
      for (const attribute of [...item.attributes]) {
        const name = attribute.localName.toLowerCase()
        if (name.startsWith('on') || name === 'src' || name === 'srcset' ||
            (name === 'href' && !attribute.value.startsWith('#'))) {
          item.removeAttributeNode(attribute)
        }
      }
    }
    return root
  }

  /** 从原 YAML frontmatter 提取安全的纯文本 `title` 并重新编码为最小单字段 frontmatter，异常或无标题时返回 `''`。 */
  function titleFrontmatter(fields, indent) {
    let title
    try {
      const yaml = indent ? fields.split('\n')
        .map((line) => line.startsWith(indent) ? line.slice(indent.length) : line).join('\n') : fields
      title = window.NuwaMermaidYamlTitle(yaml)
    } catch {
      // A malformed title does not keep the rest of the diagram from rendering.
      return ''
    }
    if (!title) return ''
    const encoded = JSON.stringify(title).replace(/[<>%&\u0085\u2028\u2029]/g,
      (character) => '\\u' + character.charCodeAt(0).toString(16).padStart(4, '0'))
    return '---\ntitle: ' + encoded + '\n---\n'
  }

  /** 归一化换行与 BOM、净除 `%%{...}%%` 指令块与多余 YAML 头并转义内联图片标签，输出安全可渲染的 Mermaid 源码。 */
  function prepareSource(source) {
    let title = ''
    let body = source.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n')
      .replace(frontmatter, (_header, indent, fields) => {
        title = titleFrontmatter(fields, indent)
        return ''
      })
      .replace(/%%\{[\s\S]*?\}%%/g, '')
      .replace(/%%\{[^\n]*/g, '')
      .replace(/<((?:img|image)\s+)/gi, '&lt;$1')
    // A stripped directive or header can leave more YAML at the start of the body.
    while (frontmatter.test(body)) body = body.replace(frontmatter, '')
    return title + body
  }

  /** 入队执行带代数防竞态的异步 Mermaid 图表渲染（支持明暗/跟随系统主题切换及流式未闭合末尾行回退）。 */
  function draw(payload, theme, loading = false) {
    lastInput = { payload, theme, loading }
    const generation = ++latest
    result = -1
    queue = queue.catch(() => {}).then(async () => {
      if (generation !== latest) return
      try {
        if (payload.length > 267000 || !window.mermaid) throw new Error('Unavailable diagram renderer')
        const bytes = Uint8Array.from(atob(payload), (character) => character.charCodeAt(0))
        const input = new TextDecoder().decode(bytes)
        if (input.length > sourceLimit) throw new Error('Diagram is too large')
        const source = prepareSource(input)
        if (source.length > sourceLimit) throw new Error('Diagram is too large')
        if (!source.trim()) {
          if (!loading) clear()
          result = loading ? (displayedSource ? 0 : -4) : -3
          return
        }
        const dark = theme === 'dark' || (theme === 'system' && systemDark.matches)
        window.mermaid.initialize({
          theme: dark ? 'dark' : 'default',
          fontFamily: 'trebuchet ms, verdana, arial, sans-serif',
          securityLevel: 'strict',
          startOnLoad: false,
          suppressErrorRendering: true,
          maxTextSize: sourceLimit,
          maxEdges: 500,
          secure: ['secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'maxEdges',
            'suppressErrorRendering', 'dompurifyConfig', 'fontFamily', 'altFontFamily',
            'themeCSS', 'themeVariables'],
        })
        const render = async (input, suffix = '') => {
          const { svg } = await window.mermaid.render('nuwa-diagram-' + generation + suffix, input)
          if (generation !== latest) return
          diagram.replaceChildren(safeSvg(svg))
          displayedSource = input
          displayedDark = dark
          result = 0
        }
        try {
          await render(source)
        } catch (error) {
          if (generation !== latest) return
          if (!loading) throw error
          const trimmed = source.trimEnd()
          const lineEnd = Math.max(trimmed.lastIndexOf('\n'), trimmed.lastIndexOf('\r'))
          const prefix = trimmed.slice(0, Math.max(0, lineEnd))
          if (prefix && !(displayedDark === dark && displayedSource.startsWith(prefix))) {
            try {
              await render(prefix, '-prefix')
              return
            } catch {
              if (generation !== latest) return
            }
          }
          result = displayedSource ? 0 : -4
        }
      } catch {
        if (generation !== latest) return
        if (!loading) clear()
        result = loading ? (displayedSource ? 0 : -4) : -2
      }
    })
    return 0
  }

  systemDark.addEventListener('change', () => {
    if (lastInput?.theme === 'system') draw(lastInput.payload, lastInput.theme, lastInput.loading)
  })

  window.NuwaMermaid = Object.freeze({
    draw,
    status: () => result === 0 ? Math.ceil(diagram.getBoundingClientRect().height) : result,
  })
})()
