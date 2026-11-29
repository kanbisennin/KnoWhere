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
    <key>CFBundleVersion</key><string>0.3.0</string>
    <key>CFBundleShortVersionString</key><string>0.3.0</string>
    <key>CFBundleExecutable</key><string>EverythingMac</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
EOF

# ── 签名 ────────────────────────────────────────────────────────────────
# ad-hoc 临时签名每次构建都会改变二进制身份, macOS TCC 无法把「完全磁盘访问」
# 等授权绑定到新身份 → 授权失效、启动时反复弹窗。
# 若本机存在自签名代码签名证书 (名字含 EverythingMac), 优先用它:
#   创建方法: 钥匙串访问 → 证书助理 → 创建证书 → 名称 "EverythingMac Local" / 类型 "代码签名"
IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | { grep -i "everythingmac" || true; } | head -1 \
        | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]*[A-F0-9]+[[:space:]]+"(.*)"$/\1/')
fi

if [ -n "$IDENTITY" ]; then
    if codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null; then
        echo "✓ 已用证书 \"$IDENTITY\" 签名 (TCC 授权可跨重建/重启保留)"
    else
        codesign --force --sign - "$APP" 2>/dev/null || true
        echo "⚠ 证书 \"$IDENTITY\" 签名失败, 已退回 ad-hoc (TCC 授权将随重建失效)"
    fi
else
    codesign --force --sign - "$APP" 2>/dev/null || echo "⚠ ad-hoc 签名失败 (不影响本地运行)"
    echo "ℹ 未检测到自签名代码签名证书 — ad-hoc 签名下, 重建后需重新授权 FDA"
    echo "  消除弹窗: 钥匙串访问 → 证书助理 → 创建证书 → 名称 EverythingMac Local / 类型 代码签名, 然后重新构建"
fi

echo "✓ 构建完成: $(pwd)/$APP"
echo "  运行: open \"$APP\""
