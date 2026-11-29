#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

# CONFIG=release ./scripts/build_app.sh 可產出最佳化版本（build_dmg.sh 預設使用 release）
CONFIG="${CONFIG:-debug}"

echo "Building PikminSend ($CONFIG)..."
swift build --disable-sandbox -c "$CONFIG"

BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/PikminSend"
APP_DIR="build/PikminSend.app"

# 沒有圖示時自動產生一份
if [ ! -f "Resources/AppIcon.icns" ]; then
    echo "Generating AppIcon.icns..."
    swift scripts/make_icon.swift Resources/pikmin_idle.png Resources/AppIcon.icns
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/PikminSend"
cp "Info.plist" "$APP_DIR/Contents/Info.plist"
if [ -d "Resources" ]; then
    cp -R Resources/. "$APP_DIR/Contents/Resources/"
fi

codesign --force --deep --sign - "$APP_DIR"

echo "Built: $APP_DIR"
echo "Run with: open $APP_DIR"
