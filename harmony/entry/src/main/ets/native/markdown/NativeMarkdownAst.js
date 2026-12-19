/**
 * 模块职责：封装底层 `MarkdownAstBundle.js` 的轻量级 JS 适配胶水层，向 ArkTS 暴露类型友好的 Markdown AST 解析与缓存清理入口。
 * 调用链与依赖：上游对接 `NativeMarkdownAst.d.ts` 的 ArkTS 调用方（如 `NativeMarkdown.ets`）；下游直接委托 `./MarkdownAstBundle.js` 的 `toMdAst` 与 `clearMdAstCache`。
 * 核心约束：输入 `sourceIndices` 需转换为 `{ index }[]` 对象数组以匹配 bundle 内部信源映射约定；不得在此层引入平台特定异步副作用。
 */
import { clearMdAstCache, toMdAst } from './MarkdownAstBundle.js'

/**
 * 将原始 Markdown 字符串及信源索引列表解析为 mdast 语法树。
 * @param {string} input 待解析的 Markdown 文本
 * @param {number[] | undefined} sourceIndices 允许挂载的引用信源编号数组
 * @param {boolean} disableLink 是否禁用链接节点生成
 * @returns {object} Markdown AST 根节点对象
 */
export function toNativeMarkdownAst(input, sourceIndices, disableLink) {
  const sources = sourceIndices?.map((index) => ({ index }))
  return toMdAst(input, { sources, disableLink })
}

/**
 * 清理 `MarkdownAstBundle` 内部维护的解析结果缓存，释放内存占用。
 */
export function clearNativeMarkdownAstCache() {
  clearMdAstCache()
}
