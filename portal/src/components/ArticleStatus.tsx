/**
 * 模块职责：为官网首页“最新研究”及研究栏目列表/详情页提供统一的无障碍加载态（`role="status"`）与错误重试提示块（`role="alert"`）。
 * 调用链与依赖：被 `HomePage.tsx` 与 `ResearchPage.tsx` 复用，接收 `App.tsx` 透传的 `usePublicData().research` 状态。
 * 核心约束：正常加载完成且无错误（`!loading && !error`）时严格返回 `null`，不占用额外布局空间。
 */

/** 文章异步加载与错误重试状态组件属性 */
export interface ArticleStatusProps {
  loading: boolean;
  error: string | null;
  retry: () => void;
}

/** 渲染文章加载中占位文案或带“重新加载文章”按钮的错误告警区 */
export function ArticleStatus({ loading, error, retry }: ArticleStatusProps) {
  if (loading) return <p role="status" className="py-12 text-[14px] text-[#686d74]">正在加载文章…</p>;
  if (!error) return null;
  return (
    <div role="alert" className="py-12 text-[14px] text-[#5d6168]">
      <p>文章加载失败。{error}</p>
      <button type="button" className="mt-4 rc-text-link" onClick={retry}>重新加载文章</button>
    </div>
  );
}
