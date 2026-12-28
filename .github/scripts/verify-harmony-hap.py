"""HarmonyOS Release HAP 安装包容器完整性与内嵌清单校验脚本。

- 邀测包中的 HAP 与独立 HAP 共用版本、权限与构建模式校验，拒绝直接申请相机权限。
- 直接打开 `.hap` ZIP 容器执行 CRC 完整性校验 (`testzip()`) 并解析唯一内嵌的 `module.json`。
- 强制核验模块名 (`entry`)、包名 (`com.rankchord.nuwa`)、Release 构建模式、`debug == False` 以及与预期严格一致的 `versionName` 和整数型 `versionCode`。

调用链与依赖：
- 上游：`build-harmony-hap.sh`（构建后预检）与 `sign-harmony-hap.sh`（签名前后双重校验）；`test_release_workflows.py` 单元测试调用。
- 下游：依赖 Python 标准库 `zipfile` 与 `json`，校验失败时向 CI 输出统一 `::error::` 标记并以非零状态退出。

核心约束：`versionCode` 必须使用 `type(...) is int` 严格校验，拒绝布尔值或字符串伪造。
"""

import io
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
    if not isinstance(metadata, dict) or not isinstance(metadata.get("module"), dict):
        raise ValueError("Invalid module metadata")
    permissions = metadata["module"].get("requestPermissions", [])
    if not isinstance(permissions, list) or any(
        not isinstance(item, dict) or not isinstance(item.get("name"), str) for item in permissions
    ):
        raise ValueError("Invalid permission list")
    if any(item["name"] == "ohos.permission.CAMERA" for item in permissions):
        raise ValueError("Use the system camera picker without requesting CAMERA")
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


def verify_invite_app(path, version, code):
    """Check the actual embedded entry module before signing and submitting the invite package."""
    with zipfile.ZipFile(path) as pack:
        entries = [name for name in pack.namelist() if name.endswith(".hap")]
        if len(entries) != 1 or pack.testzip() is not None:
            raise ValueError("Expected a single Nuwa entry HAP in the invite package")
        verify_hap(io.BytesIO(pack.read(entries[0])), version, code)


if __name__ == "__main__":
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "--app":
            verify_invite_app(sys.argv[2], os.environ["VER"], os.environ["VER_CODE"])
        elif len(sys.argv) == 2:
            verify_hap(sys.argv[1], os.environ["VER"], os.environ["VER_CODE"])
        else:
            raise ValueError("Unexpected arguments")
    except (OSError, KeyError, IndexError, TypeError, ValueError, zipfile.BadZipFile):
        sys.exit("::error::Check HAP integrity, version, release mode and system camera permissions.")
