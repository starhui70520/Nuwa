/**
 * @file MessageList.module.css.d.ts
 * @description `MessageList.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MessageList.tsx` 会话消息流列表容器组件。
 * - 下游依赖：对应同目录下的 `MessageList.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明消息列表外层容器 `container`、滚动视口层 `scroll` 与居中内容列 `column` 只读类名。
 */
/** 消息流滚动列表 CSS Modules 类名映射表 */
declare const styles: {
  readonly "container": string;
  readonly "scroll": string;
  readonly "column": string;
};
export = styles;

