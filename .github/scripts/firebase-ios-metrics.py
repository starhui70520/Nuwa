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
STUDIO_CASE = "testStudioDrawer300kSessions270kBindings"
STUDIO_COUNTS = {"catalog": 300000, "bindings": 270000, "ordinary": 30000,
                 "grouped": 240000, "projects": 32, "first": 7504, "chats": 120}
BROWSER = re.compile(r"https://console\.(?:developers|cloud)\.google\.com/storage/browser/([a-zA-Z0-9._/:-]+)(?=[\]\s]|$)")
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


def verify_studio(cases, log):
    """A single dedicated device case, with numeric counters from both launches."""
    if len(cases) != 1 or cases[0]["name"] != STUDIO_CASE or not cases[0]["passed"]:
        raise ValueError("Expected one passing Studio XCUITest")
    launch = set(STUDIO_COUNTS) | {"ready_ms", "seed_ms", "catalog_ms", "drawer_ms", "read_ms"}
    page = {"session", "cap", "swipes", "page2_session", "page2_ms", "page3_ms", "open_ms"}
    schema = {
        "initial": launch, "reopen": launch, "character": {"session", "open_ms"},
        "project": page, "ordinary": page,
        "search": {"title_hits", "body_hits", "session", "jump", "title_ms", "search_ms", "jump_ms"},
    }
    results = {}
    for line in log.splitlines():
        if "[NUWA_STUDIO] " not in line:
            continue
        payload = line.split("[NUWA_STUDIO] ", 1)[1].strip()
        if not re.fullmatch(r"stage=[a-z]+(?: [a-z0-9_]+=[0-9]{1,10})+", payload):
            raise ValueError("Invalid Studio measurement format")
        name, *parts = payload.split()
        stage = name[6:]
        data = {key: int(value) for key, value in (part.split("=") for part in parts)}
        if len(parts) != len(data) or set(data) != schema.get(stage):
            raise ValueError("Unknown or incomplete Studio measurement")
        if stage in results and results[stage] != data:
            raise ValueError("Conflicting Studio measurement")
        results[stage] = data
    if set(results) != set(schema):
        raise ValueError("Missing Studio launch, navigation, pagination or jump")
    for stage in ("initial", "reopen"):
        if any(results[stage][k] != v for k, v in STUDIO_COUNTS.items()):
            raise ValueError("Wrong Studio catalog or binding population")
    if results["character"]["session"] != 8:
        raise ValueError("Character route did not select the latest independent conversation")
    for stage in ("project", "ordinary"):
        row = results[stage]
        for key, lower in (("page2_session", 120), ("session", 240)):
            i = row[key]
            offset = (i // 320) * 8 + i % 10 if stage == "project" else i // 10
            valid = ((i // 10) % 32 == 0 and 1 <= i % 10 <= 7) if stage == "project" else i % 10 == 9
            if not valid or not lower <= offset < lower + 120:
                raise ValueError("Wrong Studio row or page")
        if (not 360 <= row["cap"] <= 480 or row["cap"] % 120 or not 2 <= row["swipes"] <= 36
                or row["page2_ms"] > row["page3_ms"]):
            raise ValueError("Invalid Studio scroll window or timing")
    search = results["search"]
    if (search["title_hits"], search["body_hits"], search["session"], search["jump"]) != (300000, 1, 299990, 1):
        raise ValueError("Studio search or grouped role jump incomplete")
    return results


def verify_benchmarks(metrics):
    for name in sorted(STRESS):
        if not name.startswith(("test05_", "test06_", "test07_")):
            continue
        for metric in ("Clock Monotonic Time, s", "CPU Time (nuwa), s", "Memory Peak Physical (nuwa), kB"):
            if metrics.get(name, {}).get(metric, {}).get("avg", 0) <= 0:
                raise ValueError(f"Missing {metric} for {name}")


def storage(*args):
    return subprocess.run(
        ["gcloud", "storage", *args], capture_output=True, text=True, errors="replace", check=True, timeout=90,
    ).stdout


def fetch(text):
    match = BROWSER.search(text)
    if not match or "/" not in match[1].strip("/"):
        raise ValueError("Missing Test Lab result prefix")
    # iOS names include a literal UTC time (hh:mm:ss). Never accept a
    # truncated timestamp or list the whole test-artifacts bucket.
    location = match[1].rstrip("/")
    if not re.fullmatch(r"test-lab-[a-zA-Z0-9.-]+/\d{4}-\d{2}-\d{2}_\d{2}:\d{2}:\d{2}\.\d+_[a-zA-Z0-9_-]+", location):
        raise ValueError("Unexpected iOS Test Lab result directory")
    prefix = "gs://" + location + "/"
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
    if not xml or not log:
        raise ValueError("Incomplete iOS Test Lab XML or device measurements")
    return xml, log


def job_log(job):
    """Read one device job only from this workflow and branch."""
    if not re.fullmatch(r"[0-9]{6,18}", job):
        raise ValueError("Provide a numeric iOS Actions job ID")
    uri = f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/jobs/{job}"
    meta = json.loads(subprocess.check_output(["gh", "api", uri], timeout=60))
    tier = re.match(r"Tier ([123]) \(", meta["name"])
    if (meta["head_branch"] != os.environ["GITHUB_REF_NAME"]
            or meta["workflow_name"] != "Nuwa Firebase Test Lab Stress Tests" or not tier):
        raise ValueError("Only this branch's iOS stress jobs can be inspected")
    flags = ["--allow-escape-sequences"] if b"--allow-escape-sequences" in subprocess.check_output(
        ["gh", "api", "--help"]) else []
    text = subprocess.check_output(["gh", "api", *flags, uri + "/logs"], timeout=60).decode(errors="replace")
    if len(BROWSER.findall(text)) != 1:
        raise ValueError("Expected one iOS Test Lab location")
    category = "studio" if meta["name"].startswith("Tier 1 (Studio 300k)") else tier[1]
    return category, meta["head_sha"], text


def previous_result(job):
    """Recover metrics only for an already-passed device."""
    tier, sha, text = job_log(job)
    count = r"1 test cases? passed" if tier == "studio" else r"10 test cases passed"
    axis = re.search(r"Passed\s+│\s+([A-Za-z0-9_]+)-([0-9.]+)-zh_CN-portrait\s+│\s+" + count + r"\b", text)
    if not axis:
        raise ValueError("Unexpected iOS device result or case count")
    key = "studio" if tier == "studio" else "tier" + tier
    return (key, "Revalidated " + axis[1] + " / " + axis[2],
            axis[1], axis[2], 0, text, sha)


def diagnostics(xml, log):
    """Expose only fixed categories, known test names and source line numbers."""
    expected = STRESS | {spec[0] for spec in PROFILES.values()}
    cases = parse_cases(xml)
    if any(c["name"] == STUDIO_CASE for c in cases) or "StudioScaleUITests" in log:
        expected = {STUDIO_CASE}
    signals = {
        "timeout": r"timed? ?out|timeout exceeded|time limit exceeded",
        "metricEngine": r"MXMMetric|MetricKit|willStartAtEstimatedTime|failed to start measuring",
        "appLaunch": r"failed to launch|launch.*timed? ?out",
        "accessibility": r"failed to get.*snapshot|accessibility.*timed? ?out|failed to scroll to visible",
        "executionAllowance": r"time allowance|exceeded.*time limit|execution time.*exceeded",
        "runner": r"test runner (?:exited|crashed)|lost connection|connection (?:was )?invalidated|test runner failed",
        "restart": r"restarting after|retrying test|restart(?:ing)? test runner",
        "memory": r"jetsam|memory pressure|memory limit|memory warning|resource type memory",
        "crash": r"sig(?:kill|abrt|segv|trap|bus)|exc_bad_access|crash(?:ed|ing)\b|unexpectedly quit",
        "assert": r"XCTAssert\w* failed|XCTFail|assertion fail",
        "interaction": r"failed to (?:tap|scroll|swipe|synthesize|find)|not hittable",
        "measurement": r"metric.+failed|failed to (?:collect|measure)|standard deviation.+exceed",
        "device": r"device (?:disconnected|is locked|was locked|lost)|device.*unavailable",
        "error": r": error:|testing failed|test failed|fatal error",
    }
    boundaries = {name: {"started": 0, "passed": 0, "failed": 0} for name in sorted(expected)}
    categories = {}
    active = "unassigned"
    for line in log.splitlines():
        case = re.search(r"Test Case .{0,96}?\b(test\w+)\b.{0,8} (started|passed|failed)\b", line)
        if case and case[1] in expected:
            active = case[1]
            boundaries[active][case[2]] += 1
        flags = [key for key, rule in signals.items() if re.search(rule, line, re.I)]
        if flags:
            counters = categories.setdefault(active, {})
            for flag in flags:
                counters[flag] = counters.get(flag, 0) + 1
            where = re.search(r"\b(?:StressTests|ScaleHistoryUITests|StudioScaleUITests)\.swift:(\d{1,5})\b", line)
            if where:
                counters.setdefault("lines", set()).add(int(where[1]))
        if case and case[2] != "started":
            active = "unassigned"
    for counters in categories.values():
        if "lines" in counters:
            counters["lines"] = sorted(counters["lines"])
    return {
        "missingOrFailed": sorted(expected - {c["name"] for c in cases if c["passed"]}),
        "unknownCases": sum(c["name"] not in expected for c in cases),
        "unspecified": sum("TEST_STATUS_UNSPECIFIED" in c["failure"] for c in cases),
        "events": boundaries, "signals": categories,
    }


def main():
    if sys.argv[1] == "--diagnose":
        _, _, text = job_log(sys.argv[2])
        output = json.dumps(diagnostics(*fetch(text)), indent=2)
        Path("ios-diagnostics.json").write_text(output + "\n", encoding="utf-8")
        print(output)
        return
    if sys.argv[1] == "--recollect":
        tier_key, tier_label, model, version, exit_code, text, commit = previous_result(sys.argv[2])
    else:
        tier_key, tier_label, model, version, exit_code, path = sys.argv[1:7]
        text = Path(path).read_text(encoding="utf-8", errors="replace")
        commit = os.environ["GITHUB_SHA"]
    url = CONSOLE.search(text)
    cases, metrics, scale = [], {}, []
    error = None
    try:
        xml, log = fetch(text)
        cases = parse_cases(xml)
        if tier_key == "studio":
            # Publish numeric fixture evidence only, never UI snapshots from failures.
            cases = [{**c, "name": STUDIO_CASE if c["name"] == STUDIO_CASE else "unknown",
                      "failure": "" if c["passed"] else "Failed or skipped"} for c in cases]
            metrics = verify_studio(cases, log)
        else:
            metrics, scale = parse_log(log)
            verify(cases, scale)
            verify_benchmarks(metrics)
    except (ValueError, KeyError, ET.ParseError) as exc:
        error = str(exc)
    report = {
        "tier_key": tier_key, "tier_label": tier_label, "model": model, "version": version,
        "commit": commit, "exit_code": int(exit_code), "console_url": url[0] if url else "",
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
