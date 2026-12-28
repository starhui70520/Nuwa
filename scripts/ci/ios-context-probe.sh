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
p=Path("NuwaUITests/StressTests.swift")
s=p.read_text()
key='func test09_ComposerAttachmentSeparationAndQuotaSettings() {'
assert s.count(key)==1
s=s.replace(key,key+r'''
        func snapshot(_ label: String, _ a: XCUIElement, _ b: XCUIElement) {
            let left = a.frame
            let right = b.frame
            print("NUWA_CONTEXT \(label) left=\(left) right=\(right) intersection=\(left.intersection(right)) screen=\(app.frame) keyboard=\(app.keyboards.firstMatch.exists)")
            print("NUWA_CONTEXT \(label) hitA=\(a.isHittable) hitB=\(b.isHittable) enabledA=\(a.isEnabled) enabledB=\(b.isEnabled)")
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "nuwa060-09_\(label)"
            shot.lifetime = .keepAlways
            add(shot)
        }
''')
for needle, snapshot in [
 ('XCTAssertFalse(photos.frame.intersects(documents.frame))','snapshot("tray", photos, documents)'),
 ('XCTAssertFalse(attach.frame.intersects(send.frame))','snapshot("draft", attach, send)'),
]:
    assert s.count(needle)==1
    s=s.replace(needle,snapshot+"\n        "+needle)
for label in ("voice", "keyboard"):
    needle = '        assertComposerSlots(action: '+label+')'
    assert s.count(needle)>=1
    s=s.replace(needle,'        snapshot("'+label+'", attach, '+label+')\n'+needle,1)
needle='        assertComposerSlots(action: send)'
assert s.count(needle)>=1
last=s.rindex(needle)
assert s[last+len(needle):].startswith('\n    }')
s=s[:last]+needle+r'''
        let think = app.buttons["nuwa.composer.thinkingToggle"]
        if (think.value as? String) != "on" { think.tap() }
        send.tap()
        XCTAssertTrue(stop.exists || stop.waitForExistence(timeout: 5))
        let rects = (attach.frame, stop.frame)
        XCTAssertFalse(rects.0.intersects(rects.1), "Overlap in stop state")
        print("NUWA_CONTEXT stop attachment=\(rects.0) stop=\(rects.1)")
        let proof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        proof.name = "nuwa060-09_stream"
        proof.lifetime = .keepAlways
        add(proof)
        XCTAssertTrue(waitForVisibleButton(voice))
        XCTAssertFalse(stop.exists)
        // Use a new reply so that the simulator's short offline response cannot
        // finish while XCTest encodes the previous screenshot and reads frames.
        input.tap()
        input.typeText("Stop this reply")
        XCTAssertTrue(waitForVisibleButton(send))
        send.tap()
        XCTAssertTrue(stop.exists || stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(waitForVisibleButton(voice))
        XCTAssertFalse(stop.exists)
        print("NUWA_CONTEXT second stream stopped by button and returned to voice")
'''+s[last+len(needle):]
s=s.replace('        for control in controls {', r'''        print("NUWA_CONTEXT all=\(controls.map { $0.frame })")
        for control in controls {''')
opened='XCTAssertTrue(memory.waitForExistence(timeout: 5), "Missing image memory control in character session")'
assert s.count(opened)==1
s=s.replace(opened,opened+'''
        let qaOpened = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        qaOpened.name = "nuwa060-08_opened_character_memory"
        qaOpened.lifetime = .keepAlways
        add(qaOpened)
''')
s=s.replace('name = "08_', 'name = "nuwa060-08_')
p.write_text(s)
PY
rc=0
xcodebuild test -project Nuwa.xcodeproj -scheme Nuwa -configuration Debug \
  -derivedDataPath "$work/DerivedData" -resultBundlePath "$work/layout.xcresult" \
  -destination "platform=iOS Simulator,id=$sim" -parallel-testing-enabled NO \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  -only-testing:NuwaUITests/StressTests/test08_CharacterStudioProjectAndSidebarBleedVerification \
  -only-testing:NuwaUITests/StressTests/test09_ComposerAttachmentSeparationAndQuotaSettings 2>&1 | tee "$work/probe.log" || rc=$?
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
if len(seen)<8: raise SystemExit(f"Too few named screenshots: {len(seen)}")
PY
if ! grep -Eq 'Executed [1-9][0-9]* tests?' "$work/probe.log"; then exit 1; fi
exit "$rc"
