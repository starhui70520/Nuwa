"""Run the same 300k Android profile checks locally as Firebase Test Lab.

模块职责：本地 300k 超大规模历史库性能与一致性回归驱动脚本，复用 `.github/scripts/firebase-history.py`
的校验规则，在本地专用模拟器上运行插桩基准测试并收集 `NuwaScale` 结构化指标日志。
调用链与依赖：由开发者本地压测或自动化脚本调用，动态加载 `.github/scripts/firebase-history.py`，通过 `adb` 驱动
`com.rankchord.nuwa.scalelab.test` Instrumentation。
核心约束：使用唯一 UUID 起止哨兵隔离当次 logcat 流（禁止 `logcat -c` 清空其他应用日志）；目标输出路径仅在全部指标校验通过时原子创建，失败时仅将脱敏计数写入 `.failed.json`。
"""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import threading
import time
import uuid

LAB = "com.rankchord.nuwa.scalelab"
INSTRUMENT = LAB + ".test/androidx.test.runner.AndroidJUnitRunner"
CHECKS = runpy.run_path(str(Path(__file__).resolve().parents[2] / ".github/scripts/firebase-history.py"))


def arguments():
    """解析并严格校验命令行参数（专用模拟器命名、样本数区间、studio/seed 组合前置条件与新输出文件路径）。"""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True)
    parser.add_argument("--avd", required=True, help="Exact name of a dedicated Nuwa test emulator")
    parser.add_argument("--shape", required=True, choices=["pairs", "archive"])
    parser.add_argument("--seed", action="store_true", help="Recreate only the two synthetic scalelab databases")
    parser.add_argument("--studio", action="store_true", help="Add 270000 synthetic links on a fresh pairs install")
    parser.add_argument("--timeline", action="store_true", help="Traverse 2,000 rounds and verify a live reply jump")
    parser.add_argument("--scroll", action="store_true", help="Require drag frames and navigation from the bottom")
    parser.add_argument("--samples", type=int, default=24)
    parser.add_argument("--max-ram-mib", type=int, help="Fail if the emulator silently inflated RAM")
    parser.add_argument("--max-cores", type=int)
    parser.add_argument("--result", type=Path, required=True, help="A new JSON file for the verified counters")
    args = parser.parse_args()
    if not re.fullmatch(r"emulator-[0-9]{4,5}", args.serial) or not re.fullmatch(r"Nuwa[\w.-]+", args.avd):
        parser.error("A dedicated Nuwa AVD and emulator serial are required")
    if args.studio and (not args.seed or args.shape != "pairs"):
        parser.error("--studio requires --seed --shape pairs and an empty studio database")
    if (args.result.exists() or args.result.with_name(args.result.name + ".failed.json").exists()
            or not 3 <= args.samples <= 100):
        parser.error("Use a new output file and 3 to 100 samples")
    return args


def check_device(args, call):
    """核验目标模拟器 AVD 名称、开机完成状态、插桩包安装状态及实际内存/CPU 核数上限，返回设备 SDK 版本字符串。"""
    if call("emu", "avd", "name").splitlines()[0].strip() != args.avd:
        raise RuntimeError("Unexpected emulator")
    if call("shell", "getprop", "sys.boot_completed") != "1":
        raise RuntimeError("Wait for the emulator to boot")
    if f"instrumentation:{INSTRUMENT} (target={LAB})" not in call("shell", "pm", "list", "instrumentation").splitlines():
        raise RuntimeError("Install the isolated benchmark and benchmarkAndroidTest APKs first")
    ram = int(re.search(r"MemTotal:\s+(\d+)", call("shell", "cat", "/proc/meminfo"))[1]) // 1024
    cores = len(re.findall(r"(?m)^processor\s*:", call("shell", "cat", "/proc/cpuinfo")))
    if not cores:
        raise RuntimeError("Could not verify CPU count")
    print(f"Confirmed {args.avd}: {ram} MiB, {cores} CPU(s)", flush=True)
    if (args.max_ram_mib and ram > args.max_ram_mib) or (args.max_cores and cores > args.max_cores):
        raise RuntimeError("Actual emulator configuration exceeds requested limits")
    return call("shell", "getprop", "ro.build.version.sdk")


@contextmanager
def collect(adb, call):
    """启动后台线程按唯一 UUID 边界实时捕获 `NuwaScale` 标签下的 `NW_SCALE` 阶段度量记录。"""
    # Do not clear other applications' logs. A unique bracket also prevents using
    # an earlier run's successful values if this instrumentation fails halfway.
    tag = "NuwaScale"
    start = "begin-" + uuid.uuid4().hex
    end = "end-" + uuid.uuid4().hex
    with subprocess.Popen([*adb, "logcat", "-v", "raw", "-T", "1", tag + ":I", "*:S"],
                          stdout=subprocess.PIPE, encoding="utf-8", errors="replace") as log:
        started, finished = threading.Event(), threading.Event()
        records = []

        def capture():
            for line in log.stdout:
                line = line.strip()
                if line == start:
                    started.set()
                elif line == end:
                    finished.set()
                    return
                elif started.is_set() and line.startswith("NW_SCALE stage="):
                    records.extend(CHECKS["extract_markers"](line))
                    if records and records[-1].get("stage") in ("seeded", "cold", "catalogSweep", "uiJump"):
                        print(line, flush=True)

        thread = threading.Thread(target=capture, daemon=True)
        thread.start()
        try:
            call("shell", "log", "-t", tag, start)
            if not started.wait(10):
                raise RuntimeError("Failed to establish a fresh measurement stream")
            yield records
            call("shell", "log", "-t", tag, end)
            if not finished.wait(10):
                raise RuntimeError("Incomplete measurement stream")
        finally:
            log.terminate()
            thread.join(5)


def main():
    """编排设备核验、Instrumentation 压测执行、`firebase-history.py` 指标断言以及成功/失败结果 JSON 原子落盘。"""
    args = arguments()
    adb = [args.adb, "-s", args.serial]

    def call(*parts, timeout=45):
        return subprocess.check_output([*adb, *parts], timeout=timeout, encoding="utf-8", errors="replace").strip()

    api = check_device(args, call)
    phase = "all" if args.seed else "profile"
    params = dict(sessions=300000, samples=args.samples, shape=args.shape, phase=phase,
                  runUi="true", uiRepeats=3, verifyAtomic="true", checkCoverage="true", verifyStudio=str(args.studio).lower(),
                  verifyTimeline=str(args.timeline).lower(), timelineRounds=2000,
                  uiScroll=str(args.scroll).lower(), uiBottomPage=str(args.scroll).lower())
    flags = [value for name, data in params.items() for value in ("-e", name, str(data))]
    begin = time.monotonic()
    records = []
    args.result.parent.mkdir(parents=True, exist_ok=True)

    def save(path, status, **details):
        output = dict(api=api, shape=args.shape, seconds=round(time.monotonic() - begin, 3), phase=phase,
                      status=status, samples=args.samples, studio=args.studio, scroll=args.scroll, timeline=args.timeline,
                      results=records, **details)
        with path.open("x", encoding="utf-8") as f:
            json.dump(output, f, indent=2)
            f.write("\n")

    step = "instrumentation"
    try:
        with collect(adb, call) as records:
            text = call("shell", "am", "instrument", "-w", "-r", *flags, "-e", "class", CHECKS["TEST"],
                        INSTRUMENT, timeout=3600)
        if (not re.search(r"(?m)^OK \(1 test\)\s*$", text) or "INSTRUMENTATION_STATUS_CODE: 0" not in text
                or f"INSTRUMENTATION_STATUS: test={CHECKS['CASE']}" not in text
                or "INSTRUMENTATION_CODE: -1" not in text
                or re.search(r"INSTRUMENTATION_STATUS_CODE: -|FAILURES!!!|Process crashed|INSTRUMENTATION_FAILED", text)):
            cause = re.search(r"(?m)^INSTRUMENTATION_(?:STATUS: stack|RESULT: shortMsg)=(.*)$", text)
            raise RuntimeError("Instrumentation did not pass. " + (cause[1][:200] if cause else "Check the emulator."))
        step = "validation"
        os.environ.update(STUDIO=str(args.studio).lower(), DEVICE_API=api, SHAPE=args.shape,
                          PROFILE="true", SCROLL=str(args.scroll).lower(), ROUND_TRIP="false", RECOVERY="false",
                          LAB_TIMELINE=str(args.timeline).lower(),
                          LAB_MODE="android-scroll" if args.scroll else "android-profile")
        CHECKS["validate"](records, [True], reuse_fixture=not args.seed, samples=args.samples)
    except (Exception, KeyboardInterrupt) as error:
        # Keep the requested file reserved for verified results only. Never copy an
        # exception message, device path, raw logcat or a stack trace into the counters.
        failed = args.result.with_name(args.result.name + ".failed.json")
        save(failed, "failed", failedStep=step, errorType=type(error).__name__)
        print(f"Incomplete profile, partial counters only in {failed.name}", flush=True)
        raise
    save(args.result, "passed")
    print(f"Verified {args.shape}, {args.samples} distributed hits, 300000 unique catalog rows and 3 UI passes.")


if __name__ == "__main__":
    main()
