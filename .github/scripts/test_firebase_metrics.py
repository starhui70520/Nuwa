"""Offline contract checks for the Test Lab collectors, using synthetic markers only."""
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent
ANDROID = runpy.run_path(str(ROOT / "firebase-history.py"))
IOS = runpy.run_path(str(ROOT / "firebase-ios-metrics.py"))


def sample_profile():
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
            dict(stage="uiCold", iteration=i, sessions="300000", shape="pairs", readyMs="10"),
            dict(stage="uiDrawer", iteration=i, visibleMs="5"),
            dict(stage="uiFrames", iteration=i, frames="35", dropped="0", over50="0", over100="0", **durations),
            dict(stage="uiJump", iteration=i, visibleMs="7", messages="2", target="a1-1"),
            *(dict(stage="uiSearch", iteration=i, target=t, visibleMs="1") for t in ("scale-41", "scale-1")),
            *(dict(stage="uiPage", iteration=i, action=a, visibleMs="2")
              for a in ("Next", "Previous", "Latest")),
        ])
    return rows


@patch.dict("os.environ", SHAPE="pairs", DEVICE_API="27", PROFILE="true", RECOVERY="false", ROUND_TRIP="false",
            STUDIO="false", SCROLL="false")
class AndroidProfileTest(unittest.TestCase):
    def test_complete_workload(self):
        ANDROID["validate"](sample_profile(), [True])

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
        for step, key, bad in [
            ("seed", "bindings", "269999"), ("ready", "bindings", "400"), ("ready", "visible", "0"),
            ("page", "ms", "-1"), ("search", "target", "2"), ("character", "heapKiB", "0"),
            ("complete", "bindings", "3"), ("ui", "pages", "1"), ("ui", "selected", "false"),
        ]:
            with self.subTest(step=step, key=key), self.assertRaises(RuntimeError):
                broken = [dict(r) for r in rows]
                next(r for r in broken if r.get("step") == step)[key] = bad
                ANDROID["validate"](broken, [True])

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


class IOSMetricsTest(unittest.TestCase):
    def test_incomplete_cpu_or_memory_measurements_do_not_pass(self):
        with self.assertRaises(ValueError):
            IOS["verify_benchmarks"]({})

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
