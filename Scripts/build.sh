#!/bin/bash
# Builds "VC Audio Guard.app" (Apple Silicon, ad-hoc signed) into build/.
#   Scripts/build.sh            full build (Swift, extensions, Safari extension)
#   SKIP_SAFARI=1 Scripts/build.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
APP="$ROOT/build/VC Audio Guard.app"
cd "$ROOT"

echo "▸ Swift (release, arm64)"
swift build -c release --arch arm64 -Xswiftc -warnings-as-errors >/dev/null
BIN="$(swift build -c release --arch arm64 --show-bin-path)"

echo "▸ Browser extensions"
( cd Extensions && { [ -d node_modules ] || npm ci --no-audit --no-fund >/dev/null; } && npm run --silent build >/dev/null )

if [ "${SKIP_SAFARI:-0}" != "1" ]; then
  echo "▸ Safari extension"
  Scripts/build-safari.sh >/dev/null
fi

if [ ! -f Resources/AppIcon.icns ]; then
  echo "▸ Icons"
  swift Scripts/make-icons.swift build/AppIcon.iconset Extensions/icons >/dev/null
  iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
fi

echo "▸ Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Extensions" "$APP/Contents/Library/LaunchAgents"
for exe in VCAudioGuard VCAGWatchdog vcag-nmhost vcagctl; do cp "$BIN/$exe" "$APP/Contents/MacOS/"; done
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp -R Extensions/dist/chromium Extensions/dist/firefox "$APP/Contents/Resources/Extensions/"
cp README.md "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>VC Audio Guard</string>
  <key>CFBundleExecutable</key><string>VCAudioGuard</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>app.vcaudioguard.VCAudioGuard</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>VC Audio Guard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>Runs locally. No analytics, no network.</string>
</dict>
</plist>
PLIST

cat > "$APP/Contents/Library/LaunchAgents/app.vcaudioguard.watchdog.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>app.vcaudioguard.watchdog</string>
  <key>BundleProgram</key><string>Contents/MacOS/VCAGWatchdog</string>
  <key>AssociatedBundleIdentifiers</key><array><string>app.vcaudioguard.VCAudioGuard</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>1</integer>
  <key>ProcessType</key><string>Background</string>
</dict>
</plist>
PLIST

if [ -d "build/safari/VCAGSafari Extension.appex" ]; then
  mkdir -p "$APP/Contents/PlugIns"
  cp -R "build/safari/VCAGSafari Extension.appex" "$APP/Contents/PlugIns/"
fi

echo "▸ Signing (ad-hoc)"
for exe in VCAGWatchdog vcag-nmhost vcagctl; do
  codesign --force --sign - --identifier "app.vcaudioguard.$exe" "$APP/Contents/MacOS/$exe"
done
if [ -d "$APP/Contents/PlugIns/VCAGSafari Extension.appex" ]; then
  codesign --force --sign - --entitlements Sources/SafariExtension/SafariExtension.entitlements \
    "$APP/Contents/PlugIns/VCAGSafari Extension.appex"
fi
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "✓ $APP"
