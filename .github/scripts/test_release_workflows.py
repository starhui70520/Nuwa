"""跨平台发布工作流与签名发布脚本离线安全契约测试套件。

模块职责：
- 静态解析 `.github/workflows/*.yml` 与 `.github/scripts/*`，无需执行真实构建、签名或联网即可校验发布流水线核心安全不变量：
  1. 版本号必须先经 `resolve-release-version.mjs` 校验，严禁在 `run:` 脚本中直接拼接 `${{ steps.version.outputs.* }}` 以防命令注入。
  2. 所有内联 Bash 步骤与 `.sh` 脚本通过 `bash -n` 语法检查，`sign-ios-archive.py` 通过 `ast.parse` 检查。
  3. 构建任务（`build-apk` / `build-hap` / `build-ipa`）仅持 `contents: read` 权限且零 `secrets.` 引用，彻底隔离编译与签名发布。
  4. 验证 Android/HarmonyOS/iOS 拒绝回退 Debug 签名、配置缺失快速失败、临时文件恢复与 Pages 部署目录约束。

调用链与依赖：
- 上游：CI 工作流校验任务或本地 `python .github/scripts/test_release_workflows.py`（依赖 PyYAML、Node.js 24 与 Bash）。
- 下游：只读审计 `.github/workflows/*.yml`、`.github/scripts/*`、`scripts/ci/ios-simulator-tests.sh` 及 `android-native/app/build.gradle.kts`。

核心约束：调用子 Shell 时仅转发最小安全环境变量 (`PATH`/`SystemRoot`/`TEMP`/`TMP`)，绝不透传宿主机签名或发布密钥。
"""

import ast
import fnmatch
import importlib.util
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

import yaml


ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / ".github/scripts"
WORKFLOWS = ROOT / ".github/workflows"
BASH = "C:/Program Files/Git/bin/bash.exe" if os.name == "nt" else "bash"


def read(path):
    return path.read_text(encoding="utf-8")


def workflow(name):
    """使用 `yaml.BaseLoader`（避免将 `on:` 误解析为布尔 `True`）读取指定 GitHub Actions 工作流定义。"""
    return yaml.load(read(WORKFLOWS / (name + ".yml")), Loader=yaml.BaseLoader)


def all_steps(name):
    for job in workflow(name)["jobs"].values():
        yield from job["steps"]


def shell(source, *, args=(), cwd=ROOT, env=None):
    """在清洗后的最小环境变量沙箱中调用无配置文件的 Bash 执行语法检查或惰性片段验证。"""
    # Intentionally do not forward the runner's signing or upload environment.
    safe = {name: os.environ[name] for name in ("PATH", "SystemRoot", "TEMP", "TMP") if name in os.environ}
    return subprocess.run(
        [BASH, "--noprofile", "--norc", *args, "-s"],
        input=source,
        capture_output=True,
        cwd=cwd,
        env={**safe, **(env or {})},
        encoding="utf-8",
    )


def require_step(job, step_id):
    return next(step for step in job["steps"] if step.get("id") == step_id)


class ReleaseWorkflows(unittest.TestCase):
    """Android / HarmonyOS / iOS / Pages 发布流水线结构与安全门禁单元测试。"""
    def test_version_resolver_is_used_before_passing_values_as_data(self):
        for name in ["android-apk", "harmony-hap", "ios-ipa", "firebase-test-lab"]:
            with self.subTest(workflow=name):
                steps = list(all_steps(name))
                self.assertTrue(any(step.get("id") == "version" and
                                    "node .github/scripts/resolve-release-version.mjs" in step["run"] for step in steps))
                for step in steps:
                    self.assertNotRegex(step.get("run", ""), r"\$\{\{[^}]*version\.outputs\.")
        huawei = read(WORKFLOWS / "huawei-test-upload.yml")
        self.assertLess(huawei.index("parseVersion(appConfig.app.versionName)"), huawei.index("RESOLVED_VERSION_NAME="))

    def test_script_syntax_without_executing_workflows(self):
        for name in ["android-apk", "firebase-test-lab", "harmony-hap", "harmony-perf-test", "huawei-test-upload", "ios-ipa", "pages"]:
            for step in all_steps(name):
                if "run" in step and step.get("shell", "bash") == "bash":
                    with self.subTest(workflow=name, step=step.get("name")):
                        self.assertEqual(shell(step["run"], args=("-n",)).returncode, 0)
        for filename in ["build-harmony-hap.sh", "sign-harmony-hap.sh", "sign-android-apk.sh",
                         "publish-android-portal.sh", "prepare-ios-project.sh", "upload-ios-testflight.sh"]:
            with self.subTest(script=filename):
                self.assertEqual(shell(read(SCRIPTS / filename), args=("-n",)).returncode, 0)
        ast.parse(read(SCRIPTS / "sign-ios-archive.py"))

    def test_push_paths_cover_every_referenced_repository_script(self):
        """仅修改工作流直接或间接调用的独立脚本时，对应 main push 工作流也必须被触发。"""
        reference = re.compile(r"(?:\.github/scripts|scripts/ci|scripts)/[A-Za-z0-9_.-]+")
        for name in ["android-apk", "harmony-hap", "huawei-test-upload", "ios-ipa"]:
            with self.subTest(workflow=name):
                definition = workflow(name)
                paths = definition["on"]["push"]["paths"]
                self.assertIsInstance(paths, list)
                pending = []
                for job in definition["jobs"].values():
                    for step in job["steps"]:
                        pending.extend(reference.findall(step.get("run", "")))
                referenced = set()
                while pending:
                    relative = pending.pop()
                    script = ROOT / relative
                    if not script.is_file() or relative in referenced:
                        continue
                    referenced.add(relative)
                    if script.suffix in {".sh", ".py", ".mjs"}:
                        pending.extend(reference.findall(read(script)))
                self.assertTrue(referenced, f"{name} should invoke repository scripts")
                missing = sorted(relative for relative in referenced
                                 if not any(fnmatch.fnmatchcase(relative, pattern) for pattern in paths))
                self.assertEqual(missing, [], f"{name} push.paths is missing referenced scripts: {missing}")

    def test_node_runtime_is_selected_after_ohos_before_any_staging(self):
        for name in ["harmony-hap", "harmony-perf-test"]:
            steps = list(all_steps(name))
            ohos = next(i for i, step in enumerate(steps) if "setup-ohos@" in step.get("uses", ""))
            node = next(i for i, step in enumerate(steps) if "setup-node@" in step.get("uses", ""))
            stage = next(i for i, step in enumerate(steps) if "stage-mermaid" in step.get("run", ""))
            self.assertLess(ohos, node)
            self.assertLess(node, stage)
            self.assertEqual(steps[node]["with"]["node-version"], "24")
        source = read(WORKFLOWS / "harmony-perf-test.yml")
        self.assertLess(source.index("require('node:zlib').crc32"), source.index("prepare-offline-english"))
        subprocess.run(["node", "-e", "if (typeof require('node:zlib').crc32 !== 'function') process.exit(1)"],
                       check=True)

    def test_portal_treats_changelog_as_one_literal_field(self):
        source = read(SCRIPTS / "publish-android-portal.sh")
        self.assertNotRegex(source, r"(?m)\s-F\s")
        self.assertNotIn("--location", source)
        self.assertEqual(source.count("--form "), 1)
        self.assertIn('--form "file=@$apk"', source)
        self.assertIn("--output /dev/null", source)
        field, = [line.strip().removesuffix("\\").strip() for line in source.splitlines() if "changelog=" in line and line.strip().startswith("--form-string ")]
        self.assertEqual(field, '--form-string "changelog=$changelog"')
        for notes in ["界面调整; 保留收藏", "@团队\n更新备注", "<调整> 多行文本\n说明"]:
            output = shell("printf '%s\\0' " + field, env={"changelog": notes})
            self.assertEqual(output.returncode, 0)
            self.assertEqual(output.stdout.split("\0"), ["--form-string", "changelog=" + notes, ""])

    def test_build_jobs_are_separate_from_publishing_and_have_no_signing_secrets(self):
        for name, package in [("android-apk", "apk"), ("harmony-hap", "hap"), ("ios-ipa", "ipa")]:
            definition = workflow(name)
            build = definition["jobs"]["build-" + package]
            self.assertEqual(definition["permissions"], {"contents": "read"})
            self.assertNotIn("secrets.", json.dumps(build))
            for job_id, job in definition["jobs"].items():
                for step in job["steps"]:
                    if "action-gh-release@" not in step.get("uses", ""):
                        continue
                    self.assertNotEqual(job_id, "build-" + package)
                    self.assertEqual(job["permissions"]["contents"], "write")
                    self.assertNotIn("*", step["with"]["files"])
                    self.assertEqual(step["with"]["fail_on_unmatched_files"], "true")

    def test_portal_changelog_restore_cannot_republish_or_rebuild(self):
        jobs = workflow("android-apk")["jobs"]
        self.assertIn("inputs.notes_tag == ''", jobs["build-apk"]["if"])
        correction = jobs["restore-portal-notes"]
        for part in ["github.event_name == 'workflow_dispatch'", "github.ref == 'refs/heads/main'", "inputs.notes_tag != ''"]:
            self.assertIn(part, correction["if"])
        self.assertEqual(set(re.findall(r"secrets\.(\w+)", json.dumps(correction))), {"NUWA_PORTAL_TOKEN"})
        self.assertNotIn("permissions", correction)
        self.assertNotIn("publish-android-portal.sh", json.dumps(correction))
        for jp in ("publish-apk", "restore-portal-notes"):
            checkout, = [step for step in jobs[jp]["steps"] if "actions/checkout@" in step.get("uses", "")]
            self.assertEqual(checkout["with"]["ref"], "$" + "{{ github.sha }}")
            self.assertEqual(checkout["with"]["fetch-depth"], "0")
            self.assertEqual(checkout["with"]["persist-credentials"], "false")

    def test_android_release_never_falls_back_to_debug(self):
        jobs = workflow("android-apk")["jobs"]
        build = require_step(jobs["build-apk"], "build")["run"]
        self.assertIn("app-release-unsigned.apk", build)
        self.assertIn("com.rankchord.nuwa.nativedebug", build)
        self.assertIn("variant == 'unsigned'", jobs["publish-apk"]["if"])
        gradle = read(ROOT / "android-native/app/build.gradle.kts")
        release = gradle.split("    buildTypes {")[1].split('buildTypes.create("benchmark")')[0]
        self.assertNotIn('getByName("debug")', release)
        self.assertIn('if (hasReleaseKeystore) signingConfigs.getByName("release") else null', release)
        self.assertIn("keystoreFileEnv.isFile", gradle)
        self.assertIn('if (scaleLab && System.getenv("NUWA_SCALE_PROFILE") == "true")', gradle)
        self.assertIn('signingConfig = signingConfigs.getByName("debug")', gradle.split('buildTypes.create("benchmark")')[1])
        script = read(SCRIPTS / "sign-android-apk.sh")
        self.assertIn("androiddebugkey", script)
        self.assertIn("manifest debuggable", script)
        self.assertIn('check_manifest "$unsigned"', script)
        self.assertLess(script.index('"$signer" verify'), script.index('mv "$private/signed.apk"'))

    def test_missing_signing_settings_fail_before_any_tool_runs(self):
        files = {
            "sign-android-apk.sh": ["KEYSTORE_B64", "NUWA_KEYSTORE_PASSWORD", "NUWA_KEY_ALIAS", "NUWA_KEY_PASSWORD"],
            "sign-harmony-hap.sh": ["P12_B64", "CER_B64", "P7B_B64", "HARMONY_KEYSTORE_PASSWORD",
                                    "HARMONY_KEY_ALIAS", "HARMONY_KEY_PASSWORD"],
        }
        for filename, keys in files.items():
            script = read(SCRIPTS / filename)
            # Only the validation loop, strictly before any file or tool operations.
            loop = script.split("unset value\n", 1)[0]
            self.assertEqual(loop.split("for key in ")[1].split("; do")[0].split(), keys)
            dummy = {key: "present" for key in keys}
            self.assertEqual(shell(loop, env=dummy).returncode, 0)
            for missing in keys:
                self.assertNotEqual(shell(loop, env={**dummy, missing: " "}).returncode, 0)
            self.assertIn("umask 077", script)
            self.assertIn('trap \'rm -rf -- "$private"\' EXIT', script)
            self.assertIn("mktemp -d", script)
            self.assertNotIn("set -x", script)

    def test_harmony_staging_restores_original_files_after_interruption(self):
        source = read(SCRIPTS / "build-harmony-hap.sh")
        self.assertIn("-p buildMode=release", source)
        self.assertIn("entry-default-unsigned.hap", source)
        stage = source.split("node scripts/prepare-offline-english.mjs", 1)[0]
        self.assertNotIn("hvigorw", stage)
        with TemporaryDirectory() as directory:
            base = Path(directory)
            (base / ".github/scripts").mkdir(parents=True)
            shutil.copy(SCRIPTS / "resolve-release-version.mjs", base / ".github/scripts")
            app = base / "harmony/AppScope/app.json5"
            profile = base / "harmony/build-profile.json5"
            app.parent.mkdir(parents=True)
            before = {
                app: '// DevEco comment\n{\n  /* block comment */\n  "app": {\n    "versionName": "0.1.0",\n    "versionCode": 10000,\n  },\n}\n',
                profile: '{\n  // Product profile\n  "app": {\n    "products": [\n      {\n        "name": "default",\n        "signingConfig": "local",\n      },\n    ],\n  },\n}\n',
            }
            for path, content in before.items():
                path.write_text(content, encoding="utf-8")
            env = {"RUNNER_TEMP": ".", "VER": "0.4.3", "VER_CODE": "40003"}
            snippet = stage + "cat AppScope/app.json5; echo; cat build-profile.json5; exit 17\n"
            result = shell(snippet, cwd=base, env=env)
            self.assertEqual(result.returncode, 17, result.stderr)
            self.assertIn('"versionName": "0.4.3"', result.stdout)
            self.assertIn('"versionCode": 40003', result.stdout)
            self.assertNotIn("signingConfig", result.stdout)
            self.assertNotEqual(shell(stage, cwd=base, env={**env, "VER_CODE": "1"}).returncode, 0)
            for path, content in before.items():
                self.assertEqual(read(path), content)
            self.assertEqual(list((base / "harmony").glob("nuwa-hap-build.*")), [])

    def test_harmony_system_camera_policy_in_standalone_and_invite_builds(self):
        module = runpy.run_path(str(SCRIPTS / "verify-harmony-hap.py"))
        app = {"bundleName": "com.rankchord.nuwa", "versionName": "0.6.0",
               "versionCode": 60000, "debug": False, "buildMode": "release"}
        with TemporaryDirectory() as directory:
            hap = Path(directory) / "entry.hap"
            pack = Path(directory) / "nuwa.app"
            for allowed, permissions in [
                (True, [{"name": "ohos.permission.MICROPHONE"}]),
                (False, [{"name": "ohos.permission.INTERNET"}, {"name": "ohos.permission.CAMERA"}]),
                (False, ["ohos.permission.CAMERA"]), (False, None),
            ]:
                manifest = {"app": app, "module": {"name": "entry", "requestPermissions": permissions}}
                with zipfile.ZipFile(hap, "w") as archive:
                    archive.writestr("module.json", json.dumps(manifest))
                with zipfile.ZipFile(pack, "w") as outer:
                    outer.write(hap, "entry-default.hap")
                for check, path in [(module["verify_hap"], hap), (module["verify_invite_app"], pack)]:
                    if allowed:
                        check(path, "0.6.0", "60000")
                    else:
                        with self.assertRaises(ValueError):
                            check(path, "0.6.0", "60000")
            with zipfile.ZipFile(pack, "w") as outer:
                outer.writestr("pack.info", "{}")
            with self.assertRaises(ValueError):
                module["verify_invite_app"](pack, "0.6.0", "60000")
        pipeline = read(WORKFLOWS / "huawei-test-upload.yml")
        self.assertLess(pipeline.index("verify-harmony-hap.py --app"), pipeline.index("sign-app \\"))

    def test_harmony_hap_checks_actual_container_not_filename(self):
        spec = importlib.util.spec_from_file_location("hap_check", SCRIPTS / "verify-harmony-hap.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        app = {"bundleName": "com.rankchord.nuwa", "versionName": "0.4.2",
               "versionCode": 40002, "debug": False, "buildMode": "release"}
        with TemporaryDirectory() as directory:
            path = Path(directory) / "test.hap"

            def make(changes):
                with zipfile.ZipFile(path, "w") as archive:
                    archive.writestr("module.json", json.dumps({"app": {**app, **changes}, "module": {"name": "entry"}}))

            make({})
            module.verify_hap(path, "0.4.2", "40002")
            for change in [{"debug": True}, {"buildMode": "debug"}, {"bundleName": "other"},
                           {"versionName": "0.4.1"}, {"versionCode": 40001}, {"versionCode": "40002"}]:
                make(change)
                with self.assertRaises(ValueError):
                    module.verify_hap(path, "0.4.2", "40002")
            path.write_bytes(b"interrupted")
            with self.assertRaises(zipfile.BadZipFile):
                module.verify_hap(path, "0.4.2", "40002")
        script = read(SCRIPTS / "sign-harmony-hap.sh")
        self.assertEqual(script.count("verify-harmony-hap.py"), 2)
        self.assertIn("verify-app", script)
        self.assertEqual(script.count("> /dev/null 2>&1"), 2)
        self.assertLess(script.index("verify-app"), script.index('mv "$private/signed.hap"'))

    def test_xctest_pipefail_and_nonempty_execution_are_required(self):
        simulator = read(ROOT / "scripts/ci/ios-simulator-tests.sh")
        self.assertIn("set -euo pipefail", simulator)
        self.assertIn('| tee "$log"', simulator)
        self.assertNotEqual(shell("false | tee /dev/null\n", args=("-eo", "pipefail")).returncode, 0)
        pattern = re.search(r"grep -Eq '([^']+)'", simulator).group(1)
        self.assertIsNone(re.search(pattern, "Executed 0 tests"))
        self.assertIsNotNone(re.search(pattern, "Executed 19 tests"))
        for name in ["ios-ipa", "firebase-test-lab"]:
            self.assertTrue(any("bash scripts/ci/ios-simulator-tests.sh" in step.get("run", "")
                                for step in all_steps(name)))

    def test_ios_manual_false_and_skipped_upload_cannot_distribute(self):
        jobs = workflow("ios-ipa")["jobs"]
        testflight = jobs["testflight"]
        self.assertIn("inputs.upload_testflight == true", testflight["if"])
        self.assertIn("needs.build-ipa.outputs.upload == 'true'", testflight["if"])
        self.assertIn("steps.archive.outcome == 'success'", require_step(testflight, "upload")["if"])
        step, = [s for s in testflight["steps"] if "distribute-testflight-external" in s.get("run", "")]
        self.assertIn("steps.upload.outcome == 'success'", step["if"])
        self.assertIn("needs.build-ipa.outputs.external == 'true'", step["if"])
        self.assertIn("needs.testflight.outputs.uploaded == 'success'", jobs["attach-unsigned-ipa"]["if"])
        self.assertNotIn("~/.appstoreconnect", read(SCRIPTS / "upload-ios-testflight.sh"))
        self.assertIn('"codesign", "--verify", "--deep", "--strict"', read(SCRIPTS / "sign-ios-archive.py"))

    def test_ios_only_a_completely_unconfigured_main_push_may_skip_auto_upload(self):
        step = require_step(workflow("ios-ipa")["jobs"]["testflight"], "config")
        flags = {key: "true" for key in step["env"]}
        missing = {key: "false" for key in flags}
        with TemporaryDirectory() as directory:
            out = Path(directory) / "result"
            env = {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main", "GITHUB_OUTPUT": "result"}

            def check(values, **extra):
                out.write_text("", encoding="utf-8")
                return shell(step["run"], cwd=directory, env={**values, **env, **extra}).returncode

            self.assertEqual(check(flags), 0)
            self.assertEqual(read(out).strip(), "ready=true")
            self.assertEqual(check(missing), 0)
            self.assertEqual(read(out).strip(), "ready=false")
            self.assertNotEqual(check(missing, GITHUB_EVENT_NAME="workflow_dispatch"), 0)
            self.assertNotEqual(check(missing, GITHUB_REF="refs/tags/v0.4.2"), 0)
            for key in flags:
                self.assertNotEqual(check({**flags, key: "false"}), 0)

    def test_pages_is_discoverable_manual_and_rooted_in_chat_demo(self):
        self.assertFalse((ROOT / "chat-demo/.github/workflows/pages.yml").exists())
        pages = workflow("pages")
        self.assertEqual(set(pages["on"]), {"workflow_dispatch"})
        build = pages["jobs"]["build"]
        self.assertEqual(build["if"], "github.ref == 'refs/heads/main'")
        self.assertEqual(build["defaults"]["run"]["working-directory"], "chat-demo")
        self.assertTrue(any(step.get("with", {}).get("path") == "chat-demo/dist" for step in build["steps"]))
        self.assertTrue(any(step.get("with", {}).get("cache-dependency-path") == "chat-demo/pnpm-lock.yaml"
                            for step in build["steps"]))
        self.assertEqual(pages["jobs"]["deploy"]["needs"], "build")

    def test_portal_upload_redacts_internal_url_and_reports_http_code(self):
        source = read(SCRIPTS / "publish-android-portal.sh")
        self.assertNotIn("--fail", source)
        self.assertNotIn("--show-error", source)
        mock_curl = 'curl() { cat >/dev/null; printf "%s" "$MOCK_HTTP_CODE"; return "${MOCK_CURL_RC:-0}"; }\n'
        with TemporaryDirectory() as directory:
            base = Path(directory)
            (base / "Nuwa-v0.4.3.apk").write_bytes(b"apk-bytes")
            portal_url = "https://secret-admin.internal.invalid/portal"
            env = {
                "RUNNER_TEMP": base.as_posix(),
                "VER": "0.4.3",
                "VER_CODE": "40003",
                "NUWA_PORTAL_URL": portal_url,
                "NUWA_PORTAL_TOKEN": "synthetic-token",
                "GITHUB_REF": "refs/heads/main",
                "MOCK_HTTP_CODE": "401",
            }
            rejected = shell(mock_curl + source, cwd=ROOT, env=env)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn("::error::Portal rejected release upload (HTTP 401).", rejected.stdout)
            self.assertNotIn(portal_url, rejected.stdout + rejected.stderr)
            self.assertNotIn("synthetic-token", rejected.stdout + rejected.stderr)

            net_err = shell(mock_curl + source, cwd=ROOT, env={**env, "MOCK_HTTP_CODE": "000", "MOCK_CURL_RC": "28"})
            self.assertNotEqual(net_err.returncode, 0)
            self.assertIn("::error::Portal rejected release upload (HTTP 000).", net_err.stdout)
            self.assertNotIn(portal_url, net_err.stdout + net_err.stderr)

            accepted = shell(mock_curl + source, cwd=ROOT, env={**env, "MOCK_HTTP_CODE": "201"})
            self.assertEqual(accepted.returncode, 0, accepted.stderr)

    def test_huawei_tag_version_code_and_dispatch_submit_priority(self):
        jobs = workflow("huawei-test-upload")["jobs"]["upload-test-package"]
        build_cfg = require_step(jobs, "build-config")["run"]
        node_script = build_cfg.split("node --input-type=module <<'NODE'\n", 1)[1].rsplit("\nNODE", 1)[0]
        with TemporaryDirectory() as directory:
            base = Path(directory)
            (base / ".github/scripts").mkdir(parents=True)
            shutil.copy(SCRIPTS / "resolve-release-version.mjs", base / ".github/scripts")
            app_file = base / "harmony/AppScope/app.json5"
            profile_file = base / "harmony/build-profile.json5"
            app_file.parent.mkdir(parents=True)
            app_file.write_text('// comment\n{\n  "app": {\n    "versionName": "0.4.2",\n    "versionCode": 40002,\n  },\n}\n', encoding="utf-8")
            profile_file.write_text('{\n  "app": {\n    "products": [{ "name": "default", "signingConfig": "default", }],\n  },\n}\n', encoding="utf-8")
            gh_env = base / "github_env"
            gh_env.write_text("", encoding="utf-8")
            proc = subprocess.run(
                ["node", "--input-type=module", "-e", node_script],
                cwd=base,
                env={
                    **os.environ,
                    "GITHUB_REF": "refs/tags/v0.4.3",
                    "GITHUB_RUN_NUMBER": "88",
                    "GITHUB_RUN_ATTEMPT": "1",
                    "GITHUB_ENV": str(gh_env),
                    "REQUESTED_VERSION_CODE": "",
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            staged_app = json.loads(read(app_file))
            self.assertEqual(staged_app["app"]["versionName"], "0.4.3")
            self.assertEqual(staged_app["app"]["versionCode"], 40003)

        upload_step = next(s["run"] for s in jobs["steps"] if s.get("name") == "Upload to the Huawei testing area")
        invite_logic = "SUBMIT_INVITE=\"false\"\n" + upload_step.split('SUBMIT_INVITE="false"\n', 1)[1].split("\n\nTEST_DESC=", 1)[0] + '\nprintf "%s" "$SUBMIT_INVITE"\n'
        cases = [
            ({"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main", "INPUT_SUBMIT_INVITE_TEST": ""}, "false"),
            ({"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/tags/v0.4.3", "INPUT_SUBMIT_INVITE_TEST": ""}, "true"),
            ({"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/tags/v0.4.3", "INPUT_SUBMIT_INVITE_TEST": "false"}, "false"),
            ({"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/tags/v0.4.3", "INPUT_SUBMIT_INVITE_TEST": "true"}, "true"),
            ({"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main", "INPUT_SUBMIT_INVITE_TEST": "false"}, "false"),
            ({"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main", "INPUT_SUBMIT_INVITE_TEST": "true"}, "true"),
        ]
        for case_env, expected in cases:
            with self.subTest(case=case_env):
                res = shell(invite_logic, env=case_env)
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(res.stdout, expected)

    def test_xcuitest_keychain_preservation_and_single_device_validation(self):
        ftl = read(WORKFLOWS / "firebase-test-lab.yml")
        self.assertIn("umask 077", ftl)
        self.assertIn("security list-keychains -d user", ftl)
        self.assertIn('"${EXISTING_KEYCHAINS[@]}"', ftl)
        tier1 = workflow("firebase-test-lab")["jobs"]["tier1-flagship"]
        run_step = next(s["run"] for s in tier1["steps"] if "gcloud firebase test ios run" in s.get("run", ""))
        validation_snippet = (
            'DEFAULT_MODEL=iphone16pro\nDEFAULT_VERSION=18.3\n'
            + run_step.split('MODEL_ID="${DEFAULT_MODEL}"', 1)[1].split('echo "Running ', 1)[0]
        )
        valid_run = shell(
            'MODEL_ID="${DEFAULT_MODEL}"' + validation_snippet,
            env={"REQ_MODE": "single-device", "INPUT_MODEL": "iphone16pro", "INPUT_VERSION": "18.3", "TIMEOUT": "30m"},
        )
        self.assertEqual(valid_run.returncode, 0, valid_run.stderr)
        for bad_env in [
            {"REQ_MODE": "single-device", "INPUT_MODEL": "iphone16pro,locale=en", "INPUT_VERSION": "18.3", "TIMEOUT": "30m"},
            {"REQ_MODE": "single-device", "INPUT_MODEL": "iphone16pro", "INPUT_VERSION": "18.3;id", "TIMEOUT": "30m"},
            {"REQ_MODE": "single-device", "INPUT_MODEL": "iphone16pro", "INPUT_VERSION": "18.3", "TIMEOUT": "30m --bad"},
        ]:
            bad_run = shell('MODEL_ID="${DEFAULT_MODEL}"' + validation_snippet, env=bad_env)
            self.assertEqual(bad_run.returncode, 2)

    def test_kotlin_kdoc_test_mention_never_breaks_android_test_discovery(self):
        regression = runpy.run_path(str(SCRIPTS / "firebase-regression.py"))
        discover = regression["discover_test_methods"]
        kotlin_source = '''
package com.rankchord.nuwa.nativeapp.data

/**
 * 模块职责：验证 SQLite WAL 事务恢复与离线回归。
 * 核心约束：每个 `@Test` 用例必须在独立沙盒数据库上运行，禁止修改共享状态（/* 嵌套块注释中的 @Test */）。
 */
class SampleWalTest {
    // 单行注释中提及 @Test 不应计入测试方法总数
    private val literal = "@Test fun notATest()"
    private val multiline = """
        @Test
        fun rawStringNotATest() {}
    """

    /** 验证第一个 `@Test` 用例通过。 */
    @Test
    fun walCommitPersistsCleanly() {
    }

    @Test(timeout = 5000)
    fun rollbackRestoresSnapshot() {
    }
}
'''
        self.assertEqual(discover(kotlin_source, "SampleWalTest.kt"), [
            "walCommitPersistsCleanly",
            "rollbackRestoresSnapshot",
        ])
        with self.assertRaises(ValueError):
            discover(kotlin_source + "\n@Test val malformed = 1\n", "BrokenTest.kt")


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    unittest.main()
