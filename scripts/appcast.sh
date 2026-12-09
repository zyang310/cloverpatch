#!/bin/bash
# Writes docs/appcast.xml, the feed the app checks for updates, pointing at the DMG of this version
# on its GitHub release (tag v<VERSION>), signed with your Sparkle key.
#   VERSION=0.3 BUILD=3 scripts/appcast.sh          (scripts/notarize.sh runs it for you)
#   NOTES="<p>What changed</p>"                      optional release notes, HTML
#
# One-time setup: make a signing key (kept in your login keychain; back it up with -x) and save
# the public half where the build finds it:
#   .build/artifacts/sparkle/Sparkle/bin/generate_keys
#   .build/artifacts/sparkle/Sparkle/bin/generate_keys -p > Resources/sparkle-public-key.txt
#
# Release order: upload the DMG to the GitHub release first, then push docs/appcast.xml.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${VERSION:?set VERSION, e.g. VERSION=0.3}"
: "${BUILD:?set BUILD, e.g. BUILD=3 (must be higher than the last release)}"
DMG="build/Clover-Patch-$VERSION.dmg"
[[ -f "$DMG" ]] || { echo "no $DMG; run scripts/notarize.sh first" >&2; exit 1; }
[[ -x .build/artifacts/sparkle/Sparkle/bin/sign_update ]] || swift package resolve
SIG="$(.build/artifacts/sparkle/Sparkle/bin/sign_update "$DMG")"   # sparkle:edSignature="…" length="…"
URL="https://github.com/zyang310/cloverpatch/releases/download/v$VERSION/Clover-Patch-$VERSION.dmg"
DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

cat > docs/appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Clover Patch</title>
    <link>https://cloverpatch.garden/</link>
    <item>
      <title>Clover Patch $VERSION</title>
      <pubDate>$DATE</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[${NOTES:-}]]></description>
      <enclosure url="$URL" $SIG type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML
echo "wrote docs/appcast.xml for $VERSION ($BUILD): upload $DMG to release v$VERSION, then push docs/appcast.xml"
