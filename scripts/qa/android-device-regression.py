"""Run the Nuwa offline lab suites on one explicitly selected Android phone.

The target must already contain the exact pair of APKs supplied on the command line.
Never install, uninstall, clear data, modify device settings or collect device logs here.
Tests can reset their own isolated scalelab databases. Do not store real data in that app.
"""
import argparse
from collections import Counter
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import runpy
import subprocess
import time

ROOT = Path(__file__).resolve().parents[2]
CI = runpy.run_path(str(ROOT / ".github/scripts/emulator-regression.py"))
APP = "com.rankchord.nuwa.scalelab"
BASE = CI["BASE"]
EXTRA = (
    "ChatPhotoPickerDeviceTest", "ImageMemoryStoreTest", "ImageMemoryEngineTest",
    "ImageMemoryWireTest", "Round2RegressionDeviceTest", "CharacterStudioStressEmulatorTest",
    "SearchIndexStressEmulatorTest",
)


def plan():
    suites = list(CI["suites"]())
    for short in EXTRA:
        source = (CI["SOURCE"] / (short + ".kt")).read_text(encoding="utf-8")
        name = BASE + "." + short
        expected = {(name, method) for method in CI["DISCOVER"](source, short)}
        suites.append((short, ["-e", "class", name], expected))
    migration = "platform.PendingMigrationStoreDeviceTest"
    java = (CI["SOURCE"] / "platform/PendingMigrationStoreDeviceTest.java").read_text(encoding="utf-8")
    name = BASE + "." + migration
    methods = re.findall(r"@Test\s+public\s+void\s+(\w+)\s*\(", strip_comments(java))
    if not methods or len(methods) != len(re.findall(r"@Test\b", strip_comments(java))):
        raise ValueError("Review Java migration test discovery")
    suites.append((migration, ["-e", "class", name], {(name, m) for m in methods}))
    long_case = "testMegaNovel500RoundRealSqliteWalSaveAndReopenPerformance"
    name = BASE + ".DurabilityEmulatorTest"
    suites.append(("long-novel", ["-e", "class", name + "#" + long_case], {(name, long_case)}))
    return suites


def strip_comments(java):
    return CI["_REGRESSION"]["strip_kotlin_comments"](java)


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial")
    parser.add_argument("--app", type=Path)
    parser.add_argument("--tests", type=Path)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--only", nargs="+", help="run selected groups and mark the report as partial")
    options = parser.parse_args()
    suites = plan()
    if options.plan:
        for label, _, tests in suites:
            print(label, len(tests))
        print("TOTAL", sum(len(t) for _, _, t in suites))
        return
    if not (options.serial and options.app and options.tests and options.report):
        parser.error("provide --serial --app --tests --report")
    if options.only:
        if set(options.only) - {g for g, _, _ in suites}:
            parser.error("unknown group, see --plan")
        suites = [s for s in suites if s[0] in options.only]
    if options.report.exists():
        parser.error("use a new report path to preserve earlier results")

    def shell(*args, timeout=25):
        result = subprocess.run(
            [options.adb, "-s", options.serial, "shell", *args],
            capture_output=True, timeout=timeout, check=False,
        )
        if result.returncode:
            raise RuntimeError("ADB command failed: " + args[0])
        return result.stdout.decode("utf8", "replace").replace("\r", "").strip()

    def verify_apk(package, source):
        path = re.fullmatch(r"package:(/data/app/[\w./=+~-]+/base\.apk)", shell("pm", "path", package))
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        if not path or shell("sha256sum", path[1]).split()[0] != digest:
            raise RuntimeError("Package absent or digest mismatch: " + package)
        return digest

    if shell("getprop", "ro.kernel.qemu") == "1":
        raise RuntimeError("A physical phone is required")
    if CI["APP"] != APP or CI["RUNNER"] != APP + ".test/androidx.test.runner.AndroidJUnitRunner":
        raise RuntimeError("Unexpected test target")
    app_hash = verify_apk(APP, options.app)
    test_hash = verify_apk(APP + ".test", options.tests)
    listing = shell("pm", "list", "instrumentation", APP)
    if f"instrumentation:{CI['RUNNER']} (target={APP})" not in listing.splitlines():
        raise RuntimeError("Unexpected instrumentation or target")
    if re.search(r"^\s+android\.permission\.INTERNET(?:$|:)", shell("dumpsys", "package", APP), re.M):
        raise RuntimeError("Offline lab must not have INTERNET")
    data = {
        "started_utc": datetime.now(timezone.utc).isoformat(), "partial": bool(options.only),
        "app": APP, "version": shell("pm", "list", "packages", "--show-versioncode", APP).splitlines(),
        "model": shell("getprop", "ro.product.model"), "sdk": shell("getprop", "ro.build.version.sdk"),
        "app_sha256": app_hash, "test_sha256": test_hash,
        "expected": sum(len(t) for _, _, t in suites), "groups": [],
    }
    options.report.parent.mkdir(exist_ok=True, parents=True)

    def save():
        tmp = options.report.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False), encoding="utf-8")
        tmp.replace(options.report)

    save()
    for label, args, expected in suites:
        entry = {"group": label, "expected": len(expected), "pass": False}
        start = time.monotonic()
        print("START", label, len(expected), flush=True)
        try:
            raw = shell("am", "instrument", "-w", "-r", *args, CI["RUNNER"], timeout=2400)
            successful = Counter()
            current = {}
            for line in raw.splitlines():
                match = re.fullmatch(r"INSTRUMENTATION_STATUS: (class|test)=(\S+)", line)
                if match:
                    current[match[1]] = match[2]
                if line.startswith("INSTRUMENTATION_STATUS_CODE: "):
                    case = current.get("class"), current.get("test")
                    if line.endswith(": 0") and case in expected:
                        successful[case] += 1
                    current = {}
            entry["passed"] = sorted(c + "#" + m for (c, m), n in successful.items() if n == 1)
            entry["unconfirmed"] = sorted(c + "#" + m for c, m in expected if successful[c, m] != 1)
            CI["verify"](raw, expected)
            entry["pass"] = True
        except ValueError:
            # Include only fixed test identifiers, exception classes and source locations.
            entry["error_types"] = sorted(set(re.findall(r"\b(\w+(?:Exception|Error))\b", raw)))[:12]
            entry["locations"] = list(dict.fromkeys(re.findall(r"\b(\w+\.(?:java|kt):\d+)\)", raw)))[:20]
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            entry["transport"] = type(error).__name__
        entry["elapsed_s"] = round(time.monotonic() - start, 2)
        data["groups"].append(entry)
        save()
        print("OK" if entry["pass"] else "FAIL", label, len(entry.get("passed", [])),
              entry.get("unconfirmed", [])[:3], entry.get("locations", [])[:4], flush=True)
        if "transport" in entry:
            break

    data["finished_utc"] = datetime.now(timezone.utc).isoformat()
    data["passed"] = sum(len(g.get("passed", [])) for g in data["groups"])
    data["all_selected_passed"] = len(data["groups"]) == len(suites) and all(g["pass"] for g in data["groups"])
    save()
    print("Confirmed", data["passed"], "/", data["expected"])
    if not data["all_selected_passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    run()
