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
#
# Auto-update (Sparkle): the app checks https://cloverpatch.garden/appcast.xml once a day when
# Resources/sparkle-public-key.txt holds your Sparkle public key (see scripts/appcast.sh).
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
SPARKLE=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"

SU_KEY="${SPARKLE_PUBLIC_KEY:-$(tr -d '[:space:]' < Resources/sparkle-public-key.txt 2>/dev/null || true)}"
UPDATES=""
if [[ -n "$SU_KEY" ]]; then
  UPDATES="  <key>SUFeedURL</key><string>https://cloverpatch.garden/appcast.xml</string>
  <key>SUPublicEDKey</key><string>$SU_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>"
else
  echo "note: no Resources/sparkle-public-key.txt, so this build won't check for updates" >&2
fi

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
$UPDATES
</dict>
</plist>
PLIST

if [[ -z "${SIGN_ID+x}" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)"
  SIGN_ID="${SIGN_ID:--}"
fi

if [[ "$SIGN_ID" == "-" ]]; then opts=(--sign -); else opts=(--options runtime --timestamp --sign "$SIGN_ID"); fi
sign() { codesign --force "${opts[@]}" "$@"; }
# Sparkle's parts first, inside out (as its documentation lists them), then the app
FW="$APP/Contents/Frameworks/Sparkle.framework"
sign "$FW/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
sign "$FW/Versions/B/Autoupdate"
sign "$FW/Versions/B/Updater.app"
sign "$FW"
sign "$APP"
codesign --verify --strict --deep "$APP"
if [[ "$SIGN_ID" == "-" ]]; then
  echo "built $APP (ad-hoc signed: runs on this Mac only)"
else
  echo "built $APP (signed: $SIGN_ID)"
fi
