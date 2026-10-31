#!/bin/zsh
# Compile Booth with swiftc directly. SwiftPM (`swift build -c release`) works too where its toolchain is healthy;
# on Command Line Tools 27 its PackageDescription library fails to link, so this is the default path.
#   scripts/build.sh            release: whole-module, fastest code, slowest build (what bundle.sh ships)
#   scripts/build.sh dev        incremental: only changed files (and their dependents) recompile; use while iterating
#   scripts/build.sh debug      unoptimised with symbols
set -euo pipefail
cd "${0:A:h}/.."
CONFIG=${1:-release}
OUT=.build/$CONFIG
mkdir -p "$OUT"
SOURCES=($(find Sources/Booth -name '*.swift' | sort))
FLAGS=(-O -Ounchecked -whole-module-optimization)
case $CONFIG in
  debug) FLAGS=(-Onone -g) ;;
  dev)
    # Per-file objects plus swiftc's dependency records let it rebuild only what a change touches.
    OBJ=$OUT/obj
    mkdir -p "$OBJ"
    MAP=$OUT/output-file-map.json
    {
      print -n '{"": {"swift-dependencies": "'$OBJ'/module.swiftdeps"}'
      for f in $SOURCES; do
        b=$OBJ/${${f//\//_}%.swift}
        print -n ', "'$PWD/$f'": {"object": "'$b'.o", "swift-dependencies": "'$b'.swiftdeps", "dependencies": "'$b'.d"}'
      done
      print '}'
    } > "$MAP.tmp"
    cmp -s "$MAP.tmp" "$MAP" 2>/dev/null && command rm -f "$MAP.tmp" || mv -f "$MAP.tmp" "$MAP"
    SOURCES=(${SOURCES/#/$PWD/})
    FLAGS=(-O -incremental -enable-batch-mode -j "$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo 8)"
           -output-file-map "$MAP")
    ;;
esac
swiftc "${FLAGS[@]}" -swift-version 5 \
  -target arm64-apple-macos15.0 -sdk "$(xcrun --show-sdk-path)" \
  -module-name Booth \
  -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework Accelerate \
  -framework AVKit -framework SwiftUI -framework AppKit \
  "${SOURCES[@]}" \
  -o "$OUT/Booth"
echo "$OUT/Booth"
