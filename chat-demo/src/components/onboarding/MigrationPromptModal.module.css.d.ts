/**
 * @file MigrationPromptModal.module.css.d.ts
 * @description `MigrationPromptModal.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MigrationPromptModal.tsx` 历史聊天数据迁移引导弹窗。
 * - 下游依赖：对应同目录下的 `MigrationPromptModal.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明迁移弹窗卡片 `modal`、主体区 `body`、应用图标 `logo`、说明文案 `description` 与纵向按钮组 `actions` 只读类名。
 */
/** 数据迁移引导弹窗 CSS Modules 类名映射表 */
declare const styles: {
  readonly "modal": string;
  readonly "body": string;
  readonly "logo": string;
  readonly "description": string;
  readonly "actions": string;
};
export = styles;
