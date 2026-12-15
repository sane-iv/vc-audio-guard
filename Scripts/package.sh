#!/bin/bash
# Packages build/VC Audio Guard.app into dist/VC-Audio-Guard-<version>.dmg
# (drag-to-Applications layout plus an install guide).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-1.0.0}"
APP="$ROOT/build/VC Audio Guard.app"
[ -d "$APP" ] || "$ROOT/Scripts/build.sh"

STAGE="$ROOT/build/dmg"
DMG="$ROOT/dist/VC-Audio-Guard-$VERSION.dmg"
rm -rf "$STAGE" && mkdir -p "$STAGE" "$ROOT/dist"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/Scripts/INSTALL.txt" "$STAGE/Read Me First.txt"

rm -f "$DMG"
hdiutil create -volname "VC Audio Guard" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null
echo "✓ $DMG ($(du -h "$DMG" | cut -f1))"
