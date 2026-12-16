#!/usr/bin/env bash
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
