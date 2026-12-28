"""Android 与 iOS Firebase Test Lab 指标采集器全量离线契约单元测试。

模块职责：
- 验证 `firebase-history.py`（Android 300k 压测、时间线遍历、双向滑动帧率、角色工坊、外部 UI 探针、跨目录防拼凑及历史任务重验）。
- 验证 `firebase-ios-metrics.py`（iOS 11 用例矩阵、历史版本重采、基准跳转要求、云端非零退出码透传、重复/冲突 XML 拦截及诊断信息脱敏）。

调用链与依赖：
- 上游：`firebase-test-lab.yml` 前置自检步骤或本地 `unittest` 运行。
- 下游：通过 `runpy` 加载 `firebase-history.py`、`firebase-ios-metrics.py`、`android-native/scripts/probe-history.py` 与 `verify-history.py`。

核心约束：所有 GCS 存储操作均通过 `fake_storage` 内存桩模拟，确保在无任何 GCP 凭据环境下确定性运行。
"""
from contextlib import contextmanager, redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import unittest
from tempfile import TemporaryDirectory
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parent
ANDROID = runpy.run_path(str(ROOT / "firebase-history.py"))
IOS = runpy.run_path(str(ROOT / "firebase-ios-metrics.py"))


def sample_profile():
    """生成一份完整满足 Android `android-profile` 30 万会话契约的合成 `NW_SCALE` 指标记录列表。"""
    durations = dict(p50Ms="2", p95Ms="5", maxMs="8")
    rows = [
        dict(stage="device", sessions="300000", shape="pairs", phase="all", sdk="27",
             build="benchmark", debuggable="false"),
        dict(stage="seeded", sessions="300000", messages="600000", docs="900000"),
        dict(stage="cold", sessions="300000", visible="256", coldMs="20"),
        dict(stage="integrity", sessions="300000", latestQuery="true", checked="24"),
        dict(stage="indexState", covered="true", firstTicket="0", backlog="false"),
        dict(stage="finished", heapHighKiB="40000", pssKiB="81000"),
        dict(stage="atomicRead", reads="40", writes="36", mixed="0", concurrent="1", walSnapshot="true"),
        dict(stage="payloadChecked", unicode="true"),
        dict(stage="catalogSweep", sessions="300000", unique="300000", pages="1172", reverse="1172",
             pinned="17", forwardMs="1700", backwardMs="1800"),
        *(dict(stage="shortQuery", count="60", length=n, ms="15") for n in ("1", "2", "3")),
        *(dict(stage=name, n="24", **durations) for name in ("rare", "hot", "detail", "spread", "spreadDetail")),
        *(dict(stage=name, kind=kind, reads="0", canceled="false", ms="2")
          for name in ("nearMiss", "adjacentMiss") for kind in ("title", "body")),
    ]
    for i in ("1", "2", "3"):
        rows.extend([
            dict(stage="uiCold", iteration=i, sessions="300000", shape="pairs", historyMs="4", readyMs="10"),
            dict(stage="uiDrawer", iteration=i, visibleMs="5"),
            dict(stage="uiFrames", iteration=i, frames="35", dropped="0", over50="0", over100="0", **durations),
            dict(stage="uiJump", iteration=i, visibleMs="7", consumedMs="3", pssKiB="80000", messages="2", target="a1-1"),
            *(dict(stage="uiSearch", iteration=i, target=t, resultMs="0", firstVisibleMs="1", visibleMs="1")
              for t in ("scale-41", "scale-1")),
            *(dict(stage="uiPage", iteration=i, action=a, rows="256", modelMs="1", visibleMs="2")
              for a in ("Next", "Previous", "Latest")),
        ])
    return rows


def ordered_pages(rows, scroll=False):
    """将指标列表中的 `uiPage` 记录替换为带严格递增 `ordinal` 序号的新版翻页事件序列。"""
    actions = ["Next", "Previous", "Next", "Latest"]
    if scroll:
        actions += ["Next", "Latest"]
    return [r for r in rows if r["stage"] != "uiPage"] + [
        dict(stage="uiPage", iteration=i, action=action, ordinal=str(j), rows="256", modelMs="1", visibleMs="2")
        for i in ("1", "2", "3") for j, action in enumerate(actions, 1)]


def continuous_profile(*, timed=True, scroll=False):
    """Replay the UI stream in device order, including the original four-field A10 format."""
    source = sample_profile()
    rows = [r for r in source if "iteration" not in r]
    for i in ("1", "2", "3"):
        window = [r for r in source if r.get("iteration") == i]
        by_stage = {r["stage"]: r for r in window}
        opened = dict(stage="uiObserve", iteration=i, action="Open", ordinal="0", completed="true",
                      elapsedMs="5", draws="2", firstDrawMs="1", probed="false")
        prefetch = dict(stage="scrollPrefetch", iteration=i, first="256", loaded="512",
                        resident="512", restored="true")
        rows.extend([by_stage["uiCold"], dict(by_stage["uiDrawer"], wide="false"), opened, prefetch])
        if timed:
            prefetch.update(olderDrags="26", newerDrags="25", loadedMs="10500", restoredMs="21000")
            rows.append(dict(opened, action="ContinuousScroll", elapsedMs="21001", draws="1250", firstDrawMs="21",
                             probed="true", sampleMs="753", roots="1", rowLabels="9", nextInLayout="false",
                             targetKnown="false", targetInLayout="false"))
        if scroll:
            rows.append(dict(stage="uiScroll", iteration=i, restored="true", rows="256", reachedIndex="28",
                             viewportPx="1100", olderDrags="4", newerDrags="4", homeDrags="1"))
        rows.extend(r for r in window if r["stage"] == "uiSearch")
        rows.extend([by_stage["uiJump"], dict(by_stage["uiFrames"], observedTrim="0")])
        if scroll:
            for name in ("startup", "drawer", "continuousScroll", "prefetchOlder", "prefetchOlderLoaded",
                         "scrollSetup", "scrollOlder", "checkOlder", "scrollNewer", "checkNewer",
                         "titleSearch", "bodySearch", "jump", "jumpVisibility", "teardown"):
                phase = dict(stage="uiPhase", iteration=i, phase=name, durationMs="0", frames="0", droppedBefore="0")
                if name in {"continuousScroll", "scrollSetup", "teardown"}:
                    phase.update(unavailable="true")
                else:
                    phase.update(durationMs="1650", frames="2", over100="0", over50="0", p50Ms="2",
                                 p95Ms="5", maxMs="5", layoutP95Ms="2", drawP95Ms="3")
                rows.append(phase)
    return rows


def fake_storage(files):
    """基于内存字典构造 `gcloud storage` (`ls` / `cat`) 模拟函数。"""
    def storage(operation, path):
        if operation == "ls":
            return "\n".join(files)
        assert operation == "cat"
        return files[path]
    return storage


def android_xml(status="run"):
    return '<testsuite><testcase classname="{}" name="{}" status="{}"/></testsuite>'.format(
        ANDROID["TEST"], ANDROID["CASE"], status)


def android_log(rows):
    return "\n".join("NW_SCALE " + " ".join(f"{k}={v}" for k, v in r.items()) for r in rows)


@patch.dict("os.environ", SHAPE="pairs", DEVICE_API="27", PROFILE="true", RECOVERY="false", ROUND_TRIP="false",
            STUDIO="false", SCROLL="false", LAB_MODE="")
class AndroidProfileTest(unittest.TestCase):
    """Android 30 万会话真机与本地探针采集校验契约测试集。"""
    def test_android_focus_uses_only_devices_in_the_workload(self):
        select = ANDROID["selected_devices"]
        self.assertEqual(select("android-scale"), ANDROID["matrix"]("android-scale"))
        self.assertEqual({d["shape"] for d in select("android-scale", "a10")}, {"pairs", "archive"})
        self.assertEqual([d["id"] for d in select("android-scroll", "a03sutfn")], ["a03sutfn"])
        for unknown in ("*", "a10,aruba", "a10\n", "a03", "../test"):
            with self.assertRaises(ValueError):
                select("android-scale", unknown)

    def test_require_all_timeline_pages_and_live_jump(self):
        rows = [dict(stage="timeline", step=direction, pages=str(n), messages="4000", ms=str(n * 90),
                     maximum="80" if direction == "earlier" and n == 1 else "120",
                     maxHeapMiB="64", heapKiB="27000", pssKiB="86000")
                for direction, final in (("earlier", 99), ("later", 97)) for n in (1, 20, 40, 60, 80, final)]
        rows.append(dict(stage="timelineLive", ms="521", settled="true", messages="24"))
        validate = ANDROID["validate_timeline"]
        validate(rows)
        for broken in ([], rows[:-1], rows[1:], rows + rows[-1:], rows[:4] + rows[3:]):
            with self.assertRaises(RuntimeError):
                validate(broken)
        for index, change in ((2, {"maximum": "4000"}), (1, {"ms": "0"}), (4, {"heapKiB": "999999"}),
                              (6, {"messages": "3999"}), (-2, {"pages": "96"}), (-1, {"settled": "false"})):
            broken = rows.copy()
            broken[index] = {**broken[index], **change}
            with self.assertRaises(RuntimeError):
                validate(broken)

    def test_complete_workload(self):
        ANDROID["validate"](sample_profile(), [True])

    def test_scroll_phase_contract_matches_device_instrumentation(self):
        # Catch a stale collector before the long device run. The two drag helpers
        # emit marks at their call sites, not in declaration order.
        source = ROOT.parents[1] / "android-native/app/src/androidTest/java/com/rankchord/nuwa/nativeapp"
        ui = (source / "LargeHistoryUiTest.kt").read_text(encoding="utf-8")
        sampler = (source / "HistoryFrameSampler.kt").read_text(encoding="utf-8")

        def marks(method):
            body = ui.split(f"private fun {method}(", 1)[1].split("\n    }", 1)[0]
            for name, helper in re.findall(r'frames\.mark\("(\w+)"\)|\b(scrollAndPrefetchOlder|scrollDrawer)\(', body):
                if helper:
                    yield from marks(helper)
                else:
                    yield name

        startup = sampler.split("fun start(", 1)[1].split("\n    }", 1)[0]
        phases = [*re.findall(r'mark\("(\w+)"\)', startup), *marks("exerciseOnce")]
        self.assertEqual(tuple(phases), ANDROID["SCROLL_PHASES"])

    @patch.dict("os.environ", LAB_MODE="android-profile")
    def test_continuous_prefetch_and_initial_a10_capture(self):
        validate = ANDROID["validate"]
        for timed in (False, True):
            rows = continuous_profile(timed=timed)
            self.assertEqual(ANDROID["page_evidence"](rows), "scroll_prefetch_timed" if timed else "scroll_prefetch")
            validate(ANDROID["extract_markers"](android_log(rows)), [True], allow_legacy_pages=False)
            for row in rows:
                if row["stage"] == "scrollPrefetch":
                    row.update(loaded="768", resident="1024")
            validate(rows, [True])
            # A single missing, repeated, or reordered stage cannot be supplied by another iteration.
            for index, row in enumerate(rows):
                if row.get("iteration") != "2":
                    continue
                for broken in (rows[:index] + rows[index + 1:], rows[:index + 1] + rows[index:],
                               rows[:index] + rows[index:index + 2][::-1] + rows[index + 2:]):
                    with self.subTest(timed=timed, stage=row["stage"]), self.assertRaises(RuntimeError):
                        validate(broken, [True])
        legacy = ordered_pages(sample_profile())
        validate(legacy, [True])
        with self.assertRaisesRegex(RuntimeError, "legacy"):
            validate(legacy, [True], allow_legacy_pages=False)
        with self.assertRaisesRegex(RuntimeError, "legacy"):
            validate([*legacy, next(r for r in rows if r.get("action") == "ContinuousScroll")], [True])
        for old in (legacy[-1], dict(stage="uiBottomPage", iteration="2"), dict(stage="uiUnavailable", iteration="2")):
            with self.assertRaises(RuntimeError):
                validate([*rows, old], [True])

    def test_prefetch_is_bounded_and_timing_evidence_is_all_or_nothing(self):
        for key, bad in (("first", "255"), ("loaded", "256"), ("loaded", "513"), ("resident", "513"),
                         ("resident", "1280"), ("resident", "256"), ("loaded", "768"), ("restored", "false"),
                         ("olderDrags", "49"), ("newerDrags", "0"), ("loadedMs", "0"), ("restoredMs", "10499"),
                         ("loadedMs", "bad"), ("iteration", "3")):
            rows = continuous_profile()
            sample = next(r for r in rows if r["stage"] == "scrollPrefetch" and r["iteration"] == "2")
            sample[key] = bad
            with self.subTest(key=key, bad=bad), self.assertRaises(RuntimeError):
                ANDROID["validate"](rows, [True])
        for field in ("olderDrags", "newerDrags", "loadedMs", "restoredMs"):
            for timed in (False, True):
                rows = continuous_profile(timed=timed)
                sample = next(r for r in rows if r["stage"] == "scrollPrefetch")
                if timed:
                    del sample[field]
                else:
                    sample[field] = "2"
                self.assertEqual(ANDROID["page_evidence"](rows), "incomplete")
                with self.subTest(field=field, timed=timed), self.assertRaises(RuntimeError):
                    ANDROID["validate"](rows, [True])
        # One original four-field window cannot fill a hole in a newer run.
        mixed = [r for r in continuous_profile(timed=False) if r.get("iteration") in (None, "1")]
        mixed.extend(r for r in continuous_profile() if r.get("iteration") in ("2", "3"))
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](mixed, [True])

    def test_continuous_probes_must_close_and_match_the_observed_action(self):
        for action, key, bad in (("Open", "ordinal", "1"), ("Open", "completed", "false"),
                                 ("Open", "elapsedMs", "4"), ("Open", "firstDrawMs", "6"),
                                 ("Open", "draws", "0"), ("Open", "probed", "true"),
                                 ("ContinuousScroll", "action", "Latest"), ("ContinuousScroll", "completed", "false"),
                                 ("ContinuousScroll", "probed", "false"), ("ContinuousScroll", "detached", "true"),
                                 ("ContinuousScroll", "sampleMs", "749"), ("ContinuousScroll", "elapsedMs", "20999"),
                                 ("ContinuousScroll", "roots", "-1"), ("ContinuousScroll", "targetInLayout", "true")):
            rows = continuous_profile()
            next(r for r in rows if r.get("action") == action)[key] = bad
            with self.subTest(action=action, key=key), self.assertRaises(RuntimeError):
                ANDROID["validate"](rows, [True])
        rows = continuous_profile()
        next(r for r in rows if r["stage"] == "uiDrawer")["wide"] = "true"
        next(r for r in rows if r.get("action") == "Open").update(draws="0", firstDrawMs="-1")
        ANDROID["validate"](rows, [True])

    @patch.dict("os.environ", SCROLL="true", LAB_MODE="android-scroll")
    def test_continuous_scroll_requires_ordered_vsync_buckets_and_real_drags(self):
        validate = ANDROID["validate"]
        validate(continuous_profile(scroll=True, timed=False), [True])
        rows = continuous_profile(scroll=True)
        validate(rows, [True], allow_legacy_pages=False)
        for stage, key, bad in (("uiScroll", "restored", "false"), ("uiScroll", "newerDrags", "3"),
                                ("uiScroll", "rows", "512"), ("uiScroll", "reachedIndex", "256"),
                                ("uiFrames", "frames", "20"), ("uiFrames", "observedTrim", "-1"),
                                ("scrollNewer", "durationMs", "0"), ("scrollOlder", "layoutP95Ms", "-1"),
                                ("prefetchOlder", "drawP95Ms", "-1"), ("prefetchOlderLoaded", "frames", "0"),
                                ("checkNewer", "phase", "bottomLatest"), ("scrollSetup", "unavailable", "false"),
                                ("jump", "over50", "1"), ("jump", "droppedBefore", "1"),
                                ("checkOlder", "maxMs", "9"), ("bodySearch", "p95Ms", "6")):
            broken = [dict(r) for r in rows]
            next(r for r in broken if r.get("iteration") == "2" and r.get("phase", r["stage"]) == stage)[key] = bad
            with self.subTest(stage=stage, key=key), self.assertRaises(RuntimeError):
                validate(broken, [True])
        index = next(j for j, r in enumerate(rows) if r.get("phase") == "scrollOlder")
        for broken in (rows[:index] + rows[index + 1:], rows[:index + 1] + rows[index:],
                       rows[:index] + rows[index:index + 2][::-1] + rows[index + 2:]):
            with self.assertRaises(RuntimeError):
                validate(broken, [True])
        with patch.dict(os.environ, SCROLL="false"), self.assertRaises(RuntimeError):
            validate(rows, [True])

    @patch.dict("os.environ", SCROLL="true")
    def test_scroll_must_move_restore_and_sample_both_directions(self):
        rows = sample_profile()
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows, [True])
        for i in ("1", "2", "3"):
            rows.append(dict(stage="uiScroll", iteration=i, restored="true", rows="256", reachedIndex="28",
                             viewportPx="1100", olderDrags="4", newerDrags="4", homeDrags="1"))
            rows.append(dict(stage="uiBottomPage", iteration=i, restored="true", rows="256",
                             direct="false", accessibilityScrolls="18"))
            for phase in ("scrollOlder", "scrollNewer", "bottomNext", "bottomLatest"):
                rows.append(dict(stage="uiPhase", phase=phase, iteration=i, durationMs="1320", frames="39",
                                 droppedBefore="0", over100="0", over50="2", p50Ms="13", p95Ms="45",
                                 maxMs="81", layoutP95Ms="3", drawP95Ms="11"))
        ANDROID["validate"](rows, [True])
        ANDROID["validate"](ordered_pages(rows, scroll=True), [True])
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](ordered_pages(rows), [True])
        for offset, name, bad in ((-1, "durationMs", "-1"), (-3, "frames", "0"), (-4, "p95Ms", "99"),
                                  (-5, "restored", "false"), (-6, "reachedIndex", "0"), (-7, "iteration", "3")):
            broken = rows.copy()
            broken[offset] = dict(broken[offset], **{name: bad})
            with self.assertRaises(RuntimeError):
                ANDROID["validate"](broken, [True])

    @patch.dict("os.environ", STUDIO="true")
    def test_project_fixture_and_drawer_are_independently_required(self):
        rows = sample_profile()
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows, [True])
        for step, data in [
            ("seed", {"bindings": 270000}), ("start", {}), ("history", {}),
            ("ready", {"visible": 256, "bindings": 0}), ("expanded", {}), ("page", {}),
            *(("search", {"target": n}) for n in (1, 150000, 300000)),
            ("character", {}), ("complete", {"bindings": 1}), ("ui", {"pages": 3, "selected": "true"}),
        ]:
            rows.append(dict(stage="studio", step=step, ms="1", heapKiB="128", pssKiB="192",
                             **{key: str(value) for key, value in data.items()}))
        ANDROID["validate"](rows, [True])
        role = dict(stage="studio", step="roleSearch", target="246801", heapKiB="100", pssKiB="101", ms="1")
        ANDROID["validate"]([*rows, role], [True])
        with patch.dict(os.environ, LAB_MODE="android-profile"):
            ANDROID["validate_studio"]([*rows, role])
            for extra in ([], [dict(role, target="240001")]):
                with self.assertRaisesRegex(RuntimeError, "character search"):
                    ANDROID["validate_studio"]([*rows, *extra])
        for step, key, bad in [
            ("seed", "bindings", "269999"), ("ready", "bindings", "400"), ("ready", "visible", "0"),
            ("page", "ms", "-1"), ("search", "target", "2"), ("character", "heapKiB", "0"),
            ("complete", "bindings", "3"), ("ui", "pages", "1"), ("ui", "selected", "false"),
        ]:
            with self.subTest(step=step, key=key), self.assertRaises(RuntimeError):
                broken = [dict(r) for r in rows]
                next(r for r in broken if r.get("step") == step)[key] = bad
                ANDROID["validate"](broken, [True])

    def test_external_probe_uses_fresh_dumps_and_ignores_other_packages(self):
        script = runpy.run_path(str(ROOT.parents[1] / "android-native/scripts/probe-history.py"))
        probe = script["ExternalHistoryProbe"].__new__(script["ExternalHistoryProbe"])
        probe.empty_dumps = 0
        calls = []
        data = iter(["", '<hierarchy><node package="other" enabled="true" text="decoy"/>'
                     f'<node package="{script["APP"]}" enabled="true" text="verified"/></hierarchy>'])

        def dump(command):
            self.assertIn("mktemp", command)
            calls.append(command)
            return next(data)

        probe.foreground = lambda: None
        probe.shell = dump
        with patch("time.sleep"):
            self.assertEqual(probe.find(lambda _: True)["text"], "verified")
        self.assertEqual((probe.empty_dumps, len(calls)), (1, 2))
        with self.assertRaises(RuntimeError):
            probe.tap({"package": script["APP"], "bounds": "[-1,2][3,4]"})
        self.assertEqual(len(calls), 2)

    def test_external_probe_reports_only_the_failing_step(self):
        script = runpy.run_path(str(ROOT.parents[1] / "android-native/scripts/probe-history.py"))
        main = script["main"]
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "result.json"
            args = ["probe-history.py", "--avd", "NuwaMock", "--serial", "emulator-5554", "--repeats", "1",
                    "--first-session", "149994", "--result", str(path)]
            with patch.object(sys, "argv", args), patch.object(script["ExternalHistoryProbe"], "__init__",
                     return_value=None), patch.object(script["ExternalHistoryProbe"], "check_device"), \
                    patch.object(script["ExternalHistoryProbe"], "shell", side_effect=RuntimeError("private log")), \
                    redirect_stdout(StringIO()), self.assertRaises(SystemExit) as exit_code:
                main()
            self.assertEqual(exit_code.exception.code, 1)
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")),
                             [dict(session=149994, passed=False, step="launch", reason="RuntimeError", emptyDumps=0)])

    def test_local_failure_keeps_partial_counters_but_no_device_logs(self):
        main = runpy.run_path(str(ROOT.parents[1] / "android-native/scripts/verify-history.py"))["main"]
        rows = [dict(stage="device", sdk="27")]

        @contextmanager
        def collect(*_):
            yield rows

        with TemporaryDirectory() as tmp:
            result = Path(tmp) / "counters.json"
            args = ["verify-history.py", "--avd", "NuwaMock", "--serial", "emulator-5554",
                    "--result", str(result), "--shape", "pairs"]
            with patch.object(sys, "argv", args), patch.dict(
                main.__globals__, check_device=lambda *_: "27", collect=collect
            ), patch.object(subprocess, "check_output", return_value="INSTRUMENTATION_RESULT: shortMsg=private detail"), \
                    redirect_stdout(StringIO()), self.assertRaisesRegex(RuntimeError, "private detail"):
                main()
            self.assertFalse(result.exists())
            raw = (Path(tmp) / "counters.json.failed.json").read_text(encoding="utf-8")
            self.assertNotIn("private detail", raw)
            payload = json.loads(raw)
            self.assertEqual(payload["status"], "failed")
            self.assertEqual(payload["failedStep"], "instrumentation")
            self.assertEqual(payload["results"], rows)

    def test_absent_or_skipped_test_is_not_success(self):
        xml = '<testsuite><testcase classname="{}" name="{}"><skipped/></testcase></testsuite>'.format(
            ANDROID["TEST"], ANDROID["CASE"])
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](sample_profile(), list(ANDROID["passed_cases"](xml)))

    def test_required_invariants(self):
        for stage, key, bad in [
            ("device", "debuggable", "true"), ("seeded", "docs", "1"), ("cold", "visible", "0"),
            ("indexState", "backlog", "true"), ("atomicRead", "mixed", "1"),
            ("atomicRead", "concurrent", "0"), ("atomicRead", "walSnapshot", "false"),
            ("adjacentMiss", "canceled", "true"), ("adjacentMiss", "reads", "1"),
            ("nearMiss", "reads", "7"), ("uiFrames", "frames", "0"),
            ("uiJump", "target", "other"), ("uiSearch", "target", "scale-1"),
            ("detail", "maxMs", "1"), ("payloadChecked", "unicode", "false"),
            ("catalogSweep", "unique", "299999"), ("catalogSweep", "reverse", "1171"),
            ("spread", "n", "3"), ("spreadDetail", "maxMs", "0"), ("shortQuery", "count", "59"),
        ]:
            with self.subTest(stage=stage, key=key), self.assertRaises(RuntimeError):
                rows = sample_profile()
                next(row for row in rows if row["stage"] == stage)[key] = bad
                ANDROID["validate"](rows, [True])

    def test_local_reopen_can_never_stand_in_for_a_cloud_run(self):
        rows = [r for r in sample_profile() if r["stage"] != "seeded"]
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows, [True])
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows, [True], reuse_fixture=True)
        rows[0]["phase"] = "profile"
        ANDROID["validate"](rows, [True], reuse_fixture=True)
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows, [True])
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows, [True], reuse_fixture=True, samples=100)

    def test_missing_pass_or_marker(self):
        for field, target in [("iteration", "2"), ("stage", "adjacentMiss"), ("stage", "atomicRead")]:
            with self.subTest(target=target), self.assertRaises(RuntimeError):
                ANDROID["validate"]([r for r in sample_profile() if r.get(field) != target], [True])

    def test_incomplete_timings_and_contradictory_counts(self):
        for stage, key in (("cold", "coldMs"), ("uiCold", "readyMs"), ("finished", "pssKiB")):
            rows = sample_profile()
            del next(r for r in rows if r["stage"] == stage)[key]
            with self.subTest(stage=stage), self.assertRaises(RuntimeError):
                ANDROID["validate"](rows, [True])
        with self.assertRaises(RuntimeError):
            ANDROID["validate"]([dict(sample_profile()[1], docs="1"), *sample_profile()], [True])
        with self.assertRaises(RuntimeError):
            ANDROID["extract_markers"]("NW_SCALE stage=cold coldMs=99 coldMs=10")
        ANDROID["validate"]([*sample_profile(), dict(stage="cold", pssKiB="100")], [True])

    def test_new_page_sequences_are_ordered_and_legacy_actions_are_labelled(self):
        legacy = sample_profile()
        self.assertEqual(ANDROID["page_evidence"](legacy), "legacy_actions_only")
        rows = ordered_pages(legacy)
        ANDROID["validate"](rows, [True])
        self.assertEqual(ANDROID["page_evidence"](rows), "ordered")
        with patch.dict(os.environ, LAB_MODE="android-profile"), self.assertRaises(RuntimeError):
            ANDROID["validate"](legacy, [True])
        for field, value in (("ordinal", None), ("ordinal", "4"), ("action", "Previous"),
                             ("modelMs", None), ("modelMs", "3"), ("rows", "255")):
            broken = ordered_pages(legacy)
            if value is None:
                del broken[-2][field]
            else:
                broken[-2][field] = value
            with self.subTest(field=field, value=value), self.assertRaises(RuntimeError):
                ANDROID["validate"](broken, [True])
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows[:-2] + rows[-1:], [True])
        with self.assertRaises(RuntimeError):
            ANDROID["validate"](rows[:-2] + rows[-2:][::-1], [True])

    def test_android_status_and_suite_failures(self):
        self.assertTrue(list(ANDROID["passed_cases"](android_xml())))
        for xml in (android_xml("failed"), android_xml("alien"), android_xml("skipped"),
                    android_xml().replace("<testsuite>", '<testsuite failures="1">')):
            self.assertFalse(list(ANDROID["passed_cases"](xml)))

    def test_android_sources_cannot_supply_each_others_missing_rows(self):
        fn = ANDROID["collect_prefix"]
        prefix = "gs://test-lab-offline/run/"
        rows = sample_profile()
        left, right = android_log(rows[:20]), android_log(rows[20:])
        files = {prefix + "a/test_result.xml": android_xml(), prefix + "a/logcat": left,
                 prefix + "b/logcat": right}
        with patch.dict(fn.__globals__, storage=fake_storage(files)), self.assertRaisesRegex(RuntimeError, "directories"):
            fn(prefix)
        files[prefix + "a/instrumentation.results"] = files.pop(prefix + "b/logcat")
        with patch.dict(fn.__globals__, storage=fake_storage(files)), self.assertRaisesRegex(RuntimeError, "streams"):
            fn(prefix)
        files[prefix + "a/logcat"] = android_log(rows)
        with patch.dict(fn.__globals__, storage=fake_storage(files)):
            ANDROID["validate"](*fn(prefix))
        files[prefix + "a/test_result_1.xml"] = android_xml("failed")
        with patch.dict(fn.__globals__, storage=fake_storage(files)), self.assertRaisesRegex(RuntimeError, "XML"):
            fn(prefix)

    @patch("time.sleep")
    def test_android_partial_retry_is_never_merged(self, _sleep):
        fn = ANDROID["collect_prefix"]
        prefix = "gs://test-lab-offline/run/"
        snapshots = iter([sample_profile()[:20]] + [sample_profile()[20:]] * 3)
        def storage(op, path):
            if op == "ls":
                return prefix + "test_result.xml\n" + prefix + "logcat"
            return android_xml() if path.endswith(".xml") else android_log(next(snapshots))
        with patch.dict(fn.__globals__, storage=storage), self.assertRaises(RuntimeError):
            ANDROID["validate"](*fn(prefix))

    def test_inspect_enforces_original_profile_scroll_and_backup(self):
        fn = ANDROID["inspect_previous_job"]
        meta = dict(head_branch="test", name="Android 300k / Pixel 8 / API 34 / pairs",
                    workflow_name="Nuwa Firebase Test Lab Stress Tests", run_id=777777, run_attempt=1,
                    head_sha="a" * 40)
        uri = "https://console.cloud.google.com/storage/browser/test-lab-offline/nuwa-scale/777777-1/shiba-pairs/"
        for mode, missing in (("android-profile", "studio"), ("android-scroll", "uiScroll"),
                              ("android-backup", "exportChecked")):
            rows = ordered_pages(sample_profile(), scroll=mode == "android-scroll")
            rows[0]["sdk"] = "34"
            flags = ANDROID["mode_flags"](mode, "pairs")
            legacy = "\n".join(f"2026-12-01T01:02:03.000Z   {k}: {v}" for k, v in flags.items())
            for header in (f"  LAB_MODE: {mode}", legacy):
                with self.subTest(mode=mode, header=header), \
                     patch.dict(os.environ, GITHUB_REPOSITORY="test/repo", GITHUB_REF_NAME="test"), \
                     patch.object(subprocess, "check_output", side_effect=[json.dumps(meta).encode(), b"",
                         (header + "\n" + uri).encode()]), \
                     patch.dict(fn.__globals__, collect_prefix=lambda _: (rows, [True])), \
                     patch.object(Path, "write_text") as write, self.assertRaisesRegex(RuntimeError, missing):
                    fn("888888")
                write.assert_not_called()
        device = next(d for d in ANDROID["matrix"]("android-profile") if d["id"] == "shiba")
        for header in ("", "  SCROLL: false", "  LAB_MODE: android-profile\n  SCROLL: true",
                       "  LAB_MODE: android-profile\n  LAB_MODE: android-scroll"):
            with self.assertRaises(RuntimeError):
                ANDROID["original_mode"](header, device)

    def test_all_matrix_entries_recover_original_flags(self):
        for mode in ANDROID["MODES"]:
            for device in ANDROID["matrix"](mode):
                flags = ANDROID["mode_flags"](mode, device["shape"])
                legacy = "\n".join(f"2026-12-01T01:02:03.000Z   {k}: {v}" for k, v in flags.items())
                with self.subTest(mode=mode, device=device["id"]):
                    self.assertEqual(ANDROID["original_mode"](legacy, device), (mode, False))
                    self.assertEqual(ANDROID["original_mode"](legacy + "\n  LAB_MODE: " + mode, device), (mode, True))

    def test_current_debug_workflow_and_recovered_timeout_have_distinct_status(self):
        prefix = "gs://test-lab-offline/nuwa-scale/777777-1/shiba-pairs/"
        url = "https://console.cloud.google.com/storage/browser/" + prefix[5:]
        rows = [r for r in continuous_profile() if r["stage"] in ANDROID["STAGES"] | {"uiFrames", "uiObserve", "scrollPrefetch"}
                and r.get("iteration", "1") == "1"]
        rows[0].update(sdk="34", build="debug", debuggable="true")
        data = {prefix + "test_result.xml": android_xml(), prefix + "logcat": android_log(rows)}
        fn = ANDROID["main"]
        with patch.dict(os.environ, DEVICE_ID="shiba", DEVICE_API="34", GITHUB_SHA="a" * 40,
                        LAB_MODE="android-scale", LAB_OUTCOME="success", RESULT_DIR="nuwa-scale/777777-1/shiba-pairs",
                        **ANDROID["mode_flags"]("android-scale", "pairs")), \
             patch.object(sys, "argv", ["collector", "synthetic"]), patch.object(Path, "mkdir"), \
             patch.object(Path, "glob", return_value=[]), patch.object(Path, "read_text", return_value=url), \
             patch.object(Path, "write_text") as write, patch.dict(fn.__globals__, storage=fake_storage(data)), \
             redirect_stdout(StringIO()):
            fn()
            result = json.loads(write.call_args.args[0])
            self.assertEqual(result["status"], "passed")
            self.assertEqual(result["page_evidence"], "scroll_prefetch_timed")
            self.assertEqual(len(result["passed"]), 1)
        legacy = [r for r in ordered_pages(sample_profile()) if r["stage"] in ANDROID["STAGES"] | {"uiFrames", "uiPage"}
                  and r.get("iteration", "1") == "1"]
        legacy[0].update(sdk="34", build="debug", debuggable="true")
        data[prefix + "logcat"] = android_log(legacy)
        for job_name in ("Android / Pixel 8 / API 34 / pairs", "Android 300k / Pixel 8 / API 34 / pairs"):
            meta = dict(head_branch="test", name=job_name,
                        workflow_name="Nuwa Firebase Test Lab Stress Tests", run_id=777777, run_attempt=1,
                        head_sha="a" * 40, conclusion="timed_out")
            recovered = ANDROID["inspect_previous_job"]
            with patch.dict(os.environ, GITHUB_REPOSITORY="test/repo", GITHUB_REF_NAME="test"), \
                 patch.object(subprocess, "check_output", side_effect=[json.dumps(meta).encode(), b"",
                              ("  LAB_MODE: android-scale\n" + url).encode()]), \
                 patch.object(Path, "mkdir"), patch.object(Path, "write_text") as write, \
                 patch.dict(recovered.__globals__, storage=fake_storage(data)):
                recovered("888888")
                result = json.loads(write.call_args.args[0])
                self.assertEqual(result["status"], "recovered")
                self.assertEqual(result["page_evidence"], "ordered")
                self.assertEqual(result["sourceConclusion"], "timed_out")
                self.assertEqual(result["lab_outcome"], "unknown")
                self.assertTrue(result["target_xml_passed"])
                self.assertFalse(result["passed"])

    def test_workflow_android_scale_job_name_matches_inspector_contract(self):
        workflow_path = ROOT.parent / "workflows/firebase-test-lab.yml"
        definition = yaml.load(workflow_path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
        template = definition["jobs"]["android-scale"]["name"]
        for mode in ANDROID["MODES"]:
            for device in ANDROID["matrix"](mode):
                rendered = (
                    template
                    .replace("${{ matrix.name }}", device["name"])
                    .replace("${{ matrix.api }}", device["api"])
                    .replace("${{ matrix.shape }}", device["shape"])
                )
                self.assertIn(rendered, ANDROID["job_names"](device))
                self.assertIn(
                    f"Android 300k / {device['name']} / API {device['api']} / {device['shape']}",
                    ANDROID["job_names"](device),
                )

    def test_failed_validation_or_cloud_step_cannot_publish_a_pass(self):
        fn = ANDROID["main"]
        for outcome, complete, should_pass in (("success", False, False), ("failure", True, False),
                                               ("unknown", True, False), ("success", True, True)):
            data = [r for r in continuous_profile() if complete or r["stage"] != "indexState"]
            with patch.dict(os.environ, DEVICE_ID="synthetic", GITHUB_SHA="a" * 40, LAB_OUTCOME=outcome), \
                 patch.object(sys, "argv", ["collector", "synthetic"]), patch.object(Path, "mkdir"), \
                 patch.object(Path, "glob", return_value=[]), patch.object(Path, "write_text") as write, \
                 patch.dict(fn.__globals__, collect=lambda _: (data, [True])), redirect_stdout(StringIO()):
                if should_pass:
                    fn()
                else:
                    with self.assertRaises(SystemExit):
                        fn()
                report = json.loads(write.call_args.args[0])
                self.assertTrue(report["target_xml_passed"])
                self.assertEqual(bool(report["passed"]), should_pass)
                self.assertEqual(report["status"], "passed" if should_pass else "failed")
                self.assertEqual(bool(report["validation_error"]), not should_pass)


class IOSMetricsTest(unittest.TestCase):
    """iOS 真机 11 用例压测矩阵与性能基准采集校验契约测试集。"""
    def setUp(self):
        names = sorted(IOS["STRESS"] | {entry[0] for entry in IOS["PROFILES"].values()})
        self.xml = "<testsuite>" + "".join(
            f'<testcase name="{name}" status="run" time="45"/>' for name in names) + "</testsuite>"
        self.composer = f'<testcase name="{IOS["COMPOSER_CASE"]}" status="run" time="45"/>'
        self.legacy_xml = self.xml.replace(self.composer, "")
        self.bad = self.xml.replace('time="45"/>', 'time="45"><failure>synthetic</failure></testcase>', 1)
        self.url = "https://console.cloud.google.com/storage/browser/test-lab-offline/2026-12-01_08:00:00.000_abc/"
        self.prefix = "gs://test-lab-offline/2026-12-01_08:00:00.000_abc/"
        lines = []
        for profile, (_, chats, count) in IOS["PROFILES"].items():
            for reopen in ("true", "false"):
                extra = " jump_verified=1 jump_ui_ms=70"
                if profile == "dense":
                    extra += " common_body_hits=80 common_body_search_ms=16"
                lines.append(f"[NUWA_SCALE] reopen={reopen} profile={profile} catalog=300000 full_chats={chats} "
                             f"messages={count} title_hits=300000 catalog_workers=2 ready_ms=100 title_search_ms=20 "
                             "search_ui_ms=15 open_ui_ms=50 launch_ms=60 welcome_wait_ms=40 catalog_read_decode_ms=12 "
                             "verify_ms=4" + extra)
        for name in names:
            if name.startswith(("test05_", "test06_", "test07_")):
                for metric in ("Clock Monotonic Time, s", "CPU Time (nuwa), s", "Memory Peak Physical (nuwa), kB"):
                    lines.append(f"Test Case '-[NuwaUITests.StressTests {name}]' measured [{metric}] "
                                 "average: 80.0, relative standard deviation: 4.0%")
        self.log = "\n".join(lines)

    def test_regular_and_studio_suites_match_the_swift_methods(self):
        source = ROOT.parents[1] / "ios/NuwaUITests"

        def methods(name):
            return re.findall(r"(?m)^\s*func\s+(test\w+)\s*\(", (source / name).read_text(encoding="utf-8"))

        self.assertCountEqual(methods("StressTests.swift"), IOS["STRESS"])
        self.assertCountEqual(methods("ScaleHistoryUITests.swift"), [p[0] for p in IOS["PROFILES"].values()])
        self.assertCountEqual(methods("StudioScaleUITests.swift"), [IOS["STUDIO_CASE"]])
        self.assertEqual(len(IOS["REGULAR_CASES"]), 11)
        self.assertEqual(IOS["REGULAR_CASES"] - IOS["LEGACY_CASES"],
                         {"test09_ComposerAttachmentSeparationAndQuotaSettings"})

    def test_all_eleven_named_cases_are_individually_required_once(self):
        cases = IOS["parse_cases"](self.xml)
        _, scale = IOS["parse_log"](self.log)
        for i, row in enumerate(cases):
            others = cases[:i] + cases[i + 1:]
            for replacement in ([], [others[0]], [dict(row, passed=False)], [dict(row, name="unexpected")]):
                with self.subTest(name=row["name"], replacement=replacement), self.assertRaises(ValueError):
                    IOS["verify"](others + replacement, scale)
            with self.assertRaises(ValueError):
                IOS["verify"](cases + [row], scale)
        for status in ("skipped", "failed", "notrun"):
            xml = self.xml.replace(self.composer, self.composer.replace('status="run"', f'status="{status}"'))
            with self.assertRaises(ValueError):
                IOS["verify"](IOS["parse_cases"](xml), scale)

    def test_composer_diagnostics_and_failed_reports_do_not_publish_private_text(self):
        name = IOS["COMPOSER_CASE"]
        failure = self.composer.replace('/>', '><failure>private snapshot</failure></testcase>')
        xml = self.xml.replace(self.composer, failure + self.composer + '<testcase name="private-name"/>')
        log = (self.log + f"\nTest Case '-[NuwaUITests.StressTests {name}]' started.\n"
               "private-path/StressTests.swift:570: error: XCTAssertTrue failed - private draft\n"
               f"Test Case '-[NuwaUITests.StressTests {name}]' failed (2 seconds).\n"
               "Test Case '-[NuwaUITests.StressTests private-name]' measured [private memory] "
               "average: 1.0, relative standard deviation: 2.0%")
        diag = IOS["diagnostics"](xml, log)
        self.assertEqual(diag["missingOrFailed"], [name])
        self.assertEqual(diag["duplicateCases"], [name])
        self.assertEqual(diag["unknownCases"], 1)
        self.assertEqual(diag["events"][name], dict(started=1, passed=0, failed=1))
        self.assertEqual(diag["signals"][name]["lines"], [570])
        self.assertNotIn("private", str(diag))
        fn = IOS["main"]
        with patch.dict(os.environ, GITHUB_SHA="a" * 40), \
             patch.object(sys, "argv", ["collector", "tier1", "Test", "fixture", "18.3", "0", "offline"]), \
             patch.object(Path, "read_text", return_value=self.url), patch.object(Path, "write_text") as write, \
             patch.dict(fn.__globals__, fetch=lambda _: (xml, log)), redirect_stdout(StringIO()), \
             self.assertRaises(SystemExit):
            fn()
        raw = write.call_args.args[0]
        self.assertNotIn("private", raw)
        result = json.loads(raw)
        self.assertEqual(result["status"], "failed")
        self.assertEqual(result["expected_case_count"], 11)
        self.assertEqual(result["case_issues"]["duplicateCases"], [name])

    @patch.dict("os.environ", GITHUB_REPOSITORY="test/offline", GITHUB_REF_NAME="test")
    def test_recollection_binds_case_count_to_original_revision_and_success(self):
        fn = IOS["main"]
        meta = dict(head_branch="test", name="Tier 1 (flagship) · iPhone / 18.3",
                    workflow_name="Nuwa Firebase Test Lab Stress Tests", head_sha="a" * 40,
                    status="completed", conclusion="success")

        def swift(methods):
            return "\n".join(f"    func {name}() {{}}" for name in sorted(methods)).encode()

        old = swift(IOS["STRESS"] - {IOS["COMPOSER_CASE"]})
        current = swift(IOS["STRESS"])
        axis = "│ Passed │ iphone16pro-18.3-zh_CN-portrait │ {} test cases passed │"
        for count, source, xml, expected in [
            (10, old, self.legacy_xml, "passed"), (11, current, self.xml, "passed"),
            (11, current, self.legacy_xml, "failed"), (10, old, self.xml, "failed"),
            (10, old, self.legacy_xml.replace('status="run"', 'status="failed"', 1), "failed"),
        ]:
            text = (self.url + "\n" + axis.format(count)).encode()
            with self.subTest(count=count, expected=expected), patch.object(sys, "argv", ["c", "--recollect", "123456"]), \
                 patch.object(subprocess, "check_output", side_effect=[json.dumps(meta).encode(), b"", text, source]) as gh, \
                 patch.object(Path, "write_text") as write, patch.dict(fn.__globals__, fetch=lambda _: (xml, self.log)), \
                 redirect_stdout(StringIO()), self.assertRaises(SystemExit) as exit_code:
                fn()
            report = json.loads(write.call_args.args[0])
            self.assertEqual(report["status"], expected)
            self.assertEqual(exit_code.exception.code == 0, expected == "passed")
            self.assertEqual(report["expected_case_count"], count)
            if count == 10:
                self.assertTrue(gh.call_args.args[0][-1].endswith("StressTests.swift?ref=" + meta["head_sha"]))
        for changes, summary, source in [
            ({"conclusion": "failure"}, axis.format(11), current),
            ({"conclusion": "cancelled"}, axis.format(10), old),
            ({"status": "in_progress"}, axis.format(11), current),
            ({}, axis.format(10), current), ({}, axis.format(10), b""),
            ({}, axis.format(10), subprocess.TimeoutExpired("gh", 60)),
            ({}, axis.format(11) + "\n" + axis.format(10), old),
            ({}, axis.format(11) + "\n" + axis.format(11).replace("Passed", "Failed"), current),
        ]:
            responses = [json.dumps(dict(meta, **changes)).encode(), b"", (self.url + "\n" + summary).encode(), source]
            with patch.object(subprocess, "check_output", side_effect=responses), self.assertRaises(ValueError):
                IOS["previous_result"]("123456")

    @patch.dict("os.environ", GITHUB_REPOSITORY="test/offline", GITHUB_REF_NAME="test")
    def test_failed_job_can_be_diagnosed_against_its_original_suite(self):
        fn = IOS["main"]
        meta = dict(head_branch="test", name="Tier 2 (Downgrade 4GB)",
                    workflow_name="Nuwa Firebase Test Lab Stress Tests", head_sha="a" * 40,
                    status="completed", conclusion="failure")
        for legacy in (True, False):
            methods = IOS["STRESS"] - {IOS["COMPOSER_CASE"]} if legacy else IOS["STRESS"]
            swift = "\n".join(f"    func {name}() {{}}" for name in methods).encode()
            responses = [json.dumps(meta).encode(), b"", self.url.encode(), swift]
            with patch.object(sys, "argv", ["c", "--diagnose", "123456"]), \
                 patch.object(subprocess, "check_output", side_effect=responses), \
                 patch.object(Path, "write_text") as write, redirect_stdout(StringIO()), \
                 patch.dict(fn.__globals__, fetch=lambda _: (self.legacy_xml, self.log)):
                fn()
            report = json.loads(write.call_args.args[0])
            self.assertEqual(report["expected_case_count"], 10 if legacy else 11)
            self.assertEqual(report["missingOrFailed"], [] if legacy else [IOS["COMPOSER_CASE"]])
            self.assertNotIn("status", report)

    def test_complete_ios_data_and_identical_repeated_lines(self):
        fn = IOS["fetch"]
        files = {self.prefix + "test_result.xml": self.xml, self.prefix + "xcodebuild_output.log": self.log}
        with patch.dict(fn.__globals__, storage=fake_storage(files)):
            xml, log = fn(self.url)
        metrics, scale = IOS["parse_log"](log + "\n" + log)
        IOS["verify"](IOS["parse_cases"](xml), scale)
        IOS["verify_benchmarks"](metrics)
        self.assertEqual(len(scale), 4)

    def test_live_baseline_requires_a_visible_handled_jump(self):
        cases = IOS["parse_cases"](self.xml)
        _, scale = IOS["parse_log"](self.log)
        legacy = [row.replace(" jump_verified=1 jump_ui_ms=70", "") if "profile=baseline" in row else row
                  for row in scale]
        old_cases = IOS["parse_cases"](self.legacy_xml)
        IOS["verify"](old_cases, legacy, legacy=True)
        with self.assertRaises(ValueError):
            IOS["verify"](old_cases, legacy, legacy=True, require_baseline_jump=True)
        with self.assertRaises(ValueError):
            IOS["verify"](cases, legacy)
        IOS["verify"](cases, scale)

    def test_valid_ios_measurements_do_not_hide_cloud_failure(self):
        fn = IOS["main"]
        for code, expected in (("0", "passed"), ("10", "failed")):
            args = ["collector", "tier1", "Test", "fixture", "18.3", code, "offline"]
            with patch.dict(os.environ, GITHUB_SHA="a" * 40), patch.object(sys, "argv", args), \
                 patch.object(Path, "read_text", return_value=self.url), patch.object(Path, "write_text") as write, \
                 patch.dict(fn.__globals__, fetch=lambda _: (self.xml, self.log)), redirect_stdout(StringIO()), \
                 self.assertRaises(SystemExit) as failure:
                fn()
            report = json.loads(write.call_args.args[0])
            self.assertEqual(failure.exception.code, int(code))
            self.assertEqual(report["status"], expected)
            self.assertEqual(report["validation_status"], "passed")

    def test_ios_failed_status_duplicate_case_and_conflicting_metrics(self):
        metrics, scale = IOS["parse_log"](self.log)
        for xml in (self.bad, self.xml.replace('status="run"', 'status="failed"', 1),
                    self.xml.replace("<testsuite>", '<testsuite tests="10">'),
                    self.xml.replace("<testsuite>", '<testsuite failures="1">')):
            with self.assertRaises(ValueError):
                IOS["verify"](IOS["parse_cases"](xml), scale)
        cases = IOS["parse_cases"](self.xml)
        with self.assertRaises(ValueError):
            IOS["verify"](cases + cases[:1], scale)
        with self.assertRaisesRegex(ValueError, "Conflicting"):
            IOS["verify"](cases, scale + [scale[0].replace("ready_ms=100", "ready_ms=9999")])
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            IOS["verify"](cases, [scale[0] + " catalog=300000", *scale[1:]])
        with self.assertRaisesRegex(ValueError, "Conflicting"):
            IOS["parse_log"](self.log + "\n" + self.log.replace("average: 80", "average: 90"))

    def test_ios_fetch_never_overwrites_a_failed_xml_or_mixes_executions(self):
        fn = IOS["fetch"]
        files = {self.prefix + "test_result.xml": self.bad, self.prefix + "test_result_1.xml": self.xml,
                 self.prefix + "xcodebuild_output.log": self.log}
        with patch.dict(fn.__globals__, storage=fake_storage(files)), self.assertRaisesRegex(ValueError, "XML"):
            fn(self.url)
        del files[self.prefix + "test_result.xml"]
        files[self.prefix + "another/xcodebuild_output.log"] = files.pop(self.prefix + "xcodebuild_output.log")
        with patch.dict(fn.__globals__, storage=fake_storage(files)), self.assertRaisesRegex(ValueError, "directories"):
            fn(self.url)

    @patch("time.sleep")
    def test_ios_retry_does_not_reuse_first_xml(self, _sleep):
        fn = IOS["fetch"]
        paths = iter(["test_result.xml"] + ["xcodebuild_output.log"] * 3)
        def storage(op, path):
            if op == "ls":
                return self.prefix + next(paths)
            return self.xml if path.endswith(".xml") else self.log
        with patch.dict(fn.__globals__, storage=storage), self.assertRaisesRegex(ValueError, "four reads"):
            fn(self.url)

    def test_incomplete_cpu_or_memory_measurements_do_not_pass(self):
        with self.assertRaises(ValueError):
            IOS["verify_benchmarks"]({})

    def test_composer_diagnostics_expose_only_known_controls_and_fixed_causes(self):
        name = IOS["COMPOSER_CASE"]
        xml = f'<testsuite><testcase name="{name}"><failure>private-text</failure></testcase></testsuite>'
        log = (f"Test Case '-[NuwaUITests.StressTests {name}]' started.\n"
               "StressTests.swift:607: error: XCTAssertTrue failed - Composer action is not tappable: nuwa.composer.voiceButton\n"
               "Composer action is not tappable: nuwa.composer.privateName\n"
               "Overlapping composer controls: private-frame\nTrailing action too small: private-size\n"
               "Trailing action too small: (333.500, 302.25, 43.9999999, 44.0)\n"
               "Previous app process did not terminate before relaunch\n")
        diag = IOS["diagnostics"](xml, log)
        flags = diag["signals"][name]
        self.assertEqual(flags["lines"], [607])
        for key in ["notTappable_voiceButton", "overlappingControls", "subpixelRounding", "processExit"]:
            self.assertEqual(flags[key], 1)
        self.assertEqual(flags["undersizedControl"], 2)
        self.assertNotIn("333.5", str(diag))
        self.assertNotIn("private", str(diag))

    def test_failed_case_stays_failed_and_diagnostics_omit_raw_text(self):
        name = "test05_PerformanceBaseline1200TurnsAnd50kHistory"
        xml = '<testsuite><testcase name=""><failure>TEST_STATUS_UNSPECIFIED</failure></testcase></testsuite>'
        log = (f"Test Case '-[NuwaUITests.StressTests {name}]' started.\n"
               "nonpublication/StressTests.swift:42: error: XCTAssertTrue failed - sample-private\n"
               f"Test Case '-[NuwaUITests.StressTests {name}]' failed (7.55 seconds).\n")
        with self.assertRaises(ValueError):
            IOS["verify"](IOS["parse_cases"](xml), [])
        diag = IOS["diagnostics"](xml, log)
        self.assertEqual(diag["unspecified"], 1)
        self.assertEqual(diag["events"][name], dict(started=1, passed=0, failed=1))
        self.assertEqual(diag["signals"][name]["lines"], [42])
        self.assertNotIn("nonpublication", str(diag))
        self.assertNotIn("sample-private", str(diag))


if __name__ == "__main__":
    unittest.main()
