#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
EXPECTED_TEAM_ID="${SUPERSPACE_EXPECTED_TEAM_ID:-ZQK6SX26CE}"
EXPECTED_BUNDLE_ID="sh.superspace.app"
SKIP_NOTARIZATION_CHECK="${SUPERSPACE_SKIP_NOTARIZATION_CHECK:-0}"
UPDATER_PUBKEY_FILE="$REPO_ROOT/tools/updater-public-ed25519-key.txt"
EXPECTED_UPDATER_PUBKEY="${SUPERSPACE_EXPECTED_UPDATER_PUBKEY:-}"
if [[ -z "$EXPECTED_UPDATER_PUBKEY" && -f "$UPDATER_PUBKEY_FILE" ]]; then
    EXPECTED_UPDATER_PUBKEY="$(tr -d '[:space:]' < "$UPDATER_PUBKEY_FILE")"
fi

usage() {
    echo "Usage: $(basename "$0") /path/to/Superspace.app-or-.dmg" >&2
}

if [[ $# -ne 1 ]]; then
    usage
    exit 2
fi

ARTIFACT="$1"
if [[ ! -e "$ARTIFACT" ]]; then
    echo "Release artifact does not exist: $ARTIFACT" >&2
    exit 2
fi
ARTIFACT="$(/bin/realpath "$ARTIFACT")"

for tool in codesign file find grep hdiutil plutil realpath spctl xcrun; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing required tool: $tool" >&2
        exit 2
    fi
done

TEMP_ROOT="$(/bin/realpath "$(mktemp -d "${TMPDIR:-/tmp}/superspace-verify.XXXXXX")")"
MOUNT_DIR=""

cleanup() {
    if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
        hdiutil detach "$MOUNT_DIR" >/dev/null 2>&1 || true
    fi
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT INT TERM

FAILURES=0
fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "  PASS: $*"
}

SCAN_ROOT=""
APP_BUNDLE=""

echo "Verifying Superspace release artifact: $ARTIFACT"

case "$ARTIFACT" in
    *.dmg)
        if [[ "$SKIP_NOTARIZATION_CHECK" != "1" ]]; then
            if xcrun stapler validate "$ARTIFACT" >/dev/null 2>&1; then
                pass "DMG has valid stapled notarization ticket"
            else
                fail "DMG has no valid stapled notarization ticket"
            fi
            if spctl --assess --type open --context context:primary-signature --verbose=2 "$ARTIFACT" >/dev/null 2>&1; then
                pass "DMG passes Gatekeeper assessment"
            else
                fail "DMG fails Gatekeeper assessment"
            fi
        fi

        MOUNT_DIR="$TEMP_ROOT/mount"
        mkdir -p "$MOUNT_DIR"
        if ! hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT_DIR" "$ARTIFACT" >/dev/null; then
            echo "Could not mount DMG read-only: $ARTIFACT" >&2
            exit 2
        fi
        SCAN_ROOT="$MOUNT_DIR"

        while IFS= read -r -d '' top_level_item; do
            rel="${top_level_item#"$SCAN_ROOT"/}"
            case "$rel" in
                Superspace.app|Applications|.DS_Store|.fseventsd|.VolumeIcon.icns|.background)
                    ;;
                *)
                    fail "unexpected top-level DMG item: $rel"
                    ;;
            esac
        done < <(find "$SCAN_ROOT" -mindepth 1 -maxdepth 1 -print0)

        if [[ ! -d "$SCAN_ROOT/Superspace.app" || -L "$SCAN_ROOT/Superspace.app" ]]; then
            fail "DMG must contain Superspace.app as a top-level directory"
        else
            APP_BUNDLE="$SCAN_ROOT/Superspace.app"
            pass "DMG contains top-level Superspace.app"
        fi

        if [[ ! -L "$SCAN_ROOT/Applications" || "$(readlink "$SCAN_ROOT/Applications" 2>/dev/null || true)" != "/Applications" ]]; then
            fail "DMG must contain Applications -> /Applications symlink"
        else
            pass "DMG contains Applications symlink"
        fi
        ;;
    *.app)
        if [[ ! -d "$ARTIFACT" ]]; then
            echo "App artifact is not a directory: $ARTIFACT" >&2
            exit 2
        fi
        SCAN_ROOT="$ARTIFACT"
        APP_BUNDLE="$ARTIFACT"
        ;;
    *)
        echo "Artifact must be a .app or .dmg: $ARTIFACT" >&2
        exit 2
        ;;
esac

# 1. Info.plist validation
if [[ -n "$APP_BUNDLE" ]]; then
    INFO_PLIST="$APP_BUNDLE/Contents/Info.plist"
    if [[ ! -f "$INFO_PLIST" ]]; then
        fail "Missing Info.plist"
    else
        plutil -lint "$INFO_PLIST" >/dev/null 2>&1 || fail "Invalid Info.plist"
        bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO_PLIST" 2>/dev/null || true)"
        version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST" 2>/dev/null || true)"
        build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST" 2>/dev/null || true)"
        updater_pubkey="$(/usr/libexec/PlistBuddy -c 'Print :SuperspaceUpdaterPublicEDKey' "$INFO_PLIST" 2>/dev/null || true)"
        [[ "$bundle_id" == "$EXPECTED_BUNDLE_ID" ]] || fail "Expected CFBundleIdentifier=$EXPECTED_BUNDLE_ID, got ${bundle_id:-missing}"
        [[ -n "$version" && -n "$build" ]] || fail "Missing CFBundleShortVersionString or CFBundleVersion"
        if [[ -z "$EXPECTED_UPDATER_PUBKEY" ]]; then
            fail "Missing expected updater public key file ($UPDATER_PUBKEY_FILE)"
        elif [[ "$updater_pubkey" != "$EXPECTED_UPDATER_PUBKEY" ]]; then
            fail "Expected SuperspaceUpdaterPublicEDKey=$EXPECTED_UPDATER_PUBKEY, got ${updater_pubkey:-missing}"
        else
            pass "Info.plist SuperspaceUpdaterPublicEDKey matches pinned Ed25519 key"
        fi
        pass "Info.plist valid ($bundle_id v$version build $build)"
    fi
fi

# 2. Zero leaked development/source artifacts, world-writable files, or escaping symlinks
while IFS= read -r -d '' dev_file; do
    fail "development/source artifact present: ${dev_file#"$SCAN_ROOT"/}"
done < <(find "$SCAN_ROOT" \( \
    \( -type d -name "*.dSYM" \) -o \
    \( -type f \( \
        -name "*.swift" -o -name "*.m" -o -name "*.mm" -o \
        -name "*.c" -o -name "*.cpp" -o -name "*.h" -o \
        -name "*.swiftmodule" -o -name "*.swiftinterface" -o \
        -name "*.swiftsourceinfo" \
    \) \) \
\) -print0)

while IFS= read -r -d '' writable_path; do
    fail "world-writable item present: ${writable_path#"$SCAN_ROOT"/}"
done < <(find "$SCAN_ROOT" -perm -0002 -print0)

while IFS= read -r -d '' sym; do
    target="$(readlink "$sym")"
    if [[ "$sym" == "$SCAN_ROOT/Applications" && "$target" == "/Applications" ]]; then
        continue
    fi
    if ! resolved="$(/bin/realpath "$sym" 2>/dev/null)"; then
        fail "broken symlink: ${sym#"$SCAN_ROOT"/} -> $target"
        continue
    fi
    case "$resolved" in
        "$SCAN_ROOT"|"$SCAN_ROOT"/*) ;;
        *) fail "symlink escapes artifact: ${sym#"$SCAN_ROOT"/} -> $target" ;;
    esac
done < <(find "$SCAN_ROOT" -type l -print0)

# 3. Required resources & strict code-signature / Hardened Runtime / entitlement checks
if [[ -n "$APP_BUNDLE" ]]; then
    for req in \
        "Contents/MacOS/Superspace" \
        "Contents/Resources/Shaders.metallib" \
        "Contents/Resources/osr-helper/main.mjs" \
        "Contents/Resources/osr-helper/visual-sandbox.mjs" \
        "Contents/Helpers/superspace-swiftui-host" \
        "Contents/Helpers/superspace-sim-host"; do
        if [[ ! -e "$APP_BUNDLE/$req" ]]; then
            fail "Missing required bundled component: $req"
        fi
    done

    if codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE" >/dev/null 2>&1; then
        pass "codesign --verify --deep --strict"
    else
        fail "codesign --verify --deep --strict failed on $APP_BUNDLE"
    fi

    # Verify every Mach-O binary inside the app bundle
    while IFS= read -r -d '' candidate; do
        file_desc="$(file -b "$candidate" 2>/dev/null || true)"
        if [[ "$file_desc" != *Mach-O* ]]; then
            continue
        fi
        rel="${candidate#"$APP_BUNDLE"/}"
        cs_info="$(codesign -dvv "$candidate" 2>&1 || true)"
        if ! printf '%s\n' "$cs_info" | grep -q "TeamIdentifier=${EXPECTED_TEAM_ID}"; then
            fail "$rel not signed by TeamIdentifier=${EXPECTED_TEAM_ID}"
        fi
        if ! printf '%s\n' "$cs_info" | grep -q "Authority=Developer ID Application:"; then
            fail "$rel not signed with Developer ID Application certificate"
        fi
        if ! printf '%s\n' "$cs_info" | grep -q "Timestamp="; then
            fail "$rel missing secure Apple timestamp"
        fi
        if [[ "$file_desc" == *executable* ]]; then
            if ! printf '%s\n' "$cs_info" | grep -q "flags=.*runtime"; then
                fail "$rel executable missing Hardened Runtime flag"
            fi
        fi

        # Entitlement scoping: disable-library-validation allowed ONLY on Seatbelt-sandboxed superspace-swiftui-host
        ent_xml="$(codesign -d --entitlements - --xml "$candidate" 2>/dev/null || true)"
        if [[ "$rel" == "Contents/MacOS/Superspace" ]]; then
            if ! printf '%s\n' "$ent_xml" | grep -q "com.apple.security.device.audio-input"; then
                fail "Main Superspace binary missing audio-input entitlement"
            fi
            if printf '%s\n' "$ent_xml" | grep -q "disable-library-validation"; then
                fail "Main Superspace binary must NOT carry disable-library-validation"
            fi
        elif [[ "$rel" == "Contents/Helpers/superspace-swiftui-host" ]]; then
            if ! printf '%s\n' "$ent_xml" | grep -q "com.apple.security.cs.disable-library-validation"; then
                fail "superspace-swiftui-host missing disable-library-validation entitlement for local preview dylibs"
            fi
        fi
        pass "Mach-O verified: $rel"
    done < <(find "$APP_BUNDLE" -type f -print0)

    if [[ "$SKIP_NOTARIZATION_CHECK" != "1" ]]; then
        if xcrun stapler validate "$APP_BUNDLE" >/dev/null 2>&1; then
            pass "Superspace.app has valid stapled notarization ticket"
        else
            fail "Superspace.app has no valid stapled notarization ticket"
        fi
        if spctl --assess --type exec --verbose=2 "$APP_BUNDLE" >/dev/null 2>&1; then
            pass "Superspace.app passes Gatekeeper exec assessment"
        else
            fail "Superspace.app fails Gatekeeper exec assessment"
        fi
    fi

    if [[ -n "${SUPERSPACE_VERIFY_MANIFEST:-}" ]]; then
        if [[ ! -f "$SUPERSPACE_VERIFY_MANIFEST" ]]; then
            fail "Missing update manifest to verify: $SUPERSPACE_VERIFY_MANIFEST"
        else
            VERIFY_MANIFEST_ARGS=(
                "$REPO_ROOT/tools/sign-update-manifest.swift" verify
                --manifest "$SUPERSPACE_VERIFY_MANIFEST"
                --pubkey-file "$UPDATER_PUBKEY_FILE"
            )
            if [[ -n "${SUPERSPACE_VERIFY_ARCHIVE:-}" ]]; then
                VERIFY_MANIFEST_ARGS+=(--archive "$SUPERSPACE_VERIFY_ARCHIVE")
            fi
            if swift "${VERIFY_MANIFEST_ARGS[@]}" >/dev/null 2>&1; then
                pass "Signed updates.json verified against pinned Ed25519 public key"
            else
                fail "Signed updates.json failed Ed25519/archive verification"
            fi
        fi
    fi
fi

if [[ "$FAILURES" -gt 0 ]]; then
    echo "Release verification FAILED with $FAILURES error(s)." >&2
    exit 1
fi

echo "Release verification PASSED cleanly."
