#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Build a ready-to-sideload unsigned WinPhone10VM.ipa on macOS (for BariStore / LiveContainer).
# Zero embedded dynamic frameworks — 100% statically linked.
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

for cmd in xcodegen meson ninja pkg-config xcodebuild; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Missing required macOS tool: $cmd"
        echo "Install prerequisites with: brew install xcodegen meson ninja pkg-config"
        exit 1
    fi
done

echo "[1/4] Building static iOS dependencies (libffi, glib, libslirp)..."
bash scripts/build_ios_deps.sh

echo "[2/4] Building ARM64 VM engine static library (build/ios/libwinvm.a)..."
make -j"$(sysctl -n hw.ncpu)" ios-lib

echo "[3/4] Generating Xcode project and compiling Release iphoneos bundle..."
xcodegen generate --spec ios/project.yml
xcodebuild \
    -project ios/WinPhone10VM.xcodeproj \
    -scheme WinPhone10VM \
    -configuration Release \
    -sdk iphoneos \
    -arch arm64 \
    -derivedDataPath build/DerivedData \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    AD_HOC_CODE_SIGNING_ALLOWED=YES \
    build

APP_PATH="build/DerivedData/Build/Products/Release-iphoneos/WinPhone10VM.app"
if [ ! -d "$APP_PATH" ]; then
    echo "Error: Expected .app not found at $APP_PATH"
    exit 1
fi

echo "[4/4] Packaging build/WinPhone10VM.ipa for BariStore / LiveContainer..."
STAGE="build/ipa_stage"
rm -rf "$STAGE" build/WinPhone10VM.ipa
mkdir -p "$STAGE/Payload"
cp -R "$APP_PATH" "$STAGE/Payload/WinPhone10VM.app"
(cd "$STAGE" && zip -qry "$ROOT/build/WinPhone10VM.ipa" Payload)
rm -rf "$STAGE"

echo "=== SUCCESS ==="
ls -lh build/WinPhone10VM.ipa
echo "Install build/WinPhone10VM.ipa into LiveContainer via BariStore, enable JIT with StikDebug, and import code.fd + vars.fd + windows10m.hvsparse."
