#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DIST_DIR="$SCRIPT_DIR/dist"
DERIVED_DIR="$SCRIPT_DIR/.build-xcode"
INSTALL_DIR="$HOME/Library/Application Support/Superspace/tts-helper"

INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
  esac
done

echo "[1/3] Building superspace-tts-helper via xcodebuild (includes mlx.metallib)..."
cd "$SCRIPT_DIR"
xcodebuild \
  -scheme SuperspaceTTSHelper \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED_DIR" \
  build \
  | grep -E "(BUILD SUCCEEDED|BUILD FAILED|error:|SuperspaceTTSHelper|Linking|CompileMetal)" || true

PRODUCTS_DIR="$DERIVED_DIR/Build/Products/Release"
BIN_PATH="$PRODUCTS_DIR/superspace-tts-helper"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "[2/3] Staging executable, MLX Metal bundles, and Jarvis voice reference in $DIST_DIR..."
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR/Voices"
cp "$BIN_PATH" "$DIST_DIR/superspace-tts-helper"
chmod +x "$DIST_DIR/superspace-tts-helper"

# Copy MLX resource bundles / metallibs adjacent to the binary so Bundle.module & Cmlx find mlx.metallib
shopt -s nullglob
for item in "$PRODUCTS_DIR"/*.bundle "$PRODUCTS_DIR"/*.metallib; do
  cp -R "$item" "$DIST_DIR/"
done
if [[ -f "$SCRIPT_DIR/Voices/jarvis-ref.wav" ]]; then
  cp "$SCRIPT_DIR/Voices/jarvis-ref.wav" "$DIST_DIR/Voices/jarvis-ref.wav"
fi

echo "[3/3] Built: $DIST_DIR/superspace-tts-helper"
ls -lh "$DIST_DIR"

if [[ "$INSTALL" -eq 1 ]]; then
  mkdir -p "$INSTALL_DIR/Voices"
  rsync -a --delete --exclude 'Voices/' "$DIST_DIR/" "$INSTALL_DIR/"
  rsync -a "$DIST_DIR/Voices/" "$INSTALL_DIR/Voices/"
  echo "Installed to: $INSTALL_DIR (custom Voices preserved)"
fi
