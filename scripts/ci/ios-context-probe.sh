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
xcrun simctl spawn "$sim" defaults write NSGlobalDomain AppleLanguages -array en
xcrun simctl spawn "$sim" defaults write NSGlobalDomain AppleLocale -string en_US
python3 - "$work" <<'PY'
from pathlib import Path
import sys,zlib,struct
def chunk(tag,body):
    return struct.pack(">I",len(body))+tag+body+struct.pack(">I",zlib.crc32(tag+body))
for n,(w,h,a,b) in enumerate([(403,279,b'\x22\x58\xe4',b'\xff\xff\xfe'),(311,397,b'\xff\x94\x31',b'\x21\x22\x35')]):
    body=b''.join(b'\0'+b''.join(a if (((x//68)+(y//63))%2)==0 else b for x in range(w)) for y in range(h))
    (Path(sys.argv[1])/f'photo{n}.png').write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(body,8))+chunk(b'IEND',b''))
PY
xcrun simctl addmedia "$sim" "$work/photo0.png" "$work/photo1.png"
python3 - <<'PY'
from pathlib import Path
f=Path('NuwaUITests/StressTests.swift')
s=f.read_text()
target='app.launchArguments = ["-NUWA_UI_TEST_STRESS"]'
assert s.count(target)==1
s=s.replace(target,'app.launchArguments = ["-NUWA_UI_TEST_STRESS", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-nuwa.locale", "en-US"]')
needle='    /// Check the two trailing actions'
assert s.count(needle)==1
s=s.replace(needle,r'''
    func test10_SystemPhotoAndDocumentPickers() {
        let tray = app.buttons["nuwa.composer.attachmentButton"]
        let gallery = app.buttons["nuwa.composer.gallery"]
        let documents = app.buttons["nuwa.composer.documents"]
        let send = app.buttons["nuwa.composer.sendButton"]
        let stop = app.buttons["nuwa.composer.stopButton"]
        let voice = app.buttons["nuwa.composer.voiceButton"]
        func capture(_ name: String) {
            let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            item.name = "nuwa060-10_" + name
            item.lifetime = .keepAlways
            add(item)
        }
        func describe(_ label: String) {
            let buttons = app.buttons.allElementsBoundByIndex.prefix(24)
            let names = buttons.filter { $0.isHittable }.map { String($0.label.prefix(20)) + " " + String(describing: $0.frame) }
            print("NUWA_PICKER \(label) \(names)")
        }
        func match(_ regex: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label MATCHES[c] %@", regex)).firstMatch
        }
        func pause(_ t: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(t))
        }
        func open(_ route: XCUIElement) {
            XCTAssertTrue(waitForVisibleButton(tray))
            tray.tap()
            XCTAssertTrue(waitForVisibleButton(route))
            route.tap()
            pause(2)
            let loading = app.staticTexts.matching(NSPredicate(format: "label MATCHES[c] %@", "正在载入.*|Loading.*|正在加载.*")).firstMatch
            let deadline = ProcessInfo.processInfo.systemUptime + 50
            while (loading.exists || app.activityIndicators.firstMatch.exists) && ProcessInfo.processInfo.systemUptime < deadline {
                pause(0.5)
            }
            pause(1.4)
        }
        func cancel() {
            let button = match("Cancel|Close|Dismiss|取消|关闭")
            XCTAssertTrue(button.waitForExistence(timeout: 4))
            button.tap()
            pause(1)
            XCTAssertTrue(waitForVisibleButton(send))
            XCTAssertTrue(send.isEnabled)
            XCTAssertFalse(stop.exists)
        }
        XCTAssertTrue(waitForVisibleButton(voice))
        XCTAssertFalse(send.exists)
        open(gallery)
        capture("gallery")
        describe("picker")
        capture("ready")
        var tiles: [XCUIElement] = []
        for kind in [XCUIElement.ElementType.cell, .image, .button, .other] {
            let elements = app.descendants(matching: kind).allElementsBoundByIndex.prefix(50)
            let squares = elements.filter { item in
                let r = item.frame
                return r.width > 66 && r.width < 185 && abs(r.width - r.height) <= 8 &&
                    r.midY > 100 && r.midY < app.frame.height - 55 && item.isHittable
            }
            print("NUWA_PICKER kind=\(kind.rawValue) square=\(squares.count) frames=\(elements.prefix(5).map { $0.frame })")
            if squares.count >= 2 {
                tiles = Array(squares)
                print("NUWA_PICKER photo grid kind=\(kind.rawValue) count=\(tiles.count) first=\(tiles[0].frame) next=\(tiles[1].frame)")
                break
            }
        }
        guard tiles.count >= 2 else {
            capture("missing")
            return XCTFail("Expected the Photos image grid")
        }
        tiles[0].tap()
        tiles[1].tap()
        pause(0.6)
        capture("chosen")
        describe("selected")
        let addPhotos = match("Add.*|Done|Choose.*|Select.*|Confirm|添加.*|完成|选取.*|确认")
        XCTAssertTrue(addPhotos.waitForExistence(timeout: 5))
        XCTAssertTrue(addPhotos.isEnabled)
        addPhotos.tap()
        XCTAssertTrue(send.waitForExistence(timeout: 15))
        pause(1.2)
        XCTAssertTrue(waitForVisibleButton(send))
        XCTAssertTrue(send.isEnabled)
        XCTAssertFalse(voice.exists)
        XCTAssertFalse(stop.exists)
        assertComposerSlots(action: send)
        capture("imported")
        open(documents)
        capture("documents")
        describe("document")
        let visibleFileWords = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES[c] %@", "Browse|Recents|On My iPhone|浏览|最近项目|我的 iPhone|iCloud Drive"))
        XCTAssertTrue(visibleFileWords.firstMatch.waitForExistence(timeout: 6))
        cancel()
        open(gallery)
        capture("reopened")
        cancel()
        XCTAssertFalse(voice.exists)
        assertComposerSlots(action: send)
        capture("preserved")
        print("NUWA_PICKER imported, cancelled Files and Photos, still a sendable draft")
    }

'''+needle)
f.write_text(s,encoding='utf8')
PY
rc=0
xcodebuild test -project Nuwa.xcodeproj -scheme Nuwa -configuration Debug \
  -derivedDataPath "$work/DerivedData" -resultBundlePath "$work/layout.xcresult" \
  -destination "platform=iOS Simulator,id=$sim" -parallel-testing-enabled NO \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  -only-testing:NuwaUITests/StressTests/test10_SystemPhotoAndDocumentPickers 2>&1 | tee "$work/probe.log" || rc=$?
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
if len(seen)<6: raise SystemExit(f"Too few named screenshots: {len(seen)}")
PY
if ! grep -Eq 'Executed [1-9][0-9]* tests?' "$work/probe.log"; then exit 1; fi
if [[ "$rc" == 0 ]]; then
  data=$(xcrun simctl get_app_container "$sim" com.rankchord.nuwa data)
  python3 - "$work" "$data" <<'PY'
import hashlib,sys
from pathlib import Path
work,container=map(Path,sys.argv[1:])
directory=container/'Library/Application Support/Nuwa/files'
staged=[f for f in directory.iterdir() if f.is_file() and not f.name.startswith("stress_")]
def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()
expected=sorted(digest(work/f"photo{n}.png") for n in range(2))
actual=sorted(digest(f) for f in staged)
print("NUWA_PICKER original hashes",expected,"saved",len(actual),actual[:4])
assert actual==expected and len(set(actual))==2
PY
fi
exit "$rc"
