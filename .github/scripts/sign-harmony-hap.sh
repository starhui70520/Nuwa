#!/usr/bin/env bash
# ==============================================================================
# 脚本职责：使用 HarmonyOS SDK `hap-sign-tool.jar` 对未签名 HAP 执行 `SHA256withECDSA` 离线签名与验签。
# 触发上游：`.github/workflows/harmony-hap.yml` 签名阶段调用。
# 输入环境变量 / Secrets：
#   - VER: 发布版本号，用于定位 `$RUNNER_TEMP/Nuwa-v$VER-harmony-unsigned.hap`
#   - P12_B64 / CER_B64 / P7B_B64: Base64 编码的密钥库 (`.p12`)、应用证书 (`.cer`) 与 Provision Profile (`.p7b`)
#   - HARMONY_KEYSTORE_PASSWORD / HARMONY_KEY_ALIAS / HARMONY_KEY_PASSWORD: 鸿蒙签名凭据
#   - OHOS_NDK_HOME / HOS_SDK_HOME / RUNNER_TEMP: 签名工具定位与私有临时目录
# 核心安全约束：
#   - `umask 077` 隔离解码后的证书文件并在退出时彻底擦除，执行后立即 `unset` 凭据变量。
#   - 签名前后双重运行鸿蒙 HAP 容器元数据校验脚本，并通过签名工具导出证书链与 Profile 确认签名有效。
# ==============================================================================
set -euo pipefail
umask 077

fail() { echo "::error::$1" >&2; exit 1; }
for key in P12_B64 CER_B64 P7B_B64 HARMONY_KEYSTORE_PASSWORD HARMONY_KEY_ALIAS HARMONY_KEY_PASSWORD; do
  value=${!key:-}
  [[ -n "${value//[[:space:]]/}" ]] || fail 'All HarmonyOS release signing settings are required.'
done
unset value
unsigned="$RUNNER_TEMP/Nuwa-v$VER-harmony-unsigned.hap"
python3 .github/scripts/verify-harmony-hap.py "$unsigned"
sign_tool="${OHOS_NDK_HOME:-}/toolchains/lib/hap-sign-tool.jar"
if [[ ! -f "$sign_tool" && -n "${HOS_SDK_HOME:-}" ]]; then
  sign_tool="$HOS_SDK_HOME/default/openharmony/toolchains/lib/hap-sign-tool.jar"
fi
[[ -f "$sign_tool" ]] || fail 'HarmonyOS SDK signing tool is unavailable.'

private=$(mktemp -d "$RUNNER_TEMP/nuwa-hap-sign.XXXXXX")
trap 'rm -rf -- "$private"' EXIT
printf '%s' "$P12_B64" | base64 --decode > "$private/release.p12"
printf '%s' "$CER_B64" | base64 --decode > "$private/release.cer"
printf '%s' "$P7B_B64" | base64 --decode > "$private/release.p7b"
unset P12_B64 CER_B64 P7B_B64
[[ -s "$private/release.p12" && -s "$private/release.cer" && -s "$private/release.p7b" ]] ||
  fail 'HarmonyOS signing files must be nonempty.'

if ! java -jar "$sign_tool" sign-app \
    -mode localSign -signAlg SHA256withECDSA \
    -keyAlias "$HARMONY_KEY_ALIAS" -inFile "$unsigned" -outFile "$private/signed.hap" \
    -keystoreFile "$private/release.p12" -keystorePwd "$HARMONY_KEYSTORE_PASSWORD" \
    -keyPwd "$HARMONY_KEY_PASSWORD" -appCertFile "$private/release.cer" \
    -profileFile "$private/release.p7b" -signCode 1 > /dev/null 2>&1 ||
    [[ ! -s "$private/signed.hap" ]]; then
  fail 'HarmonyOS release signing failed.'
fi
unset HARMONY_KEYSTORE_PASSWORD HARMONY_KEY_ALIAS HARMONY_KEY_PASSWORD
if ! java -jar "$sign_tool" verify-app -inFile "$private/signed.hap" \
    -outCertChain "$private/verified.cer" -outProfile "$private/verified.p7b" > /dev/null 2>&1 ||
    [[ ! -s "$private/verified.cer" || ! -s "$private/verified.p7b" ]]; then
  fail 'HarmonyOS signature verification failed.'
fi
python3 .github/scripts/verify-harmony-hap.py "$private/signed.hap"
mv "$private/signed.hap" "$RUNNER_TEMP/Nuwa-v$VER-harmony-signed.hap"
