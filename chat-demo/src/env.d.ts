/**
 * 模块职责：前端构建资源模块（CSS Modules、全局样式、PNG 静态资源、Mermaid 源码文本）与构建期全局常量（`__API_ORIGIN__`）的 TypeScript 类型声明。
 * 调用链与依赖：由 TypeScript 编译器自动纳入全局环境检查，与 `rspack.config.ts` 中的 loader / `DefinePlugin` 规则严格一一对应。
 * 核心约束：
 * - `.module.css` 统一使用默认导出映射类名键值对（对应 Rspack `namedExports: false`）；
 * - `mermaid.min.js?source` 对应 `asset/source` 规则，导出原始脚本字符串供沙箱按需执行。
 */
declare module '*.module.css' {
  const classes: Record<string, string>
  export default classes
}

declare module '*.css' {}

declare module '*.png' {
  const src: string
  export default src
}

/** 公开 API 的地址，见 rspack.config.ts 的 createConfig */
declare const __API_ORIGIN__: string

/** Prism 语言包通过副作用注册到全局 Prism */
declare module 'prismjs/components/*' {}

/** KaTeX 化学公式扩展通过副作用注册到 KaTeX */
declare module 'katex/contrib/mhchem' {}

declare module 'mermaid/dist/mermaid.min.js?source' {
  const source: string
  export default source
}
