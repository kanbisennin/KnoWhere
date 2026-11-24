#!/bin/bash
# 构建 "Everything for Mac.app" 应用包
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
echo "▸ swift build -c $CONFIG"
swift build -c "$CONFIG"

APP="build/Everything for Mac.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/EverythingMac" "$APP/Contents/MacOS/EverythingMac"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Everything for Mac</string>
    <key>CFBundleDisplayName</key><string>Everything for Mac</string>
    <key>CFBundleIdentifier</key><string>local.everythingformac.EverythingMac</string>
    <key>CFBundleVersion</key><string>0.2.0</string>
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>CFBundleExecutable</key><string>EverythingMac</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP" 2>/dev/null || echo "⚠ ad-hoc 签名失败 (不影响本地运行)"
echo "✓ 构建完成: $(pwd)/$APP"
echo "  运行: open \"$APP\""
