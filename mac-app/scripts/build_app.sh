#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAC_APP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$MAC_APP_DIR/.." && pwd)"

echo "[1/4] Cross-compiling glasses-agent (ARM64 static UHID daemon)..."
make -C "$REPO_ROOT/glasses-agent"

echo "[2/4] Building DSWorkspaceApp (Swift release)..."
cd "$MAC_APP_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/DSWorkspaceApp"
APP_BUNDLE="$MAC_APP_DIR/build/DSWorkspace.app"
CONTENTS="$APP_BUNDLE/Contents"

echo "[3/4] Assembling $APP_BUNDLE ..."
rm -rf "$APP_BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

cp "$BIN_PATH" "$CONTENTS/MacOS/DSWorkspaceApp"
cp "$REPO_ROOT/glasses-agent/build/ds-glasses-agent-arm64" "$CONTENTS/Resources/ds-glasses-agent-arm64"
cp "$REPO_ROOT/glasses-agent/build/dsw-bridge.jar" "$CONTENTS/Resources/dsw-bridge.jar"
chmod +x "$CONTENTS/MacOS/DSWorkspaceApp" "$CONTENTS/Resources/ds-glasses-agent-arm64"

cat > "$CONTENTS/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>DSWorkspaceApp</string>
    <key>CFBundleIdentifier</key>
    <string>dev.dsworkspace.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DSWorkspace</string>
    <key>CFBundleDisplayName</key>
    <string>DSWorkspace</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>ds-workspace 需要访问局域网以低延迟直连 INMO Future AR 眼镜。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>ds-workspace 需要屏幕录制权限以将 Mac 虚拟扩展屏和 RustDesk 远程桌面窗口低延迟串流到 6DoF 空间眼镜。</string>
</dict>
</plist>
EOF

# Pick a stable local signing identity if available so macOS TCC Accessibility
# permissions persist across rebuilds (ad-hoc signing changes CDHash every build).
SIGN_IDENTITY="${DSW_CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(
        security find-identity -v -p codesigning 2>/dev/null \
            | awk '/Developer ID Application|Apple Development/ { print $2; exit }'
    )"
fi

if [ -n "$SIGN_IDENTITY" ]; then
    echo "[4/4] Signing $APP_BUNDLE with local identity $SIGN_IDENTITY ..."
    if ! codesign --force --sign "$SIGN_IDENTITY" --identifier dev.dsworkspace.mac "$APP_BUNDLE"; then
        echo "Warning: local identity signing failed, falling back to ad-hoc signing."
        codesign --force --sign - --identifier dev.dsworkspace.mac "$APP_BUNDLE"
    fi
else
    echo "[4/4] Ad-hoc signing $APP_BUNDLE (no local Apple Development identity found) ..."
    codesign --force --sign - --identifier dev.dsworkspace.mac "$APP_BUNDLE"
fi

echo "Done: $APP_BUNDLE"
