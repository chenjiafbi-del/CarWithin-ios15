#!/usr/bin/env bash
# 在 macOS 上出一条未签名的 CarWithin IPA（iOS 15+）。
# 用法：./scripts/build-unsigned-ipa.sh [输出目录]
set -euo pipefail

cd "$(dirname "$0")/.."
OUT_DIR="${1:-$PWD}"
DD="$PWD/.build-derived"

xcodebuild -project TDSCarKit.xcodeproj \
  -scheme TDSCarKit \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP="$(find "$DD/Build/Products/Release-iphoneos" -maxdepth 1 -name '*.app' -print -quit)"
[ -n "$APP" ] || { echo "找不到 .app"; exit 1; }

echo "MinimumOSVersion: $(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$APP/Info.plist")"

WORK="$(mktemp -d)"
mkdir -p "$WORK/Payload"
cp -R "$APP" "$WORK/Payload/"
( cd "$WORK" && /usr/bin/zip -qry "$OUT_DIR/CarWithin-unsigned.ipa" Payload )
rm -rf "$WORK"

echo "OK -> $OUT_DIR/CarWithin-unsigned.ipa"
