"""iOS Firebase Test Lab 真机压力测试与 30 万会话规模指标采集校验脚本。

模块职责：
- 从 Google Cloud Storage 拉取单次 iOS Test Lab 执行产出的 JUnit XML 与 `xcodebuild_output.log`。
- 针对常规 11 用例矩阵（9 个 `StressTests` + `baseline`/`dense` 两个 30 万会话冷启动重开测试）或独立 `StudioScaleUITests` 用例执行失败关闭（Fail-closed）校验。
- 提取 XCTest 性能基准（时钟耗时、CPU 时间、物理内存峰值）与 `[NUWA_SCALE]` / `[NUWA_STUDIO]` 合成打点，支持 `--diagnose` 脱敏故障归因与 `--recollect` 历史通过任务重采集。

调用链与依赖：
- 上游：`.github/workflows/firebase-test-lab.yml` iOS 真机任务后置步骤调用；`test_firebase_metrics.py` 与 `test_firebase_ios_studio.py` 导入测试。
- 下游：调用 `gcloud storage` 与 `gh api`，输出 `metrics-<tier_key>.json` 或 `ios-diagnostics.json`。

核心安全与完整性约束：
- 严禁跨执行目录合并文件或用重试 XML 覆盖失败 XML；失败诊断仅暴露预定义信号计数、受控测试名与 Swift 源码行号，彻底剔除原始日志文本与 UI 快照。
"""

from collections import Counter
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

COMPOSER_CASE = "test09_ComposerAttachmentSeparationAndQuotaSettings"
STRESS = {
    "test01_Extreme1200TurnNovelScrollImageAndDisclosureTorture",
    "test02_MegaSessionPingPongAnd50kDrawerSearchTorture",
    "test03_DynamicVisualTierThemeAndFontSizeReLayoutTorture",
    "test04_ConcurrentStreamingScrollPreviewAndComposerTorture",
    "test05_PerformanceBaseline1200TurnsAnd50kHistory",
    "test06_PerformanceBaselineForcedVisualLiquidGlass",
    "test07_AlwaysExpandThinkingPerformanceBenchmark",
    "test08_CharacterStudioProjectAndSidebarBleedVerification",
    COMPOSER_CASE,
}
PROFILES = {
    "baseline": ("testDiskSearchAndColdReopen300kSessions300kMessages", 3_000, 300_000),
    "dense": ("testDenseDiskSearchAndColdReopen300kSessions600kMessages", 300_000, 600_000),
}
REGULAR_CASES = STRESS | {spec[0] for spec in PROFILES.values()}
LEGACY_CASES = REGULAR_CASES - {COMPOSER_CASE}
# The isolated media-memory XCUITest build must pass the cold relaunch probe
# in addition to all 11 regular tests. Keep every other suite unchanged.
if os.getenv("GITHUB_REF_NAME") == "qa/v060-iosmemftl":
    REGULAR_CASES = REGULAR_CASES | {"testCompactedOriginalsSurviveRelaunch"}

BENCHMARKS = ("Clock Monotonic Time, s", "CPU Time (nuwa), s", "Memory Peak Physical (nuwa), kB")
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
    """解析 iOS Test Lab JUnit XML 中的全部 `testcase` 状态，并兜底捕获未归属到具体用例的套件级失败或跳过。"""
    cases = []
    root = ET.fromstring(xml)
    for tc in root.iter("testcase"):
        error = next((e for e in tc if e.tag in ("failure", "error", "skipped")), None)
        invalid = (tc.get("status", "").lower() not in ("", "run", "passed", "success", "completed")
                   or tc.get("result", "").lower() not in ("", "passed", "success", "completed"))
        failure = ""
        if error is not None:
            detail = (error.text or "") + " " + error.get("message", "")
            failure = "TEST_STATUS_UNSPECIFIED" if "TEST_STATUS_UNSPECIFIED" in detail else error.tag
        elif invalid:
            failure = "Skipped or unsuccessful XML status"
        try:
            seconds = float(tc.get("time", "0") or 0)
            if not math.isfinite(seconds) or seconds < 0:
                raise ValueError
        except ValueError:
            raise ValueError("Invalid XCUITest duration") from None
        cases.append({
            "name": tc.get("name", ""),
            "time": seconds,
            "passed": error is None and not invalid,
            "failure": failure,
        })
    suites = [node for node in root.iter() if node.tag in {"testsuite", "testsuites"}]
    if any(not re.fullmatch(r"[0-9]+", suite.get(key, "0")) for suite in suites
           for key in ("tests", "failures", "errors", "skipped")):
        raise ValueError("Invalid XCUITest suite counters")
    if all(c["passed"] for c in cases) and any(
            any(int(suite.get(key, "0")) for key in ("failures", "errors", "skipped"))
            or ("tests" in suite.attrib and int(suite.get("tests")) != len(list(suite.iter("testcase"))))
            for suite in suites):
        cases.append({"name": "", "time": 0, "passed": False, "failure": "Unattributed suite failure or skip"})
    return cases


def parse_log(log):
    """从 `xcodebuild_output.log` 提取 XCTest `measured [...]` 性能均值/标准差与 `[NUWA_SCALE]` 合成指标行。"""
    metrics = {}
    for item in MEASUREMENT.finditer(log):
        case, metric, avg, rsd = item.groups()
        value = {"avg": float(avg), "rsd": float(rsd)}
        if metrics.setdefault(case, {}).setdefault(metric, value) != value:
            raise ValueError("Conflicting XCUITest performance measurements")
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
    # Detect conflicts in the entire input before publishing allowlisted names.
    return {name: {key: value for key, value in values.items() if key in BENCHMARKS}
            for name, values in metrics.items() if name in STRESS}, scale


def case_issues(cases, expected):
    """Only report known names. A passing repeat never erases a failed attempt."""
    counts = Counter(c["name"] for c in cases)
    failed = {c["name"] for c in cases if not c["passed"]}
    return {
        "missingOrFailed": sorted((expected - counts.keys()) | (expected & failed)),
        "duplicateCases": sorted(name for name in expected if counts[name] > 1),
        "unknownCases": sum(count for name, count in counts.items() if name not in expected),
    }


def verify(cases, scale, *, legacy=False, require_baseline_jump=False):
    """Require each named case exactly once and both launches for both 300k profiles."""
    expected = LEGACY_CASES if legacy else REGULAR_CASES
    issues = case_issues(cases, expected)
    if any(issues.values()):
        raise ValueError(f"Missing, repeated or unsuccessful XCUITests: {issues}")
    seen = set()
    for payload in scale:
        parts = payload.split()
        row = dict(part.split("=", 1) for part in parts)
        if len(row) != len(parts):
            raise ValueError("Duplicate iOS scale field")
        profile, reopen = row["profile"], row["reopen"]
        if (profile, reopen) in seen:
            raise ValueError("Conflicting iOS measurements for the same profile and launch")
        _, chats, messages = PROFILES[profile]
        required = {"catalog": "300000", "title_hits": "300000", "messages": str(messages), "full_chats": str(chats)}
        timings = ["ready_ms", "title_search_ms", "search_ui_ms", "open_ui_ms", "launch_ms",
                   "welcome_wait_ms", "catalog_read_decode_ms", "verify_ms"]
        if profile == "dense":
            required["common_body_hits"] = "80"
            timings.append("common_body_search_ms")
        if profile == "dense" or not legacy or require_baseline_jump or {"jump_verified", "jump_ui_ms"} & row.keys():
            required["jump_verified"] = "1"
            timings.append("jump_ui_ms")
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
    """确认 `test05_` / `test06_` / `test07_` 三个性能基准用例均记录了正数的时钟耗时、CPU 耗时与物理内存峰值。"""
    for name in sorted(STRESS):
        if not name.startswith(("test05_", "test06_", "test07_")):
            continue
        for metric in BENCHMARKS:
            if metrics.get(name, {}).get(metric, {}).get("avg", 0) <= 0:
                raise ValueError(f"Missing {metric} for {name}")


def storage(*args):
    """调用 `gcloud storage` 访问云端产物存储桶（90 秒超时）。"""
    return subprocess.run(
        ["gcloud", "storage", *args], capture_output=True, text=True, errors="replace", check=True, timeout=90,
    ).stdout


def fetch(text):
    """解析唯一 GCS 结果路径并带退避重试读取同一执行目录下的 `test_result*.xml` 与 `xcodebuild_output.log`。"""
    locations = {value.rstrip("/") for value in BROWSER.findall(text)}
    if len(locations) != 1:
        raise ValueError("Expected exactly one iOS Test Lab result prefix")
    location = locations.pop()
    if not re.fullmatch(r"test-lab-[a-zA-Z0-9.-]+/\d{4}-\d{2}-\d{2}_\d{2}:\d{2}:\d{2}\.\d+_[a-zA-Z0-9_-]+", location):
        raise ValueError("Unexpected iOS Test Lab result directory")
    prefix = "gs://" + location + "/"
    for attempt in range(4):
        if attempt:
            time.sleep(5 * attempt)
        try:
            # Both files must come from one execution and one complete polling pass.
            files = storage("ls", prefix + "**").splitlines()
            objects = {entry for entry in files if entry.startswith(prefix) and
                       re.fullmatch(r"test_result(?:_\d+)?\.xml|xcodebuild_output\.log", entry.rsplit("/", 1)[-1])}
            if len({entry.rsplit("/", 1)[0] for entry in objects}) > 1:
                raise ValueError("Multiple iOS execution directories. Cannot combine evidence.")
            xmls, log = set(), ""
            for entry in sorted(objects):
                if entry.endswith("/xcodebuild_output.log"):
                    log = storage("cat", entry)
                else:
                    xmls.add(storage("cat", entry))
            if len(xmls) > 1:
                raise ValueError("Conflicting iOS result XML files")
            if xmls and log:
                xml = xmls.pop()
                ET.fromstring(xml)
                return xml, log
        except (ET.ParseError, subprocess.SubprocessError, OSError) as error:
            print("Retrying incomplete Test Lab artifacts", type(error).__name__)
    raise ValueError("Incomplete iOS Test Lab XML or device measurements after four reads")


def job_log(job, *, diagnose=False):
    """Read one device job only from this workflow and branch."""
    if not re.fullmatch(r"[0-9]{6,18}", job):
        raise ValueError("Provide a numeric iOS Actions job ID")
    uri = f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/jobs/{job}"
    meta = json.loads(subprocess.check_output(["gh", "api", uri], timeout=60))
    tier = re.match(r"Tier ([123]) \(", meta["name"])
    if (meta["head_branch"] != os.environ["GITHUB_REF_NAME"]
            or meta["workflow_name"] != "Nuwa Firebase Test Lab Stress Tests" or not tier):
        raise ValueError("Only this branch's iOS stress jobs can be inspected")
    if not diagnose and (meta.get("status") != "completed" or meta.get("conclusion") != "success"):
        raise ValueError("Only a completed, successful iOS device job can be recollected")
    flags = ["--allow-escape-sequences"] if b"--allow-escape-sequences" in subprocess.check_output(
        ["gh", "api", "--help"]) else []
    text = subprocess.check_output(["gh", "api", *flags, uri + "/logs"], timeout=60).decode(errors="replace")
    if len(BROWSER.findall(text)) != 1:
        raise ValueError("Expected one iOS Test Lab location")
    category = "studio" if meta["name"].startswith("Tier 1 (Studio 300k)") else tier[1]
    return category, meta["head_sha"], text


def legacy_stress_suite(sha):
    """Authenticate the old eight-test suite from the original commit, never from missing XML rows."""
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("Invalid original iOS revision")
    uri = f"repos/{os.environ['GITHUB_REPOSITORY']}/contents/ios/NuwaUITests/StressTests.swift?ref={sha}"
    try:
        source = subprocess.check_output(
            ["gh", "api", "-H", "Accept: application/vnd.github.raw+json", uri],
            timeout=60, stderr=subprocess.DEVNULL,
        ).decode("utf-8")
    except (OSError, subprocess.SubprocessError, UnicodeError):
        raise ValueError("Cannot verify the original iOS test suite") from None
    methods = re.findall(r"\bfunc\s+(test\w+)\s*\(", source)
    return sorted(methods) == sorted(STRESS - {COMPOSER_CASE})


def previous_result(job):
    """Recover metrics only for an already-passed device."""
    tier, sha, text = job_log(job)
    rows = [line for line in re.sub(r"\x1b\[[0-9;]*m", "", text).splitlines()
            if re.search(r"-zh_CN-portrait\s*│", line)]
    if len(rows) != 1:
        raise ValueError("Expected exactly one iOS device result")
    axis = re.search(r"(?:^|│)\s*Passed\s*│\s*([A-Za-z0-9_]+)-([0-9]+(?:\.[0-9]+)*)-zh_CN-portrait"
                     r"\s*│\s*([1-9][0-9]*) test cases? passed\s*│?\s*$", rows[0])
    if not axis:
        raise ValueError("Expected exactly one passing iOS device result")
    count = int(axis[3])
    legacy = tier != "studio" and count == len(LEGACY_CASES) and legacy_stress_suite(sha)
    expected_count = 1 if tier == "studio" else len(LEGACY_CASES if legacy else REGULAR_CASES)
    if count != expected_count:
        raise ValueError("Unexpected iOS device case count")
    key = "studio" if tier == "studio" else "tier" + tier
    return (key, "Revalidated " + axis[1] + " / " + axis[2],
            axis[1], axis[2], 0, text, sha, legacy)


def diagnostics(xml, log, *, expected=None):
    """Expose only fixed categories, known test names and source line numbers."""
    cases = parse_cases(xml)
    if expected is None:
        studio = any(c["name"] == STUDIO_CASE for c in cases) or "StudioScaleUITests" in log
        expected = {STUDIO_CASE} if studio else REGULAR_CASES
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
        "invalidHitPoint": r"activation point invalid|failed to determine hittability",
        "processExit": r"Previous app process did not terminate before relaunch",
        "overlappingControls": r"Overlapping composer controls:",
        "undersizedControl": r"Trailing action too small:",
        "valueMismatch": r"XCTAssertEqual failed",
        **{f"notTappable_{control}": rf"Composer action is not tappable: nuwa\.composer\.{control}\b"
           for control in ("thinkingToggle", "searchToggle", "attachmentButton", "voiceButton",
                           "keyboardButton", "sendButton", "stopButton")},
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
        if "undersizedControl" in flags:
            # Report only the size band, never a literal frame or an arbitrary assertion value.
            sizes = re.search(
                r"Trailing action too small: \([^()\n]{1,60}?,\s*(\d+(?:\.\d+)?),\s*(\d+(?:\.\d+)?)\)",
                line,
            )
            if sizes:
                shortest = min(float(sizes[1]), float(sizes[2]))
                if 43.999 <= shortest < 44:
                    flags.append("subpixelRounding")
                elif 43.5 <= shortest < 44:
                    flags.append("withinHalfPoint")
                elif 39 <= shortest < 43.5:
                    flags.append("possiblePressScale")
                elif shortest < 39:
                    flags.append("smallActionArea")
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
        "expected_case_count": len(expected),
        **case_issues(cases, expected),
        "unspecified": sum("TEST_STATUS_UNSPECIFIED" in c["failure"] for c in cases),
        "events": boundaries, "signals": categories,
    }


def main():
    """CLI 主入口：支持 `--diagnose`、`--recollect` 与常规构建后采集三种模式，写出指标 JSON 并传播真实退出码。"""
    if sys.argv[1] == "--diagnose":
        tier, sha, text = job_log(sys.argv[2], diagnose=True)
        expected = {STUDIO_CASE} if tier == "studio" else REGULAR_CASES
        if tier != "studio" and legacy_stress_suite(sha):
            expected = LEGACY_CASES
        output = json.dumps(diagnostics(*fetch(text), expected=expected), indent=2)
        Path("ios-diagnostics.json").write_text(output + "\n", encoding="utf-8")
        print(output)
        return
    legacy = False
    if sys.argv[1] == "--recollect":
        tier_key, tier_label, model, version, exit_code, text, commit, legacy = previous_result(sys.argv[2])
    else:
        tier_key, tier_label, model, version, exit_code, path = sys.argv[1:7]
        text = Path(path).read_text(encoding="utf-8", errors="replace")
        commit = os.environ["GITHUB_SHA"]
    url = CONSOLE.search(text)
    expected = {STUDIO_CASE} if tier_key == "studio" else LEGACY_CASES if legacy else REGULAR_CASES
    cases, metrics, scale = [], {}, []
    error = None
    try:
        xml, log = fetch(text)
        cases = parse_cases(xml)
        if tier_key == "studio":
            metrics = verify_studio(cases, log)
        else:
            metrics, scale = parse_log(log)
            verify(cases, scale, legacy=legacy)
            verify_benchmarks(metrics)
    except (ValueError, KeyError, ET.ParseError) as exc:
        error = str(exc)
    report = {
        "tier_key": tier_key, "tier_label": tier_label, "model": model, "version": version,
        "commit": commit, "exit_code": int(exit_code), "console_url": url[0] if url else "",
        "status": "failed" if error or int(exit_code) else "passed",
        "validation_status": "failed" if error else "passed",
        "expected_case_count": len(expected), "case_issues": case_issues(cases, expected),
        "cases": [{**c, "name": c["name"] if c["name"] in expected else "unknown"} for c in cases],
        "metrics": metrics, "scale": scale, "validation_error": error,
    }
    output = json.dumps(report, ensure_ascii=False, indent=2)
    Path(f"metrics-{tier_key}.json").write_text(output + "\n", encoding="utf-8")
    print(output)
    if error:
        raise SystemExit(error)
    raise SystemExit(int(exit_code))


if __name__ == "__main__":
    main()
