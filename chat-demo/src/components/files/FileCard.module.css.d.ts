/**
 * @file FileCard.module.css.d.ts
 * @description `FileCard.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`FileCard.tsx` 文档附件卡片组件。
 * - 下游依赖：对应同目录下的 `FileCard.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明文档卡片容器、可点击/可编辑/失败态修饰类、旋转加载器、标题与副标题及删除按钮只读类名。
 */
/** 文档文件卡片 CSS Modules 类名映射表 */
declare const styles: {
  readonly "card": string;
  readonly "remove": string;
  readonly "clickable": string;
  readonly "editable": string;
  readonly "failed": string;
  readonly "icon": string;
  readonly "retry": string;
  readonly "spinner": string;
  readonly "spin": string;
  readonly "content": string;
  readonly "caption": string;
  readonly "subCaption": string;
  readonly "invalidRemove": string;
};
export = styles;

