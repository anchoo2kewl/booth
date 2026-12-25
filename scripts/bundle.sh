#!/bin/zsh
# Build Booth.app (ad-hoc signed) and install it to ~/Applications.
#   scripts/bundle.sh            build, bundle, install
#   scripts/bundle.sh --no-install   leave it at .build/Booth.app
set -euo pipefail
cd "${0:A:h}/.."
BIN=$(scripts/build.sh release | tail -1)
APP=.build/Booth.app
command rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
command cp -f "$BIN" "$APP/Contents/MacOS/Booth"
swiftc -O scripts/make-icon.swift -o .build/make-icon -sdk "$(xcrun --show-sdk-path)"
command rm -rf .build/Booth.iconset
.build/make-icon .build/Booth.iconset >/dev/null
iconutil -c icns .build/Booth.iconset -o "$APP/Contents/Resources/Booth.icns"
# The .boothmotion player Booth copies into the motion documents it creates (see docs/MOTION.md).
command cp -R Resources/motion-player "$APP/Contents/Resources/motion-player"
# BOOTH_VERSION (e.g. 0.1.0) or the latest v* tag sets the version the app shows; the build number is the commit.
SHORT=${BOOTH_VERSION:-$(git describe --tags --abbrev=0 --match "v*" 2>/dev/null | sed "s/^v//" || true)}
SHORT=${SHORT:-0.1.0}
VERSION=$(git describe --tags --always 2>/dev/null || echo "$SHORT")
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.anshumanbiswas.booth</string>
  <key>CFBundleName</key><string>Booth</string>
  <key>CFBundleDisplayName</key><string>Booth</string>
  <key>CFBundleExecutable</key><string>Booth</string>
  <key>CFBundleIconFile</key><string>Booth</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${SHORT}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSMicrophoneUsageDescription</key><string>Booth records your voice-over from the microphone.</string>
  <key>NSCameraUsageDescription</key><string>Stage records your camera alongside the screen.</string>
  <key>NSCameraUseContinuityCameraDeviceType</key><true/>
</dict>
</plist>
PLIST
# A stable identity keeps macOS privacy grants (screen recording, camera, input monitoring) across rebuilds;
# ad-hoc signatures change every build, so each rebuild would need the grants again.
# `find-identity -v` still lists revoked certificates (CSSMERR_...); macOS moves apps signed with one to the Trash as malware.
# Sign by hash: a replacement certificate can have the same name as the revoked one.
SIGN_ID=${BOOTH_SIGN_ID:-$(security find-identity -v -p codesigning | awk '!/CSSMERR/ && /Apple Development|Developer ID Application/ {print $2; exit}')}
codesign --force --sign "${SIGN_ID:--}" --timestamp=none "$APP"
if [[ ${1:-} != --no-install ]]; then
  mkdir -p ~/Applications
  command rm -rf ~/Applications/Booth.app
  command cp -R "$APP" ~/Applications/
  echo ~/Applications/Booth.app
else
  echo "$APP"
fi
