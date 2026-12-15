#!/bin/bash
# Builds the Safari web extension (.appex) to embed in VC Audio Guard.app.
# Generates the Xcode project with Apple's converter, swaps in our handler, and
# builds only the extension target, ad-hoc signed. Output: build/safari/VCAGSafari Extension.appex
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GEN="$ROOT/build/safari-gen"
OUT="$ROOT/build/safari"
rm -rf "$GEN" "$OUT"
xcrun safari-web-extension-converter "$ROOT/Extensions/dist/safari" --project-location "$GEN" \
  --app-name VCAGSafari --bundle-identifier app.vcaudioguard.VCAudioGuard --macos-only --swift --no-open --no-prompt --force >/dev/null
PROJ="$GEN/VCAGSafari"
cp "$ROOT/Sources/SafariExtension/SafariWebExtensionHandler.swift" "$PROJ/VCAGSafari Extension/SafariWebExtensionHandler.swift"
xcodebuild -project "$PROJ/VCAGSafari.xcodeproj" -target "VCAGSafari Extension" -configuration Release \
  -arch arm64 ONLY_ACTIVE_ARCH=YES MACOSX_DEPLOYMENT_TARGET=14.0 \
  PRODUCT_BUNDLE_IDENTIFIER=app.vcaudioguard.VCAudioGuard.SafariExtension \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  SYMROOT="$GEN/build" -quiet
mkdir -p "$OUT"
cp -R "$GEN/build/Release/VCAGSafari Extension.appex" "$OUT/"
codesign --force --sign - --entitlements "$ROOT/Sources/SafariExtension/SafariExtension.entitlements" \
  "$OUT/VCAGSafari Extension.appex"
echo "Built $OUT/VCAGSafari Extension.appex"
