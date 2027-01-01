#!/usr/bin/env bash
# Build, package and sign a release for the in-app updater:
#   dist/WhatsAppWork-<version>-universal.dmg
#   dist/WhatsAppWork-<version>-universal.dmg.sig   (Ed25519, base64)
# The version is MARKETING_VERSION in apps/macos/project.yml. Publishing is
# a separate, deliberate step: the command is printed at the end. See
# docs/releasing.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAC="$ROOT/apps/macos"
VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"$/\1/p' "$MAC/project.yml")"
BUILD="$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\(.*\)"$/\1/p' "$MAC/project.yml")"
[ -n "$VERSION" ] && [ -n "$BUILD" ] || {
  echo "release: MARKETING_VERSION / CURRENT_PROJECT_VERSION not found in project.yml" >&2; exit 1; }

# The published tag must name the code that was built, and CI must have seen
# it. Checked first: the build takes minutes.
cd "$ROOT"
COMMIT="$(git rev-parse HEAD)"
[ -z "$(git status --porcelain)" ] || {
  echo "release: the working tree has changes; commit or remove them first" >&2; exit 1; }
git fetch --quiet --tags origin main
git merge-base --is-ancestor "$COMMIT" origin/main || {
  echo "release: $COMMIT is not on origin/main yet" >&2; exit 1; }
! git rev-parse --quiet --verify "refs/tags/v$VERSION" >/dev/null || {
  echo "release: v$VERSION exists already; raise MARKETING_VERSION" >&2; exit 1; }
grep -qF "## [$VERSION]" CHANGELOG.md || {
  echo "release: CHANGELOG.md has no section for $VERSION" >&2; exit 1; }
LAST="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
if [ -n "$LAST" ]; then
  LAST_BUILD="$(git show "$LAST:apps/macos/project.yml" |
    sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\(.*\)"$/\1/p')"
  [ "$BUILD" -gt "${LAST_BUILD:-0}" ] || {
    echo "release: CURRENT_PROJECT_VERSION $BUILD is not above $LAST_BUILD ($LAST)" >&2; exit 1; }
fi

"$ROOT/scripts/build-core.sh"
if xcodebuild -version >/dev/null 2>&1; then
  if command -v xcodegen >/dev/null; then (cd "$MAC" && xcodegen generate); fi
  # project.yml is the source of truth even if the generated project is stale.
  (cd "$MAC" && xcodebuild -quiet -scheme WhatsAppWork -configuration Release \
    -derivedDataPath build/DerivedData-release \
    MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" build)
  APP="$MAC/build/DerivedData-release/Build/Products/Release/WhatsApp Work.app"
else
  echo "release: xcodebuild is not available, building with the Command Line Tools"
  APP="$MAC/build/clt-release/WhatsApp Work.app"
  "$ROOT/scripts/build-app-clt.sh" "$APP"
fi
PLIST="$APP/Contents/Info.plist"

# The app must carry this version and the public half of YOUR release key,
# or every installed copy would reject the update.
BUILT="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST")"
[ "$BUILT" = "$VERSION" ] || { echo "release: built $BUILT, expected $VERSION" >&2; exit 1; }
EMBEDDED="$(/usr/libexec/PlistBuddy -c 'Print WWUpdatePublicKey' "$PLIST")"
SIGNER="$(swift "$ROOT/scripts/release-key.swift" public)"
[ "$EMBEDDED" = "$SIGNER" ] || {
  echo "release: the app's WWUpdatePublicKey does not match your release key" >&2; exit 1; }
CORE="$("$APP/Contents/MacOS/whatsapp-core" -version)"
[ "$CORE" = "$VERSION" ] || {
  echo "release: the bundled core reports $CORE, expected $VERSION" >&2; exit 1; }
codesign --verify --deep --strict "$APP"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/WhatsApp Work.app"
ln -s /Applications "$STAGE/Applications"
mkdir -p "$ROOT/dist"
DMG="$ROOT/dist/WhatsAppWork-$VERSION-universal.dmg"
hdiutil create -quiet -volname "WhatsApp Work $VERSION" -srcfolder "$STAGE" \
  -format UDZO -ov "$DMG"
swift "$ROOT/scripts/release-key.swift" sign "$DMG" > "$DMG.sig"

echo "Built and signed WhatsApp Work $VERSION:"
echo "  $DMG"
echo "  $DMG.sig"
echo "Publish (the updater needs BOTH files on the release):"
echo "  gh release create v$VERSION \"$DMG\" \"$DMG.sig\" --target $COMMIT --title \"WhatsApp Work $VERSION\" --notes-file <notes.md>"
