#!/usr/bin/env bash
# Build the Release app without Xcode, using only the Command Line Tools:
#   ./scripts/build-app-clt.sh <output WhatsApp Work.app>
# Run scripts/build-core.sh first. release.sh uses this when xcodebuild is
# not available. Settings come from apps/macos/project.yml; the compiler
# flags mirror Xcode's Release configuration. There is no dSYM, and the unit
# tests still need Xcode (CI runs them).
set -euo pipefail
APP=${1:?usage: build-app-clt.sh <output WhatsApp Work.app>}
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAC="$ROOT/apps/macos"
SRC="$MAC/WhatsAppWork"

setting() {
  local value
  value="$(sed -n "s/^ *$1: *\"\{0,1\}\([^\"]*\)\"\{0,1\}\$/\1/p" "$MAC/project.yml" | head -1)"
  [ -n "$value" ] || { echo "build-app-clt: $1 not found in project.yml" >&2; return 1; }
  printf '%s' "$value"
}
VERSION="$(setting MARKETING_VERSION)"
BUILD="$(setting CURRENT_PROJECT_VERSION)"
BUNDLE_ID="$(setting PRODUCT_BUNDLE_IDENTIFIER)"
EXECUTABLE="$(setting EXECUTABLE_NAME)"
MODULE="$(setting PRODUCT_MODULE_NAME)"
MIN_MACOS="$(setting MACOSX_DEPLOYMENT_TARGET)"
SWIFT_LANG="$(setting SWIFT_VERSION)"

# swiftc only compiles Swift. Anything Xcode would process or copy (asset
# catalogs, string tables, entitlements) must stop the build here instead of
# going missing from the app.
EXTRA="$(find "$SRC" -type f ! -name '*.swift' ! -name .DS_Store \
  ! -path "$SRC/Info.plist" ! -path "$SRC/Resources/AppIcon.icns")"
[ -z "$EXTRA" ] || {
  echo "build-app-clt: cannot build these without Xcode (or teach this script to):" >&2
  echo "$EXTRA" >&2; exit 1; }

SDK="$(xcrun --sdk macosx --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
WORK="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$WORK"' EXIT

echo "== $EXECUTABLE $VERSION ($BUILD), macOS SDK $SDK_VERSION: x86_64 + arm64 =="
SOURCES=()
while IFS= read -r -d '' file; do SOURCES+=("$file"); done \
  < <(find "$SRC" -name '*.swift' -print0)
PIDS=()
for arch in x86_64 arm64; do
  xcrun swiftc -module-name "$MODULE" -swift-version "${SWIFT_LANG%%.*}" \
    -target "$arch-apple-macosx$MIN_MACOS" -sdk "$SDK" \
    -O -whole-module-optimization -parse-as-library \
    -Xlinker -dead_strip -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$WORK/$arch" "${SOURCES[@]}" &
  PIDS+=($!)
done
for pid in "${PIDS[@]}"; do wait "$pid"; done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/$EXECUTABLE" "$WORK/x86_64" "$WORK/arm64"
cp "$SRC/Resources/AppIcon.icns" "$APP/Contents/Resources/"
printf 'APPL????' > "$APP/Contents/PkgInfo"

PLIST="$APP/Contents/Info.plist"
sed -e "s/\$(EXECUTABLE_NAME)/$EXECUTABLE/" \
  -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$BUNDLE_ID/" \
  -e "s/\$(MARKETING_VERSION)/$VERSION/" \
  -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD/" "$SRC/Info.plist" > "$PLIST"
if grep -n '\$(' "$PLIST" >&2; then
  echo "build-app-clt: Info.plist uses a build setting this script does not expand" >&2; exit 1
fi
plutil -insert CFBundleSupportedPlatforms -json '["MacOSX"]' "$PLIST"
plutil -insert DTPlatformName -string macosx "$PLIST"
plutil -insert DTSDKName -string "macosx$SDK_VERSION" "$PLIST"
plutil -convert binary1 "$PLIST"

# Same signing as the Xcode build: ad-hoc, hardened runtime on the app.
"$ROOT/scripts/bundle-core.sh" "$APP"
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/whatsapp-core"
codesign --force --sign - --options runtime --timestamp=none "$APP"
echo "Build OK ($VERSION) → $APP"
