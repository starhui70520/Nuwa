"""Check the exact offline data test set on one physical device. Output no raw fixture/log data."""
from collections import Counter
from pathlib import Path
import json
import os
import re
import runpy
import sys
import time
import xml.etree.ElementTree as ET

PACKAGE = "com.rankchord.nuwa.nativeapp.data"
ROOT = Path(__file__).resolve().parents[2]


def expected_tests():
    src = ROOT / "android-native/app/src/androidTest/java" / PACKAGE.replace(".", "/")
    cases = set()
    for path in sorted(src.glob("*Test.kt")):
        source = path.read_text(encoding="utf-8")
        methods = re.findall(r"@Test\s+fun\s+(\w+)\(", source)
        if not methods or len(methods) != source.count("@Test"):
            raise ValueError(f"Review Android test discovery for {path.name}")
        cases.update((f"{PACKAGE}.{path.stem}", name) for name in methods)
    if not cases:
        raise ValueError("No Android instrumentation cases found")
    return cases


def validate(xml, expected):
    root = ET.fromstring(xml)
    seen, failed = Counter(), []
    for node in root.iter("testcase"):
        identity = (node.get("classname", ""), node.get("name", ""))
        seen[identity] += 1
        if (any(node.find(tag) is not None for tag in ("skipped", "error", "failure"))
                or node.get("status", "").lower() not in ("", "run", "passed", "success", "completed")
                or node.get("result", "").lower() not in ("", "passed", "success", "completed")):
            failed.append(identity)
            if identity in expected:
                # Never print raw failure details, device storage paths or test payloads.
                report = next((node.find(tag) for tag in ("failure", "error", "skipped")
                               if node.find(tag) is not None), None)
                if report is not None:
                    details = (report.get("message", "") + "\n" + (report.text or ""))[:10000]
                    frames = re.findall(r"\b([A-Za-z0-9_]+\.kt):(\d+)\)", details)
                    labels = re.findall(r"\b([A-Za-z0-9_]+(?:Exception|Error))\b", details)
                    print(f"Case {identity[1]}, failure types {labels[:3]}, frames {frames[:4]}")
    if failed or seen != Counter(expected):
        names = sorted((set(failed) | (expected - set(seen))) & expected)
        raise ValueError(f"Expected {len(expected)}, received {sum(seen.values())}, "
                         f"missing or failed {len(names)}: {names[:10]}")
    for tag in ("testsuite", "testsuites"):
        for node in root.iter(tag):
            if any(int(node.get(k, "0")) for k in ("failures", "errors", "skipped", "disabled")):
                raise ValueError("Android suite reported errors or skipped cases")
    return dict(Counter(name.rsplit(".", 1)[-1] for name, _ in seen))


def main(path):
    library = runpy.run_path(str(Path(__file__).with_name("firebase-history.py")))
    storage = library["storage"]
    location = library["browser_location"](Path(path).read_text(errors="replace"))
    if not location.endswith("/" + os.environ["RESULT_DIR"].strip("/")):
        raise ValueError("Different execution directory")
    expected = expected_tests()
    prefix = "gs://" + location + "/"
    for attempt in range(4):
        if attempt:
            time.sleep(5 * attempt)
        files = [obj for obj in storage("ls", prefix + "**").splitlines()
                 if obj.startswith(prefix) and re.fullmatch(r"test_result(?:_\d+)?\.xml", obj.rsplit("/", 1)[-1])]
        if not files:
            continue
        if len({obj.rsplit("/", 1)[0] for obj in files}) != 1:
            raise ValueError("Found multiple device executions")
        xmls = {storage("cat", obj) for obj in files}
        if len(xmls) != 1:
            raise ValueError("Conflicting XML reports")
        summary = dict(device=os.environ["DEVICE_ID"], api=os.environ["DEVICE_API"],
                       passed=len(expected), classes=validate(xmls.pop(), expected))
        out = Path("scale-metrics")
        out.mkdir(exist_ok=True)
        (out / "transactions.json").write_text(json.dumps(summary, indent=2))
        print(json.dumps(summary))
        return
    raise RuntimeError("Missing Test Lab results")


if __name__ == "__main__":
    main(sys.argv[1])
