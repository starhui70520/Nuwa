/**
 * @file Sider.module.css.d.ts
 * @description `Sider.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Sider.tsx` 与 `CollapsedSider.tsx` 侧边栏导航组件。
 * - 下游依赖：对应同目录下的 `Sider.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明侧边栏主栏、品牌顶栏、搜索框、分组会话滚动列表、空状态、底部账户余额栏及移动端推拉抽屉只读类名。
 */
/** 侧边栏与移动端抽屉 CSS Modules 类名映射表 */
declare const styles: {
  readonly "sider": string;
  readonly "top": string;
  readonly "brand": string;
  readonly "brandLogo": string;
  readonly "appName": string;
  readonly "newChat": string;
  readonly "newChatIcon": string;
  readonly "searchWrap": string;
  readonly "searchIcon": string;
  readonly "searchInput": string;
  readonly "searchClear": string;
  readonly "listWrap": string;
  readonly "list": string;
  readonly "emptyState": string;
  readonly "emptyTitle": string;
  readonly "emptySubtitle": string;
  readonly "emptyAction": string;
  readonly "emptySearch": string;
  readonly "section": string;
  readonly "sectionHeader": string;
  readonly "bottom": string;
  readonly "selectHeader": string;
  readonly "selectTitle": string;
  readonly "selectClose": string;
  readonly "selectBar": string;
  readonly "selectAction": string;
  readonly "selectActionDanger": string;
  readonly "selectDivider": string;
  readonly "settings": string;
  readonly "settingsTrigger": string;
  readonly "profileAvatar": string;
  readonly "profileMain": string;
  readonly "settingsLabel": string;
  readonly "profileBalance": string;
  readonly "profileBalanceLow": string;
  readonly "profileMore": string;
  readonly "collapsed": string;
  readonly "collapsedGroup": string;
  readonly "drawer": string;
  readonly "drawerOpen": string;
  readonly "mobile": string;
};
export = styles;
