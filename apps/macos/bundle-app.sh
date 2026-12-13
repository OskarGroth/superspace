#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$SCRIPT_DIR"

SKIP_BUILD=0
WITH_ELECTRON=0
for arg in "$@"; do
    case "$arg" in
        --no-build)
            SKIP_BUILD=1
            ;;
        --with-electron)
            WITH_ELECTRON=1
            ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--no-build] [--with-electron]"
            echo "Packages apps/macos into dist/Superspace.app."
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $arg" >&2
            echo "Usage: $(basename "$0") [--no-build] [--with-electron]" >&2
            exit 1
            ;;
    esac
done

APP_NAME="Superspace"
DIST_DIR="$SCRIPT_DIR/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
OSR_DIR="$RESOURCES_DIR/osr-helper"

BINARY_SRC="$SCRIPT_DIR/.build/release/superspace-metal"
SWIFTUI_HOST_SRC="$SCRIPT_DIR/.build/release/superspace-swiftui-host"
SIM_HOST_SRC="$SCRIPT_DIR/.build/release/superspace-sim-host"
METALLIB_SRC="$SCRIPT_DIR/.build/release/Shaders.metallib"
OSR_MAIN_SRC="$SCRIPT_DIR/osr-helper/main.mjs"
OSR_SANDBOX_SRC="$SCRIPT_DIR/osr-helper/visual-sandbox.mjs"
OSR_NODE_SRC="$SCRIPT_DIR/osr-helper/iosurface_sender.node"

DESKTOP_ASSETS_DIR="$REPO_ROOT/desktop/assets"
ICON_ICNS_SRC="$DESKTOP_ASSETS_DIR/icon.icns"
ASSETS_CAR_SRC="$DESKTOP_ASSETS_DIR/Assets.car"
ICON_PNG_FALLBACK=""
for candidate in \
    "$DESKTOP_ASSETS_DIR/dock-icon-dark.png" \
    "$REPO_ROOT/desktop/dock-icon-dark.png" \
    "$REPO_ROOT/desktop/icon-source.png"; do
    if [ -f "$candidate" ]; then
        ICON_PNG_FALLBACK="$candidate"
        break
    fi
done

TMP_ICON_ROOT=""
cleanup() {
    if [ -n "$TMP_ICON_ROOT" ] && [ -d "$TMP_ICON_ROOT" ]; then
        rm -rf "$TMP_ICON_ROOT"
    fi
}
trap cleanup EXIT

if [ "$SKIP_BUILD" -eq 0 ]; then
    echo "[1/5] Building release binary, shaders, and OSR helper..."
    "$SCRIPT_DIR/build.sh"
else
    echo "[1/5] Skipping build (--no-build)..."
fi

for required in "$BINARY_SRC" "$METALLIB_SRC" "$OSR_MAIN_SRC" "$OSR_SANDBOX_SRC"; do
    if [ ! -f "$required" ]; then
        echo "Error: Missing required artifact: $required" >&2
        echo "Run ./build.sh (or omit --no-build) first." >&2
        exit 1
    fi
done

echo "[2/5] Creating bundle skeleton at $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$HELPERS_DIR" "$RESOURCES_DIR" "$OSR_DIR"

echo "[3/5] Copying binary, SwiftUI host helper, Metal shaders, OSR helper, and app icon..."
cp "$BINARY_SRC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
if [ -f "$SWIFTUI_HOST_SRC" ]; then
    cp "$SWIFTUI_HOST_SRC" "$HELPERS_DIR/superspace-swiftui-host"
    chmod +x "$HELPERS_DIR/superspace-swiftui-host"
else
    echo "Warning: $SWIFTUI_HOST_SRC not found; bundling without isolated SwiftUI preview helper." >&2
fi
if [ -f "$SIM_HOST_SRC" ]; then
    cp "$SIM_HOST_SRC" "$HELPERS_DIR/superspace-sim-host"
    chmod +x "$HELPERS_DIR/superspace-sim-host"
else
    echo "Warning: $SIM_HOST_SRC not found; bundling without headless Simulator helper." >&2
fi
cp "$METALLIB_SRC" "$RESOURCES_DIR/Shaders.metallib"
cp "$OSR_MAIN_SRC" "$OSR_DIR/main.mjs"
cp "$OSR_SANDBOX_SRC" "$OSR_DIR/visual-sandbox.mjs"
if [ -f "$OSR_NODE_SRC" ]; then
    cp "$OSR_NODE_SRC" "$OSR_DIR/iosurface_sender.node"
else
    echo "Warning: $OSR_NODE_SRC not found; bundling without native IOSurface sender." >&2
fi

if [ "$WITH_ELECTRON" -eq 1 ]; then
    ELECTRON_APP_SRC="$REPO_ROOT/desktop/node_modules/electron/dist/Electron.app"
    if [ -d "$ELECTRON_APP_SRC" ]; then
        echo "Embedding Electron.app OSR helper runtime into Contents/Resources/Electron.app..."
        ditto "$ELECTRON_APP_SRC" "$RESOURCES_DIR/Electron.app"
    else
        echo "Warning: $ELECTRON_APP_SRC not found; skipping --with-electron." >&2
    fi
fi

HAS_ASSETS_CAR=0
if [ -f "$ICON_ICNS_SRC" ]; then
    cp "$ICON_ICNS_SRC" "$RESOURCES_DIR/AppIcon.icns"
    if [ -f "$ASSETS_CAR_SRC" ]; then
        cp "$ASSETS_CAR_SRC" "$RESOURCES_DIR/Assets.car"
        HAS_ASSETS_CAR=1
    fi
elif [ -n "$ICON_PNG_FALLBACK" ]; then
    echo "Generating AppIcon.icns from $ICON_PNG_FALLBACK via iconutil..."
    TMP_ICON_ROOT="$(mktemp -d /tmp/superspace-metal-icon.XXXXXX)"
    TMP_ICONSET="$TMP_ICON_ROOT/AppIcon.iconset"
    mkdir -p "$TMP_ICONSET"
    for spec in \
        "16 icon_16x16.png" \
        "32 icon_16x16@2x.png" \
        "32 icon_32x32.png" \
        "64 icon_32x32@2x.png" \
        "128 icon_128x128.png" \
        "256 icon_128x128@2x.png" \
        "256 icon_256x256.png" \
        "512 icon_256x256@2x.png" \
        "512 icon_512x512.png" \
        "1024 icon_512x512@2x.png"; do
        size="${spec%% *}"
        name="${spec#* }"
        sips -z "$size" "$size" "$ICON_PNG_FALLBACK" --out "$TMP_ICONSET/$name" >/dev/null
    done
    iconutil -c icns "$TMP_ICONSET" -o "$RESOURCES_DIR/AppIcon.icns"
else
    echo "Warning: No icon asset found under desktop/; bundle will use default macOS icon." >&2
fi

echo "[4/5] Writing Contents/Info.plist..."
ICON_NAME_XML=""
if [ "$HAS_ASSETS_CAR" -eq 1 ]; then
    ICON_NAME_XML="    <key>CFBundleIconName</key>
    <string>Superspace</string>
"
fi

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Superspace</string>
    <key>CFBundleExecutable</key>
    <string>Superspace</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
${ICON_NAME_XML}    <key>CFBundleIdentifier</key>
    <string>sh.superspace.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Superspace</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Superspace uses your microphone for local-first voice dictation transcribed strictly on your own Superspace host.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Superspace uses on-device Apple Neural Engine speech recognition for realtime voice dictation and optional local wake-phrase listening. Audio never leaves your Mac.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Superspace uses ScreenCaptureKit to stream live macOS app windows directly inside your local Space canvas. Video frames stay strictly in local GPU memory and never leave your Mac.</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

# Prefer an explicit SUPERSPACE_SIGN_IDENTITY, otherwise auto-select the first valid local
# "Apple Development" certificate so macOS TCC permissions (Screen Recording, Mic, Speech)
# bind to a stable Team ID + Bundle ID instead of breaking on every ad-hoc rebuild.
SIGN_IDENTITY="${SUPERSPACE_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/"Apple Development:/ { print $2; exit }')"
fi
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "[5/5] Signing $APP_DIR with '$SIGN_IDENTITY' (stable TCC identity)..."
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
else
  echo "[5/5] Ad-hoc signing $APP_DIR (set SUPERSPACE_SIGN_IDENTITY for persistent TCC permissions)..."
  codesign --force --deep --sign - "$APP_DIR"
fi

echo "Bundled: $APP_DIR"
