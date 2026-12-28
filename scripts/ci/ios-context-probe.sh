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
s=s.replace(target,'app.launchArguments = ["-NUWA_UI_TEST_STRESS", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-nuwa.locale", "en-US", "-nuwa.authMode", "api-key", "-nuwa.apiBaseUrl", "https://127.0.0.1:18766/v1", "-nuwa.apiProtocol", "openai", "-nuwa.apiModel", "offline-multimodal-fixture"]')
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
        func point(_ x: CGFloat, _ y: CGFloat) {
            // Fixed iPhone SE 3 simulator. The Photos picker is a remote sheet
            // whose grid is outside the host's accessibility tree on iOS 26.5.
            XCTAssertEqual(app.frame.size, CGSize(width: 375, height: 667))
            app.coordinate(withNormalizedOffset: CGVector(dx: x / 375, dy: y / 667)).tap()
        }
        func match(_ regex: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label MATCHES[c] %@", regex)).firstMatch
        }
        func pause(_ t: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(t))
        }
        func open(_ route: XCUIElement) {
            XCTAssertTrue(waitForVisibleButton(tray))
            let bounds = tray.frame
            pause(0.5)
            XCTAssertEqual(tray.frame, bounds)
            print("NUWA_PICKER open at \(bounds)")
            tray.tap()
            guard waitForVisibleButton(route) else {
                capture("tray_missing")
                return XCTFail("Picker actions were not visible after the attachment tap")
            }
            route.tap()
            pause(2)
            let loading = app.staticTexts.matching(NSPredicate(format: "label MATCHES[c] %@", "正在载入.*|Loading.*|正在加载.*")).firstMatch
            let deadline = ProcessInfo.processInfo.systemUptime + 50
            while (loading.exists || app.activityIndicators.firstMatch.exists) && ProcessInfo.processInfo.systemUptime < deadline {
                pause(0.5)
            }
            pause(1.4)
        }
        func cancel(photos: Bool) {
            let button = match("Cancel|Close|Dismiss|取消|关闭")
            if photos { point(38, 110) }
            else if button.exists && button.isHittable { button.tap() }
            else {
                // This is a remote sheet. With no accessible Cancel button, use
                // the normal pull-down dismissal, then require the draft to return.
                let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.085))
                let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.94))
                top.press(forDuration: 0.13, thenDragTo: bottom)
            }
            pause(1.7)
            capture(photos ? "photo_cancelled" : "file_cancelled")
            XCTAssertTrue(waitForVisibleButton(send))
            XCTAssertTrue(send.isEnabled)
            XCTAssertFalse(stop.exists)
        }
        XCTAssertTrue(waitForVisibleButton(voice))
        XCTAssertFalse(send.exists)
        XCTAssertTrue(app.staticTexts["nuwa.header.title"].waitForExistence(timeout: 12))
        assertComposerSlots(action: voice)
        capture("initial")
        open(gallery)
        capture("gallery")
        pause(2)
        capture("ready")
        point(62, 364)
        pause(0.35)
        point(187, 364)
        pause(0.8)
        capture("chosen")
        point(337, 110)
        guard send.waitForExistence(timeout: 15) else {
            capture("no_import")
            return XCTFail("No image attachment was imported")
        }
        capture("after_picker")
        let ready = ProcessInfo.processInfo.systemUptime + 30
        while send.exists && !send.isEnabled && ProcessInfo.processInfo.systemUptime < ready { pause(0.2) }
        capture("after_reads")
        XCTAssertTrue(waitForVisibleButton(send))
        XCTAssertTrue(send.isEnabled, "The photo draft must be enabled after all file reads finish")
        XCTAssertFalse(voice.exists)
        XCTAssertFalse(stop.exists)
        assertComposerSlots(action: send)
        capture("imported")
        open(documents)
        capture("documents")
        let visibleFileWords = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES[c] %@", "Browse|Recents|On My iPhone|浏览|最近项目|我的 iPhone|iCloud Drive"))
        let fileAX = visibleFileWords.firstMatch.waitForExistence(timeout: 24)
        capture("files_waited")
        if !fileAX { pause(14) }
        print("NUWA_PICKER System Files text in host accessibility tree: \(fileAX)")
        // Require a visible system Files label in this capture using macOS Vision
        // after exporting the xcresult. AX does not expose every remote service.
        capture("files_ready")
        cancel(photos: false)
        open(gallery)
        pause(1.8)
        capture("reopened")
        cancel(photos: true)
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
if [[ -d "$work/layout.xcresult" ]]; then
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
if [[ "$rc" -eq 0 ]]; then
  cat > "$work/verify.swift" <<'SWIFT'
import Foundation
import Vision
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
func verify(_ prefix: String, _ phrases: [String]) throws {
    let candidates = files.filter { $0.lastPathComponent.hasPrefix("nuwa060-10_" + prefix + "_") }
    guard candidates.count == 1 else { throw NSError(domain:"NuwaExpectedPickerCapture", code:1) }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US"]
    try VNImageRequestHandler(url: candidates[0], options: [:]).perform([request])
    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string.lowercased() }
    let hits = phrases.filter { p in lines.contains { $0.contains(p) } }
    print("NUWA_PICKER verified picker \(prefix) markers=\(hits.count)")
    guard !hits.isEmpty else { throw NSError(domain:"NuwaExpectedPickerLabels", code:2) }
}
try verify("files_ready", ["recents", "browse", "on my iphone", "icloud drive", "locations", "no recent files", "downloads"])
try verify("reopened", ["photos", "select up to", "collections"])
SWIFT
  xcrun swift "$work/verify.swift" "$target"
fi
exit "$rc"
