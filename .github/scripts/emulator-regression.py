"""Run an explicit offline functional suite. Raw instrumentation output stays on the hosted runner."""
from collections import Counter
from pathlib import Path
import os
import re
import runpy
import subprocess
import sys

BASE = "com.rankchord.nuwa.nativeapp"
APP = "com.rankchord.nuwa.scalelab"
RUNNER = APP + ".test/androidx.test.runner.AndroidJUnitRunner"
HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "android-native/app/src/androidTest/java" / BASE.replace(".", "/")
DATA = runpy.run_path(str(HERE / "firebase-regression.py"))["expected_tests"]
# Explicit allow-list. Scale and throughput suites are opt-in and have separate workflows.
OTHER = (
    "DurabilityEmulatorTest", "HistoryInputDeviceTest", "HistoryMutationDeviceTest",
    "HistoryOwnerDeviceTest", "SearchPagingRegressionTest", "TimelinePagingDeviceTest",
    "service.LegacySessionRecoveryTest", "SearchJumpUiEmulatorTest",
)


def suites():
    yield "transactions", ["-e", "package", BASE + ".data"], DATA()
    for suffix in OTHER:
        name = BASE + "." + suffix
        source = (SOURCE / (suffix.replace(".", "/") + ".kt")).read_text(encoding="utf-8")
        found = re.findall(r"@Test\s+fun\s+(\w+)\(", source)
        if not found or len(found) != source.count("@Test"):
            raise ValueError(f"Review instrumentation test discovery in {suffix}")
        methods = [m for m in found if m != "testMegaNovel500RoundRealSqliteWalSaveAndReopenPerformance"]
        yield suffix, ["-e", "class", ",".join(name + "#" + m for m in methods)], {(name, m) for m in methods}


def verify(output, expected):
    completed = Counter()
    fields = {}
    failed = set()
    for line in output.splitlines():
        match = re.fullmatch(r"INSTRUMENTATION_STATUS: (class|test)=(\S+)", line)
        if match:
            fields[match[1]] = match[2]
        if line.startswith("INSTRUMENTATION_STATUS_CODE: "):
            pair = (fields.get("class"), fields.get("test"))
            status = line.split()[-1]
            if status == "0":
                completed[pair] += 1
            elif status != "1":
                failed.add(pair)
            fields.clear()
    ok = re.search(r"^OK \((\d+) tests?\)", output, re.M)
    if (completed != Counter(expected) or failed or not ok or int(ok[1]) != len(expected)
            or "INSTRUMENTATION_CODE: -1" not in output):
        missing = sorted(expected.difference(completed))
        kinds = sorted(set(re.findall(r"\b(\w+(?:Exception|Error))\b", output)))
        frames = list(dict.fromkeys(re.findall(r"\b(\w+\.kt:\d+)\)", output)))
        raise ValueError(f"expected={len(expected)} passed={sum(completed.values())} "
                         f"failed or absent={missing[:5]} types={kinds[:4]} frames={frames[:8]}")


def selftest():
    expected = {("Suite", "case")}
    one = ("INSTRUMENTATION_STATUS: class=Suite\nINSTRUMENTATION_STATUS: test=case\n"
           "INSTRUMENTATION_STATUS_CODE: 0\n")
    good = one + "OK (1 test)\nINSTRUMENTATION_CODE: -1\n"
    verify(good, expected)
    for bad in (one, good.replace("CODE: 0", "CODE: -3"), one + good,
                good.replace("test=case", "test=other"), good.replace("(1 test)", "(2 tests)")):
        try:
            verify(bad, expected)
        except ValueError:
            continue
        raise RuntimeError("Accepted an incomplete Android test run")
    expected_count = sum(len(cases) for _, _, cases in suites())
    print("Planned functional instrumentation tests:", expected_count)


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true":
        raise RuntimeError("Hosted runner only")
    serial = "emulator-5554"
    adb = ["adb", "-s", serial]
    avd = subprocess.check_output(adb + ["emu", "avd", "name"], text=True).splitlines()[0].strip()
    if avd != "NuwaRecoveryCI":
        raise RuntimeError("Wrong emulator")
    total = 0
    failures = []
    for group, args, expected in suites():
        try:
            result = subprocess.run(
                adb + ["shell", "am", "instrument", "-w", "-r", *args, RUNNER],
                capture_output=True, text=True, errors="replace", timeout=420, check=True,
            )
            verify(result.stdout, expected)
            total += len(expected)
            print(f"{group} passed {len(expected)}/{len(expected)}", flush=True)
        except (ValueError, subprocess.SubprocessError) as error:
            print(f"::error::{group} {error}", flush=True)
            failures.append(group)
    if failures:
        raise SystemExit("Failed suites: " + ", ".join(failures))
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as out:
        out.write(f"Android API {os.environ['API_LEVEL']} emulator passed {total} functional tests.\n")
    print(f"Verified {total} tests, no failures or skips")


if __name__ == "__main__":
    selftest()
    if sys.argv[1:] != ["--selftest"]:
        main()
