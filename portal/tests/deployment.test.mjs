/**
 * 模块职责：审计容器化部署配置文件（`docker-compose.yml`、`.env.example`、`Dockerfile`、`.dockerignore`）的安全基线与供应链锁定约束。
 * 调用链与依赖：由 `node --import tsx --test` 执行，静态读取 `portal/` 根目录下的部署声明文件做正则与结构断言。
 * 核心约束：
 *   1. 对象存储最小暴露面：验证 `docker-compose.yml` 中 MinIO 仅绑定 `127.0.0.1` 本地回环端口、以 `1000:1000` 非 root 运行且强制要求显式配置 `MINIO_ACCESS_KEY` / `MINIO_SECRET_KEY`，Portal 容器以非特权 `node` 用户运行。
 *   2. 构建确定性与密钥防打包：验证 `Dockerfile` 全程使用 `--frozen-lockfile` 且不把 `pnpm-lock.yaml` 设为可选通配符，验证 `.dockerignore` 默认全拒（`**`）并显式排除 `.env*`、本地 `data`、`node_modules` 与 `.git`。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';

/** 读取 `portal/` 根目录下指定部署配置文件的 UTF-8 文本 */
const read = (file) => fs.readFile(new URL('../' + file, import.meta.url), 'utf8');

/** 验证 Compose 编排保持 MinIO 仅回环监听、非特权用户运行并强制注入存储密钥 */
test('Compose keeps MinIO loopback-only and requires explicit storage credentials', async () => {
  const yaml = await read('docker-compose.yml');
  const sample = await read('.env.example');
  for (const field of ['MINIO_ACCESS_KEY', 'MINIO_SECRET_KEY']) {
    const required = '$' + '{' + field + ':?Configure ' + field + '}';
    assert.ok(yaml.includes(field + ': ' + required));
    assert.ok(sample.split(/\r?\n/).includes(field + '='));
  }
  assert.ok(yaml.includes('CI_DEPLOY_TOKEN: $' + '{CI_DEPLOY_TOKEN:-}'));
  assert.ok(sample.split(/\r?\n/).includes('CI_DEPLOY_TOKEN='));
  const storage = yaml.split('\n  portal:')[0];
  assert.match(storage, /user: "1000:1000"/);
  assert.deepEqual(storage.match(/[\d.:]+:900[01]/g), ['127.0.0.1:9000:9000', '127.0.0.1:9001:9001']);
  assert.match(yaml, /target: portal\s+user: node/);
});

/** 验证 Dockerfile 锁定依赖安装且 .dockerignore 严密隔离本地环境变量与运行时数据 */
test('container installation is locked and runtime files exclude environment data', async () => {
  const recipe = await read('Dockerfile');
  const ignore = await read('.dockerignore');
  const installs = recipe.split(/\r?\n/).filter((line) => line.startsWith('RUN pnpm install'));
  assert.deepEqual(installs, ['RUN pnpm install --frozen-lockfile', 'RUN pnpm install --prod --frozen-lockfile']);
  assert.doesNotMatch(recipe, /pnpm-lock\.yaml\*/);
  assert.match(recipe, /USER node\s+ENV NODE_ENV=production/);
  assert.match(recipe, /USER 1000:1000/);
  assert.match(ignore, /^\*\*$/m);
  assert.match(ignore, /^\*\*\/\.env\*$/m);
  assert.doesNotMatch(ignore, /^!(?:\.env|data|node_modules|\.git)/m);
});
