"""Android 托管模拟器离线功能回归测试驱动与结果核验脚本。

模块职责：
- 在 GitHub Hosted Linux Runner 启动的 `NuwaRecoveryCI` (`emulator-5554`) 模拟器上，按显式白名单执行离线数据层与设备层 AndroidJUnitRunner 测试套件。
- 解析 `am instrument -w -r` 原始状态流，严格核对每个预期 `(class, test)` 用例均精确通过一次，杜绝漏跑、跳过或崩溃假绿。

调用链与依赖：
- 上游：`scripts/ci/android-simulator-tests.sh` 在模拟器冷启动断网并安装 APK 后调用；亦支持 `--selftest` 离线自检。
- 下游：动态加载 `firebase-regression.py` 的 `expected_tests` 获取 `.data` 包测试集，并通过 `adb` 驱动测试与抓取崩溃缓冲摘要，汇总结果写入 `GITHUB_STEP_SUMMARY`。

核心安全与隐私约束：
- 原始 Instrumentation 输出与 `logcat -b crash` 严禁直接打印至 CI 日志；失败时仅提取固定词表的信号标记、异常类名与 `*.kt:<line>` 源码位置。
"""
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
_REGRESSION = runpy.run_path(str(HERE / "firebase-regression.py"))
DATA = _REGRESSION["expected_tests"]
DISCOVER = _REGRESSION["discover_test_methods"]
# Explicit allow-list. Scale and throughput suites are opt-in and have separate workflows.
OTHER = (
    "DurabilityEmulatorTest", "HistoryInputDeviceTest", "HistoryMutationDeviceTest",
    "HistoryOwnerDeviceTest", "SearchPagingRegressionTest", "TimelinePagingDeviceTest",
    "service.LegacySessionRecoveryTest", "platform.WebLoginIsolationDeviceTest",
    "platform.NotificationTargetDeviceTest", "SearchJumpUiEmulatorTest",
)


def suites():
    """枚举待执行的离线功能测试分组、AndroidJUnitRunner 过滤参数与预期 `(类名, 方法名)` 集合。"""
    yield "transactions", ["-e", "package", BASE + ".data"], DATA()
    for suffix in OTHER:
        name = BASE + "." + suffix
        source = (SOURCE / (suffix.replace(".", "/") + ".kt")).read_text(encoding="utf-8")
        found = DISCOVER(source, suffix)
        methods = [m for m in found if m != "testMegaNovel500RoundRealSqliteWalSaveAndReopenPerformance"]
        yield suffix, ["-e", "class", ",".join(name + "#" + m for m in methods)], {(name, m) for m in methods}


def verify(output, expected):
    """解析 `am instrument -r` 输出流，校验完成用例多重集与 `OK (N tests)`、`INSTRUMENTATION_CODE: -1` 完全一致。"""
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
    """运行解析器正反例契约自检并统计当前代码库计划执行的功能测试总数。"""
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
    """校验托管 Runner 与目标 AVD 身份，按组顺序执行测试并在失败时输出脱敏崩溃诊断。"""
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
            subprocess.run(adb + ["logcat", "-b", "crash", "-c"], capture_output=True, timeout=12, check=True)
            result = subprocess.run(
                adb + ["shell", "am", "instrument", "-w", "-r", *args, RUNNER],
                capture_output=True, text=True, errors="replace", timeout=420, check=False,
            )
            try:
                verify(result.stdout, expected)
                if result.returncode:
                    raise ValueError("adb returned a nonzero code despite a successful runner")
            except ValueError as failure:
                # A dead instrumentation process can also terminate the shell. Retain only
                # diagnostics with a fixed vocabulary, never messages, extras or raw logcat.
                try:
                    logs = subprocess.run(adb + ["logcat", "-b", "crash", "-d", "-t", "240"],
                                          capture_output=True, text=True, errors="replace", timeout=12)
                    crash_log = logs.stdout
                except subprocess.TimeoutExpired:
                    crash_log = "device offline"
                details = result.stdout + "\n" + result.stderr + "\n" + crash_log
                classes = set(re.findall(r"\b([A-Za-z]+(?:Exception|Error))\b", details))
                locations = list(dict.fromkeys(re.findall(r"\b(\w+\.(?:kt|java):\d+)\)", details)))
                hints = [flag for flag in (
                    "Process crashed", "INSTRUMENTATION_FAILED", "INSTRUMENTATION_ABORTED",
                    "has died", "SIGSEGV", "SIGABRT", "ANR", "device offline",
                    "no devices", "OutOfMemoryError", "DeadObjectException",
                ) if flag in details]
                raise ValueError(
                    f"exit={result.returncode} {failure} exceptions={sorted(classes)[:5]} "
                    f"locations={locations[:12]} signals={hints}"
                ) from failure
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
