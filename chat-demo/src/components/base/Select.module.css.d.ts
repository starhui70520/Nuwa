/**
 * @file Select.module.css.d.ts
 * @description `Select.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Select.tsx` 下拉选择器组件。
 * - 下游依赖：对应同目录下的 `Select.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 定义触发器（`trigger`、`inline`、`open`、`placeholder`、`arrow`）与弹出列表（`menu`、`option`）只读类名契约。
 */
/** 下拉选择器 CSS Modules 类名映射表 */
declare const styles: {
  readonly "trigger": string;
  readonly "inline": string;
  readonly "open": string;
  readonly "placeholder": string;
  readonly "arrow": string;
  readonly "menu": string;
  readonly "option": string;
};
export = styles;
