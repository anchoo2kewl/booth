#!/bin/zsh
# Compile Booth with swiftc directly. SwiftPM (`swift build -c release`) works too where its toolchain is healthy;
# on Command Line Tools 27 its PackageDescription library fails to link, so this is the default path.
set -euo pipefail
cd "${0:A:h}/.."
CONFIG=${1:-release}
OUT=.build/$CONFIG
mkdir -p "$OUT"
FLAGS=(-O -Ounchecked)
[[ $CONFIG == debug ]] && FLAGS=(-Onone -g)
swiftc "${FLAGS[@]}" -swift-version 5 \
  -target arm64-apple-macos15.0 -sdk "$(xcrun --show-sdk-path)" \
  -module-name Booth \
  -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework Accelerate \
  -framework AVKit -framework SwiftUI -framework AppKit \
  $(find Sources/Booth -name '*.swift' | sort) \
  -o "$OUT/Booth"
echo "$OUT/Booth"
