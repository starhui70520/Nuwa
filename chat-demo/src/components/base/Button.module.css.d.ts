/**
 * @file Button.module.css.d.ts
 * @description `Button.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Button.tsx` 通用按钮组件。
 * - 下游依赖：对应同目录下的 `Button.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 严格保持只读类名导出契约（尺寸 `l`/`m`/`s`、变体 `primary`/`outlined`/`danger`/`dangerOutlined` 及通栏 `block`）。
 */
/** 按钮组件 CSS Modules 类名映射表 */
declare const styles: {
  readonly "button": string;
  readonly "l": string;
  readonly "m": string;
  readonly "s": string;
  readonly "block": string;
  readonly "primary": string;
  readonly "outlined": string;
  readonly "danger": string;
  readonly "dangerOutlined": string;
};
export = styles;

