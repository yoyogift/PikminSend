#!/bin/bash
# 一鍵產出 build/PikminSend.dmg（內含 PikminSend.app 與「應用程式」捷徑，拖曳即可安裝）
# 用法：./scripts/build_dmg.sh          （預設 release 版本）
#       CONFIG=debug ./scripts/build_dmg.sh
set -euo pipefail

cd "$(dirname "$0")/.."

export CONFIG="${CONFIG:-release}"
./scripts/build_app.sh

APP_DIR="build/PikminSend.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
VOL_NAME="PikminSend ${VERSION}"
DMG_PATH="build/PikminSend.dmg"
STAGING="$(mktemp -d /tmp/pikminsend_dmg.XXXXXX)"
trap 'rm -rf "$STAGING"' EXIT

echo "Staging DMG contents..."
cp -R "$APP_DIR" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

# 若有圖示，讓掛載後的磁碟區也顯示皮克敏圖示
if [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "$STAGING/.VolumeIcon.icns"
    if command -v SetFile >/dev/null 2>&1; then
        SetFile -c icnC "$STAGING/.VolumeIcon.icns" || true
        SetFile -a C "$STAGING" || true
    fi
fi

rm -f "$DMG_PATH"
echo "Creating $DMG_PATH..."
hdiutil create \
    -volname "$VOL_NAME" \
    -srcfolder "$STAGING" \
    -fs HFS+ \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    "$DMG_PATH"

hdiutil verify "$DMG_PATH" >/dev/null
echo "Built: $DMG_PATH ($(du -h "$DMG_PATH" | cut -f1))"
echo "提示：此為 ad-hoc 簽章，其他 Mac 首次開啟需在 Finder 對 App 按右鍵 →「打開」。"
