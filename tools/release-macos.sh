#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MACOS_DIR="$REPO_ROOT/apps/macos"
DIST_DIR="$MACOS_DIR/dist"
APP_BUNDLE="$DIST_DIR/Superspace.app"
RELEASE_DIR="$DIST_DIR/release"
VERIFY_SCRIPT="$REPO_ROOT/tools/verify-release-artifact.sh"

SIGN_IDENTITY="${SUPERSPACE_SIGN_IDENTITY:-Developer ID Application: Cindori AB (ZQK6SX26CE)}"
NOTARY_PROFILE="${SUPERSPACE_NOTARY_PROFILE:-notarytool}"
GITHUB_REPO="${SUPERSPACE_GITHUB_REPO:-OskarGroth/superspace}"

SKIP_TESTS=0
SKIP_NOTARIZE=0
PUBLISH=0
ALLOW_DIRTY=0
NOTES_FILE=""

usage() {
    cat <<EOF
Usage: tools/release-macos.sh [options]

Builds, Developer ID signs (inside-out + Hardened Runtime), notarizes, staples,
packages (.dmg + .zip + SHA256SUMS.txt), and verifies a Superspace macOS release.

Options:
  --skip-tests              Skip Swift/TS preflight tests and --verify-ax.
  --skip-notarize           Sign with Developer ID only (skip notarytool + stapler).
  --notary-profile NAME     Keychain profile for xcrun notarytool (default: notarytool).
  --allow-dirty             Allow running with uncommitted changes in git.
  --publish                 Tag v<version> and publish GitHub Release with assets.
  --notes-file PATH         Markdown release notes file used with --publish.
  -h, --help                Show this help.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-tests)
            SKIP_TESTS=1
            shift
            ;;
        --skip-notarize)
            SKIP_NOTARIZE=1
            shift
            ;;
        --notary-profile)
            NOTARY_PROFILE="${2:-}"
            shift 2
            ;;
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        --publish)
            PUBLISH=1
            shift
            ;;
        --notes-file)
            NOTES_FILE="${2:-}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

VERSION="${SUPERSPACE_VERSION:-$(node -p "require('$REPO_ROOT/package.json').version")}"
BUILD_NUM="${SUPERSPACE_BUILD_NUMBER:-$(git -C "$REPO_ROOT" rev-list --count HEAD)}"
TAG="v${VERSION}"
ZIP_NAME="Superspace-${VERSION}-arm64.zip"
DMG_NAME="Superspace-${VERSION}-arm64.dmg"
MANIFEST_NAME="updates.json"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"
MANIFEST_PATH="$RELEASE_DIR/$MANIFEST_NAME"
CHECKSUM_PATH="$RELEASE_DIR/SHA256SUMS.txt"

echo "=== Superspace macOS Release Pipeline: ${TAG} (build ${BUILD_NUM}) ==="
echo "  Signing identity : ${SIGN_IDENTITY}"
echo "  Notary profile   : $([[ "$SKIP_NOTARIZE" -eq 1 ]] && echo "SKIPPED" || echo "$NOTARY_PROFILE")"
echo "  Output directory : ${RELEASE_DIR}"

if [[ "$ALLOW_DIRTY" -eq 0 && -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
    echo "Error: Working tree has uncommitted changes. Commit first or pass --allow-dirty." >&2
    exit 1
fi

if [[ "$SKIP_TESTS" -eq 0 ]]; then
    echo ""
    echo "[1/7] Running preflight verification (purity, Swift tests, typecheck, lint, --verify-ax)..."
    if grep -rn "import AppKit\|import SwiftUI" "$MACOS_DIR/Sources/SuperspaceCore/" >/dev/null 2>&1; then
        echo "Error: SuperspaceCore contains forbidden AppKit/SwiftUI imports." >&2
        exit 1
    fi
    (cd "$MACOS_DIR" && swift test -Xswiftc -warnings-as-errors)
    (cd "$REPO_ROOT" && npm run typecheck && npm run lint)
    (cd "$MACOS_DIR" && swift build -Xswiftc -warnings-as-errors && .build/debug/superspace-metal --verify-ax)
else
    echo ""
    echo "[1/7] Skipping preflight tests (--skip-tests)..."
fi

echo ""
echo "[2/7] Building and signing Superspace.app inside-out (Developer ID + Hardened Runtime)..."
SUPERSPACE_VERSION="$VERSION" \
SUPERSPACE_BUILD_NUMBER="$BUILD_NUM" \
SUPERSPACE_SIGN_IDENTITY="$SIGN_IDENTITY" \
    "$MACOS_DIR/bundle-app.sh" --release

rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

TMP_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/superspace-release-stage.XXXXXX")"
cleanup() {
    rm -rf "$TMP_STAGE"
}
trap cleanup EXIT INT TERM

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
    echo ""
    echo "[3/7] Notarizing Superspace.app via Apple notarytool (profile: $NOTARY_PROFILE)..."
    APP_NOTARY_ZIP="$TMP_STAGE/Superspace-notary.zip"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$APP_NOTARY_ZIP"
    xcrun notarytool submit "$APP_NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    echo "Stapling notarization ticket to Superspace.app..."
    xcrun stapler staple "$APP_BUNDLE"
    xcrun stapler validate "$APP_BUNDLE"
else
    echo ""
    echo "[3/7] Skipping notarization (--skip-notarize)..."
fi

echo ""
echo "[4/7] Packaging $ZIP_NAME (ditto --sequesterRsrc) and creating $DMG_NAME (LZFSE / ULFO)..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

UPDATER_PUBKEY_FILE="$REPO_ROOT/tools/updater-public-ed25519-key.txt"
if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
    MANIFEST_NOTES="Superspace ${TAG}"
    if [[ -n "$NOTES_FILE" && -f "$NOTES_FILE" ]]; then
        FIRST_NOTE_LINE="$(awk 'NF && $0 !~ /^#/ { print; exit }' "$NOTES_FILE" | cut -c1-500)"
        if [[ -n "$FIRST_NOTE_LINE" ]]; then
            MANIFEST_NOTES="$FIRST_NOTE_LINE"
        fi
    fi
    swift "$REPO_ROOT/tools/sign-update-manifest.swift" sign \
        --version "$VERSION" \
        --build "$BUILD_NUM" \
        --min-macos 14.0 \
        --url "https://github.com/${GITHUB_REPO}/releases/download/${TAG}/${ZIP_NAME}" \
        --notes-url "https://github.com/${GITHUB_REPO}/releases/tag/${TAG}" \
        --archive "$ZIP_PATH" \
        --expected-pubkey-file "$UPDATER_PUBKEY_FILE" \
        --notes "$MANIFEST_NOTES" \
        --out "$MANIFEST_PATH"
else
    echo "Skipping signed $MANIFEST_NAME generation (--skip-notarize: unnotarized builds must not publish updater feeds)."
fi

DMG_STAGE="$TMP_STAGE/dmg-root"
mkdir -p "$DMG_STAGE"
ditto "$APP_BUNDLE" "$DMG_STAGE/Superspace.app"
ln -s /Applications "$DMG_STAGE/Applications"

# ULFO (LZFSE) mounts & copies ~5x faster than UDZO/ULMO on Apple Silicon (requires macOS 10.11+, we target 14.0+)
hdiutil create \
    -volname "Superspace ${VERSION}" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format ULFO \
    "$DMG_PATH" >/dev/null

codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
    echo ""
    echo "[5/7] Notarizing and stapling $DMG_NAME..."
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
else
    echo ""
    echo "[5/7] Skipping DMG notarization (--skip-notarize)..."
fi

echo ""
echo "[6/7] Running strict release artifact verification (Gatekeeper, stapler, codesign, Mach-O, entitlements)..."
if [[ "$SKIP_NOTARIZE" -eq 1 ]]; then
    SUPERSPACE_SKIP_NOTARIZATION_CHECK=1 "$VERIFY_SCRIPT" "$APP_BUNDLE"
    SUPERSPACE_SKIP_NOTARIZATION_CHECK=1 "$VERIFY_SCRIPT" "$DMG_PATH"
    (cd "$RELEASE_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > "$CHECKSUM_PATH")
else
    SUPERSPACE_VERIFY_MANIFEST="$MANIFEST_PATH" SUPERSPACE_VERIFY_ARCHIVE="$ZIP_PATH" "$VERIFY_SCRIPT" "$APP_BUNDLE"
    "$VERIFY_SCRIPT" "$DMG_PATH"
    (cd "$RELEASE_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" "$MANIFEST_NAME" > "$CHECKSUM_PATH")
fi
echo ""
echo "Checksums ($CHECKSUM_PATH):"
cat "$CHECKSUM_PATH"

if [[ "$PUBLISH" -eq 1 ]]; then
    echo ""
    echo "[7/7] Tagging $TAG and publishing GitHub Release on $GITHUB_REPO..."
    if [[ "$SKIP_NOTARIZE" -eq 1 ]]; then
        echo "Error: Refusing --publish without notarization." >&2
        exit 1
    fi
    if ! git -C "$REPO_ROOT" rev-parse "$TAG" >/dev/null 2>&1; then
        git -C "$REPO_ROOT" tag -a "$TAG" -m "Superspace ${TAG}"
    fi
    git -C "$REPO_ROOT" push origin "$TAG"
    GH_ARGS=(release create "$TAG" -R "$GITHUB_REPO" --title "Superspace ${TAG}" "$DMG_PATH" "$ZIP_PATH" "$MANIFEST_PATH" "$CHECKSUM_PATH")
    if [[ -n "$NOTES_FILE" && -f "$NOTES_FILE" ]]; then
        GH_ARGS+=(--notes-file "$NOTES_FILE")
    else
        GH_ARGS+=(--generate-notes)
    fi
    gh "${GH_ARGS[@]}"
else
    echo ""
    echo "[7/7] Release artifacts ready in $RELEASE_DIR (pass --publish to tag & create GitHub Release)."
fi

ls -lh "$RELEASE_DIR"
