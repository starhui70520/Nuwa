/**
 * @file ChatInput.module.css.d.ts
 * @description `ChatInput.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ChatInput.tsx` 与 `DraftAttachments.tsx`。
 * - 下游依赖：对应同目录下的 `ChatInput.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 覆盖桌面/移动端聊天输入框、镜像自适应高度层、草稿附件卡片、功能开关组及移动端最近相册抽屉的只读样式类名契约。
 */
/** 聊天输入区 CSS Modules 类名映射表 */
declare const styles: {
  readonly "wrapper": string;
  readonly "session": string;
  readonly "home": string;
  readonly "attachments": string;
  readonly "attachment": string;
  readonly "attachmentFailed": string;
  readonly "failedStatic": string;
  readonly "failedReason": string;
  readonly "invalidRemove": string;
  readonly "remove": string;
  readonly "uploading": string;
  readonly "spin": string;
  readonly "failed": string;
  readonly "textareaWrapper": string;
  readonly "textarea": string;
  readonly "textareaHidden": string;
  readonly "mirror": string;
  readonly "functionRow": string;
  readonly "toggles": string;
  readonly "collapsedToggles": string;
  readonly "toggleLabel": string;
  readonly "toggle": string;
  readonly "selected": string;
  readonly "right": string;
  readonly "actionCircle": string;
  readonly "sendButton": string;
  readonly "disabled": string;
  readonly "composerRoot": string;
  readonly "attachToggle": string;
  readonly "attachToggleOpen": string;
  readonly "attachDrawer": string;
  readonly "recentPhotosRow": string;
  readonly "recentPhotoItem": string;
  readonly "recentPhotoSkeleton": string;
  readonly "recentPhotoPicking": string;
  readonly "recentPhotoBadge": string;
  readonly "recentPhotoBadgeSelected": string;
  readonly "attachPanel": string;
  readonly "attachCard": string;
  readonly "attachCardIcon": string;
  readonly "attachCardLabel": string;
};
export = styles;
