#!/usr/bin/env bash
# Sync or install Superspace.app on a secondary Mac (e.g., MacBook) directly from your
# Superspace host over Tailscale.
#
# Usage:
#   ./sync-desktop-macbook.sh https://your-host.tailnet.ts.net [--full]
#
# Fast path (default when /Applications/Superspace.app already exists):
#   Downloads only the ~32 KB Electron shell JS files (main.mjs, preload.cjs, offline.html),
#   re-signs, and relaunches Superspace.app in ~1 second.
# Full path (first install or --full when Electron runtime version changes):
#   Downloads Superspace-macOS.zip from your host over Tailscale and replaces /Applications/Superspace.app.

set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

HOST_URL="${1:-}"
MODE="${2:-auto}"

if [[ -z "$HOST_URL" ]]; then
  echo "Usage: $0 https://<your-mac>.ts.net [--full]" >&2
  exit 1
fi

HOST_URL="${HOST_URL%/}"
if [[ ! "$HOST_URL" =~ ^https://[^/]+\.ts\.net$ && ! "$HOST_URL" =~ ^http://(localhost|127\.0\.0\.1)(:[0-9]+)?$ ]]; then
  echo "Refusing non-Tailscale / non-localhost host URL: $HOST_URL" >&2
  exit 1
fi

APP_PATH="/Applications/Superspace.app"
APP_RES_DIR="$APP_PATH/Contents/Resources/app"
STATE_DIR="$HOME/Library/Application Support/Superspace"
TARGET_FILE="$STATE_DIR/desktop-target.json"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
printf '{\n  "url": "%s"\n}\n' "$HOST_URL" > "$TARGET_FILE"
chmod 600 "$TARGET_FILE"

if [[ "$MODE" == "--full" || ! -d "$APP_PATH" ]]; then
  echo "Installing full Superspace.app from $HOST_URL..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  curl -fSL --progress-bar "$HOST_URL/api/desktop/app.zip" -o "$TMP_DIR/Superspace-macOS.zip"
  osascript -e 'tell application "Superspace" to quit' >/dev/null 2>&1 || true
  sleep 0.5
  ditto -x -k "$TMP_DIR/Superspace-macOS.zip" "$TMP_DIR/extracted"
  rm -rf "$APP_PATH"
  ditto "$TMP_DIR/extracted/Superspace.app" "$APP_PATH"
  xattr -dr com.apple.quarantine "$APP_PATH" >/dev/null 2>&1 || true
  codesign --force --deep --sign - "$APP_PATH" >/dev/null
  open -a "$APP_PATH"
  echo "Installed and launched $APP_PATH -> $HOST_URL"
  exit 0
fi

echo "Fast-syncing desktop shell (~32 KB) from $HOST_URL..."
TMP_JSON="$(mktemp)"
trap 'rm -f "$TMP_JSON"' EXIT
curl -fsSL "$HOST_URL/api/desktop/shell.json" -o "$TMP_JSON"

osascript -e 'tell application "Superspace" to quit' >/dev/null 2>&1 || true
sleep 0.4

node -e '
  const fs = require("node:fs");
  const path = require("node:path");
  const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  const outDir = process.argv[2];
  fs.mkdirSync(path.join(outDir, "assets"), { recursive: true });
  for (const [name, content] of Object.entries(data.files || {})) {
    if (name.includes("..") || name.startsWith("/")) continue;
    const dest = path.join(outDir, name);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, content, "utf8");
  }
  for (const [name, b64] of Object.entries(data.binaryFiles || {})) {
    if (name.includes("..") || name.startsWith("/")) continue;
    const dest = path.join(outDir, name);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.writeFileSync(dest, Buffer.from(b64, "base64"));
  }
  if (typeof data.iconIcns === "string" && data.iconIcns.length > 0) {
    fs.writeFileSync(path.resolve(outDir, "..", "Superspace.icns"), Buffer.from(data.iconIcns, "base64"));
  }
  if (typeof data.assetsCar === "string" && data.assetsCar.length > 0) {
    fs.writeFileSync(path.resolve(outDir, "..", "Assets.car"), Buffer.from(data.assetsCar, "base64"));
  }
' "$TMP_JSON" "$APP_RES_DIR"

if [[ -f "$APP_PATH/Contents/Resources/Assets.car" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIconName Superspace" "$APP_PATH/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string Superspace" "$APP_PATH/Contents/Info.plist"
fi

touch "$APP_PATH"
codesign --force --deep --sign - "$APP_PATH" >/dev/null
open -a "$APP_PATH"
echo "Updated and relaunched $APP_PATH -> $HOST_URL"
