#!/usr/bin/env bash
# ==============================================================================
# 脚本职责：使用 App Store Connect API 密钥通过 `xcrun altool` 将已导出 IPA 上传至 TestFlight。
# 触发上游：`.github/workflows/ios-ipa.yml` 上传阶段调用。
# 输入环境变量 / Secrets：
#   - APP_VERSION: 应用版本号，对应 `$RUNNER_TEMP/Nuwa-v$APP_VERSION-appstore.ipa`
#   - APPSTORE_API_KEY_ID: 字母数字组成的 App Store Connect API Key ID
#   - APPSTORE_API_ISSUER_ID: 36 位 UUID 格式的 Issuer ID
#   - APPSTORE_API_KEY_P8_BASE64: Base64 编码的 `.p8` 私钥内容
# 核心安全约束：
#   - 在 `umask 077` 私有临时目录内创建 `private_keys/AuthKey_<ID>.p8`，不污染 Runner 全局目录或钥匙串。
#   - `EXIT` trap 确保无论上传成功或失败均删除 `.p8` 私钥与临时 `.ipa` 产物，且静默底层输出防凭据回显。
# ==============================================================================
set -euo pipefail
umask 077

ipa="$RUNNER_TEMP/Nuwa-v$APP_VERSION-appstore.ipa"
private=$(mktemp -d "$RUNNER_TEMP/nuwa-testflight.XXXXXX")
cleanup() {
  rm -rf -- "$private"
  rm -f -- "$ipa"
}
trap cleanup EXIT
[[ -s "$ipa" && "$APPSTORE_API_KEY_ID" =~ ^[A-Za-z0-9]+$ &&
   "$APPSTORE_API_ISSUER_ID" =~ ^[a-fA-F0-9-]{36}$ ]] ||
  { echo '::error::Invalid App Store Connect configuration or missing IPA.'; exit 1; }

# altool looks for ./private_keys. Use a job-owned directory and leave any
# existing runner keychain and private keys alone.
cd "$private"
export API_PRIVATE_KEYS_DIR="$private/private_keys"
mkdir "$API_PRIVATE_KEYS_DIR"
file="$API_PRIVATE_KEYS_DIR/AuthKey_$APPSTORE_API_KEY_ID.p8"
printf '%s' "$APPSTORE_API_KEY_P8_BASE64" | base64 --decode > "$file"
unset APPSTORE_API_KEY_P8_BASE64
[[ -s "$file" ]] && xcrun altool --upload-app --type ios --file "$ipa" \
  --apiKey "$APPSTORE_API_KEY_ID" --apiIssuer "$APPSTORE_API_ISSUER_ID" > /dev/null 2>&1 ||
  { echo '::error::TestFlight upload failed. Check App Store Connect before retrying.'; exit 1; }
