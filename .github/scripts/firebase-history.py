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
STAGES = {
    "device", "seeded", "cold", "rare", "hot", "detail", "integrity", "finished",
    "uiCold", "uiDrawer", "uiSearch", "uiPage", "uiJump", "nearMiss", "indexState",
}


def matrix(mode):
    if mode == "android-scale":
        devices = [
            ("shiba", "34", "Pixel 8", "archive"),
            ("a03sutfn", "33", "Galaxy A03s", "archive"),
            ("a10", "29", "Galaxy A10", "archive"),
            ("shiba", "34", "Pixel 8", "pairs"),
            ("aruba", "30", "moto e20", "pairs"),
            ("a10", "29", "Galaxy A10", "pairs"),
            ("a06", "35", "Galaxy A06", "pairs"),
            ("a15x", "36", "Galaxy A15 5G", "pairs"),
        ]
    elif mode == "android-profile":
        # Compare identical workloads and model IDs with the debug runs.
        return [d for d in matrix("android-scale") + matrix("android-compat")
                if (d["id"], d["shape"]) in {
                    ("shiba", "pairs"), ("aruba", "pairs"), ("a10", "pairs"),
                    ("a15x", "pairs"), ("F01L", "archive"), ("a03sutfn", "archive"),
                }]
    elif mode == "android-scroll":
        # Compare actual frame intervals on the two 128 MiB heap devices, the slow
        # archive devices and one high-end reference. Keep these out of ordinary timings.
        return [d for d in matrix("android-profile") if d["id"] != "a15x"]
    elif mode == "android-backup":
        devices = [
            ("shiba", "34", "Pixel 8", "pairs"),
            ("aruba", "30", "moto e20", "pairs"),
            ("F01L", "27", "F-01L", "archive"),
        ]
    elif mode == "android-recovery":
        devices = [
            ("aruba", "30", "moto e20", "array"),
            ("aruba", "30", "moto e20", "rescue"),
            ("F01L", "27", "F-01L", "array"),
            ("SH-01L", "28", "AQUOS sense2", "rescue"),
            ("shiba", "36", "Pixel 8", "rescue"),
        ]
    elif mode == "android-compat":
        devices = [
            ("RMX3231", "30", "RMX3231", "pairs"),
            ("a12", "31", "Galaxy A12", "archive"),
            ("gta4lwifi", "31", "Galaxy Tab A7", "archive"),
            ("F01L", "27", "F-01L", "archive"),
            ("SH-01L", "28", "AQUOS sense2", "archive"),
        ]
    else:
        raise ValueError("Unknown Android history mode")
    return [dict(id=i, api=api, name=n, shape=s) for i, api, n, s in devices]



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


def diagnostics(xml):
    """Keep test source locations and known failure categories. Never publish arbitrary logs."""
    failures = []
    for case in ET.fromstring(xml).iter("testcase"):
        if case.get("classname") != TEST or case.get("name") != CASE:
            continue
        for item in case:
            if item.tag not in {"error", "failure", "skipped"}:
                continue
            message = (item.text or "") + " " + item.get("message", "") + " " + item.get("type", "")
            failures.append({
                "type": item.tag,
                "exceptions": sorted(set(re.findall(r"\b[A-Za-z]+(?:Exception|Error)\b", message)))[:8],
                "locations": re.findall(r"(?:LargeHistory\w+Test|ChatViewModel|SearchIndexDatabase|"
                                        r"HistorySearch|HistoryCatalog|MainActivity)\.kt:\d+", message)[:10],
                "checks": [name for name in ("No visible open drawer", "No visible open sidebar", "cold history",
                                            "History failed to open", "Drawer button", "No visible rendered hit",
                                            "No visible search field", "No visible Next first row",
                                            "No visible Previous first row", "No visible Latest first row",
                                            "Last session and bottom page link", "Timed out waiting for", "Could not set drawer query",
                                            "Instrumentation run failed", "Process crashed", "ANR")
                           if name.lower() in message.lower()],
            })
    return failures


def window_events(log):
    """Count fixed signals inside the lab UI interval. Return no free-form log data."""
    start = log.rfind("NW_SCALE stage=nearMiss")
    if start < 0:
        return {"interval": False}
    window = log[start:].split("NW_SCALE stage=uiFrames", 1)[0]
    app = r"com\.rankchord\.nuwa\.scalelab\b"
    signals = {
        "started": r"(?:START u\d+|wm_create_activity|am_create_activity).*" + app,
        "displayed": r"(?:Displayed|wm_activity_launch_time|am_activity_launch_time).*" + app,
        "focusGained": r"(?:Focus entering|Focus request|Gaining focus|Focus moving to).*" + app,
        "focusLost": r"(?:Focus leaving|Losing focus|Removing focus from).*" + app,
        "screenOff": r"(?:Going to sleep|Turning off display|Screen turned off|Display state changed to OFF)",
        "wake": r"(?:Waking up from|Turning on display|Screen turned on|Display state changed to ON)",
        "keyguard": r"(?:keyguardShowing=true|mShowingLockscreen=true|showingKeyguard=true)",
        "permission": r"GrantPermissionsActivity",
        "anr": r"(?:ANR in|am_anr).*" + app,
        "crash": r"(?:am_crash|AndroidRuntime.*Process:).*" + app,
    }
    return {"interval": True, **{
        key: len(re.findall(pattern, window, re.I)) for key, pattern in signals.items()
    }}


def inspect_previous_job(job):
    """Read only instrumented history results for a previous run on this same branch."""
    if not re.fullmatch(r"[0-9]{6,18}", job):
        raise ValueError("Provide the numeric Android Actions job ID")
    uri = f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/jobs/{job}"
    meta = json.loads(subprocess.check_output(["gh", "api", uri]))
    if (meta["head_branch"] != os.environ["GITHUB_REF_NAME"]
            or not meta["name"].startswith("Android 300k / ")
            or meta["workflow_name"] != "Nuwa Firebase Test Lab Stress Tests"):
        raise ValueError("Only this branch's Android 300k jobs can be inspected")
    # Restrict collection to the exact device and shape printed by a known matrix job.
    allowed = {
        d["id"] + "-" + d["shape"]: d
        for mode in ("android-scale", "android-compat", "android-recovery", "android-backup", "android-profile", "android-scroll")
        for d in matrix(mode)
        if meta["name"] == f"Android 300k / {d['name']} / API {d['api']} / {d['shape']}"
    }
    flags = ["--allow-escape-sequences"] if b"--allow-escape-sequences" in subprocess.check_output(
        ["gh", "api", "--help"]) else []
    raw = subprocess.check_output(["gh", "api", *flags, uri + "/logs"], timeout=60)
    match = BROWSER.search(raw.decode(errors="replace"))
    if not match:
        raise RuntimeError("No Test Lab directory recorded")
    parts = match[1].strip("/").split("/")
    if (len(parts) != 4 or not re.fullmatch(r"test-lab-[a-zA-Z0-9.-]+", parts[0])
            or parts[1] != "nuwa-scale" or parts[2] != f"{meta['run_id']}-{meta['run_attempt']}"
            or parts[3] not in allowed):
        raise RuntimeError("Unexpected result prefix")
    prefix = "gs://" + "/".join(parts) + "/"
    count = 0
    successful = False
    entries = storage("ls", prefix + "**").splitlines()
    for entry in entries:
        if not entry.startswith(prefix) or not re.fullmatch(r"test_result(?:_\d+)?\.xml", entry.split("/")[-1]):
            continue
        xml = storage("cat", entry)
        failed, passed = diagnostics(xml), list(passed_cases(xml))
        print(json.dumps({"job": job, "failed": failed, "passed": passed}))
        if failed:
            for obj in entries:
                if obj.startswith(prefix) and obj.rsplit("/", 1)[-1] in {"logcat", "logcat.txt"}:
                    print("UI interval event counts", json.dumps(window_events(storage("cat", obj))))
            return
        successful |= bool(passed)
        count += 1
    if not count:
        raise ValueError("This test job did not publish a test result XML file")
    if not successful:
        return
    # A runner timeout can occur during the hardware queue. The test may finish later.
    # Attribute recovered measurements only to the original commit and job.
    device = allowed[parts[3]]
    os.environ.update(DEVICE_API=device["api"], SHAPE=device["shape"],
                      RECOVERY=str(device["shape"] in ("array", "rescue")).lower(),
                      ROUND_TRIP="false")
    records, passed = collect_prefix(prefix)
    if any(row.get("stage") == "exportChecked" for row in records):
        os.environ["ROUND_TRIP"] = "true"
    validate(records, passed)
    out = Path("scale-metrics")
    out.mkdir(exist_ok=True)
    (out / "android.json").write_text(json.dumps({
        "sourceJob": job, "sourceRun": meta["run_id"], "commit": meta["head_sha"],
        "deviceId": device["id"], "api": device["api"], "results": records, "passed": passed,
    }, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def required_stages():
    if os.environ.get("RECOVERY") == "true":
        return {"device", "fixture", "restoreReady", "restoreCommitted", "restored", "restoreRepeated"}
    if os.environ.get("ROUND_TRIP") == "true":
        return STAGES | {"exportChecked", "restoreReady", "restoreCommitted", "restored"}
    if os.environ.get("PROFILE") == "true":
        return STAGES | {
            "uiFrames", "atomicRead", "payloadChecked", "adjacentMiss",
            "spread", "spreadDetail", "shortQuery", "catalogSweep",
        } | ({"studio"} if os.environ.get("STUDIO") == "true" and os.environ["SHAPE"] == "pairs" else set()) | (
            {"uiScroll", "uiPhase", "uiBottomPage"} if os.environ.get("SCROLL") == "true" else set()
        )
    return STAGES


def collect(path):
    # One invocation = one device and one attempt. Never read unrelated result directories.
    match = BROWSER.search(Path(path).read_text(errors="replace"))
    if not match:
        raise RuntimeError("No Firebase result path. Inspect the gcloud step.")
    prefix = "gs://" + match[1].rstrip("/") + "/"
    if not prefix.endswith("/" + os.environ["RESULT_DIR"].strip("/") + "/"):
        raise RuntimeError("Unexpected result location")
    return collect_prefix(prefix)


def collect_prefix(prefix):
    records, passed = [], []
    for attempt in range(4):
        if attempt:
            time.sleep(5 * attempt)
        sources, signals = [], []
        failed = False
        try:
            entries = storage("ls", prefix + "**").splitlines()
            for obj in entries:
                if not obj.startswith(prefix):
                    continue
                name = obj.rsplit("/", 1)[-1]
                if re.fullmatch(r"test_result(?:_\d+)?\.xml", name):
                    xml = storage("cat", obj)
                    passed.extend(passed_cases(xml))
                    if failures := diagnostics(xml):
                        failed = True
                        print("Target test diagnostics", json.dumps(failures))
                    sources.extend(extract_markers(xml))
                elif name in {"logcat", "logcat.txt", "instrumentation.results", "instrumentation_result.txt"}:
                    text = storage("cat", obj)
                    sources.extend(extract_markers(text))
                    if name in {"logcat", "logcat.txt"}:
                        signals.append(window_events(text))
        except (ET.ParseError, subprocess.CalledProcessError) as error:
            print("Artifacts still incomplete:", type(error).__name__)
        for record in sources:
            if record not in records:
                records.append(record)
        if failed:
            print("UI interval event counts", json.dumps(signals))
            return records, []
        if passed and required_stages() <= {x["stage"] for x in records}:
            break
    return records, passed[:1]


def validate_misses(records, stage):
    misses = [r for r in records if r["stage"] == stage]
    if ({r.get("kind") for r in misses} != {"title", "body"}
            or any(r.get("reads") != "0" or r.get("canceled") != "false" or int(r["ms"]) < 0 for r in misses)):
        raise RuntimeError(f"Unexpected payload reads or incomplete search in {stage}")


def validate_coverage(records, results, samples):
    sweep = results.get("catalogSweep", {})
    # 300000 entries, pages of 256 with 224 entries on the last page.
    for key, expected in {
        "sessions": "300000", "unique": "300000", "pinned": "17", "pages": "1172", "reverse": "1172",
    }.items():
        if sweep.get(key) != expected:
            raise RuntimeError(f"Incomplete catalog traversal: {key}")
    if any(int(sweep.get(key, 0)) <= 0 for key in ("forwardMs", "backwardMs")):
        raise RuntimeError("Missing traversal timing")
    terms = [r for r in records if r["stage"] == "shortQuery"]
    if ({r.get("length") for r in terms} != {"1", "2", "3"}
            or any(r.get("count") != "60" or int(r.get("ms", -1)) < 0 for r in terms)):
        raise RuntimeError("Incomplete common short phrase results")
    for stage in ("spread", "spreadDetail"):
        row = results.get(stage, {})
        if row.get("n") != str(samples) or not 0 <= int(row["p50Ms"]) <= int(row["p95Ms"]) <= int(row["maxMs"]):
            raise RuntimeError(f"Invalid distributed search samples: {stage}")


def validate_studio(records):
    rows = [r for r in records if r["stage"] == "studio"]
    by_step = {r.get("step"): r for r in rows}
    steps = {"seed", "start", "history", "ready", "expanded", "page", "search", "character", "complete", "ui"}
    if by_step.keys() != steps:
        raise RuntimeError("Missing or unexpected project checkpoints")
    if {r.get("target") for r in rows if r["step"] == "search"} != {"1", "150000", "300000"}:
        raise RuntimeError("Incomplete project and ordinary cross-page search")
    for row in rows:
        if any(int(row.get(key, 0)) <= 0 for key in ("heapKiB", "pssKiB")):
            raise RuntimeError("Missing project memory measurements")
        if row["step"] != "start" and int(row.get("ms", -1)) < 0:
            raise RuntimeError("Missing project timings")
    if (by_step["seed"].get("bindings") != "270000" or by_step["ready"].get("visible") != "256"
            or not 0 <= int(by_step["ready"].get("bindings", -1)) <= 256
            or not 0 <= int(by_step["complete"].get("bindings", -1)) <= 2
            or by_step["ui"].get("pages") != "3" or by_step["ui"].get("selected") != "true"):
        raise RuntimeError("Incomplete project fixture, unbounded resident links or an unverified UI selection")


def validate_scroll(records):
    """Both directions and a real bottom-page action must pass in each window."""
    rows = [r for r in records if r["stage"] in {"uiScroll", "uiPhase", "uiBottomPage"}]
    if {r.get("iteration") for r in rows} != {"1", "2", "3"}:
        raise RuntimeError("Missing scroll windows")
    for i in ("1", "2", "3"):
        window = [r for r in rows if r["iteration"] == i]

        def only(stage, phase=None):
            samples = [r for r in window if r["stage"] == stage and r.get("phase") == phase]
            if len(samples) != 1:
                raise RuntimeError(f"Missing or ambiguous {stage}/{phase} in window {i}")
            return samples[0]

        drag = only("uiScroll")
        bottom = only("uiBottomPage")
        if any(r.get("restored") != "true" or r.get("rows") != "256" for r in (drag, bottom)):
            raise RuntimeError("Scroll did not restore the original page")
        if (not 5 <= int(drag.get("reachedIndex", -1)) < 256 or int(drag.get("viewportPx", 0)) <= 0
                or [drag.get(key) for key in ("olderDrags", "newerDrags", "homeDrags")] != ["4", "4", "1"]
                or bottom.get("direct") not in {"true", "false"} or int(bottom.get("accessibilityScrolls", -1)) < 0):
            raise RuntimeError("Incomplete scroll sequence")
        for name in ("scrollOlder", "scrollNewer", "bottomNext", "bottomLatest"):
            phase = only("uiPhase", name)
            if int(phase.get("durationMs", -1)) < 0:
                raise RuntimeError("Missing gesture duration")
            if name.startswith("scroll"):
                if (int(phase["durationMs"]) <= 0 or int(phase.get("frames", 0)) <= 0
                        or int(phase.get("droppedBefore", -1)) < 0
                        or int(phase.get("layoutP95Ms", -1)) < 0 or int(phase.get("drawP95Ms", -1)) < 0
                        or not 0 <= int(phase["over100"]) <= int(phase["over50"]) <= int(phase["frames"])
                        or not 0 <= int(phase["p50Ms"]) <= int(phase["p95Ms"]) <= int(phase["maxMs"])):
                    raise RuntimeError("Missing or invalid drag frame data")


def validate_iterations(records, required):
    stages = {"uiCold", "uiDrawer", "uiPage", "uiSearch", "uiJump", "uiFrames"}
    rounds = {row.get("iteration") for row in records if row["stage"] in stages}
    if rounds != {"1", "2", "3"}:
        raise RuntimeError("Expected three independent windows")
    for iteration in sorted(rounds):
        rows = [r for r in records if r.get("iteration") == iteration and r["stage"] in stages]
        if {r["stage"] for r in rows} != stages:
            raise RuntimeError(f"Incomplete UI pass {iteration}")
        for row in rows:
            if any(row.get(k) != v for k, v in required.get(row["stage"], {}).items()):
                raise RuntimeError(f"Incorrect UI pass {iteration}")
            if row["stage"] == "uiFrames" and int(row["frames"]) <= 0:
                raise RuntimeError(f"Missing frame samples in UI pass {iteration}")
        for stage, key, expected in (
            ("uiPage", "action", {"Next", "Previous", "Latest"}),
            ("uiSearch", "target", {"scale-41", "scale-1"}),
        ):
            if {r.get(key) for r in rows if r["stage"] == stage} != expected:
                raise RuntimeError(f"Incomplete {stage} in UI pass {iteration}")


def validate(records, passed, *, reuse_fixture=False, samples=24):
    """Cloud runs always validate their own seed. Local AVDs can explicitly reuse a seeded DB."""
    if not 3 <= samples <= 100:
        raise ValueError("Invalid sample count")
    if reuse_fixture and (os.environ.get("PROFILE") != "true"
                          or os.environ.get("RECOVERY") == "true" or os.environ.get("ROUND_TRIP") == "true"):
        raise ValueError("Only local profile runs can reuse an existing fixture")
    seen = {row["stage"] for row in records}
    missing = required_stages() - seen
    if reuse_fixture:
        missing.discard("seeded")
    if not passed or missing:
        raise RuntimeError(f"Missing passing target or measurements: passed={bool(passed)}, missing={missing}")
    results = {}
    for row in records:
        results.setdefault(row["stage"], {}).update(row)
    shape = os.environ["SHAPE"]
    if os.environ.get("RECOVERY") == "true":
        if shape not in ("array", "rescue"):
            raise ValueError("Unknown recovery shape")
        for stage, expected in {
            "device": {"phase": "recover", "sessions": "300000", "sdk": os.environ["DEVICE_API"]},
            "fixture": {"count": "300000"},
            "restoreReady": {"count": "300000"},
            "restoreCommitted": {},
            "restored": {"sessions": "300000", "messages": "600000"},
            "restoreRepeated": {"skipped": "300000", "changes": "0"},
        }.items():
            if results[stage].get("shape") != shape or any(results[stage].get(k) != v for k, v in expected.items()):
                raise RuntimeError(f"Unexpected recovery data in {stage}")
        for stage, keys in {
            "fixture": ("bytes", "ms"),
            "restored": ("prepareMs", "commitMs", "checkMs", "heapHighKiB", "pssKiB"),
            "restoreRepeated": ("ms",),
        }.items():
            if any(int(results[stage][key]) <= 0 for key in keys):
                raise RuntimeError(f"Missing recovery timings in {stage}")
        return
    if shape not in ("pairs", "archive"):
        raise ValueError("Unknown data shape")
    dense = shape == "pairs"
    required = {
        "device": {"phase": "all", "sessions": "300000", "shape": shape, "sdk": os.environ["DEVICE_API"]},
        "seeded": {"sessions": "300000", "messages": "600000" if dense else "300000",
                   "docs": "900000" if dense else "600000"},
        "cold": {"sessions": "300000", "visible": "256"},
        "integrity": {"sessions": "300000", "latestQuery": "true", "checked": str(samples)},
        "uiCold": {"sessions": "300000", "shape": shape},
        "indexState": {"covered": "true", "firstTicket": "0", "backlog": "false"},
        "uiJump": {"messages": "2" if dense else "100", "target": "a1-1" if dense else "a1-50"},
        **{stage: {"n": str(samples)} for stage in ("rare", "hot", "detail")},
    }
    if reuse_fixture:
        required.pop("seeded")
        required["device"]["phase"] = "profile"
        if "seeded" in results:
            raise RuntimeError("Existing fixture was unexpectedly replaced")
    if "studio" in seen or (dense and os.environ.get("STUDIO") == "true"):
        if reuse_fixture or not dense:
            raise RuntimeError("A studio benchmark requires a fresh pairs fixture")
        validate_studio(records)
    if os.environ.get("PROFILE") == "true" or results["device"].get("build") == "benchmark":
        required["device"].update(build="benchmark", debuggable="false")
        required["atomicRead"] = {"reads": "40", "writes": "36", "mixed": "0"}
        required["payloadChecked"] = {"unicode": "true"}
        # Older diagnostic captures predate the held WAL write and adjacency checks.
        if os.environ.get("PROFILE") == "true" or "walSnapshot" in results.get("atomicRead", {}):
            required["atomicRead"]["walSnapshot"] = "true"
            validate_misses(records, "adjacentMiss")
        if not 0 < int(results.get("atomicRead", {}).get("concurrent", 0)) <= 40:
            raise RuntimeError("No reads during the write sequence")
        validate_iterations(records, required)
        if os.environ.get("SCROLL") == "true" or "uiScroll" in seen:
            validate_scroll(records)
        if os.environ.get("PROFILE") == "true" or "catalogSweep" in results:
            validate_coverage(records, results, samples)
    if os.environ.get("ROUND_TRIP") == "true":
        required.update({
            "exportChecked": {"sessions": "300000", "dense": str(dense).lower()},
            "restoreReady": {"count": "300000", "shape": shape},
            "restoreCommitted": {"shape": shape},
            "restored": {"sessions": "300000", "messages": "600000" if dense else "300000", "shape": shape},
        })
        for stage, fields in {
            "exportChecked": ("bytes", "exportMs", "checkMs", "heapHighKiB", "pssKiB"),
            "restored": ("prepareMs", "commitMs", "checkMs", "heapHighKiB", "pssKiB"),
        }.items():
            if any(int(results[stage][k]) <= 0 for k in fields):
                raise RuntimeError(f"Missing archive timings in {stage}")
    validate_misses(records, "nearMiss")
    for stage, keys in (("uiPage", {"Next", "Previous", "Latest"}), ("uiSearch", {"scale-41", "scale-1"})):
        values = {r.get("action", r.get("target")) for r in records if r["stage"] == stage}
        if values != keys:
            raise RuntimeError(f"Unexpected {stage} coverage: {values}")
    for stage in ("rare", "hot", "detail"):
        median, p95, maximum = (int(results[stage][k]) for k in ("p50Ms", "p95Ms", "maxMs"))
        if not 0 <= median <= p95 <= maximum:
            raise RuntimeError(f"Invalid percentiles for {stage}")
    # Diagnostics may load earlier revisions without frame metrics. A zero-frame
    # sample is reported as unavailable, never as evidence of smooth rendering.
    for row in records:
        if row["stage"] == "uiFrames":
            frames, dropped, over50, over100 = (int(row[k]) for k in ("frames", "dropped", "over50", "over100"))
            median, p95, maximum = (int(row[k]) for k in ("p50Ms", "p95Ms", "maxMs"))
            if not (0 <= over100 <= over50 <= frames and dropped >= 0 and 0 <= median <= p95 <= maximum):
                raise RuntimeError("Invalid frame timing sample")
        if row["stage"] in {"uiDrawer", "uiSearch", "uiPage", "uiJump"} and int(row["visibleMs"]) < 0:
            raise RuntimeError("Missing UI timing")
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
    if len(sys.argv) == 3 and sys.argv[1] == "--inspect":
        inspect_previous_job(sys.argv[2])
    elif sys.argv[1:] == ["--matrix"]:
        print("devices=" + json.dumps(matrix(os.environ["MODE"]), separators=(",", ":")))
    else:
        main()
