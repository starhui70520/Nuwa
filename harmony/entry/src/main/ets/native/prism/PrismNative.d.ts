/**
 * 模块职责：`PrismNative.js` 原生代码语法高亮桥接层的 ArkTS 类型声明文件。
 * 调用链与依赖：供 ArkTS 侧 Markdown 代码块渲染器（如 `NativeMarkdown` / 高亮工作线程）静态导入；对应同目录运行时实现 `./PrismNative.js`。
 * 核心约束：
 * 1. 输入不支持的语言、超长嵌套（> 160 层）或超多高亮片段（> 8192 段）时统一返回空字符串 `''`，调用方需回退至无高亮纯文本渲染。
 */

/**
 * 对指定语言源码执行 Prism 词法高亮并解析亮/暗双主题样式，返回序列化为 JSON 字符串的区间样式数组（`Run[]`）；不可高亮或超限时返回 `''`。
 */
export function tokenizePrism(language: string, source: string): string;
