/**
 * @file iOS 发布流水线上传与外部测试分发策略决策脚本。
 *
 * 模块职责：
 * - 根据 GitHub Actions 触发事件 (`push` / `workflow_dispatch`)、Git 引用 (`refs/heads/main` / `refs/tags/v*`) 及手动开关，计算是否允许上传 TestFlight (`upload`) 与分发外部测试组 (`external`)。
 *
 * 调用链与依赖：
 * - 上游：`.github/workflows/ios-ipa.yml` 策略门禁步骤调用；`release-workflows.test.mjs` 单元测试导入。
 * - 下游：依赖 `./resolve-release-version.mjs` 校验 `vX.Y.Z` 标签合法性，并将布尔决策写入 `GITHUB_OUTPUT`。
 *
 * 核心约束：
 * - 仅信任 `refs/heads/main` 与合法 `refs/tags/vX.Y.Z` 引用，任何预览分支即使手动勾选开关也禁止上传或外发。
 * - `push` 触发时：`main` 仅上传 TestFlight 不外发；`vX.Y.Z` 标签自动上传并触发外部测试分发。
 */
import { appendFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
import { parseVersion } from './resolve-release-version.mjs'

/** 计算给定 CI 上下文下的 TestFlight 上传与外部测试分发许可布尔值。 */
export function resolveIOSPolicy({ event, ref, uploadTestflight, distributeExternal }) {
  const tagged = ref.startsWith('refs/tags/v')
  if (tagged) parseVersion(ref.slice('refs/tags/v'.length))
  const trusted = tagged || ref === 'refs/heads/main'
  const manual = event === 'workflow_dispatch'
  const upload = trusted && (event === 'push' || (manual && uploadTestflight === 'true'))
  const external = upload && (manual ? distributeExternal === 'true' : tagged)
  return { upload, external }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const { upload, external } = resolveIOSPolicy({
    event: process.env.GITHUB_EVENT_NAME,
    ref: process.env.GITHUB_REF,
    uploadTestflight: process.env.UPLOAD_TESTFLIGHT,
    distributeExternal: process.env.DISTRIBUTE_EXTERNAL,
  })
  appendFileSync(process.env.GITHUB_OUTPUT, `upload=${upload}\nexternal=${external}\n`)
}
