#!/usr/bin/env bash
# Builds and packages build/NotchSub.app: ./scripts/build-app.sh [--run]
#
# Signing: the CODESIGN_IDENTITY environment variable can specify a certificate (SHA-1 or name).
# If unset, the first valid "Apple Development" certificate in the keychain is used; if none is found, ad-hoc signing is used.
# Signing with a fixed certificate keeps the "System Audio Recording" permission from being invalidated by every rebuild.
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

# Localization, the way Xcode does it: the compiler recorded every localizable string in .stringsdata files
# (see Package.swift); sync them into the String Catalog (new strings are added, unused ones marked stale),
# then fail the build if any string lacks a translation.
STRINGS_DATA=.build/localized-strings
for data in "$STRINGS_DATA"/*.stringsdata; do
  # Drop records of source files that no longer exist.
  [[ -n "$(find Sources/NotchSub -name "$(basename "$data" .stringsdata).swift" -print -quit)" ]] || rm "$data"
done
xcrun xcstringstool sync Resources/Localizable.xcstrings --stringsdata "$STRINGS_DATA"/*.stringsdata
swift scripts/check-localizations.swift Resources/Localizable.xcstrings Resources/InfoPlist.xcstrings

APP="build/NotchSub.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/NotchSub" "$APP/Contents/MacOS/NotchSub"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Compile the String Catalogs into <lang>.lproj/{Localizable.strings,Localizable.stringsdict,InfoPlist.strings}
for catalog in Resources/Localizable.xcstrings Resources/InfoPlist.xcstrings; do
  xcrun xcstringstool compile "$catalog" --output-directory "$APP/Contents/Resources"
done
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# SwiftPM resource bundles (files needed by dependency libraries)
find "$BIN_DIR" -maxdepth 1 -name "*.bundle" -exec cp -R {} "$APP/Contents/Resources/" \;

# Verify that the SDK version recorded in the binary is correct
# (the awk calls below do not exit early: upstream commands would fail with SIGPIPE and abort the script under pipefail)
LINKED_SDK="$(vtool -show-build "$APP/Contents/MacOS/NotchSub" | awk '$1 == "sdk" && !found {print $2; found = 1}')"
if [[ "$LINKED_SDK" != "$SDK_VERSION" ]]; then
  echo "! 二进制记录的 SDK 版本是 ${LINKED_SDK}，当前 SDK 是 ${SDK_VERSION}：请把 Package.swift 里的 linkedSDKVersion 改成 $SDK_VERSION" >&2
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
echo "✓ $APP 已就绪（SDK ${LINKED_SDK}，签名：${SIGNER}）"

if [[ "${1:-}" == "--run" ]]; then
  pkill -x NotchSub 2>/dev/null || true
  open "$APP"
fi
