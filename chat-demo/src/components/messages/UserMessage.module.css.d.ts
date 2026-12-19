/**
 * @file UserMessage.module.css.d.ts
 * @description `UserMessage.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`UserMessage.tsx` 用户提问气泡与内联重编辑组件。
 * - 下游依赖：对应同目录下的 `UserMessage.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明用户消息容器、首条边距修饰、附件网格、消息气泡、悬停操作栏及内联编辑文本框只读类名。
 */
/** 用户提问消息 CSS Modules 类名映射表 */
declare const styles: {
  readonly "container": string;
  readonly "isFirst": string;
  readonly "actions": string;
  readonly "files": string;
  readonly "filesWithDocuments": string;
  readonly "bubble": string;
  readonly "bottom": string;
  readonly "alwaysShow": string;
  readonly "editor": string;
  readonly "textarea": string;
  readonly "editorActions": string;
};
export = styles;

