#!/bin/bash
# Builds, notarizes and staples Clover Patch, then wraps it in a notarized, stapled DMG:
#   build/Clover Patch.app       (stapled; zip it or copy it anywhere)
#   build/Clover-Patch-<v>.dmg   (stapled; the file to hand out)
#
# One-time setup: save your notary credentials in the keychain under a profile name
# (an app-specific password from account.apple.com, or an App Store Connect API key):
#   xcrun notarytool store-credentials cloverpatch --apple-id you@example.com --team-id TEAMID
#
#   scripts/notarize.sh                    uses profile "cloverpatch"
#   NOTARY_PROFILE=other scripts/notarize.sh
#   VERSION=0.2 BUILD=2 scripts/notarize.sh
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILE="${NOTARY_PROFILE:-cloverpatch}"
VERSION="${VERSION:-0.1}"
export VERSION

if [[ -z "${SIGN_ID:-}" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)"
fi
if [[ -z "$SIGN_ID" || "$SIGN_ID" == "-" ]]; then
  echo "No \"Developer ID Application\" certificate in the keychain; notarization needs one." >&2
  exit 1
fi
export SIGN_ID

if ! check="$(xcrun notarytool history --keychain-profile "$PROFILE" 2>&1)"; then
  if grep -q "No Keychain password item" <<<"$check"; then
    echo "No notary credentials saved as \"$PROFILE\". Run once:" >&2
    echo "  xcrun notarytool store-credentials $PROFILE --team-id <TEAMID>" >&2
  else
    echo "Apple's notary service refused the saved credentials:" >&2
    echo "$check" >&2
  fi
  exit 1
fi

scripts/build-app.sh

APP="build/Clover Patch.app"
ZIP="build/Clover Patch.zip"
DMG="build/Clover-Patch-$VERSION.dmg"

submit() {
  local out id
  out="$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json)"
  echo "$out"
  id="$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' <<<"$out" | head -1)"
  if ! grep -q '"status" *: *"Accepted"' <<<"$out"; then
    echo "Notarization was not accepted. Log:" >&2
    [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2
    exit 1
  fi
}

echo "== notarizing the app"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
submit "$ZIP"
rm -f "$ZIP"
xcrun stapler staple "$APP"

echo "== building and notarizing the DMG"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "Clover Patch" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
submit "$DMG"
xcrun stapler staple "$DMG"

echo "== Gatekeeper check"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
echo "done: $DMG"

if [[ -s Resources/sparkle-public-key.txt ]]; then
  BUILD="${BUILD:-1}" scripts/appcast.sh
fi
