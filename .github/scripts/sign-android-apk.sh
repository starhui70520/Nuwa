#!/usr/bin/env bash
# ==============================================================================
# 脚本职责：使用 Android SDK `apksigner` 对未签名 Release APK 执行离线签名与双向清单校验。
# 触发上游：`.github/workflows/android-apk.yml` 签名阶段调用。
# 输入环境变量 / Secrets：
#   - VER / VER_CODE: 期望匹配的应用版本名与版本号
#   - KEYSTORE_B64: Base64 编码的发布 Keystore 二进制内容
#   - NUWA_KEYSTORE_PASSWORD / NUWA_KEY_ALIAS / NUWA_KEY_PASSWORD: 签名密钥库凭据
#   - ANDROID_HOME / ANDROID_SDK_ROOT / RUNNER_TEMP: SDK 工具定位与临时隔离目录
# 核心安全约束：
#   - `umask 077` 配合 `EXIT` trap 销毁临时密钥目录，签名完成后立即 `unset` 内存中的敏感环境变量。
#   - 拒绝 `androiddebugkey` 调试别名，并在签名前后两次通过 `apkanalyzer` 校验包名 (`com.rankchord.nuwa`)、版本号及 `debuggable == false`。
# ==============================================================================
set -euo pipefail
umask 077

fail() { echo "::error::$1" >&2; exit 1; }
for key in KEYSTORE_B64 NUWA_KEYSTORE_PASSWORD NUWA_KEY_ALIAS NUWA_KEY_PASSWORD; do
  value=${!key:-}
  [[ -n "${value//[[:space:]]/}" ]] || fail 'All Android release signing settings are required.'
done
unset value
[[ "${NUWA_KEY_ALIAS,,}" != androiddebugkey ]] || fail 'A release signing key is required.'

unsigned="$RUNNER_TEMP/Nuwa-v$VER-unsigned.apk"
[[ -s "$unsigned" ]] || fail 'Unsigned release APK is missing.'
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
[[ -d "$sdk/build-tools" ]] || fail 'Missing Android SDK build tools.'
shopt -s nullglob
tools=("$sdk"/build-tools/*/apksigner)
(( ${#tools[@]} > 0 )) || fail 'apksigner is required.'
signer=$(printf '%s\n' "${tools[@]}" | sort -V | tail -n 1)
analyzer="$sdk/cmdline-tools/latest/bin/apkanalyzer"
[[ -x "$signer" && -x "$analyzer" ]] || fail 'Android signing or manifest tools are unavailable.'

# Do not hand signing material to Gradle or sign a debug or unexpected package.
check_manifest() {
  [[ "$("$analyzer" manifest application-id "$1")" == com.rankchord.nuwa &&
     "$("$analyzer" manifest version-name "$1")" == "$VER" &&
     "$("$analyzer" manifest version-code "$1")" == "$VER_CODE" &&
     "$("$analyzer" manifest debuggable "$1")" == false ]]
}
check_manifest "$unsigned" || fail 'Unexpected Android release manifest.'

private=$(mktemp -d "$RUNNER_TEMP/nuwa-android.XXXXXX")
trap 'rm -rf -- "$private"' EXIT
printf '%s' "$KEYSTORE_B64" | base64 --decode > "$private/release.keystore"
unset KEYSTORE_B64
[[ -s "$private/release.keystore" ]] || fail 'Android signing file is empty.'
if ! "$signer" sign --ks "$private/release.keystore" \
  --ks-pass env:NUWA_KEYSTORE_PASSWORD --ks-key-alias "$NUWA_KEY_ALIAS" \
  --key-pass env:NUWA_KEY_PASSWORD --out "$private/signed.apk" "$unsigned" \
  > /dev/null 2>&1; then
  fail 'Android release signing failed.'
fi
unset NUWA_KEYSTORE_PASSWORD NUWA_KEY_ALIAS NUWA_KEY_PASSWORD
[[ -s "$private/signed.apk" ]] && "$signer" verify "$private/signed.apk" > /dev/null 2>&1 ||
  fail 'Android signature verification failed.'
check_manifest "$private/signed.apk" || fail 'Signed Android manifest mismatch.'
mv "$private/signed.apk" "$RUNNER_TEMP/Nuwa-v$VER.apk"
