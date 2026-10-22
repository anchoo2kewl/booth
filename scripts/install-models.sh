#!/bin/zsh
# Install what Booth needs beyond the app itself:
#   whisper-cli (Homebrew whisper-cpp) and a whisper model, for transcription and fit checks;
#   deep-filter (DeepFilterNet 3), for the optional enhancer stage.
#   scripts/install-models.sh            base.en model (148 MB)
#   scripts/install-models.sh small      small.en model (488 MB): better word timings, slower
set -euo pipefail
SUPPORT=~/Library/Application\ Support/Booth
MODELS=$SUPPORT/models
mkdir -p "$MODELS"

if ! command -v whisper-cli >/dev/null; then
  echo "Installing whisper-cpp…"
  brew install whisper-cpp
fi

MODEL=ggml-${1:-base}.en.bin
if [[ ! -f $MODELS/$MODEL ]]; then
  echo "Downloading $MODEL…"
  curl -fL --progress-bar -o "$MODELS/$MODEL.part" "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$MODEL"
  mv "$MODELS/$MODEL.part" "$MODELS/$MODEL"
fi

DF_VERSION=0.5.6
if [[ ! -x $SUPPORT/deep-filter ]] && ! command -v deep-filter >/dev/null; then
  ARCH=$([[ $(uname -m) == arm64 ]] && echo aarch64 || echo x86_64)
  echo "Downloading deep-filter $DF_VERSION…"
  curl -fL --progress-bar -o "$SUPPORT/deep-filter" \
    "https://github.com/Rikorose/DeepFilterNet/releases/download/v$DF_VERSION/deep-filter-$DF_VERSION-$ARCH-apple-darwin"
  chmod +x "$SUPPORT/deep-filter"
  xattr -d com.apple.quarantine "$SUPPORT/deep-filter" 2>/dev/null || true
fi

echo "whisper-cli: $(command -v whisper-cli)"
echo "model:       $MODELS/$MODEL"
echo "deep-filter: $(command -v deep-filter || echo "$SUPPORT/deep-filter")"
