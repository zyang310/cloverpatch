#!/bin/bash
# Builds "build/Clover Patch.app" (release, ad-hoc signed).
#   scripts/build-app.sh          build
#   scripts/build-app.sh --bake   re-bake every style's artwork from design/patch.dc.html first
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" == "--bake" ]]; then
  swift run -c release Bake
fi

swift build -c release --product CloverPatch

APP="build/Clover Patch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/CloverPatch "$APP/Contents/MacOS/CloverPatch"
cp -R Resources/styles "$APP/Contents/Resources/styles"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Clover Patch</string>
  <key>CFBundleDisplayName</key><string>Clover Patch</string>
  <key>CFBundleIdentifier</key><string>local.cloverpatch.CloverPatch</string>
  <key>CFBundleExecutable</key><string>CloverPatch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" >/dev/null
echo "built $APP"
