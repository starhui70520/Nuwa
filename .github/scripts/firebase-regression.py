"""Android Firebase Test Lab 真机离线数据层事务回归校验脚本。

模块职责：
- 扫描 `android-native` 源码树中 `com.rankchord.nuwa.nativeapp.data` 包下的全部 `@Test` 方法作为真值集合。
- 从 Test Lab 云端存储桶拉取单台物理设备的 `test_result*.xml`，验证所有预期数据层事务用例 100% 运行且通过，无任何跳过、重复或套件级错误。

调用链与依赖：
- 上游：`.github/workflows/firebase-test-lab.yml` 的 `android-regression` 模式调用；`emulator-regression.py` 复用 `expected_tests()`。
- 下游：复用 `firebase-history.py` 的 `storage` 与 `browser_location`，输出汇总文件 `scale-metrics/transactions.json`。

核心隐私约束：用例失败时仅打印脱敏异常类型名与前 4 个 `*.kt:<line>` 栈帧，绝不打印设备路径或测试负载原文。
"""
from collections import Counter
from pathlib import Path
import json
import os
import re
import runpy
import sys
import time
import xml.etree.ElementTree as ET

PACKAGE = "com.rankchord.nuwa.nativeapp.data"
ROOT = Path(__file__).resolve().parents[2]


def strip_kotlin_comments(source):
    """剥离 Kotlin 源码中的 KDoc/嵌套块注释 (`/* ... */`)、单行注释 (`// ...`) 与字符串/字符字面量，防止注释内的 `@Test` 干扰注解计数。"""
    out = []
    i = 0
    n = len(source)
    while i < n:
        if source.startswith('"""', i):
            out.append('""')
            i += 3
            end = source.find('"""', i)
            if end < 0:
                break
            i = end + 3
            continue
        ch = source[i]
        if ch in ('"', "'"):
            quote = ch
            out.append(quote + quote)
            i += 1
            while i < n and source[i] != quote:
                if source[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                i += 1
            i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            i += 2
            while i < n and source[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if source[i] == "\n":
                        out.append("\n")
                    i += 1
            out.append(" ")
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def discover_test_methods(source, label):
    """在剥离注释与字符串字面量后的 Kotlin 源码上发现全部 `@Test` 方法名，若存在未识别的 `@Test` 形态则抛错拦截。"""
    clean = strip_kotlin_comments(source)
    methods = re.findall(
        r"@Test\b(?:\s*\([^)]*\))?(?:\s+@[A-Za-z_]\w*(?:\([^)]*\))?)*\s+fun\s+(\w+)\s*\(",
        clean,
    )
    if not methods or len(methods) != len(re.findall(r"@Test\b", clean)):
        raise ValueError(f"Review Android test discovery for {label}")
    return methods


def expected_tests():
    """静态扫描 `.data` 包下所有 `*Test.kt` 源文件，返回精确的 `(完整类名, 测试方法名)` 预期集合。"""
    src = ROOT / "android-native/app/src/androidTest/java" / PACKAGE.replace(".", "/")
    cases = set()
    for path in sorted(src.glob("*Test.kt")):
        source = path.read_text(encoding="utf-8")
        methods = discover_test_methods(source, path.name)
        cases.update((f"{PACKAGE}.{path.stem}", name) for name in methods)
    if not cases:
        raise ValueError("No Android instrumentation cases found")
    return cases


def validate(xml, expected):
    """校验 JUnit XML 中实际通过用例多重集与 `expected` 完全相等，并返回按测试短类名聚合的通过计数。"""
    root = ET.fromstring(xml)
    seen, failed = Counter(), []
    for node in root.iter("testcase"):
        identity = (node.get("classname", ""), node.get("name", ""))
        seen[identity] += 1
        if (any(node.find(tag) is not None for tag in ("skipped", "error", "failure"))
                or node.get("status", "").lower() not in ("", "run", "passed", "success", "completed")
                or node.get("result", "").lower() not in ("", "passed", "success", "completed")):
            failed.append(identity)
            if identity in expected:
                # Never print raw failure details, device storage paths or test payloads.
                report = next((node.find(tag) for tag in ("failure", "error", "skipped")
                               if node.find(tag) is not None), None)
                if report is not None:
                    details = (report.get("message", "") + "\n" + (report.text or ""))[:10000]
                    frames = re.findall(r"\b([A-Za-z0-9_]+\.kt):(\d+)\)", details)
                    labels = re.findall(r"\b([A-Za-z0-9_]+(?:Exception|Error))\b", details)
                    print(f"Case {identity[1]}, failure types {labels[:3]}, frames {frames[:4]}")
    if failed or seen != Counter(expected):
        names = sorted((set(failed) | (expected - set(seen))) & expected)
        raise ValueError(f"Expected {len(expected)}, received {sum(seen.values())}, "
                         f"missing or failed {len(names)}: {names[:10]}")
    for tag in ("testsuite", "testsuites"):
        for node in root.iter(tag):
            if any(int(node.get(k, "0")) for k in ("failures", "errors", "skipped", "disabled")):
                raise ValueError("Android suite reported errors or skipped cases")
    return dict(Counter(name.rsplit(".", 1)[-1] for name, _ in seen))


def main(path):
    """根据 Test Lab 日志路径定位 GCS 结果目录，轮询读取唯一 XML 报告并写出 `scale-metrics/transactions.json`。"""
    library = runpy.run_path(str(Path(__file__).with_name("firebase-history.py")))
    storage = library["storage"]
    location = library["browser_location"](Path(path).read_text(errors="replace"))
    if not location.endswith("/" + os.environ["RESULT_DIR"].strip("/")):
        raise ValueError("Different execution directory")
    expected = expected_tests()
    prefix = "gs://" + location + "/"
    for attempt in range(4):
        if attempt:
            time.sleep(5 * attempt)
        files = [obj for obj in storage("ls", prefix + "**").splitlines()
                 if obj.startswith(prefix) and re.fullmatch(r"test_result(?:_\d+)?\.xml", obj.rsplit("/", 1)[-1])]
        if not files:
            continue
        if len({obj.rsplit("/", 1)[0] for obj in files}) != 1:
            raise ValueError("Found multiple device executions")
        xmls = {storage("cat", obj) for obj in files}
        if len(xmls) != 1:
            raise ValueError("Conflicting XML reports")
        summary = dict(device=os.environ["DEVICE_ID"], api=os.environ["DEVICE_API"],
                       passed=len(expected), classes=validate(xmls.pop(), expected))
        out = Path("scale-metrics")
        out.mkdir(exist_ok=True)
        (out / "transactions.json").write_text(json.dumps(summary, indent=2))
        print(json.dumps(summary))
        return
    raise RuntimeError("Missing Test Lab results")


if __name__ == "__main__":
    main(sys.argv[1])
