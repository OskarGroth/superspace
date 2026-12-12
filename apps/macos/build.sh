#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

echo "[1/3] Compiling Swift release binary..."
swift build -c release

echo "[2/3] Precompiling Shaders.metallib via xcrun metal..."
TMP_MSL="$(mktemp /tmp/superspace-shaders.XXXXXX.metal)"
TMP_AIR="$(mktemp /tmp/superspace-shaders.XXXXXX.air)"
trap 'rm -f "$TMP_MSL" "$TMP_AIR"' EXIT

python3 - <<'PY' > "$TMP_MSL"
with open("Sources/SuperspaceCore/Shaders.swift", "r", encoding="utf-8") as f:
    src = f.read()
start = src.index('#"""\n') + 5
end = src.rindex('\n"""#')
print(src[start:end])
PY

xcrun -sdk macosx metal -O2 -ffast-math -c "$TMP_MSL" -o "$TMP_AIR"
xcrun -sdk macosx metallib "$TMP_AIR" -o .build/release/Shaders.metallib

echo "[3/4] Bundling shared visual sandbox renderer (osr-helper/visual-sandbox.mjs)..."
REPO_ROOT="$(cd ../.. && pwd)"
if [ -x "$REPO_ROOT/node_modules/.bin/rolldown" ]; then
    "$REPO_ROOT/node_modules/.bin/rolldown" \
        "$REPO_ROOT/shared/visualSandbox.ts" \
        --format esm \
        --platform node \
        --file osr-helper/visual-sandbox.mjs
    echo "Built: osr-helper/visual-sandbox.mjs"
else
    echo "Error: rolldown not found at $REPO_ROOT/node_modules/.bin/rolldown (run npm install at repo root)." >&2
    exit 1
fi

echo "[4/4] Compiling zero-copy Chromium IOSurface N-API sender (osr-helper/iosurface_sender.node)..."
NODE_INC=""
for candidate in /opt/homebrew/include/node /usr/local/include/node; do
    if [ -f "$candidate/node_api.h" ]; then
        NODE_INC="$candidate"
        break
    fi
done

if [ -n "$NODE_INC" ]; then
    clang++ -O2 -std=c++17 -shared -fPIC -undefined dynamic_lookup \
        -I"$NODE_INC" \
        -framework IOSurface -framework CoreFoundation \
        osr-helper/iosurface_sender.cc \
        -o osr-helper/iosurface_sender.node
    echo "Built: osr-helper/iosurface_sender.node"
else
    echo "Warning: node_api.h not found; skipping osr-helper/iosurface_sender.node"
fi

echo "Built: .build/release/superspace-metal + .build/release/Shaders.metallib"
ls -lh .build/release/superspace-metal .build/release/Shaders.metallib osr-helper/iosurface_sender.node 2>/dev/null || true
