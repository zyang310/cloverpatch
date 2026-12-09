#!/bin/bash
# Builds "build/Clover Patch.app": release, universal (Apple Silicon + Intel), signed.
#   scripts/build-app.sh          build
#   scripts/build-app.sh --bake   re-bake every style's artwork from design/patch.dc.html first
#
# Signing: uses the first "Developer ID Application" identity in your keychain, with the
# hardened runtime and a secure timestamp (what notarization needs). Without one it signs
# ad-hoc, which runs on this Mac only.
#   SIGN_ID="Developer ID Application: Name (TEAMID)"   pick an identity
#   SIGN_ID=-                                           force ad-hoc
#   ARCHS="arm64"                                       build one architecture (faster)
#   VERSION=0.2 BUILD=2                                 version strings
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" == "--bake" ]]; then
  swift run -c release Bake
fi

ARCHS="${ARCHS:-arm64 x86_64}"
VERSION="${VERSION:-0.1}"
BUILD="${BUILD:-1}"
BUNDLE_ID="${BUNDLE_ID:-local.cloverpatch.CloverPatch}"

bins=()
for arch in $ARCHS; do
  swift build -c release --product CloverPatch --arch "$arch"
  bins+=(".build/$arch-apple-macosx/release/CloverPatch")
done

APP="build/Clover Patch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "${bins[@]}" -output "$APP/Contents/MacOS/CloverPatch"
cp -R Resources/styles "$APP/Contents/Resources/styles"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Clover Patch</string>
  <key>CFBundleDisplayName</key><string>Clover Patch</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>CloverPatch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.entertainment</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

if [[ -z "${SIGN_ID+x}" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)"
  SIGN_ID="${SIGN_ID:--}"
fi

if [[ "$SIGN_ID" == "-" ]]; then
  codesign --force --sign - "$APP"
  echo "built $APP (ad-hoc signed: runs on this Mac only)"
else
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
  codesign --verify --strict --deep "$APP"
  echo "built $APP (signed: $SIGN_ID)"
fi
