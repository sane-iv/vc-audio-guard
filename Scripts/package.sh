#!/bin/bash
# Packages build/VC Audio Guard.app into dist/VC-Audio-Guard-<version>.dmg:
#   VC Audio Guard.app, Applications link, Read Me First, Browser Extensions/, Support/
# The window layout (background, icon positions) is written by dmgbuild (MIT), installed
# on first use into build/.venv-dmg; it is a build tool only and is not shipped.
#   NO_LAYOUT=1 Scripts/package.sh   plain DMG without the designed window
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/VC Audio Guard.app"
[ -d "$APP" ] || "$ROOT/Scripts/build.sh"
VERSION="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)"
BUILD="$(defaults read "$APP/Contents/Info.plist" CFBundleVersion)"
cd "$ROOT"

STAGE="$ROOT/build/dmg"
DMG="$ROOT/dist/VC-Audio-Guard-$VERSION.dmg"
rm -rf "$STAGE" && mkdir -p "$STAGE" "$ROOT/dist"

echo "▸ Staging"
cp -R "$APP" "$STAGE/"
python3 Scripts/md2rtf.py docs/INSTALL.md "$STAGE/Read Me First.rtf"

EXT="$STAGE/Browser Extensions"
mkdir -p "$EXT"
python3 Scripts/md2rtf.py docs/BROWSER-EXTENSIONS.md "$EXT/Install the Browser Extension.rtf"
( cd Extensions/dist/chromium && zip -qr -X "$EXT/VC Audio Guard for Chromium browsers $VERSION.zip" . )
( cd Extensions/dist/firefox && zip -qr -X "$EXT/VC Audio Guard for Firefox $VERSION (unsigned).xpi" . )
cat > "$EXT/Safari.txt" <<'TXT'
The Safari extension is built into VC Audio Guard.app; there is nothing to copy.
See "Install the Browser Extension" for the three steps to enable it in Safari.
TXT

SUP="$STAGE/Support"
mkdir -p "$SUP/Native Messaging"
cp "Scripts/dmg/Uninstall VC Audio Guard.command" "$SUP/"
python3 Scripts/md2rtf.py docs/UNINSTALL.md "$SUP/How to Uninstall.rtf"
python3 Scripts/md2rtf.py docs/TROUBLESHOOTING.md "$SUP/Troubleshooting.rtf"
python3 Scripts/md2rtf.py CHANGELOG.md "$SUP/Release Notes.rtf"
python3 Scripts/md2rtf.py docs/NATIVE-MESSAGING.md "$SUP/Native Messaging/About Native Messaging.rtf"
cp Scripts/dmg/chromium-manifest-template.json "$SUP/Native Messaging/app.vcaudioguard.host (Chromium browsers).json"
cp Scripts/dmg/firefox-manifest-template.json "$SUP/Native Messaging/app.vcaudioguard.host (Firefox).json"
printf 'VC Audio Guard %s (build %s)\nBuilt %s\n' "$VERSION" "$BUILD" "$(date -u +%Y-%m-%d)" > "$SUP/Version.txt"

rm -f "$DMG"
if [ "${NO_LAYOUT:-0}" != "1" ]; then
  echo "▸ Background"
  swift Scripts/make-dmg-background.swift build/dmg-art "$VERSION" >/dev/null
  tiffutil -cathidpicheck build/dmg-art/background.png build/dmg-art/background@2x.png -out build/dmg-art/background.tiff >/dev/null
  if [ ! -x build/.venv-dmg/bin/dmgbuild ]; then
    echo "▸ dmgbuild (first use)"
    python3 -m venv build/.venv-dmg
    build/.venv-dmg/bin/pip install -q "dmgbuild==2.0.0"
  fi
  echo "▸ Disk image (designed layout)"
  build/.venv-dmg/bin/dmgbuild -s Scripts/dmg/settings.py -D stage="$STAGE" -D art="$ROOT/build/dmg-art" \
    "VC Audio Guard $VERSION" "$DMG" >/dev/null
else
  ln -s /Applications "$STAGE/Applications"
  echo "▸ Disk image (plain)"
  hdiutil create -volname "VC Audio Guard $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
fi
hdiutil verify "$DMG" >/dev/null
shasum -a 256 "$DMG" | awk '{print $1}' > "$DMG.sha256"
echo "✓ $DMG ($(du -h "$DMG" | cut -f1)), sha256 $(cut -c1-16 "$DMG.sha256")…"
