/**
 * @file MessageFile.module.css.d.ts
 * @description `MessageFile.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MessageFile.tsx` 已发送消息附件组件。
 * - 下游依赖：对应同目录下的 `MessageFile.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明消息图片缩略图、裂图占位图标、补传蒙层与重试旋转加载器只读类名。
 */
/** 消息附件视图 CSS Modules 类名映射表 */
declare const styles: {
  readonly "image": string;
  readonly "imageThumb": string;
  readonly "failedIcon": string;
  readonly "retryImage": string;
  readonly "overlay": string;
  readonly "retryOverlay": string;
  readonly "spinner": string;
  readonly "spin": string;
};
export = styles;

