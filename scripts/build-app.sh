#!/usr/bin/env bash
# 编译并打包 build/NotchSub.app：./scripts/build-app.sh [--run]
#
# 签名：环境变量 CODESIGN_IDENTITY 可指定证书（SHA-1 或名称）。
# 未设置时自动使用钥匙串里第一张有效的 "Apple Development" 证书；找不到则用 ad-hoc 签名。
# 用固定证书签名，"系统录音"权限才不会在每次重编译后失效。
set -euo pipefail
cd "$(dirname "$0")/.."

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "✗ 需要完整的 Xcode。当前开发者目录：$(xcode-select -p)" >&2
  echo "  安装 Xcode 后运行：sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
  exit 1
fi

CONFIG=release
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
SWIFT_FLAGS=(-c "$CONFIG" --arch arm64)
swift build "${SWIFT_FLAGS[@]}"
BIN_DIR="$(swift build "${SWIFT_FLAGS[@]}" --show-bin-path)"

APP="build/NotchSub.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/NotchSub" "$APP/Contents/MacOS/NotchSub"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/Localization/*.lproj "$APP/Contents/Resources/"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# SwiftPM 资源包（依赖库需要的文件）
find "$BIN_DIR" -maxdepth 1 -name "*.bundle" -exec cp -R {} "$APP/Contents/Resources/" \;

# 确认二进制记录的 SDK 版本正确
# （下面几处 awk 不用 exit 提前退出：上游命令会因 SIGPIPE 失败，在 pipefail 下中断脚本）
LINKED_SDK="$(vtool -show-build "$APP/Contents/MacOS/NotchSub" | awk '$1 == "sdk" && !found {print $2; found = 1}')"
if [[ "$LINKED_SDK" != "$SDK_VERSION" ]]; then
  echo "! 二进制记录的 SDK 版本是 $LINKED_SDK，当前 SDK 是 $SDK_VERSION：请把 Package.swift 里的 linkedSDKVersion 改成 $SDK_VERSION" >&2
fi

IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning | awk '/"Apple Development/ && !found {print $2; found = 1}')"
fi
if [[ -n "$IDENTITY" ]]; then
  codesign --force --deep --timestamp=none --sign "$IDENTITY" "$APP"
  SIGNER="$(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ && !found {print $2; found = 1}')"
else
  echo "! 没有找到开发证书，改用 ad-hoc 签名（重编译后系统可能会重新请求录音权限）" >&2
  codesign --force --deep --sign - "$APP"
  SIGNER="ad-hoc"
fi
codesign --verify --strict "$APP"
echo "✓ $APP 已就绪（SDK $LINKED_SDK，签名：$SIGNER）"

if [[ "${1:-}" == "--run" ]]; then
  pkill -x NotchSub 2>/dev/null || true
  open "$APP"
fi
