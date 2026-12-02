#!/bin/bash
# 在 macOS + Xcode 环境执行：构建 PythonTools.app 并打包成未签名 IPA。
# 用法: bash scripts/build_ipa.sh [输出目录]
set -euo pipefail

cd "$(dirname "$0")/.."
OUT_DIR="${1:-$PWD/out}"
mkdir -p "$OUT_DIR"

echo "==> 清理旧产物"
rm -rf build Payload PythonTools-unsigned.ipa

echo "==> xcodebuild (Release / iphoneos / 关闭签名)"
xcodebuild \
  -project PythonTools.xcodeproj \
  -target PythonTools \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP="build/Build/Products/Release-iphoneos/PythonTools.app"
if [ ! -d "$APP" ]; then
  echo "构建失败：未找到 $APP" >&2
  exit 1
fi

echo "==> 校验可执行文件"
file "$APP/PythonTools"

echo "==> 组装 Payload"
mkdir -p Payload
cp -R "$APP" Payload/

echo "==> 压缩为 IPA"
zip -qry PythonTools-unsigned.ipa Payload

echo "==> 输出到 $OUT_DIR"
cp PythonTools-unsigned.ipa "$OUT_DIR/"
ls -lh "$OUT_DIR/PythonTools-unsigned.ipa"
echo "完成。注意：这是未签名 IPA，需用 Sideloadly / AltStore 等工具用你的 Apple ID 重签后才能装到真机。"
