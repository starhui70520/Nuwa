#!/usr/bin/env bash
# ==============================================================================
# 脚本职责：构建 HarmonyOS 未签名 Release HAP 安装包并进行离线包结构预检。
# 触发上游：`.github/workflows/harmony-hap.yml` 构建阶段调用。
# 输入环境变量：
#   - VER: 语义化发布版本号（如 1.2.3）
#   - VER_CODE: 派生整数构建号，必须与 `resolve-release-version.mjs` 计算结果一致
#   - RUNNER_TEMP: GitHub Actions 临时目录（用于隔离备份配置文件与暂存未签名产物）
# 阶段流程与核心约束：
#   1. 备份 `AppScope/app.json5` 与 `build-profile.json5`，注册 `EXIT` trap 确保异常退出也还原工作区。
#   2. 注入发布版本号并剥离 `default` 产品的 `signingConfig`，强制产物走独立离线签名步骤。
#   3. 准备离线英文词库、安装 OHPM 依赖并执行鸿蒙无守护进程构建产出 Release HAP。
#   4. 调用 HAP 容器元数据校验脚本核验包内 `module.json` 后输出至 `$RUNNER_TEMP`。
# ==============================================================================
set -euo pipefail

cd harmony
private=$(mktemp -d "$RUNNER_TEMP/nuwa-hap-build.XXXXXX")
restore() {
  if [[ -f "$private/ready" ]]; then
    cp "$private/app.json5" AppScope/app.json5
    cp "$private/build-profile.json5" build-profile.json5
  fi
  rm -f -- "$private/app.json5" "$private/build-profile.json5" "$private/ready"
  rmdir -- "$private"
}
trap restore EXIT
cp AppScope/app.json5 build-profile.json5 "$private/"
touch "$private/ready"

# The build job operates on a disposable checkout. Still restore both files on
# failure so a rerun can never inherit a partially staged version or profile.
node --input-type=module <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
import { parseJson5, parseVersion } from '../.github/scripts/resolve-release-version.mjs'

const { name, code } = parseVersion(process.env.VER)
if (String(code) !== process.env.VER_CODE) throw new Error('Inconsistent release version.')
const app = parseJson5(readFileSync('AppScope/app.json5', 'utf8'))
const profile = parseJson5(readFileSync('build-profile.json5', 'utf8'))
const product = profile.app.products.find(({ name }) => name === 'default')
if (!product) throw new Error('Missing default product.')
delete product.signingConfig
app.app.versionName = name
app.app.versionCode = code
writeFileSync('AppScope/app.json5', JSON.stringify(app, null, 2) + '\n')
writeFileSync('build-profile.json5', JSON.stringify(profile, null, 2) + '\n')
NODE

node scripts/prepare-offline-english.mjs
ohpm install --all
hvigorw assembleHap --mode module -p product=default -p module=entry@default -p buildMode=release --no-daemon
hap=entry/build/default/outputs/default/entry-default-unsigned.hap
python3 ../.github/scripts/verify-harmony-hap.py "$hap"
cp "$hap" "$RUNNER_TEMP/Nuwa-v$VER-harmony-unsigned.hap"
