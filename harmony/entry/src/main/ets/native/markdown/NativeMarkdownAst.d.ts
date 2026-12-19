/**
 * 模块职责：定义 HarmonyOS 原生 Markdown AST 解析桥接层的 TypeScript 类型声明。
 * 调用链与依赖：上游由 `NativeMarkdown.ets`、`NativeMarkdownStructure.ets` 等渲染与结构分析模块引入；下游对应同目录 `NativeMarkdownAst.js` 及底层 `MarkdownAstBundle.js`（mdast 兼容解析器）。
 * 核心约束：保持与 JS bundle 输出的 AST 字段严格对齐；ArkTS 侧通过此 `.d.ts` 获得静态类型约束，禁止随意增删运行时未提供的必填属性。
 */

/** AST 节点在原始 Markdown 文本中的单点字符偏移坐标。 */
export interface NativeMarkdownAstPoint {
  offset?: number;
}

/** AST 节点在源文本中的起止区间位置元数据。 */
export interface NativeMarkdownAstPosition {
  start: NativeMarkdownAstPoint;
  end: NativeMarkdownAstPoint;
}

/** 联网搜索角标引用关联的数据源索引信息。 */
export interface NativeMarkdownAstSource {
  index: number;
}

/**
 * 通用 Markdown AST 节点结构（兼容 mdast 节点协议及自定义引用扩展字段）。
 * 包含段落、标题、列表、代码块、链接、图片、表格对齐与引用角标等属性。
 */
export interface NativeMarkdownAstNode {
  type: string;
  children?: NativeMarkdownAstNode[];
  value?: string;
  depth?: number;
  ordered?: boolean;
  start?: number | null;
  checked?: boolean | null;
  lang?: string | null;
  url?: string;
  alt?: string | null;
  align?: (string | null)[];
  position?: NativeMarkdownAstPosition;
  source?: NativeMarkdownAstSource;
}

/**
 * 将 Markdown 文本解析为原生渲染所需的 AST 根节点。
 * @param input 待解析的 Markdown 源字符串（可能已注入角标或数学公式占位符）
 * @param sourceIndices 可选的引用信源编号列表，用于解析内置角标节点
 * @param disableLink 是否禁用超链接解析（例如在嵌套摘要或受限预览场景下）
 * @returns 解析后的 `root` 类型 `NativeMarkdownAstNode`
 */
export function toNativeMarkdownAst(input: string, sourceIndices: number[] | undefined,
  disableLink: boolean): NativeMarkdownAstNode;

/** 清空底层 Markdown AST 解析器的内存缓存（常用于低内存回收或会话切换）。 */
export function clearNativeMarkdownAstCache(): void;
