#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This script packages a macOS .app bundle and must run on macOS." >&2
  exit 1
fi

ARCHS=(--arch arm64 --arch x86_64) # one binary for Apple silicon and Intel
swift build -c release "${ARCHS[@]}" --product AnyPods
BIN="$(swift build -c release "${ARCHS[@]}" --show-bin-path)/AnyPods"
APP="$ROOT/dist/AnyPods.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/AnyPods"
cp "$ROOT/Scripts/Info.plist" "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp "$ROOT/Scripts/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
RES_BUNDLE="$(dirname "$BIN")/AnyPods_AnyPodsCore.bundle"
if [[ -d "$RES_BUNDLE" ]]; then
  cp -R "$RES_BUNDLE" "$APP/Contents/Resources/"
fi
codesign --force --sign - "$APP"
echo "Created $APP (ad-hoc signed; not notarized)."

# A zip for GitHub Releases, plus its checksum.
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$ROOT/Scripts/Info.plist")"
ZIP="$ROOT/dist/AnyPods-$VERSION-macOS.zip"
rm -f "$ZIP" "$ZIP.sha256"
ditto -c -k --keepParent --norsrc --noextattr --noacl "$APP" "$ZIP"
(cd "$ROOT/dist" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
echo "Created $ZIP"

# A disk image: the app next to an Applications shortcut, so installing is one drag.
DMG="$ROOT/dist/AnyPods-$VERSION-macOS.dmg"
STAGE="$(mktemp -d "$ROOT/dist/.dmg.XXXXXX")"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG" "$DMG.sha256"
hdiutil create -volname "AnyPods" -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --force --sign - "$DMG" >/dev/null 2>&1 || true
(cd "$ROOT/dist" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Created $DMG"
