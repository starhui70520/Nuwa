"""Collect one iOS Test Lab matrix. Fail closed on missing or skipped workloads."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

STRESS = {
    "test01_Extreme1200TurnNovelScrollImageAndDisclosureTorture",
    "test02_MegaSessionPingPongAnd50kDrawerSearchTorture",
    "test03_DynamicVisualTierThemeAndFontSizeReLayoutTorture",
    "test04_ConcurrentStreamingScrollPreviewAndComposerTorture",
    "test05_PerformanceBaseline1200TurnsAnd50kHistory",
    "test06_PerformanceBaselineForcedVisualLiquidGlass",
    "test07_AlwaysExpandThinkingPerformanceBenchmark",
    "test08_CharacterStudioProjectAndSidebarBleedVerification",
}
PROFILES = {
    "baseline": ("testDiskSearchAndColdReopen300kSessions300kMessages", 3_000, 300_000),
    "dense": ("testDenseDiskSearchAndColdReopen300kSessions600kMessages", 300_000, 600_000),
}
BROWSER = re.compile(r"https://console\.(?:developers|cloud)\.google\.com/storage/browser/([a-zA-Z0-9._/-]+)")
CONSOLE = re.compile(r"https://console\.firebase\.google\.com/project/[^]\s]+")
MEASUREMENT = re.compile(
    r"Test Case '-\[NuwaUITests\.StressTests ([^\]]+)\]' measured \[([^\]]+)\] "
    r"average: ([-0-9.]+), relative standard deviation: ([-0-9.]+)%"
)


def parse_cases(xml):
    cases = []
    for tc in ET.fromstring(xml).iter("testcase"):
        error = next((e for e in tc if e.tag in ("failure", "error", "skipped")), None)
        skipped = tc.get("status", "").lower() in ("skipped", "notrun", "disabled")
        cases.append({
            "name": tc.get("name", ""),
            "time": float(tc.get("time", "0") or 0),
            "passed": error is None and not skipped,
            "failure": ((error.text or error.get("message", "")).strip()[:2000] if error is not None
                        else "Skipped" if skipped else ""),
        })
    return cases


def parse_log(log):
    metrics = {}
    for item in MEASUREMENT.finditer(log):
        case, metric, avg, rsd = item.groups()
        metrics.setdefault(case, {})[metric] = {"avg": float(avg), "rsd": float(rsd)}
    scale = []
    for line in log.splitlines():
        if "[NUWA_SCALE] reopen=" not in line:
            continue
        # Only the synthetic counts, phase durations and flags are for publication.
        payload = line.split("[NUWA_SCALE] ", 1)[1].strip()
        if not re.fullmatch(r"\w+=(?:-?\d+|true|false)(?: \w+=(?:-?\d+|true|false|dense|baseline))*", payload):
            continue
        if payload not in scale:
            scale.append(payload)
    return metrics, scale


def verify(cases, scale):
    expected = STRESS | {spec[0] for spec in PROFILES.values()}
    missing = expected - {c["name"] for c in cases if c["passed"]}
    if missing or any(not c["passed"] for c in cases):
        raise ValueError(f"Missing or unsuccessful XCUITests: {sorted(missing)}")
    seen = set()
    for payload in scale:
        row = dict(part.split("=", 1) for part in payload.split())
        profile, reopen = row["profile"], row["reopen"]
        _, chats, messages = PROFILES[profile]
        required = {"catalog": "300000", "title_hits": "300000", "messages": str(messages), "full_chats": str(chats)}
        timings = ["ready_ms", "title_search_ms", "search_ui_ms", "open_ui_ms", "launch_ms",
                   "welcome_wait_ms", "catalog_read_decode_ms", "verify_ms"]
        if profile == "dense":
            required.update({"common_body_hits": "80", "jump_verified": "1"})
            timings.extend(["common_body_search_ms", "jump_ui_ms"])
        if (any(row.get(key) != value for key, value in required.items())
                or row.get("catalog_workers") not in {"1", "2"}
                or any(int(row.get(key, "-1")) < 0 for key in timings)):
            raise ValueError(f"Invalid {profile} history result (reopen={reopen})")
        seen.add((profile, reopen))
    if seen != {(p, r) for p in PROFILES for r in ("true", "false")}:
        raise ValueError(f"Incomplete initial launch and process reopen results: {sorted(seen)}")


def storage(*args):
    return subprocess.run(
        ["gcloud", "storage", *args], capture_output=True, text=True, errors="replace", check=True, timeout=90,
    ).stdout


def fetch(text):
    match = BROWSER.search(text)
    if not match or "/" not in match[1].strip("/"):
        raise ValueError("Missing Test Lab result prefix")
    prefix = "gs://" + match[1].rstrip("/") + "/"
    xml, log = "", ""
    for attempt in range(4):
        if attempt:
            time.sleep(5 * attempt)
        try:
            files = storage("ls", prefix + "**").splitlines()
            for entry in sorted(files):
                if not entry.startswith(prefix):
                    continue
                name = entry.rsplit("/", 1)[-1]
                if re.fullmatch(r"test_result(?:_\d+)?\.xml", name):
                    xml = storage("cat", entry)
                elif name == "xcodebuild_output.log":
                    log = storage("cat", entry)
        except (subprocess.SubprocessError, OSError) as error:
            print("Retrying incomplete Test Lab artifacts", type(error).__name__)
        if xml and log:
            break
    return xml, log


def main():
    tier_key, tier_label, model, version, exit_code, path = sys.argv[1:7]
    text = Path(path).read_text(encoding="utf-8", errors="replace")
    url = CONSOLE.search(text)
    cases, metrics, scale = [], {}, []
    error = None
    try:
        xml, log = fetch(text)
        metrics, scale = parse_log(log)
        cases = parse_cases(xml)
        verify(cases, scale)
    except (ValueError, KeyError, ET.ParseError) as exc:
        error = str(exc)
    report = {
        "tier_key": tier_key, "tier_label": tier_label, "model": model, "version": version,
        "commit": os.environ["GITHUB_SHA"], "exit_code": int(exit_code), "console_url": url[0] if url else "",
        "cases": cases, "metrics": metrics, "scale": scale, "validation_error": error,
    }
    output = json.dumps(report, ensure_ascii=False, indent=2)
    Path(f"metrics-{tier_key}.json").write_text(output + "\n", encoding="utf-8")
    print(output)
    if error:
        raise SystemExit(error)
    raise SystemExit(int(exit_code))


if __name__ == "__main__":
    main()
