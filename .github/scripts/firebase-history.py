"""Keep only the synthetic fixture's markers and assert the intended test actually ran."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

CASE = "diskHistorySearchAndOpen"
TEST = "com.rankchord.nuwa.nativeapp.LargeHistoryDeviceTest"
STAGES = {"device", "seeded", "cold", "rare", "hot", "detail", "integrity", "finished"}
BROWSER = re.compile(r"https://console\.(?:developers|cloud)\.google\.com/storage/browser/([a-z0-9._/-]+)", re.I)


def storage(*args):
    return subprocess.run(
        ["gcloud", "storage", *args], capture_output=True, text=True, errors="replace", check=True
    ).stdout


def extract_markers(text):
    result = []
    for line in text.splitlines():
        if "NW_SCALE stage=" not in line:
            continue
        payload = line.split("NW_SCALE ", 1)[1].strip()
        if not re.fullmatch(r"stage=[a-zA-Z]+(?: [a-zA-Z]\w*=[\w.()+-]+)+", payload):
            continue
        fields = dict(item.split("=", 1) for item in payload.split())
        if not result or result[-1] != fields:
            result.append(fields)
    return result


def passed_cases(xml):
    for node in ET.fromstring(xml).iter("testcase"):
        if node.get("classname") != TEST or node.get("name") != CASE:
            continue
        if any(node.find(tag) is not None for tag in ("failure", "error", "skipped")):
            continue
        if node.get("status", "").lower() not in ("skipped", "notrun", "disabled"):
            yield {"class": TEST, "name": CASE, "seconds": node.get("time")}


def collect(path):
    # One invocation = one device and one attempt. Never read unrelated result directories.
    match = BROWSER.search(Path(path).read_text(errors="replace"))
    if not match:
        raise RuntimeError("No Firebase result path. Inspect the gcloud step.")
    prefix = "gs://" + match[1].rstrip("/") + "/"
    if not prefix.endswith("/" + os.environ["RESULT_DIR"].strip("/") + "/"):
        raise RuntimeError("Unexpected result location")
    records, passed = [], []
    for attempt in range(4):
        if attempt:
            time.sleep(5 * attempt)
        sources = []
        try:
            entries = storage("ls", prefix + "**").splitlines()
            for obj in entries:
                if not obj.startswith(prefix):
                    continue
                name = obj.rsplit("/", 1)[-1]
                if re.fullmatch(r"test_result(?:_\d+)?\.xml", name):
                    xml = storage("cat", obj)
                    passed.extend(passed_cases(xml))
                    sources.extend(extract_markers(xml))
                elif name in {"logcat", "logcat.txt", "instrumentation.results", "instrumentation_result.txt"}:
                    sources.extend(extract_markers(storage("cat", obj)))
        except (ET.ParseError, subprocess.CalledProcessError) as error:
            print("Artifacts still incomplete:", type(error).__name__)
        for record in sources:
            if record not in records:
                records.append(record)
        if passed and STAGES <= {x["stage"] for x in records}:
            break
    return records, passed[:1]


def validate(records, passed):
    seen = {row["stage"] for row in records}
    if not passed or STAGES - seen:
        raise RuntimeError(f"Missing passing target or measurements: passed={bool(passed)}, missing={STAGES - seen}")
    results = {}
    for row in records:
        results.setdefault(row["stage"], {}).update(row)
    required = {
        "device": {"phase": "all", "sessions": "300000", "shape": "archive"},
        "seeded": {"sessions": "300000", "messages": "300000", "docs": "600000"},
        "cold": {"sessions": "300000", "visible": "256"},
        "integrity": {"sessions": "300000", "latestQuery": "true", "checked": "12"},
        **{stage: {"n": "12"} for stage in ("rare", "hot", "detail")},
    }
    for stage, values in required.items():
        for key, expected in values.items():
            if results[stage].get(key) != expected:
                raise RuntimeError(f"Unexpected {stage}.{key}")


def main():
    out = Path("scale-metrics")
    out.mkdir(exist_ok=True)
    records, passed = collect(sys.argv[1])
    meta = {
        "commit": os.environ["GITHUB_SHA"],
        "deviceId": os.environ["DEVICE_ID"],
        "api": os.environ["DEVICE_API"],
        "sha256": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in Path("packages").glob("*.apk")},
        "results": records,
        "passed": passed,
    }
    report = json.dumps(meta, indent=2, ensure_ascii=False)
    (out / "android.json").write_text(report + "\n", encoding="utf-8")
    print(report)
    validate(records, passed)


if __name__ == "__main__":
    main()
