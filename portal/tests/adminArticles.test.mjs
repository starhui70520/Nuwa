/**
 * 模块职责：管理后台文章编辑器迟到的异步成功回调回归测试，覆盖编辑 A 期间行级上下架/删除 A、保存成功复位以及媒体上传成功回填在用户切换到文章 B 后才返回时，只能作用于最新仍在编辑的目标。
 * 调用链与依赖：直接导入 `src/components/articleEditorState.ts` 的纯 reducer（与 `AdminArticles.tsx` 的 `useReducer` 使用同一实现）；Node 环境未安装 jsdom/react-testing-library，因此按真实交互顺序逐动作驱动最新状态。
 * 核心约束：对已切换目标应用迟到成功动作必须返回原状态引用且不得改写 B 的 `published`、任何草稿字段或编辑目标；仍编辑同一篇时上下架应更新开关、删除应清空表单、媒体上传应回填。
 */
import assert from 'node:assert/strict';
import test from 'node:test';
import { articleEditorReducer, EMPTY_ARTICLE_EDITOR } from '../src/components/articleEditorState.ts';

/** 构造测试文章行；发布状态、标题与正文可按用例覆盖 */
const article = (id, overrides = {}) => ({
  id,
  title: '文章 ' + id,
  slug: 'article-' + id.toLowerCase(),
  tags: ['标签' + id],
  coverUrl: '/api/media/' + id + '.png',
  author: '作者' + id,
  summary: '摘要 ' + id,
  content: '正文 ' + id,
  published: true,
  ...overrides
});

/** 按组件内 `dispatch` 的调用方式推进一次 reducer 状态 */
const apply = (state, action) => articleEditorReducer(state, action);

/** 验证 R2-PRT-03 上下架竞态：A 的 PUT 在途时切去编辑 B，A 的迟到 success 不得改写 B 表单的发布开关 */
test('late toggle success for article A never flips the published flag of B draft', () => {
  const a = article('A', { published: true });
  const b = article('B', { published: true });
  let state = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: a });
  assert.equal(state.editingId, 'A');
  // 点击 A 的“转为草稿”时成功回调捕获的服务端结果
  const lateToggleA = { type: 'applyRowPublished', articleId: a.id, published: !a.published };
  // 请求在途期间切换到 B 并留下未保存草稿
  state = apply(state, { type: 'edit', article: b });
  state = apply(state, { type: 'update', field: 'title', value: 'B 未保存标题' });
  state = apply(state, { type: 'update', field: 'content', value: 'B 未保存正文草稿' });
  const beforeLateSuccess = state;

  state = apply(state, lateToggleA);

  assert.strictEqual(state, beforeLateSuccess, '迟到的 A 上下架结果应完全忽略，不得产生新状态');
  assert.equal(state.editingId, 'B');
  assert.equal(state.published, true, 'B 的发布开关必须保持用户当前值');
  assert.equal(state.title, 'B 未保存标题');
  assert.equal(state.content, 'B 未保存正文草稿');

  // 反向场景：A 原为草稿，发布成功返回时 B 仍是草稿，不能让 B 被误发布
  const draftA = article('A', { published: false });
  const draftB = article('B', { published: false });
  let reverse = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: draftA });
  reverse = apply(reverse, { type: 'edit', article: draftB });
  const reverseBefore = reverse;
  reverse = apply(reverse, { type: 'applyRowPublished', articleId: draftA.id, published: true });
  assert.strictEqual(reverse, reverseBefore);
  assert.equal(reverse.published, false);
  assert.equal(reverse.editingId, 'B');
});

/** 验证 R2-PRT-03 删除竞态：删除 A 的 DELETE 在途时切去编辑 B，A 的迟到 success 不得清空 B 草稿 */
test('late delete success for article A never clears B unsaved draft', () => {
  const a = article('A');
  const b = article('B', { title: 'B 原始标题', content: 'B 原始正文', published: false });
  let state = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: a });
  const lateDeleteA = { type: 'resetIfEditing', articleId: a.id };
  state = apply(state, { type: 'edit', article: b });
  state = apply(state, { type: 'update', field: 'title', value: 'B 草稿标题' });
  state = apply(state, { type: 'update', field: 'content', value: 'B 草稿正文，绝不能被删除 A 的回调清空' });
  state = apply(state, { type: 'setPublished', value: true });
  const beforeLateSuccess = state;

  state = apply(state, lateDeleteA);

  assert.strictEqual(state, beforeLateSuccess, '迟到的 A 删除结果应完全忽略，不得复位 B 表单');
  assert.equal(state.editingId, 'B');
  assert.equal(state.title, 'B 草稿标题');
  assert.equal(state.content, 'B 草稿正文，绝不能被删除 A 的回调清空');
  assert.equal(state.published, true);
});

/** 验证仍编辑同一篇文章时，行级上下架应更新表单开关、删除应清空表单，而操作其他文章不得干扰当前草稿 */
test('row actions still update or reset the form only when the same article remains in the editor', () => {
  const a = article('A', { published: true });
  const b = article('B', { published: false });

  let state = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: a });
  state = apply(state, { type: 'update', field: 'content', value: 'A 正在编辑的草稿' });
  state = apply(state, { type: 'applyRowPublished', articleId: a.id, published: false });
  assert.equal(state.editingId, 'A');
  assert.equal(state.published, false, '正在编辑 A 时上下架 A 成功应同步开关');
  assert.equal(state.content, 'A 正在编辑的草稿', '上下架成功不得丢失 A 的其他表单字段');
  state = apply(state, { type: 'applyRowPublished', articleId: a.id, published: true });
  assert.equal(state.published, true);

  // 编辑 A 时操作其他文章 B：上下架/删除成功均不能影响 A
  const editingA = state;
  assert.strictEqual(apply(state, { type: 'applyRowPublished', articleId: b.id, published: true }), editingA);
  assert.strictEqual(apply(state, { type: 'resetIfEditing', articleId: b.id }), editingA);
  assert.equal(state.editingId, 'A');
  assert.equal(state.content, 'A 正在编辑的草稿');

  // 删除的正是当前仍编辑的 A：清空并回到新建态
  state = apply(state, { type: 'resetIfEditing', articleId: a.id });
  assert.deepEqual(state, EMPTY_ARTICLE_EDITOR);
  assert.notStrictEqual(state, EMPTY_ARTICLE_EDITOR);
});

/** 验证保存成功复位只清理提交时的编辑目标；切去 B 后迟到的保存成功不得清空 B，未切换时正常复位 */
test('save success resets only the submitted editor target', () => {
  let state = apply(EMPTY_ARTICLE_EDITOR, { type: 'update', field: 'title', value: '新文章草稿' });
  state = apply(state, { type: 'resetIfEditing', articleId: null });
  assert.deepEqual(state, EMPTY_ARTICLE_EDITOR, '新建文章保存成功应复位');

  const a = article('A');
  const b = article('B');
  state = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: a });
  state = apply(state, { type: 'update', field: 'content', value: 'A 已提交内容' });
  state = apply(state, { type: 'edit', article: b });
  state = apply(state, { type: 'update', field: 'content', value: 'B 未保存草稿' });
  const before = state;
  assert.strictEqual(apply(state, { type: 'resetIfEditing', articleId: a.id }), before);
  assert.strictEqual(apply(state, { type: 'resetIfEditing', articleId: null }), before);
  assert.equal(state.editingId, 'B');
  assert.equal(state.content, 'B 未保存草稿');

  state = apply(state, { type: 'resetIfEditing', articleId: b.id });
  assert.deepEqual(state, EMPTY_ARTICLE_EDITOR);
});

/** 验证媒体上传成功仅回填发起上传时的同一编辑目标：封面填 URL、正文插图追加到最新正文，切去 B 后不篡改 B */
test('late media upload only fills the editor target that started it', () => {
  // 新建文章（editingId=null）发起封面与正文图片上传
  let fresh = apply(EMPTY_ARTICLE_EDITOR, { type: 'applyMedia', targetEditingId: null, target: 'cover', url: '/api/media/cover.png' });
  assert.equal(fresh.editingId, null);
  assert.equal(fresh.coverUrl, '/api/media/cover.png');
  fresh = apply(fresh, { type: 'update', field: 'content', value: '正文先写到这里' });
  fresh = apply(fresh, { type: 'applyMedia', targetEditingId: null, target: 'inline', url: '/api/media/a.png' });
  assert.equal(fresh.content, '正文先写到这里\n\n![配图](/api/media/a.png)\n');

  // 编辑 A 时上传：成功返回时仍编辑 A，应回填并保留上传期间输入的最新草稿
  const a = article('A', { coverUrl: '', content: '起始正文' });
  const b = article('B', { coverUrl: '/api/media/B.png', content: 'B 正文' });
  let state = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: a });
  state = apply(state, { type: 'update', field: 'content', value: '上传期间继续写的 A 正文' });
  state = apply(state, { type: 'applyMedia', targetEditingId: a.id, target: 'cover', url: '/api/media/a-cover.png' });
  state = apply(state, { type: 'applyMedia', targetEditingId: a.id, target: 'inline', url: '/api/media/a-inline.png' });
  assert.equal(state.editingId, 'A');
  assert.equal(state.coverUrl, '/api/media/a-cover.png');
  assert.equal(state.content, '上传期间继续写的 A 正文\n\n![配图](/api/media/a-inline.png)\n');

  // 编辑 A 发起上传后切去编辑 B：A 的迟到封面/正文图片回填均不得写入 B
  state = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: a });
  const lateCoverA = { type: 'applyMedia', targetEditingId: a.id, target: 'cover', url: '/api/media/a-late-cover.png' };
  const lateInlineA = { type: 'applyMedia', targetEditingId: a.id, target: 'inline', url: '/api/media/a-late-inline.png' };
  state = apply(state, { type: 'edit', article: b });
  state = apply(state, { type: 'update', field: 'content', value: 'B 未保存正文草稿' });
  const beforeLateUploads = state;
  state = apply(state, lateCoverA);
  state = apply(state, lateInlineA);
  assert.strictEqual(state, beforeLateUploads, 'B 的表单状态不得被 A 的迟到上传回填改写');
  assert.equal(state.editingId, 'B');
  assert.equal(state.coverUrl, '/api/media/B.png');
  assert.equal(state.content, 'B 未保存正文草稿');

  // 新建态发起的上传在切换到 B 后返回：同样不得回填 B
  let switchedFromNew = apply(EMPTY_ARTICLE_EDITOR, { type: 'edit', article: b });
  const before = switchedFromNew;
  switchedFromNew = apply(switchedFromNew, { type: 'applyMedia', targetEditingId: null, target: 'cover', url: '/api/media/new-late.png' });
  assert.strictEqual(switchedFromNew, before);
  assert.equal(switchedFromNew.coverUrl, '/api/media/B.png');
});
