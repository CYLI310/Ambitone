#!/bin/bash
# Builds OpenEQ.app into ./build
#   scripts/build-app.sh            release build for this Mac's architecture
#   UNIVERSAL=1 scripts/build-app.sh  universal (Apple silicon + Intel) build
set -euo pipefail
cd "$(dirname "$0")/.."

# Always use the Xcode toolchain (a swiftly/other toolchain on PATH may not match the SDK).
SWIFT=(xcrun swift)
ARCH_FLAGS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then ARCH_FLAGS=(--arch arm64 --arch x86_64); fi

echo "==> Building (release)"
"${SWIFT[@]}" build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR=$("${SWIFT[@]}" build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)

APP=build/OpenEQ.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/OpenEQ" "$APP/Contents/MacOS/OpenEQ"
cp Resources/Info.plist "$APP/Contents/Info.plist"

if [[ ! -f Resources/AppIcon.icns ]]; then
  echo "==> Rendering icon"
  TMP=$(mktemp -d)
  "${SWIFT[@]}" scripts/make-icon.swift "$TMP/icon.png" >/dev/null
  ICONSET="$TMP/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
  rm -rf "$TMP"
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "==> Signing"
# SIGN_IDENTITY="Developer ID Application: …" signs with your own certificate. The default is
# an ad-hoc signature whose designated requirement is the bundle identifier, so the System Audio
# Recording permission survives rebuilds (an ad-hoc signature's default requirement is its code
# hash, which changes on every build and would make macOS ask for permission again).
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - --timestamp=none \
    -r='designated => identifier "io.github.openeq.OpenEQ"' "$APP"
fi

echo "==> Done: $APP"
