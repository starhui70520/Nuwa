/**
 * @file AssistantMessage.module.css.d.ts
 * @description `AssistantMessage.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`AssistantMessage.tsx` 助手消息组件。
 * - 下游依赖：对应同目录下的 `AssistantMessage.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 定义助手回复容器、首包等待三点跳动动画、上下文压缩进度、异常/警告提示条、搜索汇总入口与底部操作栏只读类名。
 */
/** 助手回复消息 CSS Modules 类名映射表 */
declare const styles: {
  readonly "message": string;
  readonly "actions": string;
  readonly "waiting": string;
  readonly "waitingDot": string;
  readonly "fading": string;
  readonly "notice": string;
  readonly "noticeAction": string;
  readonly "bottom": string;
  readonly "alwaysShow": string;
  readonly "continueButton": string;
  readonly "summary": string;
  readonly "summaryActive": string;
  readonly "recalledBadge": string;
  readonly "compactingStatus": string;
  readonly "compactingSpinner": string;
};
export = styles;

