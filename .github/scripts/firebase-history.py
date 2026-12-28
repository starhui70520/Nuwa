"""Android Firebase Test Lab 30 万会话大规模压测指标采集、契约校验与历史任务重验脚本。

模块职责：
- 管理 Android 真机测试矩阵（`android-regression` / `android-scale` / `android-compat` / `android-recovery` / `android-backup` / `android-profile` / `android-scroll`）。
- 通过 `gcloud storage` 从云端单个执行目录拉取 JUnit XML 与 `NW_SCALE` 结构化打点流，对 30 万会话的目录翻页、冷启动、全文检索延迟分位数、WAL 并发读写一致性、滑动帧耗时及恢复幂等性执行严格闭环断言。
- 支持 `--matrix` 输出动态矩阵 JSON，以及 `--inspect <job_id>` 从同分支历史 GitHub Actions 任务恢复并重验云端证据。

调用链与依赖：
- 上游：`.github/workflows/firebase-test-lab.yml` 在矩阵生成与真机执行后调用；`firebase-regression.py` 与 `test_firebase_metrics.py` 复用其存储与校验函数。
- 下游：调用 `gcloud storage` 读取 Test Lab 存储桶、调用 `gh api` 审计同分支任务元数据，产出脱敏报告 `scale-metrics/android.json`。

核心安全与完整性约束：
- 仅提取正则白名单内的 `NW_SCALE stage=...` 合成指标与脱敏异常定位，绝不拼接多次半途重试日志或输出原始设备 `logcat`。
- 若云端步骤状态 (`LAB_OUTCOME`) 非 `success` 或缺失任一必选阶段指标，强制失败关闭（Fail-closed）。
"""

import hashlib
import json
import os
from collections import Counter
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
    "uiCold", "uiDrawer", "uiSearch", "uiJump", "nearMiss", "indexState",
}
PREFETCH_TIMINGS = {"olderDrags", "newerDrags", "loadedMs", "restoredMs"}
# HistoryFrameSampler starts before the first LargeHistoryUiTest mark.
SCROLL_PHASES = (
    "startup", "drawer", "continuousScroll", "prefetchOlder", "prefetchOlderLoaded",
    "scrollSetup", "scrollOlder", "checkOlder", "scrollNewer", "checkNewer",
    "titleSearch", "bodySearch", "jump", "jumpVisibility", "teardown",
)
MODES = ("android-scale", "android-compat", "android-recovery", "android-backup",
         "android-profile", "android-scroll")


def mode_flags(mode, shape):
    """根据 Android 压测模式与数据形态 (`pairs` / `archive` / `array` / `rescue`) 派生布尔环境变量字典。"""
    flags = dict(RECOVERY=mode == "android-recovery", ROUND_TRIP=mode == "android-backup",
                 PROFILE=mode in ("android-profile", "android-scroll"), SCROLL=mode == "android-scroll",
                 STUDIO=mode == "android-profile" and shape == "pairs")
    return {key: str(value).lower() for key, value in flags.items()}


def original_mode(log, device):
    """Recover the requested work from the runner environment, never from the markers."""
    keys = set(mode_flags("", "")) | {"LAB_MODE"}
    values = {}
    for line in re.sub(r"\x1b\[[0-9;]*m", "", log).splitlines():
        match = re.fullmatch(r"(?:\d{4}-\d\d-\d\dT[0-9:.]+Z\s+)?\s*([A-Z_]+):\s+(\S+)\s*", line)
        if not match or match[1] not in keys:
            continue
        if values.setdefault(match[1], match[2]) != match[2]:
            raise RuntimeError("Conflicting original Android workload flags")
    mode = values.pop("LAB_MODE", None)
    if not mode and values.keys() != keys - {"LAB_MODE"}:
        raise RuntimeError("Original Android workload is unknown. All five legacy flags or LAB_MODE are required.")
    candidates = [m for m in MODES if (mode is None or mode == m) and device in matrix(m)
                  and values.items() <= mode_flags(m, device["shape"]).items()]
    if len(candidates) != 1:
        raise RuntimeError("Original Android workload does not match the job device and flags")
    return candidates[0], bool(mode)


def matrix(mode):
    """返回指定 Android 测试模式对应的物理机型列表（设备 ID、SDK API 级别、显示名与数据形态）。"""
    if mode == "android-regression":
        devices = [
            ("shiba", "34", "Pixel 8", "transactions"),
            ("a10", "29", "Galaxy A10", "transactions"),
        ]
    elif mode == "android-scale":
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
    """调用 `gcloud storage` 子命令（90 秒超时）并返回标准输出文本。"""
    return subprocess.run(
        ["gcloud", "storage", *args], capture_output=True, text=True, errors="replace", check=True, timeout=90
    ).stdout


def extract_markers(text):
    """从日志文本中提取格式合法且无重复键的 `NW_SCALE stage=...` 合成指标记录，并合并连续完全相同的重复行。"""
    result = []
    for line in text.splitlines():
        if "NW_SCALE stage=" not in line:
            continue
        payload = line.split("NW_SCALE ", 1)[1].strip()
        if not re.fullmatch(r"stage=[a-zA-Z]+(?: [a-zA-Z]\w*=[\w.()+-]+)+", payload):
            continue
        parts = payload.split()
        fields = dict(item.split("=", 1) for item in parts)
        if len(fields) != len(parts):
            raise RuntimeError("Duplicate field in Android measurement")
        if not result or result[-1] != fields:
            result.append(fields)
    return result


def passed_cases(xml):
    """解析 JUnit XML，仅当唯一目标用例 `LargeHistoryDeviceTest#diskHistorySearchAndOpen` 无任何失败/错误/跳过时产出通过记录。"""
    root = ET.fromstring(xml)
    cases = list(root.iter("testcase"))
    if len(cases) != 1 or any(int(node.get(key, "0")) for tag in ("testsuite", "testsuites")
                              for node in root.iter(tag) for key in ("failures", "errors", "skipped")):
        return
    node = cases[0]
    if (node.get("classname") != TEST or node.get("name") != CASE
            or any(node.find(tag) is not None for tag in ("failure", "error", "skipped"))
            or node.get("status", "").lower() not in ("", "run", "passed", "success", "completed")
            or node.get("result", "").lower() not in ("", "passed", "success", "completed")):
        return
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
                                            "older history prefetch", "return to latest history",
                                            "first session before prefetch", "expanded history list for prefetch",
                                            "Unexpected prefetch window", "Unbounded history after scrolling back",
                                            "original first row at the same position", "Missing frame metrics",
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


def browser_location(log):
    """从日志中提取唯一的 Google Cloud Storage 浏览器结果目录前缀，出现零个或多个前缀时报错阻断。"""
    locations = {value.rstrip("/") for value in BROWSER.findall(log)}
    if len(locations) != 1:
        raise RuntimeError("Expected exactly one Android Test Lab result prefix")
    return locations.pop()


def job_names(device):
    """返回当前工作流 (`Android / ...`) 与历史归档任务 (`Android 300k / ...`) 兼容的 Android 真机矩阵 Job 名称集合。"""
    suffix = f"{device['name']} / API {device['api']} / {device['shape']}"
    return {f"Android / {suffix}", f"Android 300k / {suffix}"}


def inspect_previous_job(job):
    """Recover only a complete, attributable execution of the original workload."""
    if not re.fullmatch(r"[0-9]{6,18}", job):
        raise ValueError("Provide the numeric Android Actions job ID")
    uri = f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/jobs/{job}"
    meta = json.loads(subprocess.check_output(["gh", "api", uri], timeout=60))
    if (meta["head_branch"] != os.environ["GITHUB_REF_NAME"]
            or meta["workflow_name"] != "Nuwa Firebase Test Lab Stress Tests"):
        raise ValueError("Only this branch's Android 300k jobs can be inspected")
    allowed = {
        d["id"] + "-" + d["shape"]: d for mode in MODES for d in matrix(mode)
        if meta["name"] in job_names(d)
    }
    if not allowed:
        raise ValueError("Unknown Android device job")
    flags = ["--allow-escape-sequences"] if b"--allow-escape-sequences" in subprocess.check_output(
        ["gh", "api", "--help"], timeout=60) else []
    log = subprocess.check_output(["gh", "api", *flags, uri + "/logs"], timeout=60).decode(errors="replace")
    parts = browser_location(log).split("/")
    if (len(parts) != 4 or not re.fullmatch(r"test-lab-[a-zA-Z0-9.-]+", parts[0])
            or parts[1] != "nuwa-scale" or parts[2] != f"{meta['run_id']}-{meta['run_attempt']}"
            or parts[3] not in allowed):
        raise RuntimeError("Unexpected result prefix")
    device = allowed[parts[3]]
    mode, current = original_mode(log, device)
    os.environ.update(DEVICE_API=device["api"], SHAPE=device["shape"], **mode_flags(mode, device["shape"]))
    # A legacy run can be validated only to its recorded level of evidence.
    os.environ["LAB_MODE"] = mode if current else ""
    os.environ["LAB_TIMELINE"] = "true" if re.search(r"(?m)\bLAB_TIMELINE:\s+true\s*$", log) else "false"
    records, passed = collect_prefix("gs://" + "/".join(parts) + "/")
    validate(records, passed)
    steps = [s for s in meta.get("steps", []) if s.get("name") ==
             "Exercise production storage, search, page navigation and visible jumps on hardware"]
    outcome = (steps[0].get("conclusion") if len(steps) == 1 else None) or "unknown"
    result = {
        "sourceJob": job, "sourceRun": meta["run_id"], "sourceAttempt": meta["run_attempt"],
        "sourceConclusion": meta.get("conclusion") or "unknown", "commit": meta["head_sha"],
        "deviceId": device["id"], "api": device["api"], "mode": mode, "results": records,
        "target_xml_passed": True, "validation_status": "passed", "status": "recovered",
        "lab_outcome": outcome, "passed": passed if outcome == "success" else [], "validation_error": None,
        "page_evidence": page_evidence(records),
    }
    out = Path("scale-metrics")
    out.mkdir(exist_ok=True)
    (out / "android.json").write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def required_stages(*, legacy_pages=False):
    """根据当前环境变量标志组合计算本次运行必须出现的 `NW_SCALE` 阶段集合。"""
    if os.environ.get("RECOVERY") == "true":
        return {"device", "fixture", "restoreReady", "restoreCommitted", "restored", "restoreRepeated"}
    stages = STAGES | ({"uiPage"} if legacy_pages else {"scrollPrefetch", "uiObserve", "uiFrames"})
    if os.environ.get("ROUND_TRIP") == "true":
        return stages | {"exportChecked", "restoreReady", "restoreCommitted", "restored"}
    if os.environ.get("PROFILE") == "true":
        stages |= {
            "uiFrames", "atomicRead", "payloadChecked", "adjacentMiss",
            "spread", "spreadDetail", "shortQuery", "catalogSweep",
        }
        if os.environ.get("STUDIO") == "true" and os.environ["SHAPE"] == "pairs":
            stages.add("studio")
        if os.environ.get("SCROLL") == "true":
            stages |= {"uiScroll", "uiPhase"}
            if legacy_pages:
                stages.add("uiBottomPage")
    return stages


def collect(path):
    """从Test Lab 步骤输出文件中定位云端存储前缀，校验与 `RESULT_DIR` 匹配后拉取执行证据。"""
    prefix = "gs://" + browser_location(Path(path).read_text(errors="replace")) + "/"
    if not prefix.endswith("/" + os.environ["RESULT_DIR"].strip("/") + "/"):
        raise RuntimeError("Unexpected result location")
    return collect_prefix(prefix)


def single_stream(streams):
    """Pick one complete source. Never manufacture a pass by joining partial logs."""
    if not streams:
        return []
    longest = max(streams, key=len)
    def counts(rows):
        return Counter(tuple(sorted(row.items())) for row in rows)
    complete = counts(longest)
    for rows in streams:
        if not counts(rows) <= complete:
            raise RuntimeError("Conflicting Android metric streams in one execution")
    return longest


def collect_prefix(prefix):
    """带退避重试（最多 4 次）从单个 GCS 执行目录拉取唯一一致的 XML 与完整指标流，禁止跨目录拼凑证据。"""
    logs = {"logcat", "logcat.txt", "instrumentation.results", "instrumentation_result.txt"}
    for attempt in range(4):
        if attempt:
            time.sleep(5 * attempt)
        # Every retry must stand on its own, even after a partial read or a parse failure.
        try:
            entries = storage("ls", prefix + "**").splitlines()
            objects = {obj for obj in entries if obj.startswith(prefix) and (
                obj.rsplit("/", 1)[-1] in logs or re.fullmatch(r"test_result(?:_\d+)?\.xml", obj.rsplit("/", 1)[-1]))}
            if len({obj.rsplit("/", 1)[0] for obj in objects}) > 1:
                raise RuntimeError("Multiple Android execution directories. Cannot combine evidence.")
            xmls, streams, signals = set(), [], []
            for obj in sorted(objects):
                name = obj.rsplit("/", 1)[-1]
                content = storage("cat", obj)
                if name not in logs:
                    xmls.add(content)
                if name in {"logcat", "logcat.txt"}:
                    signals.append(window_events(content))
                streams.append(extract_markers(content))
            if len(xmls) > 1:
                raise RuntimeError("Conflicting Android result XML files")
            if not xmls:
                continue
            xml = xmls.pop()
            passed = list(passed_cases(xml))
            if not passed:
                print("Target test diagnostics", json.dumps(diagnostics(xml)))
                print("UI interval event counts", json.dumps(signals))
                return max(streams, key=len, default=[]), []
            records = single_stream(streams)
            seen = {x["stage"] for x in records}
            if required_stages(legacy_pages="uiPage" in seen) <= seen or attempt == 3:
                return records, passed
        except (ET.ParseError, subprocess.SubprocessError, OSError) as error:
            print("Artifacts still incomplete:", type(error).__name__)
    raise RuntimeError("No complete Android Test Lab XML and metric stream after four reads")


def validate_misses(records, stage):
    """校验未命中检索阶段 (`nearMiss` / `adjacentMiss`) 覆盖标题与正文且未触发任何底层正文载荷读取 (`reads == 0`)。"""
    misses = [r for r in records if r["stage"] == stage]
    if ({r.get("kind") for r in misses} != {"title", "body"}
            or any(r.get("reads") != "0" or r.get("canceled") != "false" or int(r["ms"]) < 0 for r in misses)):
        raise RuntimeError(f"Unexpected payload reads or incomplete search in {stage}")


def validate_coverage(records, results, samples):
    """校验 30 万会话全目录正反向 1172 页完整遍历、短词检索结果数及分布式采样分位数单调性。"""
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
    """校验角色工坊 (`studio`) 27 万绑定关系下的冷启动驻留上限、跨页检索与角色独立会话跳转。"""
    rows = [r for r in records if r["stage"] == "studio"]
    by_step = {r.get("step"): r for r in rows}
    steps = {"seed", "start", "history", "ready", "expanded", "page", "search", "character", "complete", "ui"}
    if by_step.keys() - {"roleSearch"} != steps or len(rows) != len(by_step) + 2:
        raise RuntimeError("Missing or unexpected project checkpoints")
    if ((os.environ.get("LAB_MODE") or "roleSearch" in by_step)
            and by_step.get("roleSearch", {}).get("target") != "246801"):
        raise RuntimeError("Missing or incorrect off-page character search")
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


def counter(row, key):
    """Read one nonnegative integer emitted by the Android instrumentation."""
    value = row.get(key, "")
    if not isinstance(value, str) or not re.fullmatch(r"0|[1-9][0-9]*", value):
        raise RuntimeError(f"Missing or invalid {row['stage']}.{key}")
    return int(value)


def validate_prefetch(row, timed):
    """The 300k fixture grows by full pages up to ChatViewModel's four-page limit."""
    loaded, resident = counter(row, "loaded"), counter(row, "resident")
    if (row.get("first") != "256" or row.get("restored") != "true"
            or not 512 <= loaded <= resident <= 1024 or loaded % 256 or resident % 256):
        raise RuntimeError("Invalid continuous history prefetch or return to origin")
    if timed and (not all(1 <= counter(row, key) <= 48 for key in ("olderDrags", "newerDrags"))
                  or not 0 < counter(row, "loadedMs") <= counter(row, "restoredMs")):
        raise RuntimeError("Invalid continuous history drag counts or timings")


def validate_observation(row, previous):
    """The delayed semantics probe is diagnostic. The actual UI action must complete."""
    opening = previous["stage"] == "uiDrawer"
    elapsed = counter(row, "elapsedMs")
    if (row.get("action") != ("Open" if opening else "ContinuousScroll")
            or row.get("ordinal") != "0" or row.get("completed") != "true"
            or elapsed < counter(previous, "visibleMs" if opening else "restoredMs")):
        raise RuntimeError("Incomplete or inconsistent drawer observation")
    if counter(row, "draws") == 0:
        if row.get("firstDrawMs") != "-1":
            raise RuntimeError("Unexpected first draw without any draws")
    elif counter(row, "firstDrawMs") > elapsed:
        raise RuntimeError("First draw outside observation window")
    flags = {"nextInLayout", "targetKnown", "targetInLayout"}
    if row.get("probed") == "true":
        if ("detached" in row or not 750 <= counter(row, "sampleMs") <= elapsed
                or any(row.get(k) not in {"true", "false"} for k in flags)
                or (row["targetKnown"] == "false" and row["targetInLayout"] == "true")):
            raise RuntimeError("Invalid delayed drawer probe")
        counter(row, "roots")
        counter(row, "rowLabels")
    elif (row.get("probed") != "false" or row.get("detached", "true") != "true"
          or (flags | {"sampleMs", "roots", "rowLabels"}).intersection(row)):
        raise RuntimeError("Missing or inconsistent drawer probe state")


def validate_continuous(records, rounds):
    """Check one ordered stream, including window boundaries and both search targets."""
    rows = [r for r in records if r["stage"] == "scrollPrefetch"
            or (r["stage"].startswith("ui") and r["stage"] not in {"uiTrim", "uiInput"})]
    # Early 0.6 captures only closed the Open probe and had no drag counters.
    # A single new counter requires all four and a completed probe in every pass.
    timed = any(PREFETCH_TIMINGS.intersection(r) for r in rows if r["stage"] == "scrollPrefetch")
    scroll = os.environ.get("SCROLL") == "true"
    sequence = ["uiCold", "uiDrawer", "uiObserve", "scrollPrefetch"]
    if timed:
        sequence.append("uiObserve")
    if scroll:
        sequence.append("uiScroll")
    sequence.extend(["uiSearch", "uiSearch", "uiJump", "uiFrames"])
    if scroll:
        sequence.extend(["uiPhase"] * len(SCROLL_PHASES))
    if len(rows) != len(rounds) * len(sequence):
        raise RuntimeError("Missing or duplicated continuous UI measurements")
    for index, iteration in enumerate(rounds):
        window = rows[index * len(sequence):(index + 1) * len(sequence)]
        if [(r.get("iteration"), r["stage"]) for r in window] != [(iteration, stage) for stage in sequence]:
            raise RuntimeError(f"Unexpected continuous UI sequence in pass {iteration}")
    if [r.get("target") for r in rows if r["stage"] == "uiSearch"] != ["scale-41", "scale-1"] * len(rounds):
        raise RuntimeError("Unexpected continuous UI search sequence")
    for index, row in enumerate(rows):
        if row["stage"] == "scrollPrefetch":
            validate_prefetch(row, timed)
        elif row["stage"] == "uiObserve":
            validate_observation(row, rows[index - 1])
        elif row["stage"] == "uiFrames":
            counter(row, "observedTrim")
        elif row["stage"] == "uiDrawer" and row.get("wide") not in {"true", "false"}:
            raise RuntimeError("Missing drawer layout measurement")


def validate_frame_stats(row):
    """Validate the common HistoryFrameSampler histogram fields."""
    if (not 0 <= counter(row, "over100") <= counter(row, "over50") <= counter(row, "frames")
            or not 0 <= counter(row, "p50Ms") <= counter(row, "p95Ms") <= counter(row, "maxMs")):
        raise RuntimeError("Invalid frame timing sample")


def validate_phases(phases, total):
    """Verify the chronological VSYNC buckets. Brief setup steps may have no frames."""
    if tuple(row.get("phase") for row in phases) != SCROLL_PHASES:
        raise RuntimeError("Missing, duplicated or unordered scroll phases")
    timings = {"p50Ms", "p95Ms", "maxMs", "over50", "over100", "layoutP95Ms", "drawP95Ms"}
    for row in phases:
        duration, frames = counter(row, "durationMs"), counter(row, "frames")
        counter(row, "droppedBefore")
        if row["phase"] in {"prefetchOlder", "prefetchOlderLoaded", "scrollOlder", "scrollNewer"}:
            if not duration or not frames:
                raise RuntimeError("Missing gesture duration or frame samples")
        if not frames:
            if row.get("unavailable") != "true" or timings.intersection(row):
                raise RuntimeError("Inconsistent empty scroll phase")
        else:
            if "unavailable" in row or counter(row, "maxMs") > counter(total, "maxMs"):
                raise RuntimeError("Inconsistent sampled scroll phase")
            validate_frame_stats(row)
            counter(row, "layoutP95Ms")
            counter(row, "drawP95Ms")
    # A VSYNC before the first phase belongs only to the overall window.
    for key in ("frames", "droppedBefore", "over50", "over100"):
        if sum(int(r.get(key, 0)) for r in phases) > counter(total, "dropped" if key == "droppedBefore" else key):
            raise RuntimeError("Scroll phase counts exceed the frame summary")


def validate_scroll(records):
    """Check the actual drag protocol, retaining bottom-page checks for old captures."""
    continuous = any(r["stage"] == "scrollPrefetch" for r in records)
    rows = [r for r in records if r["stage"] in {"uiScroll", "uiPhase", "uiBottomPage", "uiFrames"}]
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
        if drag.get("restored") != "true" or drag.get("rows") != "256":
            raise RuntimeError("Scroll did not restore the original page")
        if (not 5 <= counter(drag, "reachedIndex") < 256 or counter(drag, "viewportPx") <= 0
                or [drag.get(key) for key in ("olderDrags", "newerDrags", "homeDrags")] != ["4", "4", "1"]):
            raise RuntimeError("Incomplete scroll sequence")
        if continuous:
            validate_phases([r for r in window if r["stage"] == "uiPhase"], only("uiFrames"))
            continue
        bottom = only("uiBottomPage")
        if (bottom.get("restored") != "true" or bottom.get("rows") != "256"
                or bottom.get("direct") not in {"true", "false"} or int(bottom.get("accessibilityScrolls", -1)) < 0):
            raise RuntimeError("Incomplete scroll sequence")
        for name in ("scrollOlder", "scrollNewer", "bottomNext", "bottomLatest"):
            phase = only("uiPhase", name)
            if int(phase.get("durationMs", -1)) < 0:
                raise RuntimeError("Missing gesture duration")
            if name.startswith("scroll"):
                if (int(phase["durationMs"]) <= 0 or int(phase.get("frames", 0)) <= 0
                        or int(phase.get("droppedBefore", -1)) < 0
                        or int(phase.get("layoutP95Ms", -1)) < 0 or int(phase.get("drawP95Ms", -1)) < 0):
                    raise RuntimeError("Missing or invalid drag frame data")
                validate_frame_stats(phase)


def page_evidence(records):
    """Identify continuous prefetch evidence separately from the two button protocols."""
    pages = [row for row in records if row["stage"] == "uiPage"]
    prefetch = [row for row in records if row["stage"] == "scrollPrefetch"]
    if prefetch:
        if pages:
            return "mixed"
        if any(PREFETCH_TIMINGS.intersection(r) for r in prefetch):
            return "scroll_prefetch_timed" if all(PREFETCH_TIMINGS <= r.keys() for r in prefetch) else "incomplete"
        return "scroll_prefetch"
    if not pages:
        return "unavailable"
    return "ordered" if all("ordinal" in row for row in pages) else "legacy_actions_only"


def validate_pages(records):
    """校验 UI 翻页动作序列、每页 256 行容量及模型就绪到界面可见的耗时单调关系 (`0 <= modelMs <= visibleMs`)。"""
    pages = [r for r in records if r["stage"] == "uiPage"]
    strict = bool(os.environ.get("LAB_MODE")) or any("ordinal" in r for r in pages)
    expected = ["Next", "Previous", "Next", "Latest"]
    if os.environ.get("SCROLL") == "true" or any(r["stage"] == "uiScroll" for r in records):
        expected.extend(["Next", "Latest"])
    for iteration in {row.get("iteration") for row in pages}:
        window = [r for r in pages if r.get("iteration") == iteration]
        if strict and [(r.get("ordinal"), r.get("action")) for r in window] != [
                (str(n), action) for n, action in enumerate(expected, 1)]:
            raise RuntimeError(f"Incomplete or unordered UI page sequence in window {iteration}")
        for row in window:
            if (strict or "modelMs" in row) and not 0 <= int(row.get("modelMs", -1)) <= int(row["visibleMs"]):
                raise RuntimeError("Missing or invalid model-to-visible page timing")
            if (strict or "rows" in row) and row.get("rows") != "256":
                raise RuntimeError("Unexpected UI page size")


def validate_iterations(records, required, profile=True):
    """校验独立 UI 观测窗口（Profile 模式 3 轮、普通云测 1 轮）内各阶段完整性、唯一性与帧采样有效性。"""
    continuous = any(r["stage"] == "scrollPrefetch" for r in records)
    rounds = ("1", "2", "3") if profile else ("1",)
    if continuous:
        validate_continuous(records, rounds)
    stages = {"uiCold", "uiDrawer", "uiSearch", "uiJump", "uiFrames"}
    if not continuous:
        stages.add("uiPage")
    if not profile and not any(r["stage"] == "uiFrames" for r in records):
        stages.remove("uiFrames")
    if {row.get("iteration") for row in records if row["stage"] in stages} != set(rounds):
        raise RuntimeError("Unexpected number of independent UI windows")
    for iteration in rounds:
        rows = [r for r in records if r.get("iteration") == iteration and r["stage"] in stages]
        if {r["stage"] for r in rows} != stages:
            raise RuntimeError(f"Incomplete UI pass {iteration}")
        for stage in stages - {"uiPage", "uiSearch"}:
            if sum(r["stage"] == stage for r in rows) != 1:
                raise RuntimeError(f"Ambiguous {stage} in UI pass {iteration}")
        if sum(r["stage"] == "uiSearch" for r in rows) != 2:
            raise RuntimeError(f"Ambiguous search in UI pass {iteration}")
        for row in rows:
            if any(row.get(k) != v for k, v in required.get(row["stage"], {}).items()):
                raise RuntimeError(f"Incorrect UI pass {iteration}")
            if profile and row["stage"] == "uiFrames" and counter(row, "frames") <= 0:
                raise RuntimeError(f"Missing frame samples in UI pass {iteration}")
        for stage, key, expected in (
            ("uiPage", "action", {"Next", "Previous", "Latest"}),
            ("uiSearch", "target", {"scale-41", "scale-1"}),
        ):
            if stage in stages and {r.get(key) for r in rows if r["stage"] == stage} != expected:
                raise RuntimeError(f"Incomplete {stage} in UI pass {iteration}")


def validate_timeline(records):
    """Require both ends, bounded intermediate pages and a live jump with no new tokens."""
    expected = [(direction, n) for direction, final in (("earlier", 99), ("later", 97))
                for n in (1, 20, 40, 60, 80, final)]
    rows = [r for r in records if r["stage"] == "timeline"]
    if [(r.get("step"), int(r.get("pages", -1))) for r in rows] != expected:
        raise RuntimeError("Timeline traversal missing, duplicated or out of order")
    elapsed = {}
    for r in rows:
        maximum = 80 if (r["step"], r["pages"]) == ("earlier", "1") else 120
        duration = int(r.get("ms", -1))
        heap, used = int(r.get("maxHeapMiB", -1)), int(r.get("heapKiB", -1))
        if (r.get("messages") != "4000" or int(r.get("maximum", -1)) != maximum
                or duration <= elapsed.get(r["step"], 0) or not 0 < used <= heap * 1024
                or int(r.get("pssKiB", -1)) <= 0):
            raise RuntimeError("Invalid history window or traversal measurement")
        elapsed[r["step"]] = duration
    live = [r for r in records if r["stage"] == "timelineLive"]
    if (len(live) != 1 or live[0].get("messages") != "24" or live[0].get("settled") != "true"
            or int(live[0].get("ms", 0)) <= 0):
        raise RuntimeError("Live search did not settle before the next stream event")


def selected_devices(mode, model=""):
    """按给定压测模式与可选聚焦机型 ID 过滤目标真机矩阵，未知机型直接抛错。"""
    devices = matrix(mode)
    if not model:
        return devices
    selected = [entry for entry in devices if entry["id"] == model]
    if not selected:
        raise ValueError("Model is not part of the selected Android workload")
    return selected


def validate(records, passed, *, reuse_fixture=False, samples=24, allow_legacy_pages=True):
    """Cloud runs always validate their own seed. Local AVDs can explicitly reuse a seeded DB."""
    if not 3 <= samples <= 100:
        raise ValueError("Invalid sample count")
    if reuse_fixture and (os.environ.get("PROFILE") != "true"
                          or os.environ.get("RECOVERY") == "true" or os.environ.get("ROUND_TRIP") == "true"):
        raise ValueError("Only local profile runs can reuse an existing fixture")
    seen = {row["stage"] for row in records}
    if os.environ.get("LAB_TIMELINE") == "true" or {"timeline", "timelineLive"} & seen:
        validate_timeline(records)
    legacy_pages = "uiPage" in seen
    if legacy_pages and (not allow_legacy_pages or "scrollPrefetch" in seen or any(
            r["stage"] == "uiObserve" and r.get("action") == "ContinuousScroll" for r in records)):
        raise RuntimeError("Unexpected legacy UI page measurements")
    missing = required_stages(legacy_pages=legacy_pages) - seen
    if reuse_fixture:
        missing.discard("seeded")
    if not passed or missing:
        raise RuntimeError(f"Missing passing target or measurements: passed={bool(passed)}, missing={missing}")
    results = {}
    unique = {"device", "seeded", "cold", "integrity", "indexState", "finished", "atomicRead",
              "payloadChecked", "catalogSweep", "spread", "spreadDetail", "rare", "hot", "detail",
              "fixture", "restoreReady", "restoreCommitted", "restored", "restoreRepeated", "exportChecked"}
    for row in records:
        stage = row["stage"]
        # Some stages legitimately emit counts and memory on separate lines.
        current = results.setdefault(stage, {})
        if stage in unique and any(k in current and current[k] != v for k, v in row.items()):
            raise RuntimeError(f"Conflicting Android measurements in {stage}")
        current.update(row)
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
    if int(results["cold"].get("coldMs", -1)) < 0:
        raise RuntimeError("Missing or invalid cold history timing")
    if any(int(results["finished"].get(k, 0)) <= 0 for k in ("heapHighKiB", "pssKiB")):
        raise RuntimeError("Missing final Android memory sample")
    if legacy_pages:
        validate_pages(records)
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
    elif os.environ.get("LAB_MODE") or not legacy_pages:
        validate_iterations(records, required, profile=False)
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
        if stage == "uiPage" and not legacy_pages:
            continue
        values = {r.get("action", r.get("target")) for r in records if r["stage"] == stage}
        if values != keys:
            raise RuntimeError(f"Unexpected {stage} coverage: {values}")
    for stage in ("rare", "hot", "detail"):
        median, p95, maximum = (int(results[stage][k]) for k in ("p50Ms", "p95Ms", "maxMs"))
        if not 0 <= median <= p95 <= maximum:
            raise RuntimeError(f"Invalid percentiles for {stage}")
    # Diagnostics may load earlier revisions without frame metrics. A zero-frame
    # sample is reported as unavailable, never as evidence of smooth rendering.
    strict_timings = bool(os.environ.get("LAB_MODE")) or not legacy_pages
    for row in records:
        if row["stage"] == "uiCold":
            ready = int(row.get("readyMs", -1))
            if ready < 0 or (("historyMs" in row or strict_timings)
                             and not 0 <= int(row.get("historyMs", -1)) <= ready):
                raise RuntimeError("Missing or invalid history-to-ready timing")
        if row["stage"] == "uiSearch" and ("firstVisibleMs" in row or strict_timings):
            if not 0 <= int(row.get("resultMs", -1)) <= int(row.get("firstVisibleMs", -1)) <= int(row["visibleMs"]):
                raise RuntimeError("Missing or invalid search visibility timings")
        if row["stage"] == "uiJump" and ("consumedMs" in row or strict_timings):
            if not 0 <= int(row.get("consumedMs", -1)) <= int(row["visibleMs"]) or int(row.get("pssKiB", 0)) <= 0:
                raise RuntimeError("Missing or invalid jump timing or memory")
        if row["stage"] == "uiFrames":
            counter(row, "dropped")
            validate_frame_stats(row)
        if row["stage"] in {"uiDrawer", "uiSearch", "uiPage", "uiJump"} and int(row["visibleMs"]) < 0:
            raise RuntimeError("Missing UI timing")
    for stage, values in required.items():
        for key, expected in values.items():
            if results[stage].get(key) != expected:
                raise RuntimeError(f"Unexpected {stage}.{key}")


def main():
    """CLI 主入口：采集并校验当前 Test Lab 任务产物，生成包含 APK SHA-256 指纹的 `scale-metrics/android.json`。"""
    out = Path("scale-metrics")
    out.mkdir(exist_ok=True)
    mode = os.environ.get("LAB_MODE", "")
    outcome = os.environ.get("LAB_OUTCOME", "unknown")
    records, passed = [], []
    error = None
    try:
        records, passed = collect(sys.argv[1])
        if mode:
            if (mode not in MODES or any(os.environ.get(k) != v for k, v in mode_flags(mode, os.environ["SHAPE"]).items())
                    or not any((d["id"], d["api"], d["shape"]) == (os.environ["DEVICE_ID"],
                                os.environ["DEVICE_API"], os.environ["SHAPE"]) for d in matrix(mode))):
                raise RuntimeError("Android job does not match the requested workload matrix")
        validate(records, passed, allow_legacy_pages=False)
        if outcome != "success":
            raise RuntimeError("Android Test Lab step did not report success. Check LAB_OUTCOME.")
    except (RuntimeError, ValueError, KeyError, OSError, subprocess.SubprocessError, ET.ParseError) as exc:
        # Keep failures attributable without publishing raw logs or subprocess arguments.
        error = str(exc) if isinstance(exc, (RuntimeError, KeyError)) else type(exc).__name__
    meta = {
        "commit": os.environ["GITHUB_SHA"], "deviceId": os.environ["DEVICE_ID"], "api": os.environ["DEVICE_API"],
        "mode": mode or "unknown", "lab_outcome": outcome, "target_xml_passed": bool(passed),
        "validation_status": "failed" if error else "passed", "validation_error": error,
        "status": "failed" if error else "passed", "page_evidence": page_evidence(records),
        "sha256": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in Path("packages").glob("*.apk")},
        "results": records, "passed": [] if error else passed,
    }
    report = json.dumps(meta, indent=2, ensure_ascii=False)
    (out / "android.json").write_text(report + "\n", encoding="utf-8")
    print(report)
    if error:
        raise SystemExit(error)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--inspect":
        inspect_previous_job(sys.argv[2])
    elif sys.argv[1:] == ["--matrix"]:
        print("devices=" + json.dumps(selected_devices(os.environ["MODE"], os.environ.get("FOCUS_MODEL")), separators=(",", ":")))
    else:
        main()
