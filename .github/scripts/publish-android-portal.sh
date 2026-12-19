#!/usr/bin/env bash
# ==============================================================================
# 脚本职责：将已签名并校验通过的 Android Release APK 上传发布至 Nuwa Portal 管理后台。
# 触发上游：`.github/workflows/android-apk.yml` 发布阶段调用。
# 输入环境变量 / Secrets：
#   - VER / VER_CODE: 发布版本名称与整数版本号
#   - NUWA_PORTAL_URL: 必须为 `https://` 开头的 Portal 服务端根地址
#   - NUWA_PORTAL_TOKEN: Portal 管理接口 Bearer 鉴权令牌
#   - GITHUB_REF / RUNNER_TEMP: 用于从 Git Annotated Tag 提取更新日志及读取待上传 APK
# 核心安全约束：
#   - 通过标准输入 (`--header @-`) 向 `curl` 传递 `Authorization` 头，避免进程命令行泄露 Token。
#   - 强制锁定 `--proto '=https'`、不跟随重定向且丢弃响应体 (`--output /dev/null`)，防止敏感回显。
# ==============================================================================
set -euo pipefail

apk="$RUNNER_TEMP/Nuwa-v$VER.apk"
[[ -s "$apk" && -n "$NUWA_PORTAL_TOKEN" && "$NUWA_PORTAL_URL" == https://?* ]]
changelog=''
if [[ "$GITHUB_REF" == refs/tags/v* ]]; then
  tag="v$VER"
  changelog=$(git tag -l --format='%(contents:body)' "$tag")
  if [[ -z "$changelog" ]]; then
    subject=$(git tag -l --format='%(contents:subject)' "$tag")
    if [[ "$subject" != "$tag" && "$subject" != "$VER" ]]; then
      changelog=$subject
    fi
  fi
fi
changelog=${changelog:-"Nuwa v$VER 自动构建发布"}

# Only the verified APK is a file. Keep the Authorization header off the
# command line, reject redirects and never print Portal response bodies or internal URLs.
rc=0
code=$(printf 'Authorization: Bearer %s\n' "$NUWA_PORTAL_TOKEN" |
  curl --disable --silent --proto '=https' \
    --connect-timeout 15 --max-time 300 --output /dev/null --write-out '%{http_code}' \
    --header @- \
    --form-string "platform=android" \
    --form-string "version=$VER" \
    --form-string "versionCode=$VER_CODE" \
    --form-string "isLatest=true" \
    --form-string "published=true" \
    --form-string "changelog=$changelog" \
    --form "file=@$apk" \
    "${NUWA_PORTAL_URL%/}/api/admin/releases") || rc=$?
if (( rc != 0 )) || [[ "$code" != 2?? ]]; then
  echo "::error::Portal rejected release upload (HTTP ${code:-000})."
  exit 1
fi
