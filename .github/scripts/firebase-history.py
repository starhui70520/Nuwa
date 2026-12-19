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
    "uiCold", "uiDrawer", "uiSearch", "uiPage", "uiJump", "nearMiss", "indexState",
}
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


def required_stages():
    """根据当前环境变量标志组合计算本次运行必须出现的 `NW_SCALE` 阶段集合。"""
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
            if required_stages() <= {x["stage"] for x in records} or attempt == 3:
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


def page_evidence(records):
    """标识 `uiPage` 记录的翻页证据等级（带严格序号 `ordered`、旧版动作集合 `legacy_actions_only` 或 `unavailable`）。"""
    pages = [row for row in records if row["stage"] == "uiPage"]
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
    stages = {"uiCold", "uiDrawer", "uiPage", "uiSearch", "uiJump", "uiFrames"}
    if not profile and not any(r["stage"] == "uiFrames" for r in records):
        stages.remove("uiFrames")
    rounds = {row.get("iteration") for row in records if row["stage"] in stages}
    if rounds != ({"1", "2", "3"} if profile else {"1"}):
        raise RuntimeError("Unexpected number of independent UI windows")
    for iteration in sorted(rounds):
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
            if profile and row["stage"] == "uiFrames" and int(row["frames"]) <= 0:
                raise RuntimeError(f"Missing frame samples in UI pass {iteration}")
        for stage, key, expected in (
            ("uiPage", "action", {"Next", "Previous", "Latest"}),
            ("uiSearch", "target", {"scale-41", "scale-1"}),
        ):
            if {r.get(key) for r in rows if r["stage"] == stage} != expected:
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


def validate(records, passed, *, reuse_fixture=False, samples=24):
    """Cloud runs always validate their own seed. Local AVDs can explicitly reuse a seeded DB."""
    if not 3 <= samples <= 100:
        raise ValueError("Invalid sample count")
    if reuse_fixture and (os.environ.get("PROFILE") != "true"
                          or os.environ.get("RECOVERY") == "true" or os.environ.get("ROUND_TRIP") == "true"):
        raise ValueError("Only local profile runs can reuse an existing fixture")
    seen = {row["stage"] for row in records}
    if os.environ.get("LAB_TIMELINE") == "true" or {"timeline", "timelineLive"} & seen:
        validate_timeline(records)
    missing = required_stages() - seen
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
    elif os.environ.get("LAB_MODE"):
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
        if row["stage"] == "uiCold":
            ready = int(row.get("readyMs", -1))
            if ready < 0 or (("historyMs" in row or os.environ.get("LAB_MODE"))
                             and not 0 <= int(row.get("historyMs", -1)) <= ready):
                raise RuntimeError("Missing or invalid history-to-ready timing")
        if row["stage"] == "uiSearch" and ("firstVisibleMs" in row or os.environ.get("LAB_MODE")):
            if not 0 <= int(row.get("resultMs", -1)) <= int(row.get("firstVisibleMs", -1)) <= int(row["visibleMs"]):
                raise RuntimeError("Missing or invalid search visibility timings")
        if row["stage"] == "uiJump" and ("consumedMs" in row or os.environ.get("LAB_MODE")):
            if not 0 <= int(row.get("consumedMs", -1)) <= int(row["visibleMs"]) or int(row.get("pssKiB", 0)) <= 0:
                raise RuntimeError("Missing or invalid jump timing or memory")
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
        validate(records, passed)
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
