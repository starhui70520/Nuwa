"""iOS App Store 归档构建、临时钥匙串隔离签名与双层重验脚本。

模块职责：
- 从环境变量一次性提取并销毁 (`os.environ.pop`) Base64 编码的发布证书 (`.p12`)、主应用与 Share Extension 描述文件 (`.mobileprovision`) 及证书密码。
- 创建随机口令保护的临时独立 Keychain 与临时 Provisioning Profiles，调用 `xcodebuild archive` 与 `-exportArchive` 生成 App Store Connect 分发 IPA。
- 解包导出的 IPA，执行 `codesign --verify --deep --strict` 严格签名校验并核对 `Info.plist` 中的 Bundle ID、版本号与构建号。

调用链与依赖：
- 上游：`.github/workflows/ios-ipa.yml` 的 `testflight` 任务归档步骤调用。
- 下游：输出已验证 IPA 至 `$RUNNER_TEMP/Nuwa-v<APP_VERSION>-appstore.ipa`，并将解析出的 `bundle_id` 写入 `GITHUB_OUTPUT`。

核心安全约束：
- 全程 `os.umask(0o077)`，底层命令标准输出与标准错误重定向至 `DEVNULL`，任何异常均统一收敛为固定错误提示，杜绝签名材料或工具输出泄露至 CI 日志。
- 使用 `ExitStack` + `SIGTERM` 信号捕获确保即使任务被中途取消也必定还原用户钥匙串列表、删除临时钥匙串与描述文件。
"""

import base64
import contextlib
import os
from pathlib import Path
import plistlib
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile


def run(*args, capture=False):
    """在 `ios/` 工作目录下静默执行外部命令；仅在 `capture=True` 时捕获二进制标准输出供内存解析。"""
    return subprocess.run(
        args,
        check=True,
        cwd="ios",
        stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).stdout


def decode_secret(name):
    """从进程环境变量弹出并严格解码非空 Base64 密钥字节流，防止子进程继承敏感环境变量。"""
    encoded = os.environ.pop(name)
    decoded = base64.b64decode("".join(encoded.split()), validate=True)
    if not decoded:
        raise ValueError("Missing signing data")
    return decoded


def install_profile(stack, profile):
    """用 `security cms -D` 解析并校验 `.mobileprovision` 的 UUID、Team ID 与 App ID 格式，安装至用户目录并注册退出清理回调。"""
    info = plistlib.loads(run("security", "cms", "-D", "-i", profile, capture=True))
    uuid = info["UUID"]
    team = info["TeamIdentifier"][0]
    prefix = team + "."
    app = info["Entitlements"]["application-identifier"]
    if (
        not re.fullmatch(r"[A-Fa-f0-9-]{36}", uuid)
        or not re.fullmatch(r"[A-Z0-9]+", team)
        or not app.startswith(prefix)
        or not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", app[len(prefix):])
        or not info["Name"]
    ):
        raise ValueError("Invalid profile")
    directory = Path.home() / "Library/MobileDevice/Provisioning Profiles"
    directory.mkdir(parents=True, exist_ok=True)
    dest = directory / (uuid + ".mobileprovision")
    if dest.exists():
        if dest.read_bytes() != profile.read_bytes():
            raise ValueError("Existing provisioning profile differs")
    else:
        with dest.open("xb") as out:
            stack.callback(dest.unlink, missing_ok=True)
            out.write(profile.read_bytes())
    return team, app[len(prefix):], info["Name"]


def install_keychain(stack, directory, certificate, password):
    """创建独立临时 Keychain 导入 `.p12` 发布证书并配置 `codesign` 分区访问列表，退出时自动恢复原钥匙串搜索链并销毁临时钥匙串。"""
    previous = shlex.split(run("security", "list-keychains", "-d", "user", capture=True).decode())
    keychain = directory / "distribution.keychain-db"
    passphrase = secrets.token_hex(32)
    run("security", "create-keychain", "-p", passphrase, keychain)
    stack.callback(run, "security", "delete-keychain", keychain)
    run("security", "set-keychain-settings", "-lut", "3600", keychain)
    run("security", "unlock-keychain", "-p", passphrase, keychain)
    run("security", "import", certificate, "-P", password, "-T", "/usr/bin/codesign",
        "-t", "cert", "-f", "pkcs12", "-k", keychain)
    run("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:",
        "-k", passphrase, keychain)
    if previous:
        stack.callback(run, "security", "list-keychains", "-d", "user", "-s", *previous)
    run("security", "list-keychains", "-d", "user", "-s", keychain, *previous)


def main():
    """串联密钥解码、描述文件与钥匙串装载、Xcode 归档导出、`codesign` 深度验签及 `Info.plist` 元数据核对。"""
    os.umask(0o077)
    version = os.environ["APP_VERSION"]
    build = os.environ["BUILD_NUMBER"]
    temp = Path(os.environ["RUNNER_TEMP"]).resolve()
    with tempfile.TemporaryDirectory(dir=temp, prefix="nuwa-archive-") as directory, contextlib.ExitStack() as stack:
        private = Path(directory)
        certificate = private / "distribution.p12"
        app_profile = private / "app.mobileprovision"
        share_profile = private / "share.mobileprovision"
        certificate.write_bytes(decode_secret("IOS_DIST_CERT_P12_BASE64"))
        app_profile.write_bytes(decode_secret("IOS_APPSTORE_PROFILE_BASE64"))
        share_profile.write_bytes(decode_secret("IOS_SHARE_EXTENSION_PROFILE_BASE64"))
        password = os.environ.pop("IOS_DIST_CERT_PASSWORD")
        if not password.strip():
            raise ValueError("Missing distribution password")

        team, bundle, profile = install_profile(stack, app_profile)
        share_team, share_bundle, share_name = install_profile(stack, share_profile)
        if share_team != team or not share_bundle.startswith(bundle + "."):
            raise ValueError("Inconsistent profiles")
        install_keychain(stack, private, certificate, password)

        archive = private / "Nuwa.xcarchive"
        export = private / "export"
        options = private / "ExportOptions.plist"
        options.write_bytes(plistlib.dumps({
            "method": "app-store-connect",
            "signingStyle": "manual",
            "teamID": team,
            "provisioningProfiles": {bundle: profile, share_bundle: share_name},
            "manageAppVersionAndBuildNumber": False,
            "uploadSymbols": True,
        }))
        run("xcodebuild", "-project", "Nuwa.xcodeproj", "-scheme", "Nuwa",
            "-configuration", "Release", "-sdk", "iphoneos", "-archivePath", archive,
            "-derivedDataPath", private / "derived", "MARKETING_VERSION=" + version,
            "CURRENT_PROJECT_VERSION=" + build, "CODE_SIGN_STYLE=Manual",
            "DEVELOPMENT_TEAM=" + team, "CODE_SIGN_IDENTITY=Apple Distribution",
            "NUWA_APP_BUNDLE_ID=" + bundle, "NUWA_APP_PROFILE=" + profile,
            "NUWA_SHARE_BUNDLE_ID=" + share_bundle, "NUWA_SHARE_PROFILE=" + share_name, "archive")
        run("xcodebuild", "-exportArchive", "-archivePath", archive,
            "-exportOptionsPlist", options, "-exportPath", export)

        ipa, = export.glob("*.ipa")
        run("ditto", "-x", "-k", ipa, private / "verify")
        application = private / "verify/Payload/Nuwa.app"
        run("codesign", "--verify", "--deep", "--strict", application)
        manifest = plistlib.loads((application / "Info.plist").read_bytes())
        if (manifest["CFBundleIdentifier"] != bundle or
                manifest["CFBundleShortVersionString"] != version or
                manifest["CFBundleVersion"] != build):
            raise ValueError("Exported app differs from requested build")
        shutil.move(ipa, temp / ("Nuwa-v" + version + "-appstore.ipa"))
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            output.write("bundle_id=" + bundle + "\n")


def interrupt(*_):
    """将 `SIGTERM` 转换为 `InterruptedError`，确保 `with` 上下文管理器与 `ExitStack` 正常执行安全清理。"""
    raise InterruptedError()


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt)
    try:
        main()
    except (Exception, KeyboardInterrupt):
        sys.exit("::error::iOS archive, signing, verification or cleanup failed. Check release configuration.")
