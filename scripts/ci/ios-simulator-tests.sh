#!/usr/bin/env bash
# ==============================================================================
# 脚本职责：在 macOS Runner 上动态创建干净的最新版 iPhone 模拟器并执行 iOS XCTest 单元/恢复回归及 Release 编译检查。
# 触发上游：`.github/workflows/firebase-test-lab.yml` 的 iOS 模拟器测试任务调用。
# 输入环境变量：
#   - RUN_MODE: 运行模式（默认 `ios-regression` 跳过超大规模压测并加跑冷启动中断恢复 UI 测试；亦支持 `staged-downgrade` / `single-device` 全量运行）
#   - RUNNER_TEMP / GITHUB_STEP_SUMMARY: 临时 DerivedData 目录与 GitHub Step Summary 报告输出路径
# 阶段流程与核心约束：
#   1. 解析 `simctl list -j` 自动挑选最高版本可用 iOS Runtime 与 iPhone 机型创建独立模拟器，`EXIT` trap 自动关机并删除设备。
#   2. 禁用代码签名运行 `NuwaTests`，强制校验日志匹配 `Executed [1-9][0-9]* test`，防止空 Scheme 假绿。
#   3. 在 `ios-regression` 模式下额外执行 `PublicationRelaunchUITests` 四个落盘中断点双冷启动恢复验证及 Release 模拟器构建校验。
# ==============================================================================
# Uses a fresh simulator, no distribution signing material or Firebase credentials.
set -euo pipefail
: "${RUNNER_TEMP:?missing runner temp directory}"
: "${GITHUB_STEP_SUMMARY:?missing job summary}"
cd "$(dirname "$0")/../../ios"
mode=${RUN_MODE:-ios-regression}
work=$(mktemp -d "$RUNNER_TEMP/nuwa-simulator.XXXXXX")
log="$work/xctest.log"
sim=''
cleanup() {
  if [[ -n "$sim" ]]; then
    xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
    xcrun simctl delete "$sim" || true
  fi
}
trap cleanup EXIT

sim=$(xcrun simctl list devices available -j | python3 -c '
import json, re, subprocess, sys
devices = json.load(sys.stdin).get("devices", {})
ios = sorted((rt for rt in devices if ".iOS-" in rt),
             key=lambda rt: tuple(map(int, re.findall(r"\d+", rt))), reverse=True)
for rt in ios:
    for dev in devices[rt]:
        model = dev.get("deviceTypeIdentifier", "")
        if dev.get("isAvailable") and ".iPhone-" in model:
            created = subprocess.check_output(["xcrun", "simctl", "create", "Nuwa CI", model, rt], text=True)
            print(created.strip())
            sys.exit(0)
sys.exit("No available iPhone runtime and device pair")
')
[[ -n "$sim" ]]
args=()
case "$mode" in
  ios-regression)
    # Functional checks only. Keep the established scale and performance jobs opt-in.
    args+=(
      -skip-testing:NuwaTests/BugfixStressPerfTests/testLongChat32KTokenInspection1000RoundsThroughput
      -skip-testing:NuwaTests/BugfixStressPerfTests/testHeavyThinkingAndSearchReplyPresentationThroughput
      -skip-testing:NuwaTests/BugfixStressPerfTests/testArchiveMagicSniffDirectJsonAndTruncatedSalvagePerf
      -skip-testing:NuwaTests/BugfixStressPerfTests/testCompactionRuleAttachmentRetentionAndDocxExtractionPerf
      -skip-testing:NuwaTests/CharacterStudioTests/testInformationFogAndThreeTierRetrievalStress
      -skip-testing:NuwaTests/SessionSearchSnapshotTests/testCommonTitleKeepsAll300kRowsReachableInCatalogOrder
      -skip-testing:NuwaTests/SessionDrawerSnapshotTests/testAll300kRowsRemainReachableAcrossOrdinaryAndProjectPages
    )
    ;;
  staged-downgrade|single-device) ;;
  *) echo "Unexpected test mode" >&2; exit 2 ;;
esac

common=(-project Nuwa.xcodeproj -derivedDataPath "$work/DerivedData" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO)
xcodebuild test "${common[@]}" -scheme NuwaTests -configuration Debug \
  -destination "platform=iOS Simulator,id=$sim" -parallel-testing-enabled NO \
  ${args[@]+"${args[@]}"} 2>&1 | tee "$log"
# Guard against a successful empty scheme or a missing test bundle.
if ! grep -Eq 'Executed [1-9][0-9]* tests?' "$log"; then
  echo "::error::XCTest reported no executed tests"
  exit 1
fi
{
  echo '### iOS XCTest'
  echo '```text'
  grep -E 'Executed [0-9]+ tests?|\[PERF\]' "$log" | tail -n 15
  echo '```'
} >> "$GITHUB_STEP_SUMMARY"

if [[ "$mode" == ios-regression ]]; then
  recovery_log="$work/recovery.log"
  xcodebuild test "${common[@]}" -scheme NuwaRecoveryTests -configuration Debug \
    -destination "platform=iOS Simulator,id=$sim" -parallel-testing-enabled NO \
    -only-testing:NuwaRecoveryUITests/PublicationRelaunchUITests 2>&1 | tee "$recovery_log"
  for method in testRecordedBeforeFirstMove testFirstFileMoved testAllFilesMovedBeforeCommit \
                testDatabaseCommittedBeforeAcknowledgement; do
    if ! grep -Eq "PublicationRelaunchUITests[ .]$method.*passed" "$recovery_log"; then
      echo "::error::No passing recovery case for $method"
      exit 1
    fi
  done
  echo 'Four interruption points passed with two cold launches each.' >> "$GITHUB_STEP_SUMMARY"
  xcodebuild build "${common[@]}" -scheme Nuwa -configuration Release \
    -destination 'generic/platform=iOS Simulator' -quiet
fi
