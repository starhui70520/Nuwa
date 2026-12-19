/**
 * 模块职责：管理后台“文章内容管理”标签页，支持研究文章的新建、编辑、草稿/发布一键切换、删除，以及向存储后端直接上传封面图与 Markdown 正文内嵌配图。
 * 调用链与依赖：依赖 `src/adminApi.ts`（`adminRequest`、`takeFile`）、`useAdminActions.ts` 与 `src/utils.ts`；由 `AdminConsole.tsx` 挂载渲染。
 * 核心约束：
 *   1. 编辑互斥保护：图片上传（`'media'`）与文章保存（`'editor'`）共享组合忙碌锁 `editingBusy`，防止封面或正文配图尚未拿到持久化 URL 时提前提交残缺草稿；针对正在编辑的文章同时禁用行级状态切换/删除并发冲突。
 *   2. 迟到成功回调按最新编辑目标归属：全部表单字段与 `editingId` 统一由 `articleEditorReducer` 管理；行级上下架/删除、保存复位与媒体上传的成功回调一律以“派发时最新状态”判定是否仍编辑同一目标，切换文章后才到达的旧响应不得改写或清空新草稿。
 *   3. 删除联动重置：仅当管理员删除的正是当前仍处于编辑态的文章时，成功后才清空表单，避免继续向已不存在的 ID 发起 `PUT`，同时保留其他文章尚未保存的草稿。
 */
import { useReducer, type FormEvent } from 'react';
import type { ArticleItem } from '../types';
import { adminRequest, takeFile } from '../adminApi';
import { formatDate } from '../utils';
import { useAdminActions, type AdminActions } from './useAdminActions';
import { articleEditorReducer, EMPTY_ARTICLE_EDITOR } from './articleEditorState';

/** 研究文章 Markdown 编辑器与已创建文章管理表格组件 */
export function AdminArticles(props: AdminActions & { articles: ArticleItem[] }) {
  const { token, articles } = props;
  const { run, busy } = useAdminActions(props);
  const uploadingMedia = busy.has('media');
  const savingArticle = busy.has('editor');
  const editingBusy = savingArticle || uploadingMedia;

  // Article editor state：editingId 与表单字段同属 reducer 最新状态，异步成功回调不再读取发起渲染时的旧闭包
  const [editor, dispatch] = useReducer(articleEditorReducer, EMPTY_ARTICLE_EDITOR);
  const {
    editingId, title: artTitle, slug: artSlug, tags: artTags, coverUrl: artCoverUrl,
    author: artAuthor, summary: artSummary, content: artContent, published: artPublished
  } = editor;

  const resetArticleForm = () => dispatch({ type: 'reset' });

  const startEditArticle = (a: ArticleItem) => {
    dispatch({ type: 'edit', article: a });
    window.scrollTo({ top: 0, behavior: 'smooth' });
  };

  /** 上传图片文件至 `/api/admin/media`，成功后自动回填封面图 URL 或向 Markdown 正文末尾追加图片语法 */
  const handleUploadMedia = (mediaFile: File, target: 'cover' | 'inline') => {
    if (editingBusy) return;
    // Capture which editor target started this upload; the late success only fills that same target.
    const targetEditingId = editingId;
    const body = new FormData();
    body.append('file', mediaFile);
    void run('media', {
      request: (signal) => adminRequest<{ url: string }>('media', token, {
        method: 'POST', body, field: 'url', signal
      }),
      success: ({ url }) => {
        if (typeof url !== 'string') throw new Error();
        dispatch({ type: 'applyMedia', targetEditingId, target, url });
        return target === 'cover' ? '封面图已上传至存储。' : '插图已上传并插入到正文末尾。';
      },
      refresh: false
    });
  };

  /** 提交新建（`POST`）或修改（`PUT`）研究文章表单，保存成功后重置编辑器状态 */
  const handleSaveArticle = (event: FormEvent) => {
    event.preventDefault();
    if (!artTitle.trim() || editingBusy) return;
    const body = {
      title: artTitle.trim(), slug: artSlug.trim() || undefined, tags: artTags, coverUrl: artCoverUrl.trim(),
      author: artAuthor.trim() || 'RankChord Team', summary: artSummary.trim(), content: artContent,
      published: artPublished
    };
    const path = editingId ? 'articles/' + encodeURIComponent(editingId) : 'articles';
    void run('editor', {
      request: (signal) => adminRequest(path, token, {
        method: editingId ? 'PUT' : 'POST', signal, body, field: 'article'
      }),
      success: () => {
        // Only the still-current editor target may be cleared after a save; never wipe another article's draft.
        dispatch({ type: 'resetIfEditing', articleId: editingId });
        return editingId ? '文章已更新。' : artPublished ? '新文章已发布。' : '文章已保存为草稿。';
      }
    });
  };

  const handleToggleArticlePublished = (article: ArticleItem) => run('article-' + article.id, {
    request: (signal) => adminRequest('articles/' + encodeURIComponent(article.id), token, {
      method: 'PUT', signal, field: 'article', body: { published: !article.published }
    }),
    success: () => {
      // Reducer checks the latest editingId when this late response is applied; never write into another article's form.
      dispatch({ type: 'applyRowPublished', articleId: article.id, published: !article.published });
      return article.published ? '文章已转为草稿。' : '文章已发布。';
    }
  });

  const handleDeleteArticle = (article: ArticleItem) => {
    if (!window.confirm('确认删除文章《' + article.title + '》？')) return;
    void run('article-' + article.id, {
      request: (signal) => adminRequest('articles/' + encodeURIComponent(article.id), token, {
        method: 'DELETE', field: 'ok', signal
      }),
      success: () => {
        // Only reset when the deleted article is still the one being edited; a late delete must not clear another draft.
        dispatch({ type: 'resetIfEditing', articleId: article.id });
        return '已删除文章《' + article.title + '》。';
      }
    });
  };

  return (
    <div className="space-y-10">
      <form
        onSubmit={handleSaveArticle}
        className="rounded-[18px] border border-[#e8e8e8] bg-white p-[28px] space-y-5"
      >
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <p className="eyebrow">{editingId ? 'EDIT ARTICLE' : 'NEW ARTICLE'}</p>
            <h2 className="mt-2 text-[23px] font-medium text-[#18181b]">
              {editingId ? '编辑研究文章' : '撰写并发布新文章'}
            </h2>
          </div>
          {editingId && (
            <button
              type="button"
              disabled={editingBusy}
              onClick={resetArticleForm}
              className="rc-pill-soft !min-h-[36px] !px-4 !text-[12px]"
            >
              取消编辑
            </button>
          )}
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
          <div>
            <label className="block text-[12px] text-[#686d74] mb-1.5">文章标题</label>
            <input
              type="text"
              value={artTitle}
              onChange={(e) => dispatch({ type: 'update', field: 'title', value: e.target.value })}
              placeholder="例如：OpenPivot 长程智能体协同架构"
              required
              className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[14px] text-[#18181b] outline-none"
            />
          </div>

          <div>
            <label className="block text-[12px] text-[#686d74] mb-1.5">
              URL Slug（留空自动生成）
            </label>
            <input
              type="text"
              value={artSlug}
              onChange={(e) => dispatch({ type: 'update', field: 'slug', value: e.target.value })}
              placeholder="openpivot-architecture"
              className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 font-mono text-[13px] text-[#18181b] outline-none"
            />
          </div>
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
          <div>
            <label className="block text-[12px] text-[#686d74] mb-1.5">
              标签（逗号分隔）
            </label>
            <input
              type="text"
              value={artTags}
              onChange={(e) => dispatch({ type: 'update', field: 'tags', value: e.target.value })}
              placeholder="OpenPivot, 智能体, 工程"
              className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[14px] text-[#18181b] outline-none"
            />
          </div>

          <div>
            <label className="block text-[12px] text-[#686d74] mb-1.5">作者</label>
            <input
              type="text"
              value={artAuthor}
              onChange={(e) => dispatch({ type: 'update', field: 'author', value: e.target.value })}
              className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[14px] text-[#18181b] outline-none"
            />
          </div>

          <div>
            <label className="block text-[12px] text-[#686d74] mb-1.5">封面图 URL</label>
            <div className="flex gap-2">
              <input
                type="text"
                value={artCoverUrl}
                  onChange={(e) => dispatch({ type: 'update', field: 'coverUrl', value: e.target.value })}
                placeholder="/api/media/... 或外部图片链接"
                className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 font-mono text-[12px] text-[#18181b] outline-none"
              />
              <label className="shrink-0 h-[42px] px-3 rounded-[10px] bg-[#f6f6f6] hover:bg-[#e8e8e8] inline-flex items-center text-[12px] font-medium text-[#18181b] cursor-pointer">
                {uploadingMedia ? '上传中' : '上传'}
                <input
                  type="file"
                  disabled={editingBusy}
                  accept="image/*"
                  className="hidden"
                  onChange={(e) => {
                    const f = takeFile(e.currentTarget);
                    if (f) void handleUploadMedia(f, 'cover');
                  }}
                />
              </label>
            </div>
          </div>
        </div>

        <div>
          <label className="block text-[12px] text-[#686d74] mb-1.5">文章摘要</label>
          <textarea
            rows={2}
            value={artSummary}
            onChange={(e) => dispatch({ type: 'update', field: 'summary', value: e.target.value })}
            placeholder="用于首页卡片与列表页展示的简短摘要…"
            className="w-full rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] p-3 text-[14px] text-[#18181b] outline-none"
          />
        </div>

        <div>
          <div className="flex items-center justify-between mb-1.5">
            <label className="block text-[12px] text-[#686d74]">正文（Markdown）</label>
            <label className="text-[12px] font-medium text-[#18181b] hover:opacity-65 cursor-pointer">
              + 插入图片到正文（MinIO）
              <input
                type="file"
                disabled={editingBusy}
                accept="image/*"
                className="hidden"
                onChange={(e) => {
                  const f = takeFile(e.currentTarget);
                  if (f) void handleUploadMedia(f, 'inline');
                }}
              />
            </label>
          </div>
          <textarea
            rows={10}
            value={artContent}
            onChange={(e) => dispatch({ type: 'update', field: 'content', value: e.target.value })}
            placeholder="支持标准 Markdown 语法（标题、代码块、引用、列表、图片）…"
            className="w-full rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] p-3 font-mono text-[13px] leading-[1.7] text-[#18181b] outline-none"
          />
        </div>

        <label className="inline-flex items-center gap-2 text-[13px] text-[#5d6168] cursor-pointer">
          <input
            type="checkbox"
            checked={artPublished}
            onChange={(e) => dispatch({ type: 'setPublished', value: e.target.checked })}
            className="accent-[#18181b]"
          />
          <span>立即公开展示在官网首页与研究列表</span>
        </label>

        <div>
          <button type="submit" disabled={editingBusy || busy.has('article-' + editingId)} className="rc-pill-dark min-w-[174px]">
            {savingArticle ? '保存中…' : editingId ? '保存修改' : '发布文章'}
          </button>
        </div>
      </form>

      <div>
        <div className="mb-5">
          <p className="eyebrow">ARTICLES</p>
          <h2 className="mt-2 text-[26px] font-medium text-[#18181b]">已创建文章列表</h2>
        </div>

        {articles.length === 0 ? (
          <p className="border-t border-b border-[#e8e8e8] py-8 text-[14px] text-[#686d74]">
            暂无文章记录。
          </p>
        ) : (
          <div className="overflow-x-auto border-t border-b border-[#e8e8e8]">
            <table className="w-full text-left text-[13px]">
              <thead className="border-b border-[#e8e8e8] text-[#686d74]">
                <tr>
                  <th className="py-3.5 pr-4 font-medium">标题</th>
                  <th className="py-3.5 pr-4 font-medium">标签</th>
                  <th className="py-3.5 pr-4 font-medium">状态</th>
                  <th className="py-3.5 pr-4 font-medium">发布日期</th>
                  <th className="py-3.5 text-right font-medium">操作</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-[#e8e8e8]">
                {articles.map((a) => (
                  <tr key={a.id}>
                    <td className="py-4 pr-4 font-medium text-[#18181b]">{a.title}</td>
                    <td className="py-4 pr-4 text-[#5d6168]">{a.tags.join(' · ') || '—'}</td>
                    <td className="py-4 pr-4">
                      <span className={a.published ? 'rc-tag-dark' : 'rc-tag'}>
                        {a.published ? '已发布' : '草稿'}
                      </span>
                    </td>
                    <td className="py-4 pr-4 font-mono text-[#686d74]">
                      {formatDate(a.publishedAt).split(' ')[0]}
                    </td>
                    <td className="py-4 text-right">
                      <div className="inline-flex items-center gap-3">
                        <button
                          type="button"
                          disabled={editingBusy || busy.has('article-' + a.id)}
                          onClick={() => startEditArticle(a)}
                          className="text-[#18181b] hover:opacity-55 cursor-pointer"
                        >
                          编辑
                        </button>
                        <button
                          type="button"
                          disabled={editingBusy || busy.has('article-' + a.id)}
                          onClick={() => handleToggleArticlePublished(a)}
                          className="text-[#5d6168] hover:text-[#18181b] cursor-pointer"
                        >
                          {a.published ? '转为草稿' : '发布'}
                        </button>
                        <button
                          type="button"
                          disabled={editingBusy || busy.has('article-' + a.id)}
                          onClick={() => handleDeleteArticle(a)}
                          className="text-[#d83a36] hover:opacity-65 cursor-pointer"
                        >
                          删除
                        </button>
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
    </div>
  );
}
