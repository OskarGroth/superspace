#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$SCRIPT_DIR"

SKIP_BUILD=0
WITH_ELECTRON=0
RELEASE_SIGN=0
for arg in "$@"; do
    case "$arg" in
        --no-build)
            SKIP_BUILD=1
            ;;
        --with-electron)
            WITH_ELECTRON=1
            ;;
        --release)
            RELEASE_SIGN=1
            ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--no-build] [--with-electron] [--release]"
            echo "Packages apps/macos into dist/Superspace.app."
            echo "  --release   Sign inside-out with Developer ID + Hardened Runtime + secure timestamp."
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $arg" >&2
            echo "Usage: $(basename "$0") [--no-build] [--with-electron] [--release]" >&2
            exit 1
            ;;
    esac
done
if [[ "${SUPERSPACE_RELEASE:-0}" == "1" ]]; then
    RELEASE_SIGN=1
fi

APP_NAME="Superspace"
DIST_DIR="$SCRIPT_DIR/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
OSR_DIR="$RESOURCES_DIR/osr-helper"

BINARY_SRC="$SCRIPT_DIR/.build/release/superspace"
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
SDK_VER="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo "")"
stamp_host_sdk_version() {
    local target="$1"
    if [[ -n "$SDK_VER" ]] && command -v vtool >/dev/null 2>&1; then
        # Stamp host SDK version strictly BEFORE codesign so macOS 26/27 AppKit/SwiftUI controls
        # do not fall back to legacy macOS 14/15 compatibility metrics due to SwiftPM's `.macOS(.v14)`.
        vtool -set-build-version macos 14.0 "$SDK_VER" -replace -output "$target" "$target"
    fi
}

cp "$BINARY_SRC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
stamp_host_sdk_version "$MACOS_DIR/$APP_NAME"
if [ -f "$SWIFTUI_HOST_SRC" ]; then
    cp "$SWIFTUI_HOST_SRC" "$HELPERS_DIR/superspace-swiftui-host"
    chmod +x "$HELPERS_DIR/superspace-swiftui-host"
    stamp_host_sdk_version "$HELPERS_DIR/superspace-swiftui-host"
else
    echo "Warning: $SWIFTUI_HOST_SRC not found; bundling without isolated SwiftUI preview helper." >&2
fi
if [ -f "$SIM_HOST_SRC" ]; then
    cp "$SIM_HOST_SRC" "$HELPERS_DIR/superspace-sim-host"
    chmod +x "$HELPERS_DIR/superspace-sim-host"
    stamp_host_sdk_version "$HELPERS_DIR/superspace-sim-host"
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
    TMP_ICON_ROOT="$(mktemp -d /tmp/superspace-icon.XXXXXX)"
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
APP_VERSION="${SUPERSPACE_VERSION:-$(node -p "require('$REPO_ROOT/package.json').version" 2>/dev/null || echo "0.2.0")}"
APP_BUILD="${SUPERSPACE_BUILD_NUMBER:-$(git -C "$REPO_ROOT" rev-list --count HEAD 2>/dev/null || echo "2")}"
UPDATER_PUBKEY_FILE="$REPO_ROOT/tools/updater-public-ed25519-key.txt"
if [[ ! -f "$UPDATER_PUBKEY_FILE" ]]; then
    echo "Error: Missing updater public key file: $UPDATER_PUBKEY_FILE" >&2
    exit 1
fi
UPDATER_PUBKEY="$(tr -d '[:space:]' < "$UPDATER_PUBKEY_FILE")"
if [[ -z "$UPDATER_PUBKEY" ]]; then
    echo "Error: Updater public key file is empty: $UPDATER_PUBKEY_FILE" >&2
    exit 1
fi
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
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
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
    <string>Superspace uses ScreenCaptureKit to display live macOS app windows inside your Space and, only when you explicitly grant a session access, sends window frames strictly to your chosen local BYOS model provider (never to any Superspace server).</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Superspace uses strictly allowlisted read-only Apple Events (Finder selection, Safari current tab, Notes list, Calendar today) only when you explicitly grant a session access to that app.</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>SuperspaceUpdaterPublicEDKey</key>
    <string>${UPDATER_PUBKEY}</string>
</dict>
</plist>
EOF

ENTITLEMENTS_DIR="$SCRIPT_DIR/entitlements"
APP_ENTITLEMENTS="$ENTITLEMENTS_DIR/Superspace.entitlements"
SWIFTUI_HOST_ENTITLEMENTS="$ENTITLEMENTS_DIR/SwiftUIHost.entitlements"

SIGN_IDENTITY="${SUPERSPACE_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    if [[ "$RELEASE_SIGN" -eq 1 ]]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
            | awk -F'"' '/"Developer ID Application:/ { print $2; exit }')"
        if [[ -z "$SIGN_IDENTITY" ]]; then
            echo "Error: --release requires a 'Developer ID Application' signing identity (or SUPERSPACE_SIGN_IDENTITY)." >&2
            exit 1
        fi
    else
        SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
            | awk -F'"' '/"Apple Development:/ { print $2; exit }')"
    fi
fi

sign_macho_exec() {
    local target="$1"
    local entitlements="${2:-}"
    local args=(--force --sign "$SIGN_IDENTITY")
    if [[ "$RELEASE_SIGN" -eq 1 ]]; then
        args+=(--options runtime --timestamp)
    fi
    if [[ -n "$entitlements" && -f "$entitlements" ]]; then
        args+=(--entitlements "$entitlements")
    fi
    codesign "${args[@]}" "$target"
}

sign_macho_lib() {
    local target="$1"
    local args=(--force --sign "$SIGN_IDENTITY")
    if [[ "$RELEASE_SIGN" -eq 1 ]]; then
        args+=(--timestamp)
    fi
    codesign "${args[@]}" "$target"
}

if [[ -n "$SIGN_IDENTITY" ]]; then
    MODE_LABEL="stable TCC identity"
    if [[ "$RELEASE_SIGN" -eq 1 ]]; then
        MODE_LABEL="Developer ID + Hardened Runtime + timestamp"
    fi
    echo "[5/5] Signing $APP_DIR inside-out with '$SIGN_IDENTITY' ($MODE_LABEL)..."

    # 1. Nested Mach-O shared libraries / native addons
    if [ -f "$OSR_DIR/iosurface_sender.node" ]; then
        sign_macho_lib "$OSR_DIR/iosurface_sender.node"
    fi
    # 2. Nested helper executables (SwiftUI preview host gets disable-library-validation inside Seatbelt)
    if [ -f "$HELPERS_DIR/superspace-swiftui-host" ]; then
        sign_macho_exec "$HELPERS_DIR/superspace-swiftui-host" "$SWIFTUI_HOST_ENTITLEMENTS"
    fi
    if [ -f "$HELPERS_DIR/superspace-sim-host" ]; then
        sign_macho_exec "$HELPERS_DIR/superspace-sim-host"
    fi
    # 3. Main app bundle (strict Hardened Runtime + audio-input entitlement)
    sign_macho_exec "$APP_DIR" "$APP_ENTITLEMENTS"
else
    echo "[5/5] Ad-hoc signing $APP_DIR (set SUPERSPACE_SIGN_IDENTITY for persistent TCC permissions)..."
    codesign --force --deep --sign - "$APP_DIR"
fi

echo "Bundled: $APP_DIR (v${APP_VERSION} build ${APP_BUILD})"
