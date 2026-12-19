/**
 * 模块职责：管理后台文章编辑器的纯状态模型（`ArticleEditorState` 与 `articleEditorReducer`），集中描述编辑对象切换、字段修改、行级上下架/删除成功回写、保存成功复位以及媒体上传回填时的状态迁移守卫。
 * 调用链与依赖：仅依赖 `src/types.ts` 的 `ArticleItem` 类型；被 `AdminArticles.tsx` 的 `useReducer` 与 `tests/adminArticles.test.mjs` 直接调用。
 * 核心约束：
 *   1. 异步成功回写必须基于 reducer 处理时的“最新”状态判定归属：仅当当前 `editingId` 仍等于发起操作的文章 ID（新建态为 `null`）时才更新或复位表单，绝不使用发起渲染时的旧闭包覆盖另一篇文章草稿。
 *   2. 全组件只保存一份文章草稿：切换编辑对象整表替换，删除当前正在编辑的文章才清空表单；删除或上下架其他文章不得影响当前草稿内容。
 */
import type { ArticleItem } from '../types';

/** 文章编辑器可编辑的文本字段名（`published` 与 `editingId` 由独立动作维护） */
export type ArticleTextField = 'title' | 'slug' | 'tags' | 'coverUrl' | 'author' | 'summary' | 'content';

/** 文章编辑器完整状态：编辑目标 ID 与表单字段同属一份状态，保证异步回写时能原子地核对归属 */
export interface ArticleEditorState {
  editingId: string | null;
  title: string;
  slug: string;
  tags: string;
  coverUrl: string;
  author: string;
  summary: string;
  content: string;
  published: boolean;
}

/** 新建文章时的空白草稿初始值 */
export const EMPTY_ARTICLE_EDITOR: ArticleEditorState = {
  editingId: null,
  title: '',
  slug: '',
  tags: '',
  coverUrl: '',
  author: 'RankChord Team',
  summary: '',
  content: '',
  published: true
};

/** 文章编辑器动作联合：同步交互与异步成功回写都通过同一组可判定归属的动作修改最新状态 */
export type ArticleEditorAction =
  | { type: 'edit'; article: ArticleItem }
  | { type: 'reset' }
  | { type: 'update'; field: ArticleTextField; value: string }
  | { type: 'setPublished'; value: boolean }
  | { type: 'applyRowPublished'; articleId: string; published: boolean }
  | { type: 'resetIfEditing'; articleId: string | null }
  | { type: 'applyMedia'; targetEditingId: string | null; target: 'cover' | 'inline'; url: string };

/**
 * 文章编辑器纯 reducer：所有针对已有编辑目标的异步成功回写都在这里对照最新 `state.editingId`，
 * 目标已切换时原样返回旧状态引用，从而彻底隔离迟到的上下架、删除、保存复位与媒体上传回调。
 */
export function articleEditorReducer(state: ArticleEditorState, action: ArticleEditorAction): ArticleEditorState {
  switch (action.type) {
    case 'edit': {
      const article = action.article;
      return {
        editingId: article.id,
        title: article.title,
        slug: article.slug,
        tags: article.tags.join(', '),
        coverUrl: article.coverUrl || '',
        author: article.author || 'RankChord Team',
        summary: article.summary || '',
        content: article.content,
        published: article.published
      };
    }
    case 'reset':
      return { ...EMPTY_ARTICLE_EDITOR };
    case 'update':
      return { ...state, [action.field]: action.value };
    case 'setPublished':
      return { ...state, published: action.value };
    case 'applyRowPublished':
      if (state.editingId !== action.articleId) return state;
      return { ...state, published: action.published };
    case 'resetIfEditing':
      if (state.editingId !== action.articleId) return state;
      return { ...EMPTY_ARTICLE_EDITOR };
    case 'applyMedia':
      if (state.editingId !== action.targetEditingId) return state;
      if (action.target === 'cover') return { ...state, coverUrl: action.url };
      return { ...state, content: state.content + '\n\n![配图](' + action.url + ')\n' };
    default:
      return state;
  }
}
