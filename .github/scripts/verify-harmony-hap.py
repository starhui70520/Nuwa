"""HarmonyOS Release HAP 安装包容器完整性与内嵌清单校验脚本。

模块职责：
- 直接打开 `.hap` ZIP 容器执行 CRC 完整性校验 (`testzip()`) 并解析唯一内嵌的 `module.json`。
- 强制核验模块名 (`entry`)、包名 (`com.rankchord.nuwa`)、Release 构建模式、`debug == False` 以及与预期严格一致的 `versionName` 和整数型 `versionCode`。

调用链与依赖：
- 上游：`build-harmony-hap.sh`（构建后预检）与 `sign-harmony-hap.sh`（签名前后双重校验）；`test_release_workflows.py` 单元测试调用。
- 下游：依赖 Python 标准库 `zipfile` 与 `json`，校验失败时向 CI 输出统一 `::error::` 标记并以非零状态退出。

核心约束：`versionCode` 必须使用 `type(...) is int` 严格校验，拒绝布尔值或字符串伪造。
"""

import json
import os
import sys
import zipfile


def verify_hap(path, version, code):
    """校验给定路径的 HAP 归档未损坏且内嵌 `module.json` 严格匹配目标正式发布版本与非调试模式。"""
    with zipfile.ZipFile(path) as archive:
        if archive.namelist().count("module.json") != 1 or archive.testzip() is not None:
            raise ValueError("Invalid HAP archive")
        metadata = json.loads(archive.read("module.json"))
    app = metadata["app"]
    if (
        metadata["module"]["name"] != "entry"
        or app["bundleName"] != "com.rankchord.nuwa"
        or app["buildMode"] != "release"
        or app.get("debug", False) is not False
        or app["versionName"] != version
        or type(app["versionCode"]) is not int
        or str(app["versionCode"]) != code
    ):
        raise ValueError("Unexpected release manifest")


if __name__ == "__main__":
    try:
        verify_hap(sys.argv[1], os.environ["VER"], os.environ["VER_CODE"])
    except (OSError, KeyError, IndexError, TypeError, ValueError, zipfile.BadZipFile):
        sys.exit("::error::HAP is corrupt or does not match the expected release version and mode.")
