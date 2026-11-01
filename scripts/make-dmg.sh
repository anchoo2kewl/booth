#!/bin/zsh
# Build a release Booth.app for Apple silicon and package it as a drag-to-Applications disk image.
#   scripts/make-dmg.sh 0.1.0     .build/Booth-0.1.0-arm64.dmg
# Signed ad-hoc (BOOTH_SIGN_ID overrides): it isn't notarized, so on first launch macOS asks to confirm it
# (right-click → Open, or System Settings → Privacy & Security → Open Anyway).
set -euo pipefail
cd "${0:A:h}/.."
VER=${1:?usage: scripts/make-dmg.sh <version>}
[[ $(uname -m) == arm64 ]] || { echo "build on Apple silicon"; exit 1; }
APP=$(BOOTH_VERSION=$VER BOOTH_SIGN_ID=${BOOTH_SIGN_ID:--} scripts/bundle.sh --no-install | tail -1)
lipo -archs "$APP/Contents/MacOS/Booth" | grep -qx arm64
STAGE=.build/dmg
command rm -rf "$STAGE"
mkdir -p "$STAGE"
command cp -R "$APP" "$STAGE/Booth.app"
ln -s /Applications "$STAGE/Applications"
DMG=.build/Booth-$VER-arm64.dmg
command rm -f "$DMG"
hdiutil create -volname "Booth $VER" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
command rm -rf "$STAGE"
shasum -a 256 "$DMG"
echo "$DMG"
