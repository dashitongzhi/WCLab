#!/usr/bin/env bash
# 编译 WCLab 并打 ad-hoc 签名的 IPA，签名里带上 App Group。
# AltStore、SideStore 这类重签工具按现有签名里的 entitlements 注册 App Group，
# 不签名的 IPA 重签后就没有 Group，worse_query 用不了。
#
# 用法：.github/scripts/build-ipa.sh [输出目录]   （默认 build）
# build 号是 UTC+8 的月日时分。在 GitHub Actions 里会把 version、build、ipa 写进 GITHUB_OUTPUT。
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$(mkdir -p "${1:-$root/build}" && cd "${1:-$root/build}" && pwd)"
cd "$root"

version="$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"/\1/p' project.yml)"
build="$(TZ=Asia/Shanghai date +%m%d%H%M)"
echo "==> Building WCLab $version ($build)"

# 本地装了 xcodegen 就按 project.yml 重新生成，CI 直接用提交的工程。
if command -v xcodegen >/dev/null; then
  xcodegen generate -q
fi

derived="$(mktemp -d)"
stage="$(mktemp -d)"
trap 'rm -rf "$derived" "$stage"' EXIT

xcodebuild -quiet \
  -project WCLab.xcodeproj \
  -scheme WCLab \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$derived" \
  CURRENT_PROJECT_VERSION="$build" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build

mkdir -p "$stage/Payload"
app="$stage/Payload/WCLab.app"
cp -R "$derived/Build/Products/Release-iphoneos/WCLab.app" "$app"

echo "==> Signing with entitlements"
codesign -f -s - --entitlements WCLab.entitlements "$app"

# 检查实际嵌进签名的 entitlements，而不是只看源文件。
python3 - "$app" <<'VERIFY'
import plistlib, subprocess, sys
app = sys.argv[1]
subprocess.run(["codesign", "--verify", "--strict", app], check=True)
raw = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", app], capture_output=True, check=True).stdout
groups = plistlib.loads(raw).get("com.apple.security.application-groups", [])
if not groups:
    raise SystemExit("签名里没有 App Group")
meta = subprocess.run(["codesign", "-dvv", app], capture_output=True, text=True, check=True).stderr
if "Signature=adhoc" not in meta or "TeamIdentifier=not set" not in meta:
    raise SystemExit("应为不带开发者身份的 ad-hoc 签名")
print("App Group:", ", ".join(groups))
VERIFY

ipa="$out/WCLab_$version.ipa"
(cd "$stage" && zip -qry "$stage/WCLab_$version.ipa" Payload)
mv -f "$stage/WCLab_$version.ipa" "$ipa"
echo "==> Wrote $ipa"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "version=$version"
    echo "build=$build"
    echo "ipa=$ipa"
  } >> "$GITHUB_OUTPUT"
fi
