"""Probe the isolated 300k pairs lab APK from outside its process. No test instrumentation attached.

模块职责：进程外 300k 会话规模压测黑盒探针脚本，通过 adb + uiautomator 从外部冷启动独立实验室包
（`com.rankchord.nuwa.scalelab`），模拟打开抽屉、检索会话、校验问答渲染并采集冷启动耗时与 `gfxinfo` 帧率分位指标。
调用链与依赖：由本地性能回归与 CI 规模验证流水线调用，仅依赖标准库与宿主机 `adb` 工具。
核心约束：严格限定仅在专用 `Nuwa*` 模拟器与 `emulator-*` 序列号上运行；每次 `uiautomator dump` 使用独立临时文件防止读取陈旧画面，且全程校验测试进程 PID 未发生重启。
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import time
import xml.etree.ElementTree as ET

APP = "com.rankchord.nuwa.scalelab"
ACTIVITY = APP + "/com.rankchord.nuwa.nativeapp.MainActivity"


def frame_summary(dump):
    """Only emit aggregate counters from this launch. Older renderers can omit them."""
    allowed = {
        "frames": r"Total frames rendered:\s*(\d+)",
        "janky": r"Janky frames:\s*(\d+)",
        "p50Ms": r"50th percentile:\s*(\d+)ms",
        "p95Ms": r"95th percentile:\s*(\d+)ms",
        "p99Ms": r"99th percentile:\s*(\d+)ms",
        "slowUiThread": r"Number Slow UI thread:\s*(\d+)",
    }
    counts = {}
    for key, pattern in allowed.items():
        match = re.search(r"(?m)^[ \t]*" + pattern, dump)
        if match:
            counts[key] = int(match[1])
    return counts if counts.get("frames", 0) > 0 else {}


class ExternalHistoryProbe:
    """封装针对专用 Nuwa 模拟器的 adb shell、UIAutomator 节点轮询点击与单轮冷启动渲染探针。"""

    def __init__(self, args):
        if not re.fullmatch("emulator-[0-9]{4,5}", args.serial) or not args.avd.startswith("Nuwa"):
            raise ValueError("Only a dedicated Nuwa test emulator is supported")
        self.adb = [args.adb, "-s", args.serial]
        self.avd = args.avd
        self.check_device()
        if "package:" + APP not in self.shell("pm list packages " + APP).splitlines():
            raise RuntimeError("Missing isolated lab package")

    def call(self, *args):
        return subprocess.check_output(
            self.adb + list(args), encoding="utf-8", errors="replace", timeout=55
        ).strip()

    def shell(self, command):
        return self.call("shell", command)

    def check_device(self):
        if self.call("emu", "avd", "name").splitlines()[0].strip() != self.avd:
            raise RuntimeError("Unexpected emulator")

    def foreground(self):
        self.check_device()
        focus = self.shell("dumpsys window | grep mCurrentFocus || true")
        if ACTIVITY not in focus or "Not Responding" in focus:
            raise RuntimeError("Lab activity is not in the foreground")

    def find(self, condition):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            self.foreground()
            text = self.shell(
                # A failed dump can exit with status 0. Never read a previous screen.
                "path=$(mktemp /data/local/tmp/nuwa-probe.XXXXXX) || exit 1; "
                "trap 'rm -f \"$path\"' EXIT; "
                'uiautomator dump "$path" >/dev/null && cat "$path"'
            )
            if not text:
                self.empty_dumps += 1
                time.sleep(0.3)
                continue
            for node in ET.fromstring(text).iter("node"):
                a = node.attrib
                if a["package"] == APP and a["enabled"] == "true" and condition(a):
                    return a
            time.sleep(0.3)
        raise RuntimeError("Target was not visible")

    def tap(self, a):
        area = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", a.get("bounds", ""))
        if not area or a.get("package") != APP:
            raise RuntimeError("Invalid target")
        x, y, r, b = map(int, area.groups())
        if x >= r or y >= b:
            raise RuntimeError("Invalid target")
        self.foreground()
        self.shell(f"input tap {(x + r) // 2} {(y + b) // 2}")

    def probe(self, number):
        """执行单轮冷启动（`am start -W -S`）、侧边栏检索跳转目标卷号、正文校验与渲染帧统计采集。"""
        self.empty_dumps = 0
        self.step = "device"
        self.check_device()
        self.step = "launch"
        started = self.shell(f"am start -W -S -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n {ACTIVITY}")
        if "Status: ok" not in started:
            raise RuntimeError("Cold start failed")
        total_time = re.search(r"TotalTime: (\d+)", started)
        if total_time is None:
            raise RuntimeError("Launch timing unavailable")
        elapsed = int(total_time[1])
        launch_pid = self.shell(f"pidof {APP}")
        if not launch_pid.isdecimal():
            raise RuntimeError("No unique lab process")
        self.step = "drawer"
        time.sleep(0.8)
        self.tap(self.find(lambda a: a["content-desc"] in {"打开边栏", "Open sidebar", "Open drawer"}))
        self.step = "catalog"
        time.sleep(0.5)
        self.find(lambda a: "目录 第" in a["text"])
        self.step = "query"
        field = self.find(lambda a: a["class"] == "android.widget.EditText")
        self.tap(field)
        self.foreground()
        self.shell(f"input text {number}")
        time.sleep(0.6)
        self.step = "title"
        self.tap(self.find(lambda a: a["text"] == f"目录 第{number} 卷"))
        time.sleep(0.6)
        self.step = "question"
        self.find(lambda a: "继续第1 章" in a["text"])
        self.step = "answer"
        self.find(lambda a: f"记录{number}" in a["text"] and "青石街道" in a["text"])
        self.foreground()
        self.step = "process"
        if self.shell(f"pidof {APP}") != launch_pid:
            raise RuntimeError("Lab process restarted during verification")
        # Each -S launch starts a new process and a new gfxinfo interval.
        self.step = "frames"
        return {"launchMs": elapsed, "gfx": frame_summary(self.shell(f"dumpsys gfxinfo {APP}"))}


def main():
    """解析命令行参数，按递减会话编号循环执行黑盒探测并将逐轮 JSON 结果落盘，任一轮失败则非零退出。"""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True)
    parser.add_argument("--avd", required=True)
    parser.add_argument("--first-session", type=int, default=149999, help="First synthetic ID, then descend by one")
    parser.add_argument("--repeats", type=int, default=5)
    parser.add_argument("--result", type=Path, required=True)
    args = parser.parse_args()
    if not (1 <= args.repeats <= 100) or args.result.exists():
        parser.error("Supply 1-100 repetitions and a new output path")
    if not args.repeats <= args.first_session <= 300000:
        parser.error("All requested IDs must be in the 300k synthetic pairs fixture")
    probe = ExternalHistoryProbe(args)
    results = []
    for n in range(args.repeats):
        number = args.first_session - n
        try:
            result = {"session": number, **probe.probe(number), "passed": True}
        except (RuntimeError, ET.ParseError, subprocess.SubprocessError) as error:
            result = {"session": number, "passed": False, "reason": type(error).__name__, "step": probe.step}
        result["emptyDumps"] = probe.empty_dumps
        print(json.dumps(result), flush=True)
        results.append(result)
        args.result.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    if not all(r["passed"] for r in results):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
