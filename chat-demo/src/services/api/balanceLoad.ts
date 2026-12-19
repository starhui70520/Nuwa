/**
 * 模块职责：RankAI 余额与套餐弹窗多标签页（概览/套餐/账单/调用/价格）的按需懒加载判定纯函数。
 * 调用链与依赖：被余额与套餐管理面板切换 Tab 时调用，决定是否自动发起首次数据请求。
 * 核心约束：
 * - 仅在数据为空（`value === null`）、未在加载中（`!loading`）且无历史报错（`error === null`）时自动触发加载；
 * - 一旦请求失败保留错误态，禁止在 Tab 重绘或切换时死循环自动重试，必须由用户点击刷新按钮显式重试。
 */
/** 首次打开标签时加载一次。失败后保留错误，由用户明确重试。 */
export const shouldLoadBalanceTab = (value: unknown, loading: boolean, error: string | null) =>
  value === null && !loading && error === null
