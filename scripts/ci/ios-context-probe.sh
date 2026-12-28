#!/usr/bin/env bash
# Visual checks only. No project signing material, no linked accounts and no persistent simulator.
set -euo pipefail
cd "$(dirname "$0")/../../ios"
: "${RUNNER_TEMP:?missing RUNNER_TEMP}"
target="$RUNNER_TEMP/nuwa-ios-visuals"
mkdir -p "$target"
work=$(mktemp -d "$RUNNER_TEMP/nuwa-layout.XXXXXX")
sim=''
cleanup() {
  if [[ -n "$sim" ]]; then
    xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
    xcrun simctl delete "$sim" || true
  fi
}
trap cleanup EXIT
sim=$(python3 - <<'PY'
import json, re, subprocess, sys
def control(*args):
    return subprocess.check_output(['xcrun', 'simctl', *args], text=True)
all_devices = json.loads(control("list", "devices", "available", "-j"))["devices"]
runtimes = json.loads(control("list", "runtimes", "-j"))["runtimes"]
usable = [r for r in runtimes if ".iOS-" in r["identifier"] and r.get("isAvailable")]
usable.sort(key=lambda r: tuple(map(int, re.findall(r"\d+", r["identifier"]))), reverse=True)
for rt in usable:
    rid = rt["identifier"]
    ids = [m["identifier"] for m in rt.get("supportedDeviceTypes", []) if ".iPhone-" in m.get("identifier", "")]
    ids += [m["deviceTypeIdentifier"] for m in all_devices.get(rid, []) if ".iPhone-" in m.get("deviceTypeIdentifier","")]
    ids = list(dict.fromkeys(ids))
    def order(m):
        return next((n for n, suffix in enumerate(("-SE-3rd-generation", "-13-mini", "-16-Pro", "-16")) if m.endswith(suffix)), 100)
    for device in sorted(ids, key=order):
        try:
            created = control("create", "Nuwa UI verification", device, rid).strip()
            if not re.fullmatch(r"[A-Fa-f0-9-]{36}", created):
                raise SystemExit("Unexpected device ID")
            print("Selected", device, rid, file=sys.stderr)
            print(created)
            sys.exit(0)
        except subprocess.CalledProcessError:
            continue
sys.exit("No available iPhone simulator")
PY
)
[[ -n "$sim" ]]
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b
xcrun simctl spawn "$sim" defaults write NSGlobalDomain AppleLanguages -array zh-Hans en
xcrun simctl spawn "$sim" defaults write NSGlobalDomain AppleLocale -string zh_CN
python3 - <<'PY'
from pathlib import Path
f=Path('NuwaUITests/StressTests.swift')
s=f.read_text()
old='app.launchArguments = ["-NUWA_UI_TEST_STRESS"]'
assert s.count(old)==1
s=s.replace(old,'app.launchArguments = ["-NUWA_UI_TEST_STRESS", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-nuwa.locale", "en-US"]')
needle='    /// Check the two trailing actions'
assert s.count(needle)==1
f.write_text(s.replace(needle,r'''
    func test11_AttachmentOnFirstTap() {
        let tray = app.buttons["nuwa.composer.attachmentButton"]
        let gallery = app.buttons["nuwa.composer.gallery"]
        let files = app.buttons["nuwa.composer.documents"]
        let send = app.buttons["nuwa.composer.sendButton"]
        let voice = app.buttons["nuwa.composer.voiceButton"]
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        let title = app.staticTexts["nuwa.header.title"]
        func proof(_ label: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "nuwa060-11_" + label
            shot.lifetime = .keepAlways
            add(shot)
        }
        for trial in 1...5 {
            if trial > 1 {
                app.terminate()
                XCTAssertTrue(app.wait(for: .notRunning, timeout: 20))
                app.launch()
                XCTAssertTrue(timeline.waitForExistence(timeout: 25))
            }
            XCTAssertTrue(waitForVisibleButton(voice))
            XCTAssertFalse(send.exists)
            XCTAssertTrue(waitForVisibleButton(tray))
            tray.tap()
            let opened = waitForVisibleButton(gallery)
            let titleConfirmed = title.exists && title.label.contains("潮汐钟楼")
            print("NUWA_FIRST run=\(trial) opened=\(opened) titleConfirmed=\(titleConfirmed) keyboard=\(app.keyboards.firstMatch.exists) frame=\(tray.frame)")
            proof("after_first_tap_\(trial)")
            XCTAssertTrue(opened)
            XCTAssertTrue(titleConfirmed)
            XCTAssertTrue(waitForVisibleButton(files))
            XCTAssertFalse(gallery.frame.intersects(files.frame))
            XCTAssertFalse(send.exists)
            tray.tap()
            assertDismissed(gallery, "First panel failed to close")
            XCTAssertTrue(waitForVisibleButton(voice))
        }
    }
'''+needle))
PY
rc=0
xcodebuild test -project Nuwa.xcodeproj -scheme Nuwa -configuration Debug \
  -derivedDataPath "$work/DerivedData" -resultBundlePath "$work/layout.xcresult" \
  -destination "platform=iOS Simulator,id=$sim" -parallel-testing-enabled NO \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  -only-testing:NuwaUITests/StressTests/test11_AttachmentOnFirstTap 2>&1 | tee "$work/probe.log" || rc=$?
if [[ -d "$work/layout.xcresult" ]]; then
  xcrun xcresulttool export attachments --path "$work/layout.xcresult" --output-path "$work/exported"
fi
python3 - "$work/exported" "$target" <<'PY'
import sys, json, shutil, re
from pathlib import Path
root, out = map(Path, sys.argv[1:])
meta = json.loads((root/"manifest.json").read_text(encoding="utf8"))
seen=set()
def extract(obj):
    if isinstance(obj, list):
        for node in obj: extract(node)
    elif isinstance(obj, dict):
        item = obj.get("exportedFileName")
        if item:
            file=(root/item).resolve()
            assert file.parent == root.resolve() and file.is_file()
            name = " ".join(str(x) for x in obj.values() if isinstance(x,str))
            m = re.search(r"nuwa060-[A-Za-z0-9_-]+", name)
            if m:
                sig=file.read_bytes()[:12]
                ext = ".png" if sig.startswith(b"\x89PNG") else ".jpg" if sig.startswith(b"\xff\xd8") else None
                if not ext: return
                label=m[0]
                if label in seen: label+="-"+str(len(seen))
                seen.add(label)
                shutil.copyfile(file, out/(label+ext))
                print(label, file.stat().st_size)
        else:
            for child in obj.values(): extract(child)
extract(meta)
if len(seen)!=5: raise SystemExit(f"Too few named screenshots: {len(seen)}")
PY
if ! grep -Eq 'Executed [1-9][0-9]* tests?' "$work/probe.log"; then exit 1; fi
exit "$rc"
