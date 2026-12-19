/**
 * @file SourceCard.module.css.d.ts
 * @description `SourceCard.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SourceCard.tsx` 搜索引用来源卡片组件。
 * - 下游依赖：对应同目录下的 `SourceCard.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明外层链接 `anchor`、卡片主体 `card`、站点信息栏 `meta`、序号角标 `indexBadge`、标题与摘要只读类名。
 */
/** 搜索来源详情卡片 CSS Modules 类名映射表 */
declare const styles: {
  readonly "anchor": string;
  readonly "card": string;
  readonly "meta": string;
  readonly "siteIcon": string;
  readonly "siteName": string;
  readonly "divider": string;
  readonly "date": string;
  readonly "indexBadge": string;
  readonly "title": string;
  readonly "snippet": string;
};
export = styles;

