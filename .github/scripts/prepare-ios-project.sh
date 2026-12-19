#!/usr/bin/env bash
# ==============================================================================
# 脚本职责：在 macOS CI Runner 上切换目标 Xcode 工具链并使用 XcodeGen 生成 iOS 工程文件。
# 触发上游：`.github/workflows/ios-ipa.yml` 与 `.github/workflows/firebase-test-lab.yml` iOS 任务前置步骤。
# 输入环境变量：
#   - IOS_RELEASE_RUNNER: 当取值为 `xcode-27` 时固定绑定 `/Applications/Xcode_27.2.app` 并写入 `GITHUB_ENV`
#   - GITHUB_ENV: GitHub Actions 跨步骤环境变量文件
# 核心约束：生成后强制断言共享 Scheme `Nuwa.xcscheme` 存在，防止后续 `xcodebuild` 静默回退或找不到目标。
# ==============================================================================
set -euo pipefail
if [[ "$IOS_RELEASE_RUNNER" == xcode-27 ]]; then
  export DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer
  echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"
fi
cd ios
if ! command -v xcodegen >/dev/null 2>&1; then
  brew install xcodegen
fi
xcodegen generate
test -f Nuwa.xcodeproj/xcshareddata/xcschemes/Nuwa.xcscheme
