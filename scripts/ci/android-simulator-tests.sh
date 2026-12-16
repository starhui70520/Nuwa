#!/usr/bin/env bash
# Only use a fresh AVD on the isolated hosted worker. No Firebase or distribution credentials.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
case "${API_LEVEL:-}" in
  27|29) image="system-images;android-$API_LEVEL;default;x86_64" ;;
  35) image="system-images;android-35;google_apis;x86_64" ;;
  *) exit 2 ;;
esac
work=$(mktemp -d "${RUNNER_TEMP:?}/nuwa-avd.XXXXXX")
export ANDROID_AVD_HOME="$work"
export PATH="${ANDROID_HOME:?}/emulator:$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
serial=emulator-5554
if adb devices | grep -F "$serial"; then echo 'Unexpected existing emulator' >&2; exit 1; fi
[[ -c /dev/kvm ]]
sudo chgrp "$(id -gn)" /dev/kvm
sudo chmod g+rw /dev/kvm
sdkmanager --install platform-tools emulator "$image"
emulator -accel-check
echo no | avdmanager create avd -n NuwaRecoveryCI -k "$image" -d pixel
# Keep KVM for the CPU. Disable host Vulkan passthrough on the headless runner.
# API 35 twice lost the whole AVD during UiAutomation capture with the deprecated indirect backend.
graphics=(-gpu swiftshader)
if [[ "$API_LEVEL" == 35 ]]; then graphics=(-gpu software -feature -Vulkan); fi
# Read the installed package version without starting a second QEMU with audio enabled.
sed -n '/^Pkg.Revision/p' "$ANDROID_HOME/emulator/source.properties"
emulator -avd NuwaRecoveryCI -port 5554 -accel on -no-window -no-audio -no-boot-anim \
  -no-snapshot -no-metrics "${graphics[@]}" -cores 2 -memory 2048 > "$work/emulator.log" 2>&1 &
pid=$!
cleanup() {
  if kill -0 "$pid" 2>/dev/null; then
    adb -s "$serial" emu kill >/dev/null 2>&1 || kill "$pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT
for attempt in {1..150}; do
  if ! kill -0 "$pid" 2>/dev/null; then tail -n 35 "$work/emulator.log"; exit 1; fi
  boot=$(adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)
  if [[ "$boot" == 1 ]]; then break; fi
  sleep 2
done
if [[ "$boot" != 1 ]]; then tail -n 35 "$work/emulator.log"; exit 1; fi
[[ $(adb -s "$serial" shell getprop ro.build.version.sdk | tr -d '\r') == "$API_LEVEL" ]]
adb -s "$serial" shell 'svc wifi disable; svc data disable; input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard'
for apk in packages/app.apk packages/tests.apk; do
  adb -s "$serial" install -r -t "$apk"
done
if ! python3 .github/scripts/emulator-regression.py; then
  if ! kill -0 "$pid" 2>/dev/null; then
    rc=0
    wait "$pid" || rc=$?
    echo "::error::AVD exited before the test run completed (status $rc)"
  fi
  exit 1
fi
