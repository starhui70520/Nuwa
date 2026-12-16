"""Offline contract coverage for the opt-in Studio iPhone job."""
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch


IOS = runpy.run_path(str(Path(__file__).with_name("firebase-ios-metrics.py")))
NAME = IOS["STUDIO_CASE"]
LAUNCH = ("bindings=270000 catalog=300000 chats=120 first=7504 grouped=240000 ordinary=30000 "
          "projects=32 read_ms=42 ready_ms=300 seed_ms=0 catalog_ms=22 drawer_ms=55")
LOG = "\n".join("[NUWA_STUDIO] stage=" + payload for payload in [
    "initial " + LAUNCH,
    "character session=8 open_ms=12",
    "project session=9601 cap=360 swipes=9 page2_session=4801 page2_ms=110 page3_ms=212 open_ms=24",
    "reopen " + LAUNCH,
    "ordinary session=2409 cap=360 swipes=11 page2_session=1209 page2_ms=133 page3_ms=276 open_ms=26",
    "search title_hits=300000 body_hits=1 session=299990 jump=1 title_ms=50 search_ms=40 jump_ms=60",
])


def cases(status=""):
    xml = f'<testsuite><testcase name="{NAME}">{status}</testcase></testsuite>'
    return IOS["parse_cases"](xml)


class StudioCollectorTests(unittest.TestCase):
    def test_one_dedicated_case_does_not_replace_the_ten_case_matrix(self):
        result = IOS["verify_studio"](cases(), "unrelated\n" + LOG + "\n" + LOG)
        self.assertEqual(result["project"]["session"], 9601)
        self.assertEqual(result["ordinary"]["session"], 2409)
        self.assertEqual(result["search"]["jump"], 1)
        self.assertEqual(len(IOS["STRESS"]) + len(IOS["PROFILES"]), 10)
        with self.assertRaises(ValueError):
            IOS["verify"](cases(), [])
        for bad in ([], cases() * 2, cases("<skipped/>"), cases("<failure/>"), cases("<error/>")):
            with self.assertRaises(ValueError):
                IOS["verify_studio"](bad, LOG)

    def test_wrong_route_counts_scroll_or_unhandled_jump_are_rejected(self):
        for old, new in [
            ("bindings=270000", "bindings=269999"), ("catalog=300000", "catalog=299999"),
            ("ordinary=30000", "ordinary=0"), ("grouped=240000", "grouped=230000"),
            ("first=7504", "first=7500"), ("projects=32", "projects=1"), ("chats=120", "chats=240"),
            ("read_ms=42", "read_ms=-1"), ("session=8", "session=0"),
            ("session=9601", "session=4801"), ("session=9601", "session=9611"),
            ("page2_session=4801", "page2_session=1"), ("page2_session=1209", "page2_session=2409"),
            ("session=2409", "session=2408"), ("cap=360", "cap=240"), ("swipes=9", "swipes=0"),
            ("page3_ms=212", "page3_ms=99"), ("title_hits=300000", "title_hits=0"),
            ("body_hits=1", "body_hits=2"), ("jump=1", "jump=0"),
            ("session=299990", "session=299991"), ("jump_ms=60", "jump_ms=60 jump_ms=60"),
            ("jump_ms=60", "jump_ms=60 raw=secret"),
        ]:
            with self.subTest(field=old, value=new), self.assertRaises(ValueError):
                IOS["verify_studio"](cases(), LOG.replace(old, new, 1))
        for omitted in LOG.splitlines():
            with self.subTest(omitted=omitted), self.assertRaises(ValueError):
                IOS["verify_studio"](cases(), LOG.replace(omitted, ""))
        with self.assertRaises(ValueError):
            IOS["verify_studio"](cases(), LOG + "\n" + LOG.replace("open_ms=12", "open_ms=15"))

    def test_recollection_keeps_the_original_ten_case_requirement(self):
        previous = IOS["previous_result"]
        for category, passed, expected in [
            ("studio", "1 test case passed", "studio"), ("studio", "1 test cases passed", "studio"),
            ("1", "10 test cases passed", "tier1"), ("1", "1 test case passed", None),
            ("studio", "10 test cases passed", None),
        ]:
            text = "Passed │ iphone16pro-18.3-zh_CN-portrait │ " + passed
            with self.subTest(category=category, passed=passed), patch.dict(
                    previous.__globals__, {"job_log": lambda _: (category, "synthetic-sha", text)}):
                if expected:
                    self.assertEqual(previous("123456")[0], expected)
                else:
                    with self.assertRaises(ValueError):
                        previous("123456")

    def test_redacted_diagnostics_recognize_the_opt_in_case(self):
        xml = f'<testsuite><testcase name="{NAME}"><failure>private</failure></testcase></testsuite>'
        log = (f"Test Case '-[NuwaUITests.StudioScaleUITests {NAME}]' started.\n"
               "private/StudioScaleUITests.swift:36: error: XCTAssertTrue failed - private")
        result = IOS["diagnostics"](xml, log)
        self.assertEqual(result["missingOrFailed"], [NAME])
        self.assertEqual(result["signals"][NAME]["lines"], [36])
        self.assertNotIn("private", str(result))


if __name__ == "__main__":
    unittest.main()
