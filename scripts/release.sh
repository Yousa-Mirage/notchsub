#!/usr/bin/env bash
# Builds release packages: ./scripts/release.sh 0.2.0 [--publish]
#   dist/NotchSub-<version>.dmg   → drag-and-drop install
#   dist/NotchSub.zip             → the package downloaded by install.sh
# --publish: creates a GitHub Release and uploads the files (requires the gh CLI).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?Usage: release.sh <version> [--publish]}"
PLIST=Resources/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d%H%M)" "$PLIST"

./scripts/build-app.sh

rm -rf dist && mkdir -p dist/dmg
ditto -c -k --keepParent build/NotchSub.app dist/NotchSub.zip

cp -R build/NotchSub.app dist/dmg/
ln -s /Applications dist/dmg/Applications
hdiutil create -volname "NotchSub" -srcfolder dist/dmg -fs HFS+ -format UDZO -ov "dist/NotchSub-$VERSION.dmg" >/dev/null
cp "dist/NotchSub-$VERSION.dmg" dist/NotchSub.dmg
rm -rf dist/dmg
(cd dist && shasum -a 256 NotchSub.zip NotchSub.dmg > SHA256SUMS.txt)
echo "✓ dist/ is ready:"; ls -lh dist

if [[ "${2:-}" == "--publish" ]]; then
  gh release create "v$VERSION" dist/NotchSub.dmg dist/NotchSub.zip dist/SHA256SUMS.txt \
    --title "NotchSub $VERSION" --generate-notes
fi
